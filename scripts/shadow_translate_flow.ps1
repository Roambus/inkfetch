$ErrorActionPreference = 'Continue'
$repo = 'E:\Desktop\octofetch_flutter'
$outDir = Join-Path $repo 'build\shadow-test'
New-Item -ItemType Directory -Force -Path $outDir | Out-Null
$log = Join-Path $outDir 'translate-flow.txt'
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
public class ShadowTr {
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
    $limit = [Math]::Min($all.Count, 700)
    for ($i = 0; $i -lt $limit; $i++) {
      $e = $all.Item($i)
      $rect = $e.Current.BoundingRectangle
      $dict += ("{0}|{1}|{2}|{3},{4},{5},{6}" -f $e.Current.ControlType.ProgrammaticName.Replace('ControlType.',''), $e.Current.Name, $e.Current.AutomationId, [int]$rect.X, [int]$rect.Y, [int]$rect.Width, [int]$rect.Height)
    }
    Set-Content -LiteralPath (Join-Path $outDir "uia-$name.txt") -Value $dict -Encoding UTF8
    Log "uia $name count=$($all.Count)"
  } catch { Log "uia $name error=$($_.Exception.Message)" }
}

Log "start user=$env:USERNAME session=$((Get-Process -Id $PID).SessionId)"
$exe = Join-Path $repo 'build\windows\x64\runner\Release\InkFetch.exe'
$appProc = Start-Process -FilePath $exe -WorkingDirectory (Split-Path $exe) -PassThru
Log "launched pid=$($appProc.Id)"
Start-Sleep -Seconds 8
$appProc.Refresh(); $h = $appProc.MainWindowHandle
[ShadowTr]::BringToFront($h)
Start-Sleep -Milliseconds 500
[ShadowTr]::Click(875, 605)
Start-Sleep -Milliseconds 600
[ShadowTr]::Click(480, 177)
Start-Sleep -Milliseconds 250
[System.Windows.Forms.SendKeys]::SendWait('dart-lang/http')
Start-Sleep -Milliseconds 500
[ShadowTr]::Click(886, 177)
Start-Sleep -Seconds 11
Capture-Screen '30-en-detail.png'
Dump-Uia $appProc.Id 'en-detail'

# 小步滚动查找「翻译」按钮（非中文文档卡片右上角）
$target = $null; $steps = 0
for ($step = 1; $step -le 20; $step++) {
  $win = Get-AppWindow $appProc.Id
  $all = $win.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition)
  for ($i = 0; $i -lt $all.Count; $i++) {
    $e = $all.Item($i)
    $nm = $e.Current.Name
    $r = $e.Current.BoundingRectangle
    if ($e.Current.ControlType.ProgrammaticName -eq 'ControlType.Button' -and $nm -eq '翻译' -and $r.Top -gt 75 -and $r.Bottom -lt 620 -and $r.Width -gt 20) {
      $target = $e; break
    }
  }
  if ($target) { $steps = $step; break }
  [ShadowTr]::Wheel(560, 430, -120)
  Start-Sleep -Milliseconds 450
}
if (-not $target) {
  Log 'translate button NOT found after scrolling'
  Capture-Screen '31-no-translate.png'
  Dump-Uia $appProc.Id 'no-translate'
} else {
  $r = $target.Current.BoundingRectangle
  $cx = [int]($r.X + $r.Width/2); $cy = [int]($r.Y + $r.Height/2)
  Log "found translate button after $steps steps at=$cx,$cy rect=$([int]$r.X),$([int]$r.Y),$([int]$r.Width),$([int]$r.Height)"
  Capture-Screen '31-before-translate.png'
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  [ShadowTr]::Click($cx, $cy)
  Start-Sleep -Milliseconds 1500
  Capture-Screen '32-translating.png'
  Dump-Uia $appProc.Id 'translating'
  $done = $false
  for ($k = 1; $k -le 30; $k++) {
    Start-Sleep -Milliseconds 1000
    $win = Get-AppWindow $appProc.Id
    $all = $win.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition)
    $names = @(); for ($i = 0; $i -lt $all.Count; $i++) { $names += $all.Item($i).Current.Name }
    if ($names -contains '查看原文') { $done = $true; Log "translation finished detected at $($sw.ElapsedMilliseconds)ms (k=$k)"; break }
    if (($k % 5) -eq 0) { Log "waiting translation k=$k ms=$($sw.ElapsedMilliseconds) btn=$(($names | Where-Object { $_ -in @('翻译','翻译中…','查看原文') }) -join ',')" }
  }
  if (-not $done) { Log 'translation did not reach 查看原文 within 30s' }
  Capture-Screen '33-translated.png'
  Dump-Uia $appProc.Id 'translated'
  $sw.Stop()
  Log "translate total wait ms=$($sw.ElapsedMilliseconds) done=$done"
}
Log "closing pid=$($appProc.Id)"
if (-not $appProc.HasExited) { $appProc.CloseMainWindow() | Out-Null; Start-Sleep -Seconds 2 }
if (-not $appProc.HasExited) { $appProc.Kill() }
Log "done"