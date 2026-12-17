# InkFetch 单文件 EXE 打包脚本
#
#   powershell -ExecutionPolicy Bypass -File scripts\build_single_exe.ps1
#   powershell -ExecutionPolicy Bypass -File scripts\build_single_exe.ps1 -SkipBuild
#   powershell -ExecutionPolicy Bypass -File scripts\build_single_exe.ps1 -SkipSmoke
#
# 流程：
#   1. flutter build windows --release（-SkipBuild 时跳过，复用现有产物）
#   2. 用刚构建的 runner 当“打包器”，把 Release 目录里的运行所需文件
#      压进 dist\InkFetch-<版本>-windows-x64.exe
#   3. 校验单文件：拷到空目录里启动，确认不落盘、能起窗口、退出后无残留
#
# 单文件版运行时把内嵌资源解到 %TEMP%\InkFetch-<pid>-<计数>，窗口退出后
# 由同程序的 --gc 子进程删除；设置 / 记录 / 队列 / 断点续传状态存在
# HKCU\Software\InkFetch（注册表），因此磁盘上只会留下用户自己下载的文件。

param(
    [switch]$SkipBuild,
    [switch]$SkipSmoke
)

$ErrorActionPreference = "Stop"
Set-Location (Split-Path $PSScriptRoot -Parent)

# 站点/中转地址来自环境变量，不写进仓库。未提供时构建出的
# 是「无自建站点」的降级版：更新检查走 GitHub Release，加速入口隐藏。
$defines = @()
if ($env:INKFETCH_SITE_URL) { $defines += "--dart-define=INKFETCH_SITE_URL=$env:INKFETCH_SITE_URL" }
if ($env:INKFETCH_RELAY_URL) { $defines += "--dart-define=INKFETCH_RELAY_URL=$env:INKFETCH_RELAY_URL" }
if ($env:INKFETCH_RELAY_TOKEN) { $defines += "--dart-define=INKFETCH_RELAY_TOKEN=$env:INKFETCH_RELAY_TOKEN" }

$root = Get-Location
$releaseDir = Join-Path $root "build\windows\x64\runner\Release"
$distDir = Join-Path $root "dist"

# flutter 不在 PATH 时，回退到常见的 SDK 位置。
$flutterCommand = Get-Command flutter -ErrorAction SilentlyContinue
$flutter = if ($flutterCommand) { $flutterCommand.Source } else { $null }
if (!$flutter) {
    foreach ($candidate in @("C:\flutter\flutter\bin\flutter.bat", "C:\flutter\bin\flutter.bat")) {
        if (Test-Path $candidate) { $flutter = $candidate; break }
    }
}
if (!$flutter) { throw "找不到 flutter 命令，请先安装 Flutter SDK 或把它加入 PATH" }

if (!$SkipBuild) {
    Write-Host "==> flutter pub get" -ForegroundColor Cyan
    & $flutter pub get | Out-Host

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

# VC++ runtime 必须进入单文件归档。正常情况下 runner 已静态链接 CRT；
# 这里仍保留 app-local DLL，覆盖插件/engine 的动态 CRT 依赖。
$redistDir = Join-Path $root "scripts\installer\redist"
$runtimeDlls = @("vcruntime140.dll", "vcruntime140_1.dll", "msvcp140.dll")
foreach ($dll in $runtimeDlls) {
    $source = Join-Path $redistDir $dll
    if (!(Test-Path $source)) { throw "缺少 VC++ runtime：$source" }
    Copy-Item $source (Join-Path $releaseDir $dll) -Force
}

# 与安装版相同：Low 标签会让单文件壳无法使用普通 %TEMP%。
# 必须先规范 Release 中的 runner，否则 --pack 进程仍是 Low，无法向
# 已恢复 Medium 的 dist 写入输出。
$icacls = Join-Path $env:SystemRoot "System32\icacls.exe"
if (Test-Path $icacls) {
    & $icacls $releaseDir /setintegritylevel "(OI)(CI)medium" /T /C /Q | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "规范 Release 完整性标签失败（icacls $LASTEXITCODE）" }
    & $icacls $distDir /setintegritylevel "(OI)(CI)medium" /T /C /Q | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "规范 dist 完整性标签失败（icacls $LASTEXITCODE）" }
}

# 版本号取自 pubspec.yaml（例如 2.1.0+4 -> 2.1.0）
$version = (Select-String -Path (Join-Path $root "pubspec.yaml") -Pattern '^version:\s*(\S+)').Matches[0].Groups[1].Value
$version = ($version -split '\+')[0]
$outFile = Join-Path $distDir "InkFetch-$version-windows-x64.exe"

New-Item -ItemType Directory -Force -Path $distDir | Out-Null

Write-Host "==> 打包单文件 EXE：$outFile" -ForegroundColor Cyan
# runner 自身既是 GUI 程序也是打包器：--pack 时不开窗口，只做压缩写入。
# GUI 子系统程序用 Start-Process -Wait 才能拿到退出码。
$packArgs = @("--pack", "--release", $releaseDir, "--out", $outFile)
$packProcess = Start-Process -FilePath (Join-Path $releaseDir "InkFetch.exe") `
    -ArgumentList $packArgs -PassThru -Wait -NoNewWindow
if ($packProcess.ExitCode -ne 0 -or !(Test-Path $outFile)) {
    throw "单文件打包失败（退出码 $($packProcess.ExitCode)）"
}

$sizeMb = [math]::Round((Get-Item $outFile).Length / 1MB, 1)
Write-Host "    产物大小：$sizeMb MB" -ForegroundColor Green

# ---------------------------------------------------------------- 冒烟验证
if ($SkipSmoke) {
    Write-Host ""
    Write-Host "完成（已跳过冒烟验证）。" -ForegroundColor Green
    Write-Host "单文件：$outFile"
    Write-Host "SHA256：$((Get-FileHash $outFile -Algorithm SHA256).Hash)"
    exit 0
}

Write-Host "==> 冒烟验证：空目录启动 + 退出后无残留" -ForegroundColor Cyan

$tempBefore = @(Get-ChildItem $env:TEMP -Force -Directory -Filter "InkFetch-*" -ErrorAction SilentlyContinue |
    Select-Object -ExpandProperty FullName)

$sandbox = Join-Path $env:TEMP ("inkfetch-smoke-" + [guid]::NewGuid().ToString("N").Substring(0, 8))
New-Item -ItemType Directory -Force -Path $sandbox | Out-Null
$exeInSandbox = Join-Path $sandbox (Split-Path $outFile -Leaf)
Copy-Item $outFile $exeInSandbox

try {
    $proc = Start-Process -FilePath $exeInSandbox -PassThru
    $deadline = (Get-Date).AddSeconds(60)
    $windowSeen = $false
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 400
        if ($proc.HasExited) { break }
        $proc.Refresh()
        if ($proc.MainWindowHandle -ne 0) { $windowSeen = $true; break }
    }
    if (!$windowSeen) {
        throw "单文件版没有显示窗口（进程退出=$($proc.HasExited)）"
    }
    Start-Sleep -Seconds 2

    # exe 旁边允许出现 `data\inkfetch`（便携模式的状态目录，跟着 exe 走），
    # 但绝不允许把引擎资源解到原位：那说明单文件解包逻辑退回了目录版行为。
    $extraItems = @(Get-ChildItem $sandbox -Force | Where-Object { $_.Name -ne (Split-Path $exeInSandbox -Leaf) })
    $unexpected = @($extraItems | Where-Object { !$_.PSIsContainer -or $_.Name -ne "data" })
    if ($unexpected.Count -gt 0) {
        throw "运行时在 exe 同目录留下了文件：$($unexpected.Name -join ', ')"
    }
    $sandboxData = Join-Path $sandbox "data"
    if (Test-Path $sandboxData) {
        $leaked = @(Get-ChildItem $sandboxData -Force | Where-Object { $_.Name -ne "inkfetch" })
        if ($leaked.Count -gt 0) {
            throw "exe 同目录的 data 里混进了引擎资源：$($leaked.Name -join ', ')"
        }
    }
    Write-Host "    OK：窗口已显示，exe 同目录只有便携状态目录 data\inkfetch" -ForegroundColor Green

    # 解压目录带 Hidden 属性；必须用 -Force 才能核对真实资源及后续清理。
    $extracted = @(Get-ChildItem $env:TEMP -Force -Directory -ErrorAction SilentlyContinue |
        Where-Object {
            $_.Name -cmatch '^InkFetch-\d+-\d+$' -and
            ($tempBefore -notcontains $_.FullName)
        })
    if ($extracted.Count -ne 1) {
        throw "运行时应恰好有一个私有解压目录，实际 $($extracted.Count) 个"
    }
    $extractedDir = $extracted[0].FullName
    foreach ($required in @("InkFetch.exe", "flutter_windows.dll", "url_launcher_windows_plugin.dll",
            "connectivity_plus_plugin.dll", "llamadart.dll", "llama.dll",
            "ggml.dll", "ggml-base.dll", "ggml-cpu.dll",
            "vcruntime140.dll", "vcruntime140_1.dll", "msvcp140.dll",
            "data\app.so", "data\icudtl.dat", "data\flutter_assets\AssetManifest.bin")) {
        if (!(Test-Path (Join-Path $extractedDir $required))) {
            throw "私有解压目录缺少运行文件：$required"
        }
    }
    Write-Host "    OK：DLL/data/VC++ runtime 均只存在于私有临时目录" -ForegroundColor Green

    Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
    Wait-Process -Id $proc.Id -Timeout 30 -ErrorAction SilentlyContinue

    # --gc 子进程会等待主进程结束后删除目录；轮询而不是固定睡眠。
    $cleanupDeadline = (Get-Date).AddSeconds(45)
    while ((Get-Date) -lt $cleanupDeadline -and (Test-Path $extractedDir)) {
        Start-Sleep -Milliseconds 500
    }
    if (Test-Path $extractedDir) {
        throw "退出后仍有解压目录残留：$extractedDir"
    }
} finally {
    if ($proc -and !$proc.HasExited) {
        Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
        Wait-Process -Id $proc.Id -Timeout 10 -ErrorAction SilentlyContinue
    }
    Remove-Item $sandbox -Recurse -Force -ErrorAction SilentlyContinue
}

# 再检查是否还有本次测试创建但未记录到的解压目录。
$leftovers = @(Get-ChildItem $env:TEMP -Force -Directory -ErrorAction SilentlyContinue |
    Where-Object {
        $_.Name -cmatch '^InkFetch-\d+-\d+$' -and
        ($tempBefore -notcontains $_.FullName)
    })
if ($leftovers.Count -gt 0) {
    throw "退出后仍有解压目录残留：$($leftovers.FullName -join ', ')"
}
Write-Host "    OK：退出后临时目录已清理，无残留" -ForegroundColor Green

# 同目录不应有 .octopart 之类的散落状态文件（解压目录已清理，这里再确认一次）。
$stray = @(Get-ChildItem $root -Recurse -File -Filter "*.octopart" -ErrorAction SilentlyContinue)
if ($stray.Count -gt 0) {
    Write-Warning "发现 .octopart 状态文件：$($stray.FullName -join ', ')"
}

Write-Host ""
Write-Host "完成。" -ForegroundColor Green
Write-Host "单文件：$outFile"
Write-Host "SHA256：$((Get-FileHash $outFile -Algorithm SHA256).Hash)"
