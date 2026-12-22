param([string]$PrevTitleB64 = "", [int]$PrevTabs = 0, [int]$TimeoutMs = 18000, [int]$SettleMs = 3000)
$ErrorActionPreference = 'Stop'
$prev = if ($PrevTitleB64) { [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($PrevTitleB64)) } else { '' }
Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
Add-Type -AssemblyName WindowsBase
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
using System.Threading;
using System.Windows.Automation;

// Chrome pauses audible autoplay for tabs opened from outside the browser, so once the new watch
// tab has loaded we bring Chrome to the front and click the middle of the player once.
// Returns: clicked | miss-title | miss-load | miss-focus
public static class MusicPlay {
  [StructLayout(LayoutKind.Sequential)]
  struct RECT { public int Left, Top, Right, Bottom; }
  delegate bool EnumProc(IntPtr hWnd, IntPtr lParam);
  [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc cb, IntPtr lParam);
  [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr hWnd);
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
  static int CountTabs(IntPtr hWnd) {
    try {
      var root = AutomationElement.FromHandle(hWnd);
      if (root == null) return -1;
      double top = root.Current.BoundingRectangle.Top;
      var items = root.FindAll(TreeScope.Descendants, new PropertyCondition(AutomationElement.ControlTypeProperty, ControlType.TabItem));
      int n = 0;
      foreach (AutomationElement el in items) {
        var r = el.Current.BoundingRectangle;
        if (!r.IsEmpty && r.Top < top + 90 && r.Height > 0) n++;
      }
      return n;
    } catch { return -1; }
  }

  public static string Run(string prevTitle, int prevTabs, int timeoutMs, int settleMs) {
    SetProcessDPIAware();
    int deadline = Environment.TickCount + timeoutMs;
    // Wait for the newly opened tab to take over: either the window title changed, or (when the
    // same video is already the active tab, so the title stays identical) a new tab appeared.
    if (prevTitle.Length > 0) {
      int lastTabsAt = Environment.TickCount - 1000;
      while (Environment.TickCount < deadline) {
        IntPtr w = FindWindow("YouTube");
        if (w != IntPtr.Zero) {
          if (TitleOf(w) != prevTitle) break;
          if (prevTabs > 0 && Environment.TickCount - lastTabsAt >= 500) {
            lastTabsAt = Environment.TickCount;
            int n = CountTabs(w);
            if (n > prevTabs) break;
          }
        }
        Thread.Sleep(100);
      }
      if (Environment.TickCount >= deadline) return "miss-title";
    }
    // Wait for the watch page title ("... - YouTube"), then let the player finish rendering.
    int readyAt = 0;
    while (Environment.TickCount < deadline) {
      IntPtr h = FindWindow(" - YouTube");
      if (h != IntPtr.Zero) {
        if (readyAt == 0) readyAt = Environment.TickCount;
        if (Environment.TickCount - readyAt >= settleMs) break;
      } else {
        readyAt = 0;
      }
      Thread.Sleep(100);
    }
    if (readyAt == 0) return "miss-load";
    // Other windows (e.g. an Android emulator) keep grabbing focus, so re-activate Chrome and
    // verify it is really foreground right before clicking the player.
    for (int attempt = 0; attempt < 15; attempt++) {
      IntPtr h = FindWindow(" - YouTube");
      if (h != IntPtr.Zero) {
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
[Console]::Out.WriteLine([MusicPlay]::Run($prev, $PrevTabs, $TimeoutMs, $SettleMs))
