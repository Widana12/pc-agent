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
using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;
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

  static bool WindowShowsTitle(IntPtr h, string hint) {
    if (string.IsNullOrEmpty(hint)) return false;
    try {
      var root = AutomationElement.FromHandle(h);
      if (root == null) return false;
      var panes = root.FindAll(TreeScope.Descendants, new PropertyCondition(AutomationElement.ControlTypeProperty, ControlType.Pane));
      foreach (AutomationElement p in panes) {
        string n = p.Current.Name ?? "";
        if (n.IndexOf(hint, StringComparison.OrdinalIgnoreCase) >= 0) return true;
      }
    } catch {}
    return false;
  }

  // Best visible Chrome window showing YouTube: the window whose media indicator matches the
  // playing title wins, then foreground, then watch pages over other YouTube pages.
  static IntPtr BestWindow(string titleHint, out string bestUrl) {
    IntPtr fg = GetForegroundWindow();
    IntPtr best = IntPtr.Zero;
    string bestU = "";
    int bestScore = -1;
    string hint = (titleHint ?? "").Trim();
    if (hint.Length > 28) hint = hint.Substring(0, 28);
    EnumWindows((h, l) => {
      if (!IsWindowVisible(h)) return true;
      string t = WindowTitle(h);
      if (t.Length == 0 || !IsChrome(h)) return true;
      string url = ReadOmnibox(h);
      if (url.IndexOf("youtube.com", StringComparison.OrdinalIgnoreCase) < 0) return true;
      int score = url.IndexOf("youtube.com/watch", StringComparison.OrdinalIgnoreCase) >= 0 ? 2 : 1;
      if (h == fg) score += 4;
      if (hint.Length > 0 && WindowShowsTitle(h, hint)) score += 8;
      if (score > bestScore) { bestScore = score; best = h; bestU = url; }
      return true;
    }, IntPtr.Zero);
    bestUrl = best == IntPtr.Zero ? "" : bestU;
    return best;
  }

  public static string ReadUrl() {
    string u;
    BestWindow("", out u);
    return u;
  }

  public static string ReadUrl(string titleHint) {
    string u;
    BestWindow(titleHint, out u);
    return u;
  }

  static string UrlParam(string url, string key) {
    try {
      string s = (url ?? "").Trim();
      if (!Regex.IsMatch(s, "^[a-z][a-z0-9+.-]*://", RegexOptions.IgnoreCase)) s = "https://" + s;
      var u = new Uri(s);
      string q = u.Query;
      if (q.StartsWith("?")) q = q.Substring(1);
      foreach (var part in q.Split('&')) {
        int eq = part.IndexOf('=');
        if (eq <= 0) continue;
        if (string.Equals(part.Substring(0, eq), key, StringComparison.OrdinalIgnoreCase))
          return Uri.UnescapeDataString(part.Substring(eq + 1));
      }
    } catch {}
    return "";
  }

  static string JsonEscape(string s) {
    if (s == null) return "";
    var sb = new StringBuilder();
    foreach (char c in s) {
      if (c == '\\') sb.Append("\\\\");
      else if (c == '"') sb.Append("\\\"");
      else if (c == '\n' || c == '\r' || c == '\t') sb.Append(' ');
      else if (c < 32) sb.Append(' ');
      else sb.Append(c);
    }
    return sb.ToString();
  }

  // Playlist panel row accessible names look like "<title> 4 menit, 33 detik <channel>"
  // (units localized, e.g. "minutes/seconds" or "menit/detik").
  static void ParseTitleMeta(string name, out string title, out string channel, out string duration) {
    title = (name ?? "").Trim();
    channel = "";
    duration = "";
    if (title.Length == 0) return;
    int h = 0, mi = 0, s = 0;
    Match m = Regex.Match(title, @"\b(?:(\d+)\s*(?:jam|hours?|hrs?)\s*,?\s*)?(?:(\d+)\s*(?:menit|minutes?|mins?)\s*,?\s*)?(\d+)\s*(?:detik|seconds?|secs?)\b", RegexOptions.IgnoreCase);
    if (m.Success) {
      if (m.Groups[1].Success) h = Int32.Parse(m.Groups[1].Value);
      if (m.Groups[2].Success) mi = Int32.Parse(m.Groups[2].Value);
      s = Int32.Parse(m.Groups[3].Value);
    } else {
      m = Regex.Match(title, @"\b(?:(\d+)\s*(?:jam|hours?|hrs?)\s*,?\s*)?(\d+)\s*(?:menit|minutes?|mins?)\b", RegexOptions.IgnoreCase);
      if (!m.Success) return;
      if (m.Groups[1].Success) h = Int32.Parse(m.Groups[1].Value);
      mi = Int32.Parse(m.Groups[2].Value);
    }
    string t = title.Substring(0, m.Index).Trim();
    string c = title.Substring(m.Index + m.Length).Trim();
    if (t.Length == 0) return;
    title = t;
    channel = c;
    duration = h > 0 ? (h + ":" + mi.ToString("00") + ":" + s.ToString("00")) : (mi + ":" + s.ToString("00"));
  }

  class QueueItem {
    public string id = "";
    public string title = "";
    public string channel = "";
    public string duration = "";
    public int index = 0;
  }

  class QueueInfo {
    public IntPtr hwnd = IntPtr.Zero;
    public string listId = "";
    public string title = "";
    public List<QueueItem> items = new List<QueueItem>();
  }

  // Reads the playlist queue actually rendered in the YouTube playlist panel (not a freshly
  // generated anonymous mix): each row is a hyperlink whose URL carries v, list and index.
  public static string ReadQueue() { return ReadQueue(""); }

  public static string ReadQueue(string titleHint) {
    try {
      string activeUrl;
      IntPtr activeHwnd = BestWindow(titleHint, out activeUrl);
      string activeList = UrlParam(activeUrl, "list");
      string activeVideo = UrlParam(activeUrl, "v");
      var queues = new List<QueueInfo>();
      EnumWindows((h, l) => {
        if (!IsWindowVisible(h) || !IsChrome(h)) return true;
        AutomationElement root = null;
        try { root = AutomationElement.FromHandle(h); } catch { return true; }
        if (root == null) return true;
        AutomationElementCollection links;
        try {
          links = root.FindAll(TreeScope.Descendants, new PropertyCondition(AutomationElement.ControlTypeProperty, ControlType.Hyperlink));
        } catch { return true; }
        var info = new QueueInfo();
        info.hwnd = h;
        var seen = new HashSet<string>();
        try {
          foreach (AutomationElement el in links) {
            object vp;
            string url;
            try {
              if (!el.TryGetCurrentPattern(ValuePattern.Pattern, out vp)) continue;
              url = ((ValuePattern)vp).Current.Value ?? "";
            } catch { continue; }
            if (url.IndexOf("youtube.com/watch", StringComparison.OrdinalIgnoreCase) < 0) continue;
            string id = UrlParam(url, "v");
            string list = UrlParam(url, "list");
            if (id.Length != 11 || list.Length < 10) continue;
            bool inPanel = false;
            try {
              TreeWalker walker = TreeWalker.RawViewWalker;
              AutomationElement p = walker.GetParent(el);
              for (int d = 0; d < 3 && p != null; d++) {
                string cls = p.Current.ClassName ?? "";
                if (cls.IndexOf("playlist-items", StringComparison.OrdinalIgnoreCase) >= 0) { inPanel = true; break; }
                p = walker.GetParent(p);
              }
            } catch {}
            if (!inPanel) continue;
            if (info.listId.Length == 0) info.listId = list;
            if (!string.Equals(info.listId, list, StringComparison.OrdinalIgnoreCase)) continue;
            if (seen.Contains(id)) continue;
            seen.Add(id);
            string title, channel, duration;
            ParseTitleMeta(el.Current.Name ?? "", out title, out channel, out duration);
            if (title.Length == 0) continue;
            var qi = new QueueItem();
            qi.id = id;
            qi.title = title;
            qi.channel = channel;
            qi.duration = duration;
            int idx = 0;
            Int32.TryParse(UrlParam(url, "index"), out idx);
            qi.index = idx > 0 ? idx : info.items.Count + 1;
            info.items.Add(qi);
          }
        } catch {}
        if (info.items.Count == 0) return true;
        info.items.Sort(delegate(QueueItem a, QueueItem b) { return a.index.CompareTo(b.index); });
        try {
          var hcs = root.FindAll(TreeScope.Descendants, new PropertyCondition(AutomationElement.ClassNameProperty, "header style-scope ytd-playlist-panel-renderer"));
          if (hcs.Count > 0) {
            var tx = hcs[0].FindFirst(TreeScope.Descendants, new PropertyCondition(AutomationElement.ControlTypeProperty, ControlType.Text));
            if (tx != null) info.title = tx.Current.Name ?? "";
          }
        } catch {}
        queues.Add(info);
        return true;
      }, IntPtr.Zero);
      QueueInfo chosen = null;
      for (int i = 0; i < queues.Count; i++) {
        if (activeHwnd != IntPtr.Zero && queues[i].hwnd == activeHwnd) { chosen = queues[i]; break; }
      }
      for (int i = 0; chosen == null && i < queues.Count; i++) {
        if (activeList.Length > 0 && string.Equals(queues[i].listId, activeList, StringComparison.OrdinalIgnoreCase)) { chosen = queues[i]; break; }
      }
      if (chosen == null && queues.Count > 0) chosen = queues[0];
      if (chosen == null) return "{\"ok\":true,\"listId\":\"\",\"title\":\"\",\"currentIndex\":-1,\"items\":[]}";
      int cur = -1;
      for (int i = 0; i < chosen.items.Count; i++) {
        if (activeVideo.Length == 11 && chosen.items[i].id == activeVideo) { cur = i; break; }
      }
      var sb = new StringBuilder();
      sb.Append("{\"ok\":true,\"listId\":\"").Append(JsonEscape(chosen.listId)).Append("\",\"title\":\"").Append(JsonEscape(chosen.title)).Append("\",\"currentIndex\":").Append(cur).Append(",\"items\":[");
      for (int i = 0; i < chosen.items.Count; i++) {
        var it = chosen.items[i];
        if (i > 0) sb.Append(",");
        sb.Append("{\"id\":\"").Append(JsonEscape(it.id)).Append("\",\"title\":\"").Append(JsonEscape(it.title)).Append("\",\"channel\":\"").Append(JsonEscape(it.channel)).Append("\",\"duration\":\"").Append(JsonEscape(it.duration)).Append("\",\"index\":").Append(it.index).Append(",\"current\":").Append(i == cur ? "true" : "false").Append("}");
      }
      sb.Append("]}");
      return sb.ToString();
    } catch (Exception ex) {
      return "{\"ok\":false,\"error\":\"" + JsonEscape(ex.Message) + "\"}";
    }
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

function Get-SmtcTitle {
  $s = Get-ChromeSession
  if (-not $s) { return '' }
  try {
    $status = $s.GetPlaybackInfo().PlaybackStatus.ToString()
    if ($status -ne 'Playing' -and $status -ne 'Paused') { return '' }
    $props = Await ($s.TryGetMediaPropertiesAsync()) ([Windows.Media.Control.GlobalSystemMediaTransportControlsSessionMediaProperties])
    return [string]$props.Title
  } catch { return '' }
}

function Get-StateJson {
  $hint = ''
  try { $hint = Get-SmtcTitle } catch {}
  $url = ''
  try { $url = [YtBridge]::ReadUrl($hint) } catch {}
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
    } elseif ($line -eq 'Q') {
      $hint = ''
      try { $hint = Get-SmtcTitle } catch {}
      [Console]::Out.WriteLine([YtBridge]::ReadQueue($hint))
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
