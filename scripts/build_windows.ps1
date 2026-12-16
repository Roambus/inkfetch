# InkFetch Windows build script
# Requires Flutter SDK 3.47.0+ and Visual Studio 2022
# with the "Desktop development with C++" workload.
#
# 构建 release、真正的单文件便携 EXE 和 Inno 安装版：
#   powershell -ExecutionPolicy Bypass -File scripts\build_windows.ps1
#   powershell -ExecutionPolicy Bypass -File scripts\build_windows.ps1 -SkipBuild
#   powershell -ExecutionPolicy Bypass -File scripts\build_windows.ps1 -SkipBuild -SkipSmoke

param(
    [switch]$SkipBuild,
    [switch]$SkipSmoke
)

$ErrorActionPreference = "Stop"
Set-Location (Split-Path $PSScriptRoot -Parent)
$root = Get-Location

# 本机 Flutter 未必加入 PATH，优先使用已验证的固定 SDK 位置。
$flutterCommand = Get-Command flutter -ErrorAction SilentlyContinue
$flutter = if ($flutterCommand) { $flutterCommand.Source } else { $null }
if (!$flutter) {
    foreach ($candidate in @("C:\flutter\flutter\bin\flutter.bat", "C:\flutter\bin\flutter.bat")) {
        if (Test-Path $candidate) { $flutter = $candidate; break }
    }
}
if (!$flutter) { throw "找不到 flutter 命令，请安装 Flutter SDK 或把它加入 PATH" }
Write-Host "==> Flutter：$flutter" -ForegroundColor Cyan

if (!$SkipBuild) {
    Write-Host "==> flutter pub get" -ForegroundColor Cyan
    & $flutter pub get
    if ($LASTEXITCODE -ne 0) { throw "flutter pub get 失败（退出码 $LASTEXITCODE）" }

    Write-Host "==> flutter build windows --release" -ForegroundColor Cyan
    & $flutter build windows --release
    if ($LASTEXITCODE -ne 0) { throw "flutter build windows 失败（退出码 $LASTEXITCODE）" }
}

$releaseDir = Join-Path $root "build\windows\x64\runner\Release"
if (!(Test-Path (Join-Path $releaseDir "InkFetch.exe"))) {
    throw "Build output not found: $releaseDir\InkFetch.exe"
}

$versionRaw = (Select-String -Path (Join-Path $root "pubspec.yaml") -Pattern '^version:\s*(\S+)' |
    Select-Object -First 1).Matches.Groups[1].Value
if (-not $versionRaw) { throw "Cannot read version from pubspec.yaml" }
# 去掉 +build 号；保留 -beta.1 之类的预发布后缀，产物名与版本号保持一致。
$version = ($versionRaw -split '\+')[0]

$distDir = Join-Path $root "dist"
New-Item -ItemType Directory -Force -Path $distDir | Out-Null

# Low 完整性目录中的文件会继承 Low 标签。从这种目录启动的安装器/便携壳
# 不能写普通用户的 Temp、桌面、开始菜单和 HKCU。发布前统一恢复 Medium。
$icacls = Join-Path $env:SystemRoot "System32\icacls.exe"
if (Test-Path $icacls) {
    & $icacls $distDir /setintegritylevel "(OI)(CI)medium" /T /C /Q | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "规范 dist 完整性标签失败（icacls $LASTEXITCODE）" }
} else {
    Write-Warning "未找到 icacls.exe；若构建目录带 Low 标签，安装器可能无法创建快捷方式和卸载项。"
}

# 单文件脚本会把 VC++ runtime 一并打包，并执行空目录启动/清理冒烟。
$singleExeScript = Join-Path $PSScriptRoot "build_single_exe.ps1"
Write-Host "==> 构建单文件便携 EXE" -ForegroundColor Cyan
if ($SkipSmoke) {
    & $singleExeScript -SkipBuild -SkipSmoke
} else {
    & $singleExeScript -SkipBuild
}
if (!$?) { throw "单文件 EXE 构建/验证失败" }

# 便携交付只保留上面的单文件 EXE，不再生成带 DLL/data 的 portable.zip。

# 安装版复用同一份 Release；Inno 脚本还会在安装后规范 {app} 的完整性标签。
$installerScript = Join-Path $PSScriptRoot "build_installer.ps1"
Write-Host "==> 构建 Inno 安装版" -ForegroundColor Cyan
& $installerScript -SkipBuild
if (!$?) { throw "安装版构建失败" }

$portablePath = Join-Path $distDir "InkFetch-$version-windows-x64.exe"
$setupPath = Join-Path $distDir "InkFetch-$version-windows-x64-setup.exe"
foreach ($package in @($portablePath, $setupPath)) {
    if (!(Test-Path $package)) { throw "最终产物不存在：$package" }
    if (Test-Path $icacls) {
        & $icacls $package /setintegritylevel medium /C /Q | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "规范产物完整性标签失败：$package" }
    }
}

Write-Host ""
Write-Host "Done." -ForegroundColor Green
Write-Host "Run:       $releaseDir\InkFetch.exe"
Write-Host "Portable:  $portablePath"
Write-Host "Installer: $setupPath"
