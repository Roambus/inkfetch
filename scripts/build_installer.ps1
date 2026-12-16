# InkFetch 本地安装版打包脚本（Inno Setup 6）
#
#   powershell -ExecutionPolicy Bypass -File scripts\build_installer.ps1
#   powershell -ExecutionPolicy Bypass -File scripts\build_installer.ps1 -SkipBuild
#
# 流程：
#   1. flutter build windows --release（-SkipBuild 时复用现有产物）
#   2. 用 Inno Setup 的 ISCC 把 Release 目录 + VC++ 运行时打成
#      dist\InkFetch-<版本>-windows-x64-setup.exe
#
# 与 build_single_exe.ps1 的区别：
#   * 单文件版 = 免安装，拷到哪跑哪（自研 SFX，启动时解到 %TEMP%）；
#   * 安装版（本脚本）= 装到 %LOCALAPPDATA%\Programs\InkFetch，有快捷方式、
#     支持覆盖升级与卸载。
#
# 为什么要单独做安装版：自解压壳每次启动都要解包，且最容易触发 Windows
# 的「未知发布者」提示。安装版只在安装那一次面对 SmartScreen，之后从
# 快捷方式启动的是普通本地程序。
#
# 签名说明（重要）：仓库里没有代码签名证书，构建出的安装包是**未签名**的。
# 没有证书就无法彻底消除 SmartScreen 首次警告——自签证书与不签等效。
# 本脚本能做的是把「每次启动都被拦」降为「只在安装时被拦一次」。

param(
    [switch]$SkipBuild
)

$ErrorActionPreference = "Stop"
Set-Location (Split-Path $PSScriptRoot -Parent)

$root = Get-Location
$releaseDir = Join-Path $root "build\windows\x64\runner\Release"
$distDir = Join-Path $root "dist"
$issFile = Join-Path $root "scripts\installer\InkFetch.iss"
$redistDir = Join-Path $root "scripts\installer\redist"

# ---------------------------------------------------------------- 前置检查
if (!(Test-Path $issFile)) {
    throw "找不到安装脚本：$issFile"
}

# VC++ 运行时必须随包分发，缺了会在干净机器上「双击起不来」。
$runtimeDlls = @("vcruntime140.dll", "vcruntime140_1.dll", "msvcp140.dll")
$missing = @($runtimeDlls | Where-Object { !(Test-Path (Join-Path $redistDir $_)) })
if ($missing.Count -gt 0) {
    $missingText = $missing -join ', '
    throw "缺少 VC++ 运行时 DLL：$missingText`n它们应当位于：$redistDir`n从 Visual Studio 的 Redist 目录复制（不要从 System32 复制）：`n  <VS>\VC\Redist\MSVC\<版本>\x64\Microsoft.VC143.CRT\"
}

# ISCC 探测：PATH → 常见安装位置。找不到就明确报错，不自动下载安装。
$isccCommand = Get-Command iscc -ErrorAction SilentlyContinue
$iscc = if ($isccCommand) { $isccCommand.Source } else { $null }
if (!$iscc) {
    foreach ($candidate in @(
            "C:\Program Files (x86)\Inno Setup 6\ISCC.exe",
            "C:\Program Files\Inno Setup 6\ISCC.exe",
            "C:\Program Files (x86)\Inno Setup 5\ISCC.exe")) {
        if (Test-Path $candidate) { $iscc = $candidate; break }
    }
}
if (!$iscc) {
    throw "找不到 Inno Setup 的 ISCC.exe。`n请先安装 Inno Setup 6：`n  winget install JRSoftware.InnoSetup`n或从 https://jrsoftware.org/isdl.php 下载安装。"
}
Write-Host "==> ISCC：$iscc" -ForegroundColor Cyan

# ---------------------------------------------------------------- 构建
if (!$SkipBuild) {
    $flutterCommand = Get-Command flutter -ErrorAction SilentlyContinue
    $flutter = if ($flutterCommand) { $flutterCommand.Source } else { $null }
    if (!$flutter) {
        foreach ($candidate in @("C:\flutter\flutter\bin\flutter.bat", "C:\flutter\bin\flutter.bat")) {
            if (Test-Path $candidate) { $flutter = $candidate; break }
        }
    }
    if (!$flutter) { throw "找不到 flutter 命令，请先安装 Flutter SDK 或把它加入 PATH" }

    Write-Host "==> flutter pub get" -ForegroundColor Cyan
    & $flutter pub get | Out-Host

    # 站点/中转地址来自环境变量，与单文件版保持一致的口径。
    $defines = @()
    if ($env:INKFETCH_SITE_URL) { $defines += "--dart-define=INKFETCH_SITE_URL=$env:INKFETCH_SITE_URL" }
    if ($env:INKFETCH_RELAY_URL) { $defines += "--dart-define=INKFETCH_RELAY_URL=$env:INKFETCH_RELAY_URL" }
    if ($env:INKFETCH_RELAY_TOKEN) { $defines += "--dart-define=INKFETCH_RELAY_TOKEN=$env:INKFETCH_RELAY_TOKEN" }

    Write-Host "==> flutter build windows --release" -ForegroundColor Cyan
    if ($defines.Count -gt 0) {
        Write-Host "    注入配置：$($defines -join ' ')"
        & $flutter build windows --release @defines
    } else {
        Write-Host "    未提供 INKFETCH_* 环境变量，构建无站点的降级版" -ForegroundColor Yellow
        & $flutter build windows --release
    }
    if ($LASTEXITCODE -ne 0) { throw "flutter build windows 失败" }
}

if (!(Test-Path (Join-Path $releaseDir "InkFetch.exe"))) {
    throw "找不到构建产物：$releaseDir\InkFetch.exe"
}

# 版本号取自 pubspec.yaml（2.9.1+14 -> 2.9.1；3.4.0-beta.1+27 -> 3.4.0-beta.1）
$versionRaw = (Select-String -Path (Join-Path $root "pubspec.yaml") -Pattern '^version:\s*(\S+)').Matches[0].Groups[1].Value
$version = ($versionRaw -split '\+')[0]
# Windows 版本资源只接受纯数字段，预发布后缀单独用于展示与文件名。
$numericVersion = if ($version -match '^(\d+(?:\.\d+)*)') { $Matches[1] } else { '0.0.0' }

New-Item -ItemType Directory -Force -Path $distDir | Out-Null

Write-Host "==> 编译安装包（版本 $version，版本资源 $numericVersion）" -ForegroundColor Cyan
$isccArgs = @(
    "/Qp",
    "/DMyAppVersion=$version",
    "/DMyAppNumericVersion=$numericVersion",
    "/O$distDir",
    $issFile
)
& $iscc @isccArgs
if ($LASTEXITCODE -ne 0) { throw "ISCC 编译失败（退出码 $LASTEXITCODE）" }

$outFile = Join-Path $distDir "InkFetch-$version-windows-x64-setup.exe"
if (!(Test-Path $outFile)) { throw "安装包未生成：$outFile" }

$sizeMb = [math]::Round((Get-Item $outFile).Length / 1MB, 1)
Write-Host ""
Write-Host "完成。" -ForegroundColor Green
Write-Host "安装包：$outFile"
Write-Host "大小：$sizeMb MB"
Write-Host "SHA256：$((Get-FileHash $outFile -Algorithm SHA256).Hash)"
Write-Host ""
Write-Host "说明：安装包未做代码签名（仓库无证书）。没有证书就无法消除" -ForegroundColor Yellow
Write-Host "Windows 的「未知发布者」提示；自签证书与不签等效。" -ForegroundColor Yellow
Write-Host "可用上面这行 SHA-256 校验下载完整性。" -ForegroundColor Yellow
