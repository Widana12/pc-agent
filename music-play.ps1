param(
  [string]$UrlB64 = "",
  [string]$HintB64 = "",
  [string]$ActiveVideoId = "",
  [string]$ChromeB64 = "",
  [int]$TimeoutMs = 18000,
  [int]$SettleMs = 3000
)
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
using System.Threading;
using System.Windows.Automation;

// Plays a YouTube video from the phone in Chrome on the PC, reusing the existing YouTube tab:
// the watch URL is typed into the tab's address bar (in place) so no extra tab is opened.
// Only when Chrome has no YouTube tab at all does it open one new tab. Afterwards it brings
// Chrome to the front; if the video is not already playing it clicks the middle of the player
// (Chrome pauses audible autoplay for tabs opened from outside the browser).
// Returns "<mode>:<result>" with mode reuse|newtab and result clicked|playing|miss-title|miss-load|miss-focus|fail-*|no-chrome
public static class MusicPlay {
  [StructLayout(LayoutKind.Sequential)]
  struct RECT { public int Left, Top, Right, Bottom; }
  delegate bool EnumProc(IntPtr hWnd, IntPtr lParam);
  [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc cb, IntPtr lParam);
  [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr hWnd);
  [DllImport("user32.dll")] static extern bool IsWindow(IntPtr hWnd);
  [DllImport("user32.dll")] static extern bool IsIconic(IntPtr hWnd);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowText(IntPtr hWnd, StringBuilder text, int max);
  [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr hWnd, out RECT rect);
  [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
  [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] static extern bool SetCursorPos(int x, int y);
  [DllImport("user32.dll")] static extern void mouse_event(uint flags, int dx, int dy, uint data, UIntPtr extra);
  [DllImport("user32.dll")] static extern bool ShowWindow(IntPtr hWnd, int cmd);
  [DllImport("user32.dll")] static extern void SwitchToThisWindow(IntPtr hWnd, bool altTab);
  [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr hWnd);
  [DllImport("user32.dll")] static extern bool SetProcessDPIAware();
  [DllImport("user32.dll")] static extern void keybd_event(byte bVk, byte bScan, uint dwFlags, UIntPtr dwExtraInfo);
  [DllImport("user32.dll")] static extern uint MapVirtualKey(uint uCode, uint uMapType);

  static string TitleOf(IntPtr hWnd) {
    var sb = new StringBuilder(512);
    GetWindowText(hWnd, sb, sb.Capacity);
    return sb.ToString();
  }

  static bool IsChrome(IntPtr hWnd) {
    uint pid;
    GetWindowThreadProcessId(hWnd, out pid);
    if (pid == 0) return false;
    try { using (var p = Process.GetProcessById((int)pid)) { return string.Equals(p.ProcessName, "chrome", StringComparison.OrdinalIgnoreCase); } }
    catch { return false; }
  }

  static void Tap(byte vk) {
    byte scan = (byte)MapVirtualKey(vk, 0);
    keybd_event(vk, scan, 0, UIntPtr.Zero);
    Thread.Sleep(25);
    keybd_event(vk, scan, 2, UIntPtr.Zero);
  }

  static void CtrlL() {
    keybd_event(0x11, (byte)MapVirtualKey(0x11, 0), 0, UIntPtr.Zero);
    Thread.Sleep(20);
    keybd_event(0x4C, (byte)MapVirtualKey(0x4C, 0), 0, UIntPtr.Zero);
    Thread.Sleep(25);
    keybd_event(0x4C, (byte)MapVirtualKey(0x4C, 0), 2, UIntPtr.Zero);
    keybd_event(0x11, (byte)MapVirtualKey(0x11, 0), 2, UIntPtr.Zero);
  }

  static bool Activate(IntPtr hWnd, int timeoutMs) {
    int deadline = Environment.TickCount + timeoutMs;
    while (Environment.TickCount < deadline) {
      if (!IsWindow(hWnd)) return false;
      if (IsIconic(hWnd)) ShowWindow(hWnd, 9);
      if (GetForegroundWindow() == hWnd) return true;
      SwitchToThisWindow(hWnd, true);
      SetForegroundWindow(hWnd);
      Thread.Sleep(120);
    }
    return GetForegroundWindow() == hWnd;
  }

  // Topmost visible Chrome window whose title contains the marker.
  static IntPtr FindWindow(string marker) {
    IntPtr found = IntPtr.Zero;
    EnumWindows((h, l) => {
      if (found != IntPtr.Zero || !IsWindowVisible(h)) return true;
      if (TitleOf(h).IndexOf(marker, StringComparison.OrdinalIgnoreCase) < 0) return true;
      if (!IsChrome(h)) return true;
      found = h;
      return false;
    }, IntPtr.Zero);
    return found;
  }

  // Browser tab-strip items live at the very top of the window; web pages can expose their own
  // TabItem controls (YouTube's filter chips), so only count items inside the strip band.
  static List<AutomationElement> StripTabs(AutomationElement root, double rootTop) {
    var list = new List<AutomationElement>();
    try {
      var items = root.FindAll(TreeScope.Descendants, new PropertyCondition(AutomationElement.ControlTypeProperty, ControlType.TabItem));
      foreach (AutomationElement el in items) {
        var r = el.Current.BoundingRectangle;
        if (!r.IsEmpty && r.Top < rootTop + 90 && r.Height > 0) list.Add(el);
      }
    } catch {}
    return list;
  }

  static int CountTabs(IntPtr hWnd) {
    try {
      var root = AutomationElement.FromHandle(hWnd);
      if (root == null) return -1;
      return StripTabs(root, root.Current.BoundingRectangle.Top).Count;
    } catch { return -1; }
  }

  static bool IsYouTubeTabName(string name) {
    if (string.IsNullOrEmpty(name)) return false;
    if (name.IndexOf("YouTube", StringComparison.OrdinalIgnoreCase) < 0) return false;
    if (name.IndexOf("YouTube Studio", StringComparison.OrdinalIgnoreCase) >= 0) return false;
    return true;
  }

  static bool IsSelected(AutomationElement el) {
    try {
      object sp;
      if (el.TryGetCurrentPattern(SelectionItemPattern.Pattern, out sp)) return ((SelectionItemPattern)sp).Current.IsSelected;
    } catch {}
    return false;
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

  static string OmniboxValue(IntPtr hWnd) {
    try {
      var root = AutomationElement.FromHandle(hWnd);
      if (root == null) return "";
      var edits = root.FindAll(TreeScope.Descendants, new PropertyCondition(AutomationElement.ControlTypeProperty, ControlType.Edit));
      foreach (AutomationElement el in edits) {
        try {
          string cls = el.Current.ClassName ?? "";
          if (cls.IndexOf("Omnibox", StringComparison.OrdinalIgnoreCase) < 0) continue;
          object vp;
          if (!el.TryGetCurrentPattern(ValuePattern.Pattern, out vp)) continue;
          return ((ValuePattern)vp).Current.Value ?? "";
        } catch {}
      }
    } catch {}
    return "";
  }

  static AutomationElement FindOmnibox(IntPtr hWnd) {
    try {
      var root = AutomationElement.FromHandle(hWnd);
      if (root == null) return null;
      var edits = root.FindAll(TreeScope.Descendants, new PropertyCondition(AutomationElement.ControlTypeProperty, ControlType.Edit));
      foreach (AutomationElement el in edits) {
        try {
          string cls = el.Current.ClassName ?? "";
          if (cls.IndexOf("Omnibox", StringComparison.OrdinalIgnoreCase) < 0) continue;
          object vp;
          if (el.TryGetCurrentPattern(ValuePattern.Pattern, out vp)) return el;
        } catch {}
      }
    } catch {}
    return null;
  }

  static bool HintMatches(string text, string hint) {
    if (string.IsNullOrEmpty(text) || string.IsNullOrEmpty(hint)) return false;
    if (text.IndexOf(hint, StringComparison.OrdinalIgnoreCase) >= 0) return true;
    // Tab titles are shortened with an ellipsis when long; compare the first words too.
    string h = hint.Length > 24 ? hint.Substring(0, 24) : hint;
    if (h.Length >= 8 && text.IndexOf(h, StringComparison.OrdinalIgnoreCase) >= 0) return true;
    return false;
  }

  static bool WindowShowsTitle(AutomationElement root, string hint) {
    if (string.IsNullOrEmpty(hint) || root == null) return false;
    try {
      var panes = root.FindAll(TreeScope.Descendants, new PropertyCondition(AutomationElement.ControlTypeProperty, ControlType.Pane));
      foreach (AutomationElement p in panes) {
        string n = "";
        try { n = p.Current.Name ?? ""; } catch { continue; }
        if (HintMatches(n, hint)) return true;
      }
    } catch {}
    return false;
  }

  class Candidate {
    public IntPtr hwnd = IntPtr.Zero;
    public int tabIndex = -1;
    public bool pwa = false;
    public int score = -1000;
  }

  // Finds the Chrome window/tab already showing YouTube: prefers the tab that matches the
  // playing media title (hint) or the active YouTube address, then the foreground window's
  // selected YouTube tab, then any YouTube tab (including Chrome app windows without tabs).
  public static string FindTarget(string titleHint, string activeVideoId) {
    IntPtr fg = GetForegroundWindow();
    string hint = (titleHint ?? "").Trim();
    var best = (Candidate)null;
    EnumWindows((h, l) => {
      if (!IsWindowVisible(h) || !IsChrome(h)) return true;
      string wt = TitleOf(h);
      if (wt.Length == 0) return true;
      AutomationElement root = null;
      try { root = AutomationElement.FromHandle(h); } catch { return true; }
      if (root == null) return true;
      double top = 0;
      try { top = root.Current.BoundingRectangle.Top; } catch {}
      var tabs = StripTabs(root, top);
      if (tabs.Count == 0) {
        string ov = OmniboxValue(h);
        if (wt.IndexOf("YouTube", StringComparison.OrdinalIgnoreCase) < 0 && ov.IndexOf("youtube.com", StringComparison.OrdinalIgnoreCase) < 0) return true;
        var c = new Candidate();
        c.hwnd = h;
        c.tabIndex = -1;
        c.pwa = true;
        int sc = 0;
        if (h == fg) sc += 1;
        if (hint.Length > 0 && (HintMatches(wt, hint) || WindowShowsTitle(root, hint))) sc += 14;
        if (activeVideoId.Length == 11 && UrlParam(ov, "v") == activeVideoId) sc += 6;
        if (ov.IndexOf("youtube.com", StringComparison.OrdinalIgnoreCase) >= 0) sc += 2;
        c.score = sc;
        if (best == null || c.score > best.score) best = c;
        return true;
      }
      string url = "";
      bool urlRead = false;
      for (int i = 0; i < tabs.Count; i++) {
        AutomationElement el = tabs[i];
        string name = "";
        try { name = el.Current.Name ?? ""; } catch {}
        if (!IsYouTubeTabName(name)) continue;
        bool sel = IsSelected(el);
        if (sel) {
          if (!urlRead) { url = OmniboxValue(h); urlRead = true; }
          if (url.Length > 0 && url.IndexOf("youtube.com", StringComparison.OrdinalIgnoreCase) < 0) continue;
        }
        var c = new Candidate();
        c.hwnd = h;
        c.tabIndex = i;
        int sc = 0;
        if (h == fg) sc += 1;
        if (sel) sc += 2;
        if (hint.Length > 0) {
          if (HintMatches(name, hint)) sc += 14;
          else if (sel && (HintMatches(wt, hint) || WindowShowsTitle(root, hint))) sc += 14;
        }
        if (sel) {
          if (activeVideoId.Length == 11 && UrlParam(url, "v") == activeVideoId) sc += 6;
          sc += 2;
        }
        c.score = sc;
        if (best == null || c.score > best.score) best = c;
      }
      return true;
    }, IntPtr.Zero);
    if (best == null) return "";
    return best.hwnd.ToInt64() + "|" + best.tabIndex;
  }

  static bool SelectTab(IntPtr hWnd, int tabIndex) {
    try {
      AutomationElement root = AutomationElement.FromHandle(hWnd);
      if (root == null) return false;
      double top = root.Current.BoundingRectangle.Top;
      var tabs = StripTabs(root, top);
      AutomationElement target = null;
      if (tabIndex >= 0 && tabIndex < tabs.Count) {
        string n0 = "";
        try { n0 = tabs[tabIndex].Current.Name ?? ""; } catch {}
        if (IsYouTubeTabName(n0)) target = tabs[tabIndex];
      }
      if (target == null) {
        foreach (AutomationElement el in tabs) {
          string n1 = "";
          try { n1 = el.Current.Name ?? ""; } catch {}
          if (IsYouTubeTabName(n1)) { target = el; break; }
        }
      }
      if (target == null) return false;
      if (IsSelected(target)) return true;
      object sp;
      if (target.TryGetCurrentPattern(SelectionItemPattern.Pattern, out sp)) {
        try { ((SelectionItemPattern)sp).Select(); } catch {}
        Thread.Sleep(300);
        root = AutomationElement.FromHandle(hWnd);
        if (root != null) {
          foreach (AutomationElement el in StripTabs(root, root.Current.BoundingRectangle.Top)) {
            string n2 = "";
            try { n2 = el.Current.Name ?? ""; } catch {}
            if (IsYouTubeTabName(n2) && IsSelected(el)) return true;
          }
        }
      }
      System.Windows.Rect r = target.Current.BoundingRectangle;
      if (!r.IsEmpty && r.Width > 2 && r.Height > 2) {
        if (!Activate(hWnd, 1500)) return false;
        SetCursorPos((int)(r.Left + r.Width / 2), (int)(r.Top + r.Height / 2));
        Thread.Sleep(60);
        mouse_event(0x0002, 0, 0, 0, UIntPtr.Zero);
        Thread.Sleep(40);
        mouse_event(0x0004, 0, 0, 0, UIntPtr.Zero);
        Thread.Sleep(350);
        root = AutomationElement.FromHandle(hWnd);
        if (root != null) {
          foreach (AutomationElement el in StripTabs(root, root.Current.BoundingRectangle.Top)) {
            string n3 = "";
            try { n3 = el.Current.Name ?? ""; } catch {}
            if (IsYouTubeTabName(n3) && IsSelected(el)) return true;
          }
        }
      }
      return false;
    } catch { return false; }
  }

  public static string TabNameAt(IntPtr hWnd, int tabIndex) {
    try {
      AutomationElement root = AutomationElement.FromHandle(hWnd);
      if (root == null) return "";
      var tabs = StripTabs(root, root.Current.BoundingRectangle.Top);
      if (tabIndex >= 0 && tabIndex < tabs.Count) return tabs[tabIndex].Current.Name ?? "";
    } catch {}
    return "";
  }

  static string TabKey(string name) {
    if (name == null) return "";
    string k = Regex.Replace(name, @"\s*-\s*Memory usage - .*$", "");
    k = Regex.Replace(k, @"\s*-\s*Audio playing\s*$", "");
    return k.Trim();
  }

  // After a new-tab fallback, closes the background YouTube tab that navigation could not
  // reuse (matched by its captured tab name, never the selected/new tab) so only one remains.
  public static bool CloseTabByName(IntPtr hWnd, string oldName) {
    try {
      string key = TabKey(oldName);
      if (key.Length == 0) return false;
      AutomationElement root = AutomationElement.FromHandle(hWnd);
      if (root == null) return false;
      var tabs = StripTabs(root, root.Current.BoundingRectangle.Top);
      foreach (AutomationElement el in tabs) {
        string n = "";
        try { n = el.Current.Name ?? ""; } catch {}
        if (TabKey(n) != key) continue;
        if (!IsYouTubeTabName(n)) continue;
        if (IsSelected(el)) continue;
        var btnCond = new AndCondition(
          new PropertyCondition(AutomationElement.ControlTypeProperty, ControlType.Button),
          new PropertyCondition(AutomationElement.ClassNameProperty, "TabCloseButton"));
        AutomationElement btn = el.FindFirst(TreeScope.Children, btnCond);
        if (btn == null) continue;
        object ip;
        if (!btn.TryGetCurrentPattern(InvokePattern.Pattern, out ip)) continue;
        try { ((InvokePattern)ip).Invoke(); } catch { continue; }
        Thread.Sleep(400);
        return true;
      }
    } catch {}
    return false;
  }

  static AutomationElement FocusedEdit(IntPtr hWnd) {
    try {
      if (GetForegroundWindow() != hWnd) return null;
      AutomationElement f = AutomationElement.FocusedElement;
      if (f == null) return null;
      if (f.Current.ControlType != ControlType.Edit) return null;
      object vp;
      if (!f.TryGetCurrentPattern(ValuePattern.Pattern, out vp)) return null;
      string cls = f.Current.ClassName ?? "";
      string nm = f.Current.Name ?? "";
      if (cls.IndexOf("Omnibox", StringComparison.OrdinalIgnoreCase) >= 0) return f;
      if (nm.IndexOf("Address", StringComparison.OrdinalIgnoreCase) >= 0) return f;
      if (nm.IndexOf("URL", StringComparison.OrdinalIgnoreCase) >= 0) return f;
      if (nm.IndexOf("search", StringComparison.OrdinalIgnoreCase) >= 0) return f;
      return null;
    } catch { return null; }
  }

  static AutomationElement FocusOmnibox(IntPtr hWnd) {
    AutomationElement omni = FindOmnibox(hWnd);
    if (omni != null) {
      try { omni.SetFocus(); } catch {}
      Thread.Sleep(200);
      AutomationElement f = FocusedEdit(hWnd);
      if (f != null) return f;
    }
    if (!Activate(hWnd, 2000)) return null;
    CtrlL();
    Thread.Sleep(350);
    AutomationElement fe = FocusedEdit(hWnd);
    if (fe != null) return fe;
    omni = FindOmnibox(hWnd);
    if (omni != null) {
      try { omni.SetFocus(); } catch {}
      Thread.Sleep(200);
      fe = FocusedEdit(hWnd);
      if (fe != null) return fe;
    }
    return null;
  }

  // Navigates the given Chrome window's YouTube tab to the URL in place (address bar edit,
  // Enter) so no new tab is opened. Returns "ok" once the navigation visibly started.
  public static string Navigate(IntPtr hWnd, int tabIndex, string url) {
    if (!IsWindow(hWnd)) return "fail-window";
    if (!Activate(hWnd, 3000)) return "fail-focus";
    if (tabIndex >= 0) {
      if (!SelectTab(hWnd, tabIndex)) return "fail-tab";
      if (!Activate(hWnd, 2000)) return "fail-focus";
    }
    string preTitle = TitleOf(hWnd);
    AutomationElement omni = FocusOmnibox(hWnd);
    if (omni == null) return "fail-omnibox";
    object vpObj;
    if (!omni.TryGetCurrentPattern(ValuePattern.Pattern, out vpObj)) return "fail-omnibox";
    var vp = (ValuePattern)vpObj;
    try { vp.SetValue(url); } catch { return "fail-set"; }
    Thread.Sleep(300);
    string got = "";
    try { got = vp.Current.Value ?? ""; } catch {}
    if (got.Length == 0) return "fail-set";
    if (!Activate(hWnd, 2000)) return "fail-focus";
    Tap(0x0D);
    int deadline = Environment.TickCount + 5000;
    bool retried = false;
    while (Environment.TickCount < deadline) {
      Thread.Sleep(120);
      string t = TitleOf(hWnd);
      string ov = OmniboxValue(hWnd);
      if (t.Length > 0 && t != preTitle) return "ok";
      if (ov.Length > 0 && ov != url && ov.IndexOf("youtube.com", StringComparison.OrdinalIgnoreCase) >= 0) return "ok";
      if (!retried && Environment.TickCount > deadline - 3200) {
        retried = true;
        if (Activate(hWnd, 1500)) {
          AutomationElement fe = FocusedEdit(hWnd);
          if (fe == null) fe = FocusOmnibox(hWnd);
          if (fe != null) { try { fe.SetFocus(); Thread.Sleep(150); } catch {} }
          if (GetForegroundWindow() == hWnd) Tap(0x0D);
        }
      }
    }
    return "fail-enter";
  }

  public static string WindowState() {
    IntPtr found = FindWindow("YouTube");
    if (found == IntPtr.Zero) return "0\n";
    return CountTabs(found) + "\n" + TitleOf(found);
  }

  public static bool LaunchChrome(string chromePath, string url) {
    try {
      var psi = new ProcessStartInfo();
      psi.FileName = chromePath;
      psi.Arguments = "\"" + url + "\"";
      psi.UseShellExecute = false;
      Process.Start(psi);
      return true;
    } catch { return false; }
  }

  // Waits until the newly opened tab takes over: either the YouTube window title changed, or
  // (when the same video is already the active tab, so the title stays identical) a new tab
  // appeared.
  public static string WaitNewTab(string prevTitle, int prevTabs, int timeoutMs) {
    if (string.IsNullOrEmpty(prevTitle)) return "ok";
    int deadline = Environment.TickCount + timeoutMs;
    int lastTabsAt = Environment.TickCount - 1000;
    while (Environment.TickCount < deadline) {
      IntPtr w = FindWindow("YouTube");
      if (w != IntPtr.Zero) {
        if (TitleOf(w) != prevTitle) return "ok";
        if (prevTabs > 0 && Environment.TickCount - lastTabsAt >= 500) {
          lastTabsAt = Environment.TickCount;
          int n = CountTabs(w);
          if (n > prevTabs) return "ok";
        }
      }
      Thread.Sleep(100);
    }
    return "miss-title";
  }

  // Waits for the watch page title ("... - YouTube"), then lets the player finish rendering.
  public static IntPtr WaitWatchReady(IntPtr hWnd, int tabIndex, int settleMs, int timeoutMs) {
    int deadline = Environment.TickCount + timeoutMs;
    if (hWnd != IntPtr.Zero && tabIndex < 0) {
      // Chrome app window: the title stays the app name, so just give the page time to load.
      Thread.Sleep(Math.Min(settleMs, Math.Max(0, timeoutMs)));
      return hWnd;
    }
    IntPtr readyHwnd = IntPtr.Zero;
    int readyAt = 0;
    while (Environment.TickCount < deadline) {
      IntPtr h = hWnd != IntPtr.Zero ? hWnd : FindWindow(" - YouTube");
      if (h != IntPtr.Zero && IsWindow(h)) {
        string t = TitleOf(h);
        if (t.IndexOf(" - YouTube", StringComparison.OrdinalIgnoreCase) >= 0) {
          if (readyHwnd != h) { readyHwnd = h; readyAt = 0; }
          if (readyAt == 0) readyAt = Environment.TickCount;
          if (Environment.TickCount - readyAt >= settleMs) return readyHwnd;
        } else {
          readyHwnd = IntPtr.Zero;
          readyAt = 0;
        }
      } else {
        readyHwnd = IntPtr.Zero;
        readyAt = 0;
      }
      Thread.Sleep(100);
    }
    return IntPtr.Zero;
  }

  static bool IsPlayButtonName(string name) {
    if (string.IsNullOrEmpty(name)) return false;
    string s = name.Trim();
    if (s == "Play" || s == "Putar" || s == "Play video" || s == "Putar video") return true;
    if (s.StartsWith("Play (", StringComparison.Ordinal) || s.StartsWith("Putar (", StringComparison.Ordinal)) return true;
    return false;
  }

  // Clicks YouTube's own Play button through UI Automation, so playback starts even while
  // Chrome cannot be brought to the foreground (e.g. a system dialog holds focus).
  public static string InvokePlayButton(IntPtr hWnd) {
    try {
      IntPtr h = hWnd != IntPtr.Zero ? hWnd : FindWindow(" - YouTube");
      if (h == IntPtr.Zero) return "miss";
      AutomationElement root = AutomationElement.FromHandle(h);
      if (root == null) return "miss";
      var cond = new PropertyCondition(AutomationElement.ControlTypeProperty, ControlType.Button);
      var btns = root.FindAll(TreeScope.Descendants, cond);
      foreach (AutomationElement b in btns) {
        string n = "";
        try { n = b.Current.Name ?? ""; } catch {}
        if (!IsPlayButtonName(n)) continue;
        if (b.Current.IsOffscreen) continue;
        object ip;
        if (!b.TryGetCurrentPattern(InvokePattern.Pattern, out ip)) continue;
        try { ((InvokePattern)ip).Invoke(); } catch { continue; }
        Thread.Sleep(700);
        return "clicked";
      }
    } catch {}
    return "miss";
  }

  // Other windows (e.g. an Android emulator) keep grabbing focus, so re-activate Chrome and
  // verify it is really foreground right before clicking the player.
  public static string ClickPlayer(IntPtr hWnd, int timeoutMs) {
    int deadline = Environment.TickCount + timeoutMs;
    while (Environment.TickCount < deadline) {
      IntPtr h = hWnd != IntPtr.Zero ? hWnd : FindWindow(" - YouTube");
      if (h != IntPtr.Zero && IsWindow(h)) {
        if (IsIconic(h)) ShowWindow(h, 9);
        if (GetForegroundWindow() != h) {
          SwitchToThisWindow(h, true);
          SetForegroundWindow(h);
          Thread.Sleep(150);
        }
        if (GetForegroundWindow() == h) {
          RECT rect;
          if (GetWindowRect(h, out rect)) {
            int w = rect.Right - rect.Left;
            int hh = rect.Bottom - rect.Top;
            if (w > 240 && hh > 240) {
              SetCursorPos(rect.Left + w / 2, rect.Top + (int)(hh * 0.55));
              Thread.Sleep(80);
              mouse_event(0x0002, 0, 0, 0, UIntPtr.Zero);
              Thread.Sleep(50);
              mouse_event(0x0004, 0, 0, 0, UIntPtr.Zero);
              return "clicked";
            }
          }
        }
      }
      Thread.Sleep(100);
    }
    return "miss-focus";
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
$smtcMgr = $null
try {
  $mgrType = [Windows.Media.Control.GlobalSystemMediaTransportControlsSessionManager,Windows.Media.Control,ContentType=WindowsRuntime]
  $smtcMgr = Await ($mgrType::RequestAsync()) ([Windows.Media.Control.GlobalSystemMediaTransportControlsSessionManager])
} catch {}
function Get-ChromePlaybackStatus {
  if (-not $smtcMgr) { return '' }
  try {
    foreach ($s in $smtcMgr.GetSessions()) {
      if ($s.SourceAppUserModelId -like 'Chrome*') {
        try { return $s.GetPlaybackInfo().PlaybackStatus.ToString() } catch { return '' }
      }
    }
  } catch {}
  return ''
}

function Decode([string]$value) {
  if (-not $value) { return '' }
  return [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($value))
}

$url = Decode $UrlB64
$hint = Decode $HintB64
$chrome = Decode $ChromeB64
$activeVid = if ($ActiveVideoId -match '^[A-Za-z0-9_-]{11}$') { $ActiveVideoId } else { '' }

$mode = 'reuse'
$hwnd = [IntPtr]::Zero
$tabIndex = 0
$target = ''
$oldTabHwnd = [IntPtr]::Zero
$oldTabName = ''
try { $target = [MusicPlay]::FindTarget($hint, $activeVid) } catch { $target = '' }
if ($target) {
  $parts = $target.Split('|')
  $hwnd = [IntPtr][long]$parts[0]
  $tabIndex = [int]$parts[1]
  if ($tabIndex -ge 0) {
    try { $oldTabName = [MusicPlay]::TabNameAt($hwnd, $tabIndex) } catch { $oldTabName = '' }
  }
  $nav = 'fail'
  try { $nav = [MusicPlay]::Navigate($hwnd, $tabIndex, $url) } catch { $nav = 'fail-error' }
  if ($nav -ne 'ok') {
    # Reusing the tab failed; fall back to opening a tab so playback still works.
    $oldTabHwnd = $hwnd
    $target = ''
  }
}
if (-not $target) {
  $mode = 'newtab'
  $hwnd = [IntPtr]::Zero
  $tabIndex = 0
  $state = [MusicPlay]::WindowState()
  $prevTabs = 0
  $prevTitle = ''
  $nl = $state.IndexOf("`n")
  if ($nl -ge 0) {
    $prevTabs = [int]$state.Substring(0, $nl)
    $prevTitle = $state.Substring($nl + 1)
  }
  if (-not $chrome -or -not [MusicPlay]::LaunchChrome($chrome, $url)) {
    [Console]::Out.WriteLine("${mode}:no-chrome")
    exit
  }
  $changed = [MusicPlay]::WaitNewTab($prevTitle, $prevTabs, $TimeoutMs)
  if ($changed -ne 'ok') {
    [Console]::Out.WriteLine("${mode}:miss-title")
    exit
  }
  $watch = [MusicPlay]::WaitWatchReady([IntPtr]::Zero, 0, $SettleMs, $TimeoutMs)
  if ($watch -eq [IntPtr]::Zero) {
    [Console]::Out.WriteLine("${mode}:miss-load")
    exit
  }
  $hwnd = $watch
  if ($oldTabHwnd -ne [IntPtr]::Zero -and $oldTabName) {
    # Close the YouTube tab we meant to reuse so the new tab replaces it instead of piling up.
    try { [MusicPlay]::CloseTabByName($hwnd, $oldTabName) | Out-Null } catch {}
  }
} else {
  $watch = [MusicPlay]::WaitWatchReady($hwnd, $tabIndex, $SettleMs, $TimeoutMs)
  if ($watch -eq [IntPtr]::Zero) {
    [Console]::Out.WriteLine("${mode}:miss-load")
    exit
  }
  $hwnd = $watch
}

# If the video is already playing (autoplay in the reused tab), don't touch the player — a click
# in the middle of a playing YouTube video would pause it.
$status = Get-ChromePlaybackStatus
if ($status -eq 'Playing') {
  [Console]::Out.WriteLine("${mode}:playing")
  exit
}
$click = [MusicPlay]::InvokePlayButton($hwnd)
if ($click -ne 'clicked') { $click = [MusicPlay]::ClickPlayer($hwnd, 3000) }
if ($click -ne 'clicked') {
  [Console]::Out.WriteLine("${mode}:${click}")
  exit
}
Start-Sleep -Milliseconds 1800
$status = Get-ChromePlaybackStatus
if ($status -ne 'Playing') {
  # The first click may have landed while the player was still settling; try once more.
  $click2 = [MusicPlay]::InvokePlayButton($hwnd)
  if ($click2 -ne 'clicked') { $click2 = [MusicPlay]::ClickPlayer($hwnd, 1500) }
  if ($click2 -ne 'clicked') {
    [Console]::Out.WriteLine("${mode}:${click2}")
    exit
  }
}
[Console]::Out.WriteLine("${mode}:clicked")
