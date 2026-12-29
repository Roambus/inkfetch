$ErrorActionPreference = 'Continue'
$repo = 'E:\Desktop\octofetch_flutter'
$outDir = Join-Path $repo 'build\shadow-test'
New-Item -ItemType Directory -Force -Path $outDir | Out-Null
$log = Join-Path $outDir 'flow.txt'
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
public class ShadowFlow {
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern bool SetCursorPos(int X, int Y);
  [DllImport("user32.dll")] public static extern void mouse_event(uint flags, uint dx, uint dy, uint data, UIntPtr extra);
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
  public static void Click(int x, int y) {
    SetCursorPos(x, y); Thread.Sleep(150);
    mouse_event(0x0002, 0, 0, 0, UIntPtr.Zero); Thread.Sleep(70);
    mouse_event(0x0004, 0, 0, 0, UIntPtr.Zero); Thread.Sleep(300);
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
function Dump-Uia([int]$procId, [string]$name, [switch]$NoReturn) {
  try {
    $root = [System.Windows.Automation.AutomationElement]::RootElement
    $cond = New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ProcessIdProperty, $procId)
    $win = $root.FindFirst([System.Windows.Automation.TreeScope]::Children, $cond)
    if (-not $win) { Log "uia $name no window"; return $null }
    $all = $win.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition)
    $dict = @()
    $limit = [Math]::Min($all.Count, 500)
    for ($i = 0; $i -lt $limit; $i++) {
      $e = $all.Item($i)
      $rect = $e.Current.BoundingRectangle
      $dict += ("{0}|{1}|{2}|{3},{4},{5},{6}" -f $e.Current.ControlType.ProgrammaticName.Replace('ControlType.',''), $e.Current.Name, $e.Current.AutomationId, [int]$rect.X, [int]$rect.Y, [int]$rect.Width, [int]$rect.Height)
    }
    Set-Content -LiteralPath (Join-Path $outDir "uia-$name.txt") -Value $dict -Encoding UTF8
    Log "uia $name count=$($all.Count)"
    return $win
  } catch { Log "uia $name error=$($_.Exception.Message)"; return $null }
}
function Paste-Text([string]$text) {
  try { Set-Clipboard -Value $text; Start-Sleep -Milliseconds 200 } catch { Log "set-clipboard failed $($_.Exception.Message)"; return }
  [System.Windows.Forms.SendKeys]::SendWait('^a'); Start-Sleep -Milliseconds 120
  [System.Windows.Forms.SendKeys]::SendWait('^v'); Start-Sleep -Milliseconds 400
}

Log "start user=$env:USERNAME session=$((Get-Process -Id $PID).SessionId)"
$exe = Join-Path $repo 'build\windows\x64\runner\Release\InkFetch.exe'
$appProc = Start-Process -FilePath $exe -WorkingDirectory (Split-Path $exe) -PassThru
Log "launched pid=$($appProc.Id)"
Start-Sleep -Seconds 8
$appProc.Refresh(); $h = $appProc.MainWindowHandle
[ShadowFlow]::BringToFront($h)
Start-Sleep -Milliseconds 500
# 关闭影子会话首次启动的 OneDrive 备份推广浮窗（位置固定在右下）
[ShadowFlow]::Click(875, 605)
Start-Sleep -Milliseconds 700
Capture-Screen '10-home.png'
Dump-Uia $appProc.Id 'flow-home' | Out-Null

# 首页搜索框输入仓库名并搜索（优先 UIA ValuePattern，失败回退 SendKeys）
[ShadowFlow]::Click(480, 177)
Start-Sleep -Milliseconds 300
$win = Dump-Uia $appProc.Id 'flow-home' $null
$editCond = New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::Edit)
$edits = $win.FindAll([System.Windows.Automation.TreeScope]::Descendants, $editCond)
Log "edits=$($edits.Count)"
$setOk = $false
if ($edits.Count -gt 0) {
  try {
    $vp = $edits.Item(0).GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
    $vp.SetValue('Roambus/inkfetch')
    $setOk = $true
    Log 'ValuePattern.SetValue ok'
  } catch { Log "ValuePattern failed: $($_.Exception.Message)" }
}
if (-not $setOk) {
  [ShadowFlow]::Click(480, 177)
  Start-Sleep -Milliseconds 200
  [System.Windows.Forms.SendKeys]::SendWait('Roambus/inkfetch')
  Log 'SendKeys typed'
}
Start-Sleep -Milliseconds 700
Capture-Screen '11-typed.png'
Dump-Uia $appProc.Id 'flow-typed' | Out-Null
[ShadowFlow]::Click(886, 177)
Start-Sleep -Milliseconds 1500
Capture-Screen '12-searching.png'
Dump-Uia $appProc.Id 'flow-searching' | Out-Null
Start-Sleep -Seconds 12
Capture-Screen '13-results.png'
Dump-Uia $appProc.Id 'flow-results' | Out-Null

Log "closing pid=$($appProc.Id)"
if (-not $appProc.HasExited) { $appProc.CloseMainWindow() | Out-Null; Start-Sleep -Seconds 2 }
if (-not $appProc.HasExited) { $appProc.Kill() }
Log "done"

