$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.Encoding]::UTF8
Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
Add-Type -AssemblyName WindowsBase
Add-Type -AssemblyName System.Runtime.WindowsRuntime
$uiaRefs = @(
  [System.Windows.Automation.AutomationElement].Assembly.Location,
  [System.Windows.Automation.ControlType].Assembly.Location,
  [System.Windows.Rect].Assembly.Location
)
Add-Type -ReferencedAssemblies $uiaRefs -TypeDefinition @"
using System;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using System.Windows.Automation;

public static class YtBridge {
  delegate bool EnumProc(IntPtr hWnd, IntPtr lParam);
  [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc cb, IntPtr lParam);
  [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr hWnd);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowText(IntPtr hWnd, StringBuilder text, int max);
  [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
  [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();

  static bool IsChrome(IntPtr h) {
    uint pid;
    GetWindowThreadProcessId(h, out pid);
    if (pid == 0) return false;
    try {
      using (var p = Process.GetProcessById((int)pid)) {
        return string.Equals(p.ProcessName, "chrome", StringComparison.OrdinalIgnoreCase);
      }
    } catch { return false; }
  }

  static string WindowTitle(IntPtr h) {
    var sb = new StringBuilder(512);
    GetWindowText(h, sb, sb.Capacity);
    return sb.ToString();
  }

  static string ReadOmnibox(IntPtr h) {
    try {
      var root = AutomationElement.FromHandle(h);
      if (root == null) return "";
      var edits = root.FindAll(TreeScope.Descendants, new PropertyCondition(AutomationElement.ControlTypeProperty, ControlType.Edit));
      foreach (AutomationElement el in edits) {
        try {
          object vp;
          if (!el.TryGetCurrentPattern(ValuePattern.Pattern, out vp)) continue;
          string v = ((ValuePattern)vp).Current.Value;
          if (!string.IsNullOrEmpty(v)) return v;
        } catch {}
      }
    } catch {}
    return "";
  }

  // Best visible Chrome window showing YouTube: foreground wins, watch pages beat other YouTube pages.
  public static string ReadUrl() {
    IntPtr fg = GetForegroundWindow();
    IntPtr best = IntPtr.Zero;
    int bestScore = -1;
    EnumWindows((h, l) => {
      if (!IsWindowVisible(h)) return true;
      string t = WindowTitle(h);
      if (t.Length == 0 || !IsChrome(h)) return true;
      string url = ReadOmnibox(h);
      if (url.IndexOf("youtube.com", StringComparison.OrdinalIgnoreCase) < 0) return true;
      int score = url.IndexOf("youtube.com/watch", StringComparison.OrdinalIgnoreCase) >= 0 ? 2 : 1;
      if (h == fg) score += 4;
      if (score > bestScore) { bestScore = score; best = h; }
      return true;
    }, IntPtr.Zero);
    if (best == IntPtr.Zero) return "";
    return ReadOmnibox(best);
  }
}
"@

$asTaskGeneric = ([System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
  $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1'
})[0]
function Await($op, $type) {
  $task = $asTaskGeneric.MakeGenericMethod($type).Invoke($null, @($op))
  $task.Wait(-1) | Out-Null
  $task.Result
}
$mgrType = [Windows.Media.Control.GlobalSystemMediaTransportControlsSessionManager,Windows.Media.Control,ContentType=WindowsRuntime]
$mgr = Await ($mgrType::RequestAsync()) ([Windows.Media.Control.GlobalSystemMediaTransportControlsSessionManager])

function Get-ChromeSession {
  foreach ($s in $mgr.GetSessions()) {
    if ($s.SourceAppUserModelId -like 'Chrome*') { return $s }
  }
  return $null
}

function Get-StateJson {
  $url = ''
  try { $url = [YtBridge]::ReadUrl() } catch {}
  $s = Get-ChromeSession
  $smtc = @{ found = $false }
  if ($s) {
    try {
      $info = $s.GetPlaybackInfo()
      $tl = $s.GetTimelineProperties()
      $props = Await ($s.TryGetMediaPropertiesAsync()) ([Windows.Media.Control.GlobalSystemMediaTransportControlsSessionMediaProperties])
      $smtc = @{
        found = $true
        app = $s.SourceAppUserModelId
        status = $info.PlaybackStatus.ToString()
        title = [string]$props.Title
        artist = [string]$props.Artist
        position = [Math]::Round($tl.Position.TotalSeconds, 2)
        duration = [Math]::Round(($tl.EndTime - $tl.StartTime).TotalSeconds, 2)
        canNext = [bool]$info.Controls.IsNextEnabled
        canPrev = [bool]$info.Controls.IsPreviousEnabled
        canSeek = [bool]$info.Controls.IsPlaybackPositionEnabled
      }
    } catch {}
  }
  $obj = @{ ok = $true; url = $url; smtc = $smtc }
  return ($obj | ConvertTo-Json -Compress -Depth 5)
}

function Invoke-Control([string]$action, [string]$arg) {
  $s = Get-ChromeSession
  if (-not $s) { return '{"ok":false,"error":"No media session in Chrome"}' }
  try {
    $done = $false
    switch ($action) {
      'toggle' { $done = Await ($s.TryTogglePlayPauseAsync()) ([bool]) }
      'play' { $done = Await ($s.TryPlayAsync()) ([bool]) }
      'pause' { $done = Await ($s.TryPauseAsync()) ([bool]) }
      'next' { $done = Await ($s.TrySkipNextAsync()) ([bool]) }
      'prev' { $done = Await ($s.TrySkipPreviousAsync()) ([bool]) }
      'seek' {
        $sec = [double]::Parse($arg, [Globalization.CultureInfo]::InvariantCulture)
        $start = $s.GetTimelineProperties().StartTime.TotalSeconds
        $ticks = [long]([Math]::Round(($start + $sec) * 10000000))
        $done = Await ($s.TryChangePlaybackPositionAsync($ticks)) ([bool])
      }
      'skip' {
        $delta = [double]::Parse($arg, [Globalization.CultureInfo]::InvariantCulture)
        $tl = $s.GetTimelineProperties()
        $pos = $tl.Position.TotalSeconds + $delta
        $dur = ($tl.EndTime - $tl.StartTime).TotalSeconds
        if ($pos -lt 0) { $pos = 0 }
        if ($dur -gt 0 -and $pos -gt $dur - 1) { $pos = [Math]::Max(0, $dur - 1) }
        $ticks = [long]([Math]::Round(($tl.StartTime.TotalSeconds + $pos) * 10000000))
        $done = Await ($s.TryChangePlaybackPositionAsync($ticks)) ([bool])
      }
    }
    if ($done) { return '{"ok":true}' }
    return '{"ok":false,"error":"Chrome did not accept the action"}'
  } catch {
    $msg = $_.Exception.Message.Replace('"', "'")
    return ('{"ok":false,"error":"' + $msg + '"}')
  }
}

[Console]::Out.WriteLine('READY')
[Console]::Out.Flush()
while ($true) {
  $line = [Console]::In.ReadLine()
  if ($null -eq $line) { break }
  $line = $line.Trim()
  if ($line -eq '') { continue }
  try {
    if ($line -eq 'S') {
      [Console]::Out.WriteLine((Get-StateJson))
    } elseif ($line.StartsWith('C ')) {
      $parts = $line.Split(' ')
      $arg = if ($parts.Length -gt 2) { $parts[2] } else { '' }
      [Console]::Out.WriteLine((Invoke-Control $parts[1] $arg))
    } else {
      [Console]::Out.WriteLine('{"ok":false,"error":"Unknown command"}')
    }
  } catch {
    $msg = $_.Exception.Message.Replace('"', "'").Replace("`r", ' ').Replace("`n", ' ')
    [Console]::Out.WriteLine('{"ok":false,"error":"' + $msg + '"}')
  }
  [Console]::Out.Flush()
}
