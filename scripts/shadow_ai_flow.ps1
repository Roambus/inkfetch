$ErrorActionPreference = 'Continue'
$repo = 'E:\Desktop\octofetch_flutter'
$outDir = Join-Path $repo 'build\shadow-test'
New-Item -ItemType Directory -Force -Path $outDir | Out-Null
$log = Join-Path $outDir 'ai-flow.txt'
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
public class ShadowAi {
  [StructLayout(LayoutKind.Sequential)] public struct MOUSEINPUT { public int dx, dy; public uint mouseData, dwFlags, time; public IntPtr dwExtraInfo; }
  [StructLayout(LayoutKind.Sequential)] public struct KEYBDINPUT { public ushort wVk, wScan; public uint dwFlags, time; public IntPtr dwExtraInfo; }
  [StructLayout(LayoutKind.Explicit)] public struct INPUT { [FieldOffset(0)] public uint type; [FieldOffset(8)] public MOUSEINPUT mi; [FieldOffset(8)] public KEYBDINPUT ki; }
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern bool SetCursorPos(int X, int Y);
  [DllImport("user32.dll")] public static extern void mouse_event(uint flags, uint dx, uint dy, uint data, UIntPtr extra);
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
  [DllImport("user32.dll")] public static extern uint SendInput(uint nInputs, INPUT[] pInputs, int cbSize);
  public static void Click(int x, int y) {
    SetCursorPos(x, y); Thread.Sleep(150);
    mouse_event(0x0002, 0, 0, 0, UIntPtr.Zero); Thread.Sleep(70);
    mouse_event(0x0004, 0, 0, 0, UIntPtr.Zero); Thread.Sleep(300);
  }
  public static uint TypeUnicode(string text) {
    uint sent = 0;
    foreach (char ch in text) {
      INPUT[] a = new INPUT[2];
      a[0].type = 1; a[0].ki.wScan = (ushort)ch; a[0].ki.dwFlags = 0x0004;
      a[1].type = 1; a[1].ki.wScan = (ushort)ch; a[1].ki.dwFlags = 0x0004 | 0x0002;
      sent += SendInput(2, a, Marshal.SizeOf(typeof(INPUT)));
      Thread.Sleep(35);
    }
    return sent;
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
[ShadowAi]::BringToFront($h)
Start-Sleep -Milliseconds 500
[ShadowAi]::Click(875, 605)
Start-Sleep -Milliseconds 600
[ShadowAi]::Click(480, 177)
Start-Sleep -Milliseconds 250
$query = '帮我找能下载视频的开源工具'
$sent = [ShadowAi]::TypeUnicode($query)
Log "typed Chinese query chars=$($query.Length) sendInputEvents=$sent"
Start-Sleep -Milliseconds 500
Capture-Screen '40-ai-typed.png'
Dump-Uia $appProc.Id 'ai-typed'
[ShadowAi]::Click(886, 177)
$sw = [System.Diagnostics.Stopwatch]::StartNew()
Start-Sleep -Milliseconds 1500
Capture-Screen '41-ai-early.png'
Dump-Uia $appProc.Id 'ai-early'
Start-Sleep -Milliseconds 2500
Capture-Screen '42-ai-mid.png'
Dump-Uia $appProc.Id 'ai-mid'
Start-Sleep -Seconds 8
Capture-Screen '43-ai-late.png'
Dump-Uia $appProc.Id 'ai-late'
Start-Sleep -Seconds 12
Capture-Screen '44-ai-final.png'
Dump-Uia $appProc.Id 'ai-final'
Log "ai flow elapsed ms=$($sw.ElapsedMilliseconds)"
Log "closing pid=$($appProc.Id)"
if (-not $appProc.HasExited) { $appProc.CloseMainWindow() | Out-Null; Start-Sleep -Seconds 2 }
if (-not $appProc.HasExited) { $appProc.Kill() }
Log "done"