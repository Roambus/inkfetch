$ErrorActionPreference = 'Continue'
$repo = 'E:\Desktop\octofetch_flutter'
$outDir = Join-Path $repo 'build\shadow-test'
New-Item -ItemType Directory -Force -Path $outDir | Out-Null
$log = Join-Path $outDir 'result.txt'
$lines = New-Object System.Collections.Generic.List[string]
function Log([string]$text) {
  $line = "[$(Get-Date -Format 'HH:mm:ss.fff')] $text"
  $lines.Add($line)
  Set-Content -LiteralPath $log -Value $lines -Encoding UTF8
}
Log "start user=$env:USERNAME session=$((Get-Process -Id $PID).SessionId)"

Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
Add-Type @"
using System;
using System.Runtime.InteropServices;
public class ShadowTestNative {
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hWnd, out RECT rect);
  [DllImport("user32.dll")] public static extern bool PrintWindow(IntPtr hWnd, IntPtr hdcBlt, uint nFlags);
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern bool MoveWindow(IntPtr hWnd, int X, int Y, int W, int H, bool repaint);
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
  [DllImport("user32.dll")] public static extern bool SetCursorPos(int X, int Y);
  [DllImport("user32.dll")] public static extern void mouse_event(uint flags, uint dx, uint dy, uint data, UIntPtr extra);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hWnd, out RECT rect2);
}
"@

function Save-WindowShot([IntPtr]$hwnd, [string]$name) {
  $r = New-Object ShadowTestNative+RECT
  [ShadowTestNative]::GetWindowRect($hwnd, [ref]$r) | Out-Null
  $w = [Math]::Max(1, $r.Right - $r.Left); $h = [Math]::Max(1, $r.Bottom - $r.Top)
  $bmp = New-Object System.Drawing.Bitmap $w, $h
  $g = [System.Drawing.Graphics]::FromImage($bmp)
  $hdc = $g.GetHdc()
  $ok = [ShadowTestNative]::PrintWindow($hwnd, $hdc, 2)
  $g.ReleaseHdc($hdc); $g.Dispose()
  $path = Join-Path $outDir $name
  $bmp.Save($path, [System.Drawing.Imaging.ImageFormat]::Png)
  $bmp.Dispose()
  Log "shot $name ${w}x${h} ok=$ok"
}

function Click-Screen([int]$x, [int]$y) {
  [ShadowTestNative]::SetCursorPos($x, $y) | Out-Null
  Start-Sleep -Milliseconds 120
  [ShadowTestNative]::mouse_event(0x0002, 0, 0, 0, [UIntPtr]::Zero)
  Start-Sleep -Milliseconds 60
  [ShadowTestNative]::mouse_event(0x0004, 0, 0, 0, [UIntPtr]::Zero)
  Start-Sleep -Milliseconds 250
}

function Dump-Uia([IntPtr]$hwnd, [string]$name) {
  try {
    $root = [System.Windows.Automation.AutomationElement]::RootElement
    $cond = New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ProcessIdProperty, $script:appProc.Id)
    $win = $root.FindFirst([System.Windows.Automation.TreeScope]::Children, $cond)
    if (-not $win) { Log "uia $name no window"; return }
    $all = $win.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition)
    $dict = @()
    $limit = [Math]::Min($all.Count, 260)
    for ($i = 0; $i -lt $limit; $i++) {
      $e = $all.Item($i)
      $rect = $e.Current.BoundingRectangle
      $dict += ("{0}|{1}|{2}|{3},{4},{5},{6}" -f $e.Current.ControlType.ProgrammaticName.Replace('ControlType.',''), $e.Current.Name, $e.Current.AutomationId, [int]$rect.X, [int]$rect.Y, [int]$rect.Width, [int]$rect.Height)
    }
    Set-Content -LiteralPath (Join-Path $outDir "uia-$name.txt") -Value $dict -Encoding UTF8
    Log "uia $name count=$($all.Count)"
  } catch {
    Log "uia $name error=$($_.Exception.Message)"
  }
}

# 1) 启动 InkFetch 并放到影子桌面左上角最大化显示
$exe = Join-Path $repo 'build\windows\x64\runner\Release\InkFetch.exe'
$appProc = Start-Process -FilePath $exe -WorkingDirectory (Split-Path $exe) -PassThru
Log "launched InkFetch pid=$($appProc.Id)"
Start-Sleep -Seconds 8
$appProc.Refresh()
if ($appProc.HasExited) { Log "app exited early code=$($appProc.ExitCode)"; exit 1 }
Log "alive after 8s hwnd=$($appProc.MainWindowHandle) title=$($appProc.MainWindowTitle)"
if ($appProc.MainWindowHandle -ne 0) {
  [ShadowTestNative]::MoveWindow($appProc.MainWindowHandle, 0, 0, 1000, 700, $true) | Out-Null
  [ShadowTestNative]::SetForegroundWindow($appProc.MainWindowHandle) | Out-Null
  Start-Sleep -Milliseconds 800
  $r = New-Object ShadowTestNative+RECT
  [ShadowTestNative]::GetWindowRect($appProc.MainWindowHandle, [ref]$r) | Out-Null
  Log "window rect=$($r.Left),$($r.Top),$($r.Right),$($r.Bottom)"
  Save-WindowShot $appProc.MainWindowHandle '01-home.png'
  Dump-Uia $appProc.MainWindowHandle 'home'
}

# 2) 真实网络探测：内置公共翻译接口 + GitHub API
try {
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  $body = 'q=' + [Uri]::EscapeDataString('InkFetch is a fast download manager.') + '&q=' + [Uri]::EscapeDataString('It supports multi-thread downloads and AI search.')
  $resp = Invoke-WebRequest -Uri 'https://clients5.google.com/translate_a/t?client=dict-chrome-ex&sl=en&tl=zh-CN' -Method Post -Body $body -ContentType 'application/x-www-form-urlencoded; charset=utf-8' -TimeoutSec 20 -UseBasicParsing
  $sw.Stop()
  Log "publicWeb clients5 status=$($resp.StatusCode) ms=$($sw.ElapsedMilliseconds) body=$($resp.Content.Substring(0, [Math]::Min(160, $resp.Content.Length)))"
} catch { Log "publicWeb clients5 FAILED $($_.Exception.Message)" }

try {
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  $resp = Invoke-WebRequest -Uri 'https://api.github.com/search/repositories?q=flutter+download+manager&per_page=3' -Headers @{ 'User-Agent' = 'InkFetch-Test' } -TimeoutSec 20 -UseBasicParsing
  $sw.Stop()
  Log "github search status=$($resp.StatusCode) ms=$($sw.ElapsedMilliseconds) remaining=$($resp.Headers['x-ratelimit-remaining'])"
} catch { Log "github search FAILED $($_.Exception.Message)" }

# 3) 等待几秒后验证进程仍存活，关闭 App
Start-Sleep -Seconds 3
$appProc.Refresh()
if (-not $appProc.HasExited) {
  Save-WindowShot $appProc.MainWindowHandle '02-after.png'
  Log "still alive after probes; closing"
  $appProc.CloseMainWindow() | Out-Null
  Start-Sleep -Seconds 2
  if (-not $appProc.HasExited) { $appProc.Kill() }
} else {
  Log "app exited unexpectedly during probes code=$($appProc.ExitCode)"
}
Log "done"