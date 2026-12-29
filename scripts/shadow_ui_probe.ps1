$ErrorActionPreference = 'Continue'
$repo = 'E:\Desktop\octofetch_flutter'
$outDir = Join-Path $repo 'build\shadow-test'
New-Item -ItemType Directory -Force -Path $outDir | Out-Null
$log = Join-Path $outDir 'probe.txt'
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
try { Add-Type @"
using System;
using System.Runtime.InteropServices;
using System.Threading;
public class ShadowUi {
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hWnd, out RECT rect);
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern bool MoveWindow(IntPtr hWnd, int X, int Y, int W, int H, bool repaint);
  [DllImport("user32.dll")] public static extern bool SetCursorPos(int X, int Y);
  [DllImport("user32.dll")] public static extern void mouse_event(uint flags, uint dx, uint dy, uint data, UIntPtr extra);
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
  public static string Rect(IntPtr h) { RECT r; if (!GetWindowRect(h, out r)) return "ERR"; return r.Left + "," + r.Top + "," + r.Right + "," + r.Bottom + " size=" + (r.Right-r.Left) + "x" + (r.Bottom-r.Top); }
  public static void Click(int x, int y) {
    SetCursorPos(x, y); Thread.Sleep(150);
    mouse_event(0x0002, 0, 0, 0, UIntPtr.Zero); Thread.Sleep(70);
    mouse_event(0x0004, 0, 0, 0, UIntPtr.Zero); Thread.Sleep(300);
  }
  public static void BringToFront(IntPtr h) { ShowWindow(h, 9); SetForegroundWindow(h); Thread.Sleep(300); }
}
"@ -ErrorAction Stop } catch { Log "Add-Type FAILED: $($_.Exception.Message)"; exit 2 }

function Capture-Screen([string]$name, [int]$x = 0, [int]$y = 0, [int]$w = 1000, [int]$ht = 700) {
  $bmp = New-Object System.Drawing.Bitmap $w, $ht
  $g = [System.Drawing.Graphics]::FromImage($bmp)
  $g.CopyFromScreen($x, $y, 0, 0, (New-Object System.Drawing.Size $w, $ht))
  $g.Dispose()
  $path = Join-Path $outDir $name
  $bmp.Save($path, [System.Drawing.Imaging.ImageFormat]::Png)
  $bmp.Dispose()
  Log "shot $name ${w}x${ht} bytes=$((Get-Item $path).Length)"
}
function Dismiss-OneDrive {
  try {
    $root = [System.Windows.Automation.AutomationElement]::RootElement
    foreach ($nm in @('不，谢谢','No thanks','Not now')) {
      $cond = New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::NameProperty, $nm)
      $btn = $root.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $cond)
      if ($btn) {
        $r = $btn.Current.BoundingRectangle
        if ($r.Width -gt 0) { [ShadowUi]::Click([int]($r.X + $r.Width/2), [int]($r.Y + $r.Height/2)); Log "dismissed popup '$nm'"; Start-Sleep -Milliseconds 500; return }
      }
    }
    Log 'no OneDrive popup button found'
  } catch { Log "dismiss popup error=$($_.Exception.Message)" }
}
function Dump-Uia([int]$procId, [string]$name) {
  try {
    $root = [System.Windows.Automation.AutomationElement]::RootElement
    $cond = New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ProcessIdProperty, $procId)
    $win = $root.FindFirst([System.Windows.Automation.TreeScope]::Children, $cond)
    if (-not $win) { Log "uia $name no window"; return $null }
    $all = $win.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition)
    $dict = @()
    $limit = [Math]::Min($all.Count, 400)
    for ($i = 0; $i -lt $limit; $i++) {
      $e = $all.Item($i)
      $rect = $e.Current.BoundingRectangle
      $dict += ("{0}|{1}|{2}|{3},{4},{5},{6}" -f $e.Current.ControlType.ProgrammaticName.Replace('ControlType.',''), $e.Current.Name, $e.Current.AutomationId, [int]$rect.X, [int]$rect.Y, [int]$rect.Width, [int]$rect.Height)
    }
    Set-Content -LiteralPath (Join-Path $outDir "uia-$name.txt") -Value $dict -Encoding UTF8
    Log "uia $name count=$($all.Count)"
    return $win
  } catch {
    Log "uia $name error=$($_.Exception.Message)"
    return $null
  }
}
function Click-Element($win, [string]$name, [int]$index = 0) {
  $cond = New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::NameProperty, $name)
  $found = $win.FindAll([System.Windows.Automation.TreeScope]::Descendants, $cond)
  if ($found.Count -le $index) { Log "click '$name' NOT FOUND count=$($found.Count)"; return $false }
  $e = $found.Item($index)
  $rect = $e.Current.BoundingRectangle
  $x = [int]($rect.X + $rect.Width / 2); $y = [int]($rect.Y + $rect.Height / 2)
  if ($rect.Width -le 0) { Log "click '$name' zero rect"; return $false }
  [ShadowUi]::Click($x, $y)
  Log "click '$name' type=$($e.Current.ControlType.ProgrammaticName) at=$x,$y"
  return $true
}

Log "start user=$env:USERNAME session=$((Get-Process -Id $PID).SessionId)"
$exe = Join-Path $repo 'build\windows\x64\runner\Release\InkFetch.exe'
$appProc = Start-Process -FilePath $exe -WorkingDirectory (Split-Path $exe) -PassThru
Log "launched pid=$($appProc.Id)"
Start-Sleep -Seconds 8
$appProc.Refresh(); $h = $appProc.MainWindowHandle
Log "alive=$(-not $appProc.HasExited) hwnd=$h rect=$([ShadowUi]::Rect($h))"
[ShadowUi]::BringToFront($h)
Start-Sleep -Milliseconds 500
Dismiss-OneDrive
Log "after front rect=$([ShadowUi]::Rect($h))"
$x = 0; $y = 0; $w = 1000; $ht = 700
Capture-Screen '01-home.png'
$win = Dump-Uia $appProc.Id 'home'

if (Click-Element $win '设置') {
  Start-Sleep -Milliseconds 1500
  Capture-Screen '02-settings.png'
  $win = Dump-Uia $appProc.Id 'settings'
  if (Click-Element $win '翻译') {
    Start-Sleep -Milliseconds 1200
    Capture-Screen '03-settings-translation.png'
    Dump-Uia $appProc.Id 'settings-translation' | Out-Null
  }
}
Log "closing pid=$($appProc.Id)"
if (-not $appProc.HasExited) { $appProc.CloseMainWindow() | Out-Null; Start-Sleep -Seconds 2 }
if (-not $appProc.HasExited) { $appProc.Kill() }
Log "done"



