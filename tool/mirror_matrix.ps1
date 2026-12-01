# 镜像源实测矩阵
#
# 判据只有两条，缺一不可：
#   1. 支持 Range（返回 206 且字节数正好等于请求量）—— 不支持就没法分片
#   2. 首段内容与官方源一致（MD5 比对）—— 不一致说明返回的是错误页或旧版本
#
# 只测通过的双源之外还测 raw 与 codeload，因为一个镜像可能只支持其中一类。

$ErrorActionPreference = "Continue"
$ProgressPreference = "SilentlyContinue"

$hosts = @(
    "gh-proxy.com", "v4.gh-proxy.org", "gh-proxy.org", "ghproxy.net",
    "gh.monlor.com", "fastgit.cc", "githubproxy.cc", "gh.dpik.top",
    "gh.nxnow.top", "github.ednovas.xyz", "gh.noki.icu", "githubfast.com",
    "githubproxy.gohj99.site"
)

$rel = "https://github.com/BurntSushi/ripgrep/releases/download/14.1.1/ripgrep-14.1.1-x86_64-pc-windows-msvc.zip"
$arc = "https://github.com/jqlang/jq/archive/refs/heads/master.zip"
$raw = "https://raw.githubusercontent.com/github/explore/main/topics/python/python.png"

function Probe([string]$Url, [int]$Range, [string]$ExpectedMd5, [int]$MaxSec) {
    $tmp = Join-Path $env:TEMP ("mm_" + [guid]::NewGuid().ToString("N") + ".bin")
    $out = & curl.exe -sS -L -o $tmp --max-time $MaxSec `
        -w "%{http_code}|%{size_download}|%{speed_download}" `
        --range "0-$($Range - 1)" $Url 2>&1
    $text = ($out | Out-String).Trim()

    $code = "ERR"; $size = 0; $speed = 0.0
    if ($text -match "^(\d{3})\|(\d+)\|([\d\.]+)$") {
        $code = $matches[1]
        $size = [int64]$matches[2]
        $speed = [double]$matches[3]
    }

    $content = "-"
    if (Test-Path $tmp) {
        if ($size -eq $Range) {
            $md5 = (Get-FileHash $tmp -Algorithm MD5).Hash
            $content = if ($md5 -eq $ExpectedMd5) { "OK" } else { "BAD" }
        } else {
            $content = "NORANGE"
        }
    }
    Remove-Item $tmp -Force -ErrorAction SilentlyContinue

    return [pscustomobject]@{
        code    = $code
        size    = $size
        speedMb = [math]::Round($speed / 1MB, 2)
        content = $content
    }
}

# 先算官方源的基准 MD5，保证比对是自证的而不是写死的常量
Write-Output "计算基准哈希…"
function Baseline([string]$Url, [int]$Range) {
    $tmp = Join-Path $env:TEMP ("base_" + [guid]::NewGuid().ToString("N") + ".bin")
    & curl.exe -sS -L -o $tmp --max-time 60 --range "0-$($Range - 1)" $Url 2>&1 | Out-Null
    $md5 = "-"
    if (Test-Path $tmp) { $md5 = (Get-FileHash $tmp -Algorithm MD5).Hash }
    Remove-Item $tmp -Force -ErrorAction SilentlyContinue
    return $md5
}
$REL_MD5 = Baseline $rel 1048576
$ARC_MD5 = Baseline $arc 1024
$RAW_MD5 = Baseline $raw 1024
Write-Output "  rel=$REL_MD5"
Write-Output "  arc=$ARC_MD5"
Write-Output "  raw=$RAW_MD5"
Write-Output ""

$rows = @()
foreach ($h in $hosts) {
    $prefix = "https://$h/"
    Write-Output "测试 $h …"
    $r1 = Probe ($prefix + $rel) 1048576 $REL_MD5 120
    $r2 = Probe ($prefix + $rel) 1048576 $REL_MD5 120
    $a  = Probe ($prefix + $arc) 1024     $ARC_MD5 60
    $w  = Probe ($prefix + $raw) 1024     $RAW_MD5 60

    $verdict = "FAIL"
    $allOk = ($r1.content -eq "OK") -and ($r2.content -eq "OK") -and `
             ($a.content -eq "OK") -and ($w.content -eq "OK")
    if ($allOk) { $verdict = "PASS" }

    $rows += [pscustomobject]@{
        host    = $h
        rel     = "$($r1.content)/$($r2.content)"
        speed   = $r1.speedMb
        arc     = $a.content
        raw     = $w.content
        verdict = $verdict
    }
}

Write-Output ""
Write-Output ("{0,-24} {1,-12} {2,-10} {3,-8} {4,-8} {5}" -f "host", "release", "MB/s", "archive", "raw", "verdict")
foreach ($r in $rows) {
    Write-Output ("{0,-24} {1,-12} {2,-10} {3,-8} {4,-8} {5}" -f `
        $r.host, $r.rel, $r.speed, $r.arc, $r.raw, $r.verdict)
}
