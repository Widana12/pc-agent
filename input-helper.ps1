$ErrorActionPreference = 'Stop'
Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class PCInput {
  [StructLayout(LayoutKind.Sequential)]
  struct KEYBDINPUT { public ushort wVk; public ushort wScan; public uint dwFlags; public uint time; public IntPtr dwExtraInfo; }
  [StructLayout(LayoutKind.Explicit, Size = 40)]
  struct INPUT { [FieldOffset(0)] public uint type; [FieldOffset(8)] public KEYBDINPUT ki; }
  [DllImport("user32.dll", SetLastError = true)] static extern uint SendInput(uint nInputs, INPUT[] pInputs, int cbSize);
  [DllImport("user32.dll")] static extern void mouse_event(uint dwFlags, int dx, int dy, uint dwData, UIntPtr dwExtraInfo);
  [DllImport("user32.dll")] static extern void keybd_event(byte bVk, byte bScan, uint dwFlags, UIntPtr dwExtraInfo);
  [DllImport("user32.dll")] static extern uint MapVirtualKey(uint uCode, uint uMapType);
  [DllImport("user32.dll", SetLastError = true)] static extern bool SetCursorPos(int x, int y);

  const uint ME_MOVE = 0x0001, ME_LDOWN = 0x0002, ME_LUP = 0x0004, ME_RDOWN = 0x0008, ME_RUP = 0x0010, ME_MDOWN = 0x0020, ME_MUP = 0x0040, ME_WHEEL = 0x0800;
  const uint KE_EXTENDED = 0x0001, KE_KEYUP = 0x0002;

  public static void Move(int dx, int dy) { mouse_event(ME_MOVE, dx, dy, 0, UIntPtr.Zero); }
  public static void Position(int x, int y) { SetCursorPos(x, y); }
  public static void Wheel(int delta) { mouse_event(ME_WHEEL, 0, 0, unchecked((uint)delta), UIntPtr.Zero); }

  public static void Button(string action) {
    switch (action) {
      case "ldown": mouse_event(ME_LDOWN, 0, 0, 0, UIntPtr.Zero); break;
      case "lup": mouse_event(ME_LUP, 0, 0, 0, UIntPtr.Zero); break;
      case "rdown": mouse_event(ME_RDOWN, 0, 0, 0, UIntPtr.Zero); break;
      case "rup": mouse_event(ME_RUP, 0, 0, 0, UIntPtr.Zero); break;
      case "mdown": mouse_event(ME_MDOWN, 0, 0, 0, UIntPtr.Zero); break;
      case "mup": mouse_event(ME_MUP, 0, 0, 0, UIntPtr.Zero); break;
    }
  }

  static bool Extended(byte vk) {
    return vk == 0x21 || vk == 0x22 || vk == 0x23 || vk == 0x24 || vk == 0x25 || vk == 0x26 || vk == 0x27 || vk == 0x28 || vk == 0x2D || vk == 0x2E || vk == 0x5B || vk == 0x5C;
  }

  public static void Tap(string vkHex, string mods) {
    byte vk = Convert.ToByte(vkHex, 16);
    byte scan = (byte)MapVirtualKey(vk, 0);
    string[] list = (mods ?? "").Split(new char[] { ' ' }, StringSplitOptions.RemoveEmptyEntries);
    byte[] down = new byte[list.Length];
    for (int i = 0; i < list.Length; i++) {
      byte m = 0;
      string s = list[i].ToLowerInvariant();
      if (s == "ctrl") m = 0x11; else if (s == "shift") m = 0x10; else if (s == "alt") m = 0x12; else if (s == "win") m = 0x5B;
      down[i] = m;
      if (m != 0) keybd_event(m, (byte)MapVirtualKey(m, 0), Extended(m) ? KE_EXTENDED : 0, UIntPtr.Zero);
    }
    if (list.Length > 0) System.Threading.Thread.Sleep(15);
    keybd_event(vk, scan, Extended(vk) ? KE_EXTENDED : 0, UIntPtr.Zero);
    System.Threading.Thread.Sleep(25);
    keybd_event(vk, scan, (Extended(vk) ? KE_EXTENDED : 0) | KE_KEYUP, UIntPtr.Zero);
    for (int i = down.Length - 1; i >= 0; i--) {
      if (down[i] != 0) keybd_event(down[i], (byte)MapVirtualKey(down[i], 0), (down[i] == 0x5B ? KE_EXTENDED : 0) | KE_KEYUP, UIntPtr.Zero);
    }
  }

  static void TypeChar(char c) {
    INPUT[] a = new INPUT[2];
    a[0].type = 1; a[0].ki.wVk = 0; a[0].ki.wScan = c; a[0].ki.dwFlags = 0x0004;
    a[1].type = 1; a[1].ki.wVk = 0; a[1].ki.wScan = c; a[1].ki.dwFlags = 0x0004 | 0x0002;
    SendInput(2, a, Marshal.SizeOf(typeof(INPUT)));
  }

  public static void TypeText(string text) {
    foreach (char c in text) {
      if (c == '\r') continue;
      if (c == '\n') { Tap("0D", ""); continue; }
      if (c == '\t') { Tap("09", ""); continue; }
      if (c < 0x20) continue;
      TypeChar(c);
      System.Threading.Thread.Sleep(2);
    }
  }
}
"@

[Console]::Out.WriteLine('READY')
[Console]::Out.Flush()
while ($true) {
  $line = [Console]::In.ReadLine()
  if ($null -eq $line) { break }
  $line = $line.Trim()
  if ($line -eq '') { continue }
  try {
    $parts = $line.Split(' ')
    switch ($parts[0]) {
      'M' { [PCInput]::Move([int]$parts[1], [int]$parts[2]) }
      'P' { [PCInput]::Position([int]$parts[1], [int]$parts[2]) }
      'W' { [PCInput]::Wheel([int]$parts[1]) }
      'B' { [PCInput]::Button($parts[1]) }
      'K' { [PCInput]::Tap($parts[1], $(if ($parts.Length -gt 2) { $parts[2] } else { '' })) }
      'T' {
        $text = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($parts[1]))
        [PCInput]::TypeText($text)
      }
    }
    [Console]::Out.WriteLine('OK')
  } catch {
    [Console]::Out.WriteLine('ERR ' + $_.Exception.Message)
  }
  [Console]::Out.Flush()
}
