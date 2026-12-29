$ErrorActionPreference = 'Continue'
$repo = 'E:\Desktop\octofetch_flutter'
$outDir = Join-Path $repo 'build\shadow-test'
New-Item -ItemType Directory -Force -Path $outDir | Out-Null
$log = Join-Path $outDir 'download-flow.txt'
$lines = New-Object System.Collections.Generic.List[string]
function Log([string]$text) {
  $line = "[$(Get-Date -Format 'HH:mm:ss.fff')] $text"
  $lines.Add($line)
  Set-Content -LiteralPath $log -Value $lines -Encoding UTF8
}
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
Add-Type @"
using System;
using System.Runtime.InteropServices;
using System.Threading;
public class ShadowDl {
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern bool SetCursorPos(int X, int Y);
  [DllImport("user32.dll")] public static extern void mouse_event(uint flags, uint dx, uint dy, uint data, UIntPtr extra);
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
  public static void Click(int x, int y) {
    SetCursorPos(x, y); Thread.Sleep(150);
    mouse_event(0x0002, 0, 0, 0, UIntPtr.Zero); Thread.Sleep(70);
    mouse_event(0x0004, 0, 0, 0, UIntPtr.Zero); Thread.Sleep(300);
  }
  public static void Wheel(int x, int y, int delta) {
    SetCursorPos(x, y); Thread.Sleep(150);
    mouse_event(0x0800, 0, 0, unchecked((uint)delta), UIntPtr.Zero); Thread.Sleep(180);
  }
  public static void BringToFront(IntPtr h) { ShowWindow(h, 9); SetForegroundWindow(h); Thread.Sleep(300); }
}
"@ -ErrorAction Stop

function Capture-Screen([string]$name, [int]$x = 0, [int]$y = 0, [int]$w = 1000, [int]$ht = 700) {
  $bmp = New-Object System.Drawing.Bitmap $w, $ht
  $g = [System.Drawing.Graphics]::FromImage($bmp)
  $g.CopyFromScreen($x, $y, 0, 0, (New-Object System.Drawing.Size $w, $ht))
  $g.Dispose()
  $path = Join-Path $outDir $name
  $bmp.Save($path, [System.Drawing.Imaging.ImageFormat]::Png)
  $bmp.Dispose()
  Log "shot $name bytes=$((Get-Item $path).Length)"
}
function Get-AppWindow([int]$procId) {
  $root = [System.Windows.Automation.AutomationElement]::RootElement
  $cond = New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ProcessIdProperty, $procId)
  return $root.FindFirst([System.Windows.Automation.TreeScope]::Children, $cond)
}
function Dump-Uia([int]$procId, [string]$name) {
  try {
    $win = Get-AppWindow $procId
    if (-not $win) { Log "uia $name no window"; return }
    $all = $win.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition)
    $dict = @()
    $limit = [Math]::Min($all.Count, 600)
    for ($i = 0; $i -lt $limit; $i++) {
      $e = $all.Item($i)
      $rect = $e.Current.BoundingRectangle
      $dict += ("{0}|{1}|{2}|{3},{4},{5},{6}" -f $e.Current.ControlType.ProgrammaticName.Replace('ControlType.',''), $e.Current.Name, $e.Current.AutomationId, [int]$rect.X, [int]$rect.Y, [int]$rect.Width, [int]$rect.Height)
    }
    Set-Content -LiteralPath (Join-Path $outDir "uia-$name.txt") -Value $dict -Encoding UTF8
    Log "uia $name count=$($all.Count)"
  } catch { Log "uia $name error=$($_.Exception.Message)" }
}
function Snapshot-Downloads([string]$tag) {
  $dl = 'C:\Users\Shadow\Downloads'
  $items = Get-ChildItem -LiteralPath $dl -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -notmatch 'desktop.ini' }
  if (-not $items) { Log "downloads[$tag]: empty"; return }
  foreach ($it in $items) {
    $tmp = ''
    if ($it -is [System.IO.DirectoryInfo]) {
      $sum = (Get-ChildItem -LiteralPath $it.FullName -Recurse -File -ErrorAction SilentlyContinue | Measure-Object Length -Sum).Sum
      Log "downloads[$tag]: DIR $($it.Name) total=$sum"
    } else {
      Log "downloads[$tag]: FILE $($it.Name) size=$($it.Length)"
    }
  }
}

Log "start user=$env:USERNAME session=$((Get-Process -Id $PID).SessionId)"
$dlDir = 'C:\Users\Shadow\Downloads'
if (Test-Path $dlDir) { Get-ChildItem -LiteralPath $dlDir -Force -ErrorAction SilentlyContinue | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue }
Snapshot-Downloads 'before'
$exe = Join-Path $repo 'build\windows\x64\runner\Release\InkFetch.exe'
$appProc = Start-Process -FilePath $exe -WorkingDirectory (Split-Path $exe) -PassThru
Log "launched pid=$($appProc.Id)"
Start-Sleep -Seconds 8
$appProc.Refresh(); $h = $appProc.MainWindowHandle
[ShadowDl]::BringToFront($h)
Start-Sleep -Milliseconds 500
[ShadowDl]::Click(875, 605)   # dismiss OneDrive promo popup
Start-Sleep -Milliseconds 600

# 搜索 Roambus/inkfetch
[ShadowDl]::Click(480, 177)
Start-Sleep -Milliseconds 250
[System.Windows.Forms.SendKeys]::SendWait('Roambus/inkfetch')
Start-Sleep -Milliseconds 500
[ShadowDl]::Click(886, 177)
$sw = [System.Diagnostics.Stopwatch]::StartNew()
Start-Sleep -Seconds 11
Log "detail load wait ms=$($sw.ElapsedMilliseconds)"
Capture-Screen '20-detail.png'
Dump-Uia $appProc.Id 'detail'

# 小步滚动，直至 Release 资产下载按钮出现在可视区域
$target = $null; $targetName = ''; $all = $null
for ($step = 1; $step -le 12; $step++) {
  [ShadowDl]::Wheel(560, 430, -120)
  Start-Sleep -Milliseconds 450
  $win = Get-AppWindow $appProc.Id
  $all = $win.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition)
  for ($i = 0; $i -lt $all.Count; $i++) {
    $e = $all.Item($i)
    $nm = $e.Current.Name
    $r = $e.Current.BoundingRectangle
    if ($e.Current.ControlType.ProgrammaticName -eq 'ControlType.Button' -and $nm -like '下载 *windows-x64.exe*' -and $r.Top -gt 100 -and $r.Bottom -lt 615 -and $r.Height -gt 20) {
      $target = $e; $targetName = $nm; break
    }
  }
  if ($target) { Log "found asset after $step wheel steps"; break }
}
Capture-Screen '21-detail-scrolled.png'
Dump-Uia $appProc.Id 'detail-scrolled'
if ($target) {
  $r = $target.Current.BoundingRectangle
  $cx = [int]($r.X + $r.Width/2); $cy = [int]($r.Y + [Math]::Min($r.Height/2, 30))
  Log "click asset button '$targetName' at=$cx,$cy rect=$([int]$r.X),$([int]$r.Y),$([int]$r.Width),$([int]$r.Height)"
  [ShadowDl]::Click($cx, $cy)
  Start-Sleep -Seconds 2
  Capture-Screen '22-download-started.png'
  Dump-Uia $appProc.Id 'download-started'
  Snapshot-Downloads 't+2s'
  for ($k = 1; $k -le 20; $k++) {
    Start-Sleep -Seconds 2
    Snapshot-Downloads ("t+" + (2 + $k * 2) + "s")
    if ($k -eq 3) { Capture-Screen '23-download-mid.png'; Dump-Uia $appProc.Id 'download-mid' }
    if ($k -eq 10) { Capture-Screen '24-download-later.png'; Dump-Uia $appProc.Id 'download-later' }
  }
  Capture-Screen '25-download-final.png'
  Dump-Uia $appProc.Id 'download-final'
} else {
  Log 'asset button NOT visible after scroll; dumping all buttons'
  for ($i = 0; $i -lt $all.Count; $i++) {
    $e = $all.Item($i)
    if ($e.Current.ControlType.ProgrammaticName -eq 'ControlType.Button') {
      $r = $e.Current.BoundingRectangle
      if ($e.Current.Name -like '*下载*') { Log "btn '$($e.Current.Name)' rect=$([int]$r.X),$([int]$r.Y),$([int]$r.Width),$([int]$r.Height)" }
    }
  }
}
Log "closing pid=$($appProc.Id)"
if (-not $appProc.HasExited) { $appProc.CloseMainWindow() | Out-Null; Start-Sleep -Seconds 2 }
if (-not $appProc.HasExited) { $appProc.Kill() }
Log "done"

