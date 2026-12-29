#Requires -Version 5.1
<#
.SYNOPSIS
  Windows Release 一键构建（Ninja 单配置生成器兜底）。

.DESCRIPTION
  默认的 Visual Studio 生成器在部分环境下会卡在 TryCompile 链接阶段；本脚本
  使用 VS 自带的 CMake + Ninja 完成 Release 构建，再把 runner 产物同步到
  build\windows\x64\runner\Release，方便直接启动或打安装包。

  可通过 -Configure 强制重新生成 Ninja 构建目录；否则复用已有的构建目录做
  增量构建（只重编改动过的 Dart/C++ 文件，通常几十秒内完成）。

.EXAMPLE
  pwsh -NoProfile -File scripts\build_windows_ninja.ps1

.EXAMPLE
  pwsh -NoProfile -File scripts\build_windows_ninja.ps1 -Configure -SkipCopy
#>
[CmdletBinding()]
param(
  [string]$ProjectDir = (Split-Path -Parent $PSScriptRoot),
  [string]$BuildDir = '',
  [switch]$Configure,
  [switch]$SkipCopy
)

$ErrorActionPreference = 'Stop'

function Find-VisualStudio {
  $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
  $paths = @()
  if (Test-Path $vswhere) {
    $paths += & $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
  }
  $paths += @(
    'C:\Program Files (x86)\Microsoft Visual Studio\2022\BuildTools',
    'C:\Program Files\Microsoft Visual Studio\2022\Community',
    'C:\Program Files\Microsoft Visual Studio\2022\Professional',
    'C:\Program Files\Microsoft Visual Studio\2022\Enterprise'
  )
  foreach ($path in $paths) {
    if ($path -and (Test-Path (Join-Path $path 'VC\Auxiliary\Build\vcvars64.bat'))) {
      return $path.Trim()
    }
  }
  throw '未找到带 C++ 工具链的 Visual Studio / Build Tools（需要 vcvars64.bat）。'
}

function Find-Flutter {
  if ($env:FLUTTER_ROOT) {
    $candidate = Join-Path $env:FLUTTER_ROOT 'bin\flutter.bat'
    if (Test-Path $candidate) { return $candidate }
  }
  $cmd = Get-Command flutter.bat -ErrorAction SilentlyContinue
  if ($cmd) { return $cmd.Source }
  throw '未找到 flutter.bat，请把 Flutter 加入 PATH 或设置 FLUTTER_ROOT。'
}

$ProjectDir = (Resolve-Path -LiteralPath $ProjectDir).Path
if (-not $BuildDir) { $BuildDir = Join-Path $ProjectDir 'build\ninja_test' }
$ReleaseDir = Join-Path $ProjectDir 'build\windows\x64\runner\Release'
$windowsDir = Join-Path $ProjectDir 'windows'
$vcvars = Join-Path (Find-VisualStudio) 'VC\Auxiliary\Build\vcvars64.bat'

$vsRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $vcvars)))
$cmake = Join-Path $vsRoot 'Common7\IDE\CommonExtensions\Microsoft\CMake\CMake\bin\cmake.exe'
if (-not (Test-Path -LiteralPath $cmake)) {
  $cmake = Get-ChildItem -LiteralPath $vsRoot -Recurse -Filter cmake.exe -ErrorAction SilentlyContinue |
    Where-Object { $_.FullName -match 'CMake\\bin\\cmake\.exe$' } |
    Select-Object -First 1 -ExpandProperty FullName
}
if (-not $cmake -or -not (Test-Path -LiteralPath $cmake)) { throw '未找到 Visual Studio 自带的 cmake.exe。' }

if ($Configure -or -not (Test-Path (Join-Path $BuildDir 'build.ninja'))) {
  $generatedConfig = Join-Path $windowsDir 'flutter\ephemeral\generated_config.cmake'
  if (-not (Test-Path $generatedConfig)) {
    $flutter = Find-Flutter
    Write-Host '首次配置：生成 Flutter Windows 工程配置…'
    & $flutter pub get
    if ($LASTEXITCODE -ne 0) { throw 'flutter pub get 失败。' }
    & $flutter build windows --release --config-only
    if ($LASTEXITCODE -ne 0) { throw 'flutter build windows --config-only 失败。' }
  }
  if ($Configure -and (Test-Path $BuildDir)) {
    Remove-Item -LiteralPath $BuildDir -Recurse -Force
  }
  New-Item -ItemType Directory -Force -Path $BuildDir | Out-Null
  $configureBat = Join-Path $BuildDir '_configure_ninja.bat'
  @"
@echo off
call "$vcvars" >nul
if errorlevel 1 exit /b 1
"$cmake" -S "$windowsDir" -B "$BuildDir" -G Ninja -DCMAKE_BUILD_TYPE=Release -DFLUTTER_TARGET_PLATFORM=windows-x64
"@ | Set-Content -LiteralPath $configureBat -Encoding ASCII
  Write-Host '配置 Ninja Release 构建目录…'
  & cmd.exe /d /c "`"$configureBat`""
  if ($LASTEXITCODE -ne 0) { throw 'CMake Ninja 配置失败。' }
}

New-Item -ItemType Directory -Force -Path $BuildDir | Out-Null
$buildBat = Join-Path $BuildDir '_build_ninja.bat'
@"
@echo off
call "$vcvars" >nul
if errorlevel 1 exit /b 1
"$cmake" --build "$BuildDir" --target install -v
"@ | Set-Content -LiteralPath $buildBat -Encoding ASCII

$stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
Write-Host "正在构建 Release（Ninja）：$BuildDir"
& cmd.exe /d /c "`"$buildBat`""
if ($LASTEXITCODE -ne 0) { throw 'Ninja 构建失败。' }
$stopwatch.Stop()
Write-Host ("构建完成，用时 {0:N1}s" -f $stopwatch.Elapsed.TotalSeconds)

$runnerDir = Join-Path $BuildDir 'runner'
$exe = Join-Path $runnerDir 'InkFetch.exe'
$appSo = Join-Path $runnerDir 'data\app.so'
if (-not (Test-Path $exe)) { throw "构建产物缺失：$exe" }
if (-not (Test-Path $appSo)) { throw "AOT 产物缺失：$appSo" }

if (-not $SkipCopy) {
  New-Item -ItemType Directory -Force -Path $ReleaseDir | Out-Null
  Get-ChildItem -LiteralPath $runnerDir -Force |
    Where-Object { $_.Name -notin @('CMakeFiles', 'cmake_install.cmake') } |
    ForEach-Object { Copy-Item -LiteralPath $_.FullName -Destination $ReleaseDir -Recurse -Force }
  $stamp = (Get-Item -LiteralPath (Join-Path $ReleaseDir 'InkFetch.exe')).LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss')
  Write-Host "已同步产物到：$ReleaseDir（InkFetch.exe 时间：$stamp）"
}