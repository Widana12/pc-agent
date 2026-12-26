import http from 'node:http';
import crypto from 'node:crypto';
import dgram from 'node:dgram';
import os from 'node:os';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { spawn, execFile } from 'node:child_process';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const CONFIG_PATH = process.env.PC_AGENT_CONFIG || path.join(__dirname, 'config.json');
const APP_DIR = path.join(__dirname, 'app');
const APP_APK_NAME = 'pc-remote.apk';
const INPUT_HELPER = path.join(__dirname, 'input-helper.ps1');
const MUSIC_PLAY_SCRIPT = path.join(__dirname, 'music-play.ps1');
const YT_HELPER = path.join(__dirname, 'yt-helper.ps1');
const VERSION = '1.7.1';
const DISCOVERY_PORT = Number(process.env.PC_DISCOVERY_PORT) || 8788;
const DISCOVERY_MAGIC = 'PCREMOTE_DISCOVER_V1';

function readManifest() {
  try {
    const data = JSON.parse(fs.readFileSync(path.join(APP_DIR, 'manifest.json'), 'utf8'));
    const versionCode = Number(data.versionCode);
    if (!Number.isInteger(versionCode) || versionCode <= 0) return null;
    return {
      versionCode,
      versionName: String(data.versionName || ''),
      notes: String(data.notes || ''),
      sha256: String(data.sha256 || ''),
      publishedAt: String(data.publishedAt || ''),
    };
  } catch {
    return null;
  }
}

function latestApp() {
  const manifest = readManifest();
  if (!manifest) return { ok: true, available: false };
  let size = 0;
  try { size = fs.statSync(path.join(APP_DIR, APP_APK_NAME)).size; } catch { return { ok: true, available: false }; }
  return { ok: true, available: true, ...manifest, size, url: '/api/app/download' };
}

function loadConfig() {
  let cfg = {};
  try { cfg = JSON.parse(fs.readFileSync(CONFIG_PATH, 'utf8')); } catch {}
  let changed = false;
  if (!cfg.port) { cfg.port = 8787; changed = true; }
  if (!cfg.token || String(cfg.token).length < 6) {
    cfg.token = crypto.randomBytes(4).toString('hex');
    changed = true;
  }
  if (changed) {
    try { fs.writeFileSync(CONFIG_PATH, JSON.stringify(cfg, null, 2)); } catch (error) { console.error('Could not write config.json:', error.message); }
  }
  return cfg;
}

const config = loadConfig();
const TOKEN = String(config.token);
const PORT = Number(config.port) || 8787;

const PROTECTED = new Set([
  'node', 'explorer', 'dwm', 'csrss', 'wininit', 'winlogon', 'services', 'lsass', 'smss', 'system',
  'registry', 'memcompression', 'fontdrvhost', 'sihost', 'taskhostw', 'ctfmon', 'searchhost',
  'startmenuexperiencehost', 'shellexperiencehost', 'runtimebroker', 'textinputhost', 'lockapp',
]);

const QUICK_TARGETS = [
  { key: 'notepad', name: 'Notepad', target: 'notepad.exe' },
  { key: 'calc', name: 'Calculator', target: 'calc.exe' },
  { key: 'explorer', name: 'File Explorer', target: 'explorer.exe' },
  { key: 'terminal', name: 'Command Prompt', target: 'cmd.exe' },
  { key: 'powershell', name: 'PowerShell', target: 'powershell.exe' },
  { key: 'taskmgr', name: 'Task Manager', target: 'taskmgr.exe' },
  { key: 'settings', name: 'Windows Settings', target: 'ms-settings:' },
  { key: 'code', name: 'Visual Studio Code', target: path.join(process.env.LOCALAPPDATA || '', 'Programs', 'Microsoft VS Code', 'Code.exe') },
  { key: 'spotify', name: 'Spotify', target: path.join(process.env.APPDATA || '', 'Spotify', 'Spotify.exe' ) },
];

function findChrome() {
  const candidates = [
    path.join(process.env.ProgramFiles || 'C:\\Program Files', 'Google', 'Chrome', 'Application', 'chrome.exe'),
    path.join(process.env['ProgramFiles(x86)'] || 'C:\\Program Files (x86)', 'Google', 'Chrome', 'Application', 'chrome.exe'),
    path.join(process.env.LOCALAPPDATA || '', 'Google', 'Chrome', 'Application', 'chrome.exe'),
  ];
  return candidates.find((candidate) => candidate && fs.existsSync(candidate)) || null;
}
const CHROME = findChrome();

const b64 = (value) => Buffer.from(String(value), 'utf8').toString('base64');
const fromB64 = (encoded) => `([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('${encoded}')))`;
const idFor = (target) => crypto.createHash('sha1').update(String(target).toLowerCase()).digest('hex').slice(0, 10);

function ps(script, timeout = 20000) {
  return new Promise((resolve) => {
    const full = `$ProgressPreference='SilentlyContinue'; [Console]::OutputEncoding=[System.Text.Encoding]::UTF8; ${script}`;
    execFile('powershell.exe', ['-NoProfile', '-NonInteractive', '-WindowStyle', 'Hidden', '-Command', full], {
      timeout,
      windowsHide: true,
      maxBuffer: 8 * 1024 * 1024,
    }, (error, stdout, stderr) => {
      const errText = String(stderr || '').split(/\r?\n/).map((line) => line.trim()).filter(Boolean).pop() || '';
      resolve({ ok: !error, stdout: String(stdout || '').trim(), error: error ? (errText || error.message) : '' });
    });
  });
}

function friendlyError(text) {
  return String(text || 'Command failed').replace(/^.*Exception:\s*/i, '').slice(0, 300);
}

function runExe(file, args, timeout = 10000) {
  return new Promise((resolve) => {
    execFile(file, args, { timeout, windowsHide: true }, (error, stdout, stderr) => {
      resolve({ ok: !error, stdout: String(stdout || '').trim(), stderr: String(stderr || '').trim(), error: error ? (String(stderr || '').trim() || error.message) : '' });
    });
  });
}

async function launchTarget(target) {
  const t = String(target || '').trim();
  if (!t || t.length > 600) return { ok: false, error: 'Invalid app target' };
  const script = `$ErrorActionPreference='Stop'; Start-Process -FilePath ${fromB64(b64(t))}; Write-Output 'ok'`;
  const result = await ps(script, 12000);
  if (!result.ok) return { ok: false, error: friendlyError(result.error) };
  return { ok: true };
}

let registry = new Map();

function buildRegistry() {
  const map = new Map();
  const quick = [];
  const addQuick = (key, name, target, exists = true) => {
    if (!exists) return;
    const id = `q-${key}`;
    map.set(id, { id, name, target, quick: true });
    quick.push({ id, name });
  };
  addQuick('chrome', 'Google Chrome', CHROME || 'chrome.exe', Boolean(CHROME));
  for (const item of QUICK_TARGETS) {
    const exists = item.key === 'code' || item.key === 'spotify' ? fs.existsSync(item.target) : true;
    addQuick(item.key, item.name, item.target, exists);
  }

  const roots = [
    process.env.ProgramData ? path.join(process.env.ProgramData, 'Microsoft', 'Windows', 'Start Menu', 'Programs') : null,
    process.env.APPDATA ? path.join(process.env.APPDATA, 'Microsoft', 'Windows', 'Start Menu', 'Programs') : null,
  ].filter((root) => root && fs.existsSync(root));

  const seen = new Set();
  const apps = [];
  const walk = (dir, group, depth) => {
    if (depth > 6) return;
    let entries;
    try { entries = fs.readdirSync(dir, { withFileTypes: true }); } catch { return; }
    for (const entry of entries) {
      const full = path.join(dir, entry.name);
      if (entry.isDirectory()) {
        const nextGroup = depth === 0 ? entry.name : group;
        walk(full, nextGroup, depth + 1);
      } else if (entry.isFile() && /\.lnk$/i.test(entry.name)) {
        const name = entry.name.replace(/\.lnk$/i, '').trim();
        if (!name || /^uninstall/i.test(name) || /uninstall/i.test(name)) continue;
        const dedupe = name.toLowerCase();
        if (seen.has(dedupe)) continue;
        seen.add(dedupe);
        const id = `a-${idFor(full)}`;
        map.set(id, { id, name, target: full, quick: false });
        apps.push({ id, name, subtitle: group || 'Start Menu' });
      }
    }
  };
  for (const root of roots) walk(root, null, 0);
  apps.sort((a, b) => a.name.localeCompare(b.name, undefined, { sensitivity: 'base' }));
  registry = map;
  return { quick, apps };
}

async function listProcesses() {
  const script = `
$items = @(Get-Process | Where-Object { $_.MainWindowTitle -and $_.MainWindowTitle.Trim() -ne '' } |
  Sort-Object ProcessName |
  ForEach-Object { [pscustomobject]@{ pid = $_.Id; name = $_.ProcessName; title = $_.MainWindowTitle.Trim() } })
ConvertTo-Json -InputObject $items -Compress -Depth 3`;
  const result = await ps(script, 15000);
  if (!result.ok) return { ok: false, error: friendlyError(result.error) };
  let parsed = [];
  try { parsed = JSON.parse(result.stdout || '[]'); } catch { parsed = []; }
  if (!Array.isArray(parsed)) parsed = [parsed];
  const processes = parsed
    .filter((p) => p && typeof p.title === 'string' && p.title.length > 0 && !PROTECTED.has(String(p.name).toLowerCase()))
    .map((p) => ({ pid: Number(p.pid), name: String(p.name), title: String(p.title).slice(0, 200) }));
  return { ok: true, processes };
}

async function chromeRunning() {
  const result = await runExe('tasklist.exe', ['/FI', 'IMAGENAME eq chrome.exe', '/NH', '/FO', 'CSV'], 5000);
  return result.ok && /chrome\.exe/i.test(result.stdout);
}

async function closeTarget(body) {
  let name = '';
  let pid = Number(body.pid) || 0;
  if (pid > 0) {
    if (pid === process.pid) return { ok: false, error: 'That is the PC agent itself' };
    const lookup = await ps(`$p = Get-Process -Id ${pid} -ErrorAction SilentlyContinue; if ($p) { $p.ProcessName } else { '' }`, 8000);
    name = (lookup.stdout || '').split(/\r?\n/).map((l) => l.trim()).filter(Boolean).pop() || '';
    if (!name) return { ok: false, error: 'Process is no longer running' };
  } else {
    name = String(body.name || '').trim().replace(/\.exe$/i, '');
    if (!name || !/^[A-Za-z0-9 ._\-]+$/.test(name)) return { ok: false, error: 'Invalid process name' };
  }
  if (PROTECTED.has(name.toLowerCase())) return { ok: false, error: `${name} is protected and cannot be closed from here` };
  if (pid > 0 && body.force !== true) {
    // Post WM_CLOSE to the window itself: this closes UWP apps (Calculator, Settings) and
    // classic apps the same way clicking the X would, instead of killing a shared host process.
    const script = `$ErrorActionPreference='Stop'; $p = Get-Process -Id ${pid} -ErrorAction Stop; if ($p.CloseMainWindow()) { Write-Output 'CLOSED' } else { Write-Output 'NOWINDOW' }`;
    const closed = await ps(script, 8000);
    if (!closed.ok) return { ok: false, error: friendlyError(closed.error) };
    if (closed.stdout.includes('CLOSED')) return { ok: true };
  }
  const args = pid > 0 ? ['/PID', String(pid), '/T'] : ['/IM', `${name}.exe`, '/T'];
  if (body.force === true) args.push('/F');
  const result = await runExe('taskkill.exe', args, 10000);
  if (!result.ok) {
    const message = result.error || result.stdout;
    return { ok: false, error: /not found|no running/i.test(message) ? 'Process is no longer running' : message.slice(0, 300) };
  }
  return { ok: true };
}

async function chromeNewTab() {
  if (!CHROME) return { ok: false, error: 'Google Chrome was not found on this PC' };
  const script = `
$ErrorActionPreference='Stop'
$ws = New-Object -ComObject WScript.Shell
$p = Get-Process chrome -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne 0 } | Select-Object -First 1
if ($p) {
  $activated = $ws.AppActivate($p.Id)
  Start-Sleep -Milliseconds 350
  if ($activated) { $ws.SendKeys('^t'); Write-Output 'tab' } else { Write-Output 'activate-failed' }
} else {
  Start-Process -FilePath ${fromB64(b64(CHROME))}
  Write-Output 'launched'
}`;
  const result = await ps(script, 15000);
  if (!result.ok) return { ok: false, error: friendlyError(result.error) };
  if (result.stdout.includes('activate-failed')) return { ok: false, error: 'Could not bring the Chrome window to the front' };
  return { ok: true, mode: result.stdout.includes('launched') ? 'launched' : 'tab' };
}

async function chromeOpenUrl(rawUrl) {
  if (!CHROME) return { ok: false, error: 'Google Chrome was not found on this PC' };
  let candidate = String(rawUrl || '').trim();
  if (!candidate) return { ok: false, error: 'Enter a URL first' };
  if (candidate.length > 2000) return { ok: false, error: 'URL is too long' };
  if (!/^[a-z][a-z0-9+.-]*:\/\//i.test(candidate) && !/^about:/i.test(candidate)) candidate = `https://${candidate}`;
  let parsed;
  try { parsed = new URL(candidate); } catch { return { ok: false, error: 'That does not look like a valid URL' }; }
  if (parsed.protocol !== 'http:' && parsed.protocol !== 'https:') return { ok: false, error: 'Only http and https URLs are supported' };
  const script = `$ErrorActionPreference='Stop'; Start-Process -FilePath ${fromB64(b64(CHROME))} -ArgumentList @(${fromB64(b64(parsed.toString()))}); Write-Output 'ok'`;
  const result = await ps(script, 15000);
  if (!result.ok) return { ok: false, error: friendlyError(result.error) };
  return { ok: true };
}

// ---- Remote mouse / keyboard / media keys ----
// A single long-lived PowerShell process compiles the Win32 P/Invoke shim once and then
// executes one-line commands from stdin, so moves and clicks stay low-latency.
let inputProc = null;
let inputReady = false;
let inputPending = [];

function startInputHelper() {
  if (inputProc && inputProc.exitCode === null) return inputProc;
  inputReady = false;
  const child = spawn('powershell.exe', ['-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', INPUT_HELPER], {
    stdio: ['pipe', 'pipe', 'pipe'],
    windowsHide: true,
  });
  inputProc = child;
  child.stdin.on('error', () => {});
  if (child.stdout) {
    child.stdout.setEncoding('utf8');
    child.stdout.on('data', (chunk) => {
      for (const raw of String(chunk).split(/\r?\n/)) {
        const text = raw.trim();
        if (!text) continue;
        if (text === 'READY' && !inputReady) {
          inputReady = true;
          log('input helper ready');
          const queued = inputPending;
          inputPending = [];
          for (const cmd of queued) { try { child.stdin.write(cmd + '\n'); } catch {} }
        } else if (text.startsWith('ERR')) {
          log(`input helper: ${text.slice(0, 200)}`);
        }
      }
    });
  }
  if (child.stderr) {
    child.stderr.setEncoding('utf8');
    child.stderr.on('data', (chunk) => {
      const text = String(chunk).trim();
      if (text) log(`input helper stderr: ${text.slice(0, 200)}`);
    });
  }
  child.on('exit', (code) => {
    if (inputProc === child) { inputProc = null; inputReady = false; }
    log(`input helper exited (${code})`);
  });
  return child;
}

function sendInput(lines) {
  const payload = Array.isArray(lines) ? lines.join('\n') : String(lines);
  if (!payload) return true;
  const child = startInputHelper();
  if (inputReady) {
    try { child.stdin.write(payload + '\n'); return true; } catch { return false; }
  }
  // Helper is still compiling; hold a short queue so the first clicks aren't lost.
  if (inputPending.length < 300) inputPending.push(payload);
  return true;
}

const MOUSE_BUTTONS = {
  left: { down: 'ldown', up: 'lup' },
  right: { down: 'rdown', up: 'rup' },
  middle: { down: 'mdown', up: 'mup' },
};

const KEY_VK = {
  ENTER: '0D', RETURN: '0D', BACKSPACE: '08', TAB: '09', ESC: '1B', ESCAPE: '1B', SPACE: '20',
  DELETE: '2E', DEL: '2E', INSERT: '2D', HOME: '24', END: '23', PAGEUP: '21', PAGEDOWN: '22',
  LEFT: '25', UP: '26', RIGHT: '27', DOWN: '28', PRINTSCREEN: '2C', WIN: '5B',
};
for (let i = 1; i <= 12; i += 1) KEY_VK[`F${i}`] = (0x6F + i).toString(16).toUpperCase().padStart(2, '0');
for (let c = 65; c <= 90; c += 1) KEY_VK[String.fromCharCode(c)] = c.toString(16).toUpperCase().padStart(2, '0');
for (let d = 0; d <= 9; d += 1) KEY_VK[String(d)] = (0x30 + d).toString(16).toUpperCase().padStart(2, '0');

const MEDIA_VK = {
  playpause: 'B3', next: 'B0', prev: 'B1', stop: 'B2', mute: 'AD', voldown: 'AE', volup: 'AF',
};

const INPUT_MODS = new Set(['ctrl', 'shift', 'alt', 'win']);

function inputMouse(body) {
  const type = String(body.type || '');
  if (type === 'move') {
    const dx = Math.round(Number(body.dx) || 0);
    const dy = Math.round(Number(body.dy) || 0);
    if (!dx && !dy) return { ok: true };
    if (Math.abs(dx) > 400 || Math.abs(dy) > 400) return { ok: false, error: 'Move is too large' };
    sendInput(`M ${dx} ${dy}`);
    return { ok: true };
  }
  if (type === 'click') {
    const btn = MOUSE_BUTTONS[String(body.button || 'left')];
    if (!btn) return { ok: false, error: 'Unknown mouse button' };
    const count = Math.min(Math.max(Math.round(Number(body.count) || 1), 1), 3);
    const lines = [];
    for (let i = 0; i < count; i += 1) lines.push(`B ${btn.down}`, `B ${btn.up}`);
    sendInput(lines);
    return { ok: true };
  }
  if (type === 'down' || type === 'up') {
    const btn = MOUSE_BUTTONS[String(body.button || 'left')];
    if (!btn) return { ok: false, error: 'Unknown mouse button' };
    sendInput(`B ${type === 'down' ? btn.down : btn.up}`);
    return { ok: true };
  }
  if (type === 'scroll') {
    const amount = Number(body.amount) || 0;
    if (!amount) return { ok: true };
    const notches = Math.min(Math.max(amount, -15), 15);
    sendInput(`W ${Math.round(notches * 120)}`);
    return { ok: true };
  }
  return { ok: false, error: 'Unknown mouse action' };
}

function inputKey(body) {
  const type = String(body.type || '');
  if (type === 'text') {
    const text = String(body.text ?? '');
    if (!text) return { ok: false, error: 'Nothing to type' };
    if (text.length > 2000) return { ok: false, error: 'Text is too long (max 2000 characters)' };
    sendInput(`T ${Buffer.from(text, 'utf8').toString('base64')}`);
    return { ok: true };
  }
  if (type === 'key') {
    const vk = KEY_VK[String(body.key || '').toUpperCase()];
    if (!vk) return { ok: false, error: 'Unknown key' };
    const mods = (Array.isArray(body.mods) ? body.mods : []).map((m) => String(m).toLowerCase()).filter((m) => INPUT_MODS.has(m));
    sendInput(mods.length ? `K ${vk} ${mods.join(' ')}` : `K ${vk}`);
    return { ok: true };
  }
  return { ok: false, error: 'Unknown key action' };
}

function mediaAction(action) {
  const vk = MEDIA_VK[String(action || '').toLowerCase()];
  if (!vk) return { ok: false, error: 'Unknown media action' };
  sendInput(`K ${vk}`);
  return { ok: true };
}

const YT_UA = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';
const MUSIC_LIMIT = 12;

async function youtubeSearch(rawQuery) {
  const query = String(rawQuery || '').trim();
  if (!query) return { ok: false, error: 'Type a song name first' };
  if (query.length > 200) return { ok: false, error: 'Search is too long (max 200 characters)' };
  const target = `https://www.youtube.com/results?search_query=${encodeURIComponent(query)}&hl=en`;
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), 15000);
  let html = '';
  try {
    const res = await fetch(target, {
      headers: { 'user-agent': YT_UA, 'accept-language': 'en-US,en;q=0.9', cookie: 'CONSENT=YES+; SOCS=CAI' },
      signal: controller.signal,
    });
    if (!res.ok) return { ok: false, error: `YouTube answered with HTTP ${res.status}` };
    html = await res.text();
  } catch (error) {
    return { ok: false, error: error.name === 'AbortError' ? 'YouTube search timed out' : 'Could not reach YouTube from the PC' };
  } finally {
    clearTimeout(timer);
  }
  const marker = 'var ytInitialData = ';
  const start = html.indexOf(marker);
  const end = start >= 0 ? html.indexOf(';</script>', start) : -1;
  if (start < 0 || end < 0) return { ok: false, error: 'YouTube returned an unexpected page' };
  let data;
  try { data = JSON.parse(html.slice(start + marker.length, end)); } catch { return { ok: false, error: 'Could not read YouTube results' }; }
  const results = [];
  const seen = new Set();
  const walk = (node) => {
    if (!node || typeof node !== 'object' || results.length >= MUSIC_LIMIT) return;
    if (Array.isArray(node)) {
      for (const item of node) { walk(item); if (results.length >= MUSIC_LIMIT) return; }
      return;
    }
    if (node.videoRenderer) {
      const v = node.videoRenderer;
      const id = String(v.videoId || '');
      if (id && !seen.has(id)) {
        seen.add(id);
        const title = (v.title?.runs || []).map((run) => run.text).join('') || String(v.title?.simpleText || '');
        const channel = v.ownerText?.runs?.[0]?.text || v.longBylineText?.runs?.[0]?.text || '';
        const live = (v.badges || []).some((badge) => /LIVE/i.test(String(badge?.metadataBadgeRenderer?.style || '')));
        const duration = String(v.lengthText?.simpleText || (live ? 'LIVE' : ''));
        const views = String(v.viewCountText?.simpleText || v.shortViewCountText?.simpleText || '');
        if (title) {
          results.push({
            id,
            title: title.slice(0, 160),
            channel: channel.slice(0, 80),
            duration: duration.slice(0, 16),
            views: views.slice(0, 40),
            url: `https://www.youtube.com/watch?v=${id}`,
          });
        }
      }
      return;
    }
    for (const key of Object.keys(node)) walk(node[key]);
  };
  walk(data);
  if (!results.length) return { ok: false, error: 'YouTube returned no results for that search' };
  return { ok: true, results };
}

// Active YouTube Chrome window + how many tabs it has, captured before opening the watch tab
// so the play script can tell when the new tab has taken over (even for the same video title).
async function youtubeWindowState() {
  const script = `Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
Add-Type -AssemblyName WindowsBase
$uiaRefs = @([System.Windows.Automation.AutomationElement].Assembly.Location, [System.Windows.Automation.ControlType].Assembly.Location, [System.Windows.Rect].Assembly.Location)
Add-Type -ReferencedAssemblies $uiaRefs -TypeDefinition @"
using System;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using System.Windows.Automation;
public static class YtWin {
  delegate bool EnumProc(IntPtr hWnd, IntPtr lParam);
  [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc cb, IntPtr lParam);
  [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr hWnd);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowText(IntPtr hWnd, StringBuilder text, int max);
  [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
  static string TitleOf(IntPtr h) { var sb = new StringBuilder(512); GetWindowText(h, sb, sb.Capacity); return sb.ToString(); }
  static bool IsChrome(IntPtr h) { uint pid; GetWindowThreadProcessId(h, out pid); try { using (var p = Process.GetProcessById((int)pid)) { return string.Equals(p.ProcessName, "chrome", StringComparison.OrdinalIgnoreCase); } } catch { return false; } }
  static int CountTabs(IntPtr hWnd) {
    try {
      var root = AutomationElement.FromHandle(hWnd);
      if (root == null) return 0;
      double top = root.Current.BoundingRectangle.Top;
      var items = root.FindAll(TreeScope.Descendants, new PropertyCondition(AutomationElement.ControlTypeProperty, ControlType.TabItem));
      int n = 0;
      foreach (AutomationElement el in items) { var r = el.Current.BoundingRectangle; if (!r.IsEmpty && r.Top < top + 90 && r.Height > 0) n++; }
      return n;
    } catch { return 0; }
  }
  public static string Find() {
    IntPtr found = IntPtr.Zero;
    string title = "";
    EnumWindows((h, l) => {
      if (found != IntPtr.Zero || !IsWindowVisible(h)) return true;
      string t = TitleOf(h);
      if (t.IndexOf("YouTube", StringComparison.OrdinalIgnoreCase) < 0 || !IsChrome(h)) return true;
      found = h; title = t;
      return false;
    }, IntPtr.Zero);
    if (found == IntPtr.Zero) return "0\\n";
    return CountTabs(found) + "\\n" + title;
  }
}
"@
[Console]::Out.WriteLine([YtWin]::Find())`;
  const result = await ps(script, 10000);
  if (!result.ok) return { title: '', tabs: 0 };
  const text = result.stdout.replace(/\r/g, '').trim();
  const nl = text.indexOf('\n');
  const tabs = parseInt(nl < 0 ? text : text.slice(0, nl), 10) || 0;
  const title = nl < 0 ? '' : text.slice(nl + 1).trim();
  return { title, tabs };
}

async function musicPlay(rawId, rawList, rawIndex) {
  const id = String(rawId || '').trim();
  if (!/^[A-Za-z0-9_-]{11}$/.test(id)) return { ok: false, error: 'Invalid video id' };
  const list = String(rawList || '').trim();
  if (list && !/^[A-Za-z0-9_-]{10,64}$/.test(list)) return { ok: false, error: 'Invalid playlist id' };
  const idx = Number(rawIndex);
  const index = list && Number.isInteger(idx) && idx > 0 && idx <= 500 ? idx : 0;
  const url = `https://www.youtube.com/watch?v=${id}${list ? `&list=${encodeURIComponent(list)}` : ''}${index ? `&index=${index}` : ''}`;
  const prev = await youtubeWindowState();
  const opened = await chromeOpenUrl(url);
  if (!opened.ok) return opened;
  // Chrome pauses videos opened from outside the browser; music-play.ps1 waits for the
  // new watch tab, brings Chrome to the front and clicks the player so playback starts.
  const result = await new Promise((resolve) => {
    execFile('powershell.exe', [
      '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden',
      '-File', MUSIC_PLAY_SCRIPT, '-PrevTitleB64', b64(prev.title), '-PrevTabs', String(prev.tabs), '-TimeoutMs', '18000', '-SettleMs', '3000',
    ], { timeout: 27000, windowsHide: true }, (error, stdout) => {
      resolve({ ok: !error, stdout: String(stdout || '').trim() });
    });
  });
  const started = result.ok && result.stdout.endsWith('clicked');
  return { ok: true, id, list, index, url, started, detail: result.stdout || (result.ok ? '' : 'script failed') };
}

// ---- YouTube in Chrome: what's playing, queue and playback control ----
// yt-helper.ps1 reads Chrome's active YouTube tab URL (UI Automation omnibox), the Chrome media
// session (Windows SMTC: status, position, duration) and drives play/pause, next/prev and seek.
let ytProc = null;
let ytReady = false;
let ytPending = null;
let ytChain = Promise.resolve();

function settleYtError(error) {
  if (!ytPending) return;
  const entry = ytPending;
  ytPending = null;
  clearTimeout(entry.timer);
  entry.reject(error);
}

function settleYtLine(text) {
  if (!ytPending) return;
  const entry = ytPending;
  ytPending = null;
  clearTimeout(entry.timer);
  try { entry.resolve(JSON.parse(text)); } catch { entry.reject(new Error('Bad reply from the YouTube helper')); }
}

function writeYtPending() {
  if (!ytPending || ytPending.sent || !ytReady || !ytProc || ytProc.exitCode !== null) return;
  ytPending.sent = true;
  try { ytProc.stdin.write(ytPending.payload); } catch { settleYtError(new Error('Could not talk to the YouTube helper')); }
}

function startYtHelper() {
  if (ytProc && ytProc.exitCode === null) return ytProc;
  ytReady = false;
  const child = spawn('powershell.exe', ['-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', YT_HELPER], {
    stdio: ['pipe', 'pipe', 'pipe'],
    windowsHide: true,
  });
  ytProc = child;
  child.stdin.on('error', () => {});
  let buffer = '';
  if (child.stdout) {
    child.stdout.setEncoding('utf8');
    child.stdout.on('data', (chunk) => {
      buffer += chunk;
      for (let nl = buffer.indexOf('\n'); nl >= 0; nl = buffer.indexOf('\n')) {
        const line = buffer.slice(0, nl).trim();
        buffer = buffer.slice(nl + 1);
        if (!line) continue;
        if (line === 'READY') {
          if (!ytReady) {
            ytReady = true;
            log('youtube helper ready');
            writeYtPending();
          }
        } else {
          settleYtLine(line);
          writeYtPending();
        }
      }
    });
  }
  if (child.stderr) {
    child.stderr.setEncoding('utf8');
    child.stderr.on('data', (chunk) => {
      const text = String(chunk).trim();
      if (text) log(`youtube helper stderr: ${text.slice(0, 200)}`);
    });
  }
  child.on('exit', (code) => {
    if (ytProc === child) { ytProc = null; ytReady = false; }
    if (ytPending) settleYtError(new Error('YouTube helper stopped'));
    log(`youtube helper exited (${code})`);
  });
  return child;
}

function ytCommand(command, timeoutMs = 8000) {
  const run = () => new Promise((resolve, reject) => {
    const entry = { resolve, reject, payload: `${command}\n`, sent: false };
    entry.timer = setTimeout(() => {
      if (ytPending === entry) { ytPending = null; reject(new Error('YouTube helper timed out')); }
    }, timeoutMs + 6000);
    ytPending = entry;
    startYtHelper();
    writeYtPending();
  });
  const result = ytChain.then(run, run);
  ytChain = result.then(() => {}, () => {});
  return result;
}

const YT_PAGE_TTL = 5 * 60 * 1000;
const YT_PAGE_FAIL_TTL = 30 * 1000;
const ytPageCache = new Map();

function extractYtJson(html, marker) {
  const start = html.indexOf(marker);
  if (start < 0) return null;
  let i = start + marker.length;
  while (i < html.length && /\s/.test(html[i])) i += 1;
  if (html[i] !== '{') return null;
  let depth = 0;
  let inString = false;
  let escaped = false;
  for (let j = i; j < html.length; j += 1) {
    const ch = html[j];
    if (inString) {
      if (escaped) escaped = false;
      else if (ch === '\\') escaped = true;
      else if (ch === '"') inString = false;
      continue;
    }
    if (ch === '"') inString = true;
    else if (ch === '{') depth += 1;
    else if (ch === '}') {
      depth -= 1;
      if (depth === 0) {
        try { return JSON.parse(html.slice(i, j + 1)); } catch { return null; }
      }
    }
  }
  return null;
}

function ytText(value) {
  if (!value) return '';
  if (typeof value === 'string') return value;
  if (Array.isArray(value.runs)) return value.runs.map((run) => run.text || '').join('');
  return String(value.simpleText || '');
}

// Watch page HTML carries the video details and the mix/playlist queue (current + upcoming).
async function ytPageInfo(videoId, listId) {
  const key = `${videoId}|${listId}`;
  const hit = ytPageCache.get(key);
  if (hit && Date.now() - hit.at < (hit.data ? YT_PAGE_TTL : YT_PAGE_FAIL_TTL)) return hit.data;
  const watchUrl = `https://www.youtube.com/watch?v=${videoId}${listId ? `&list=${encodeURIComponent(listId)}` : ''}&hl=en`;
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), 12000);
  let html = '';
  try {
    const res = await fetch(watchUrl, {
      headers: { 'user-agent': YT_UA, 'accept-language': 'en-US,en;q=0.9', cookie: 'CONSENT=YES+; SOCS=CAI' },
      signal: controller.signal,
    });
    if (!res.ok) throw new Error(`HTTP ${res.status}`);
    html = await res.text();
  } catch {
    ytPageCache.set(key, { at: Date.now(), data: null });
    return null;
  } finally {
    clearTimeout(timer);
  }
  const data = extractYtJson(html, 'var ytInitialData = ');
  const player = extractYtJson(html, 'var ytInitialPlayerResponse = ');
  const details = player && player.videoDetails ? player.videoDetails : {};
  const twoCol = data && data.contents && data.contents.twoColumnWatchNextResults;
  const playlist = twoCol && twoCol.playlist && twoCol.playlist.playlist;
  let mix = null;
  if (playlist && Array.isArray(playlist.contents)) {
    const items = [];
    let ordinal = 0;
    for (const entry of playlist.contents) {
      const item = entry && entry.playlistPanelVideoRenderer;
      if (!item || !item.videoId) continue;
      const nav = item.navigationEndpoint && item.navigationEndpoint.watchEndpoint;
      const rawIndex = item.index !== undefined ? item.index : nav && nav.index;
      const index = Number.isFinite(Number(rawIndex)) ? Number(rawIndex) : ordinal;
      ordinal += 1;
      items.push({
        id: String(item.videoId),
        title: ytText(item.title).slice(0, 160),
        channel: ytText(item.longBylineText).slice(0, 80),
        duration: String((item.lengthText && item.lengthText.simpleText) || '').slice(0, 16),
        index,
        current: Boolean(item.selected),
      });
      if (items.length >= 60) break;
    }
    if (items.length) {
      let currentIndex = items.findIndex((item) => item.current);
      if (currentIndex < 0) currentIndex = items.findIndex((item) => item.id === videoId);
      if (currentIndex < 0) currentIndex = Math.min(Math.max(Number(playlist.currentIndex) || 0, 0), items.length - 1);
      items.forEach((item, i) => { item.current = i === currentIndex; });
      const next = items[currentIndex + 1] || null;
      mix = {
        id: String(playlist.playlistId || listId || ''),
        title: ytText(playlist.title).slice(0, 160),
        items,
        currentIndex,
        upNext: next ? { id: next.id, title: next.title, channel: next.channel, duration: next.duration } : null,
      };
    }
  }
  const info = {
    title: String(details.title || '').slice(0, 180),
    artist: String(details.author || '').slice(0, 120),
    duration: Number(details.lengthSeconds) || 0,
    mix,
  };
  ytPageCache.set(key, { at: Date.now(), data: info });
  if (ytPageCache.size > 40) ytPageCache.delete(ytPageCache.keys().next().value);
  return info;
}

function parseYtUrl(url) {
  if (!url) return null;
  try {
    const parsed = new URL(/^[a-z][a-z0-9+.-]*:\/\//i.test(url) ? url : `https://${url}`);
    const host = parsed.hostname.toLowerCase().replace(/^www\./, '');
    if (host !== 'youtube.com' && host !== 'm.youtube.com' && host !== 'music.youtube.com') return null;
    let videoId = '';
    if (parsed.pathname === '/watch') videoId = String(parsed.searchParams.get('v') || '');
    else if (parsed.pathname.startsWith('/shorts/')) videoId = parsed.pathname.split('/')[2] || '';
    if (!/^[A-Za-z0-9_-]{11}$/.test(videoId)) return null;
    const listId = String(parsed.searchParams.get('list') || '');
    return { videoId, listId: /^[A-Za-z0-9_-]{10,64}$/.test(listId) ? listId : '' };
  } catch {
    return null;
  }
}

// Chrome only refreshes its SMTC timeline on play/pause/seek; anchor the last reported position and extrapolate.
let ytTimeline = { key: '', pos: 0, at: 0, playing: false, duration: 0, holdUntil: 0 };
function observeTimeline(chrome, videoId) {
  if (!chrome) return;
  const pos = Number(chrome.position) || 0;
  const dur = Number(chrome.duration) || 0;
  const playing = chrome.status === 'Playing';
  const key = videoId || String(chrome.title || '');
  const now = Date.now();
  const prev = ytTimeline;
  const posMoved = Math.abs(prev.pos - pos) > 0.75 && now >= prev.holdUntil;
  if (!prev.key || prev.key !== key || prev.playing !== playing || posMoved) {
    ytTimeline = { key, pos, at: now, playing, duration: dur, holdUntil: prev.key === key ? prev.holdUntil : 0 };
  } else if (dur > 0) {
    ytTimeline.duration = dur;
  }
}
function estimateTimelinePosition() {
  const t = ytTimeline;
  if (!t.key) return 0;
  const est = t.pos + (t.playing ? (Date.now() - t.at) / 1000 : 0);
  return t.duration > 0 ? Math.min(Math.max(0, est), t.duration) : Math.max(0, est);
}
function anchorTimelineTarget(target) {
  if (!ytTimeline.key) return;
  ytTimeline.pos = Math.max(0, target);
  ytTimeline.at = Date.now();
  ytTimeline.holdUntil = Date.now() + 1500;
}

// The real queue only exists in the YouTube page: the watch-page HTML returns a freshly generated
// anonymous mix whose order does not match what next actually plays. yt-helper reads the rendered
// playlist panel instead (Q command), cached briefly per track.
let ytQueueCache = { key: '', at: 0, data: null };
async function ytQueueInfo(videoId, listId) {
  const key = `${videoId}|${listId}`;
  const hit = ytQueueCache.key === key ? ytQueueCache : null;
  if (hit && Date.now() - hit.at < (hit.data ? 12000 : 4000)) return hit.data;
  let data = null;
  try {
    const q = await ytCommand('Q', 6000);
    if (q && q.ok && Array.isArray(q.items) && q.items.length) data = q;
  } catch {}
  ytQueueCache = { key, at: Date.now(), data };
  return data;
}

function buildMixFromQueue(queue, videoId, fallbackListId, fallbackTitle) {
  if (!queue || !Array.isArray(queue.items)) return null;
  const items = [];
  for (const raw of queue.items) {
    const id = String((raw && raw.id) || '');
    if (!/^[A-Za-z0-9_-]{11}$/.test(id)) continue;
    items.push({
      id,
      title: String(raw.title || '').slice(0, 160),
      channel: String(raw.channel || '').slice(0, 80),
      duration: String(raw.duration || '').slice(0, 16),
      index: Number(raw.index) || items.length + 1,
      current: false,
    });
  }
  if (!items.length) return null;
  let currentIndex = items.findIndex((item) => item.id === videoId);
  const hint = Number(queue.currentIndex);
  if (currentIndex < 0 && Number.isInteger(hint) && hint >= 0 && hint < items.length) currentIndex = hint;
  items.forEach((item, i) => { item.current = i === currentIndex; });
  const next = currentIndex >= 0 ? items[currentIndex + 1] || null : null;
  return {
    id: String(queue.listId || fallbackListId || ''),
    title: String(queue.title || fallbackTitle || '').slice(0, 160),
    items,
    currentIndex,
    upNext: next ? { id: next.id, title: next.title, channel: next.channel, duration: next.duration, index: next.index } : null,
  };
}

async function musicNow() {
  let state;
  try {
    state = await ytCommand('S', 8000);
  } catch {
    return { ok: false, error: 'Could not read YouTube on the PC' };
  }
  const smtc = state && state.smtc && state.smtc.found ? state.smtc : null;
  const chrome = smtc && /^Chrome/i.test(String(smtc.app || '')) ? smtc : null;
  const yt = parseYtUrl(String((state && state.url) || ''));
  observeTimeline(chrome, yt ? yt.videoId : '');
  const playing = Boolean(chrome && chrome.status === 'Playing');
  if (!yt) {
    if (chrome && (chrome.status === 'Playing' || chrome.status === 'Paused')) {
      return {
        ok: true,
        active: true,
        playing,
        status: String(chrome.status || '').toLowerCase(),
        title: String(chrome.title || ''),
        artist: String(chrome.artist || ''),
        videoId: '',
        listId: '',
        position: Math.round(estimateTimelinePosition() * 100) / 100,
        duration: Number(chrome.duration) || 0,
        mix: null,
        upNext: null,
        canNext: Boolean(chrome.canNext),
        canPrev: Boolean(chrome.canPrev),
        canSeek: Boolean(chrome.canSeek),
      };
    }
    return { ok: true, active: false, playing: false };
  }
  const info = await ytPageInfo(yt.videoId, yt.listId);
  const queue = await ytQueueInfo(yt.videoId, yt.listId);
  const mix = buildMixFromQueue(queue, yt.videoId, yt.listId, info && info.mix ? info.mix.title : '');
  const currentItem = mix && mix.currentIndex >= 0 ? mix.items[mix.currentIndex] : null;
  const duration = info && info.duration > 0 ? info.duration : (chrome && Number(chrome.duration) > 0 ? Number(chrome.duration) : 0);
  return {
    ok: true,
    active: true,
    playing,
    status: chrome ? String(chrome.status || '').toLowerCase() : 'stopped',
    title: (info && info.title) || (currentItem && currentItem.title) || (chrome && chrome.title) || '',
    artist: (info && info.artist) || (currentItem && currentItem.channel) || (chrome && chrome.artist) || '',
    videoId: yt.videoId,
    listId: (mix && mix.id) || yt.listId,
    position: Math.round(estimateTimelinePosition() * 100) / 100,
    duration,
    mix,
    upNext: mix ? mix.upNext : null,
    canNext: Boolean(chrome && chrome.canNext),
    canPrev: Boolean(chrome && chrome.canPrev),
    canSeek: Boolean(chrome && chrome.canSeek),
  };
}

async function musicControl(body) {
  const action = String(body.action || '').toLowerCase();
  if (!['toggle', 'play', 'pause', 'next', 'prev', 'seek', 'skip'].includes(action)) return { ok: false, error: 'Unknown music action' };
  let command = `C ${action}`;
  let target = null;
  if (action === 'seek' || action === 'skip') {
    const value = Number(action === 'seek' ? body.position : body.seconds);
    if (!Number.isFinite(value) || Math.abs(value) > 24 * 3600) return { ok: false, error: action === 'seek' ? 'Invalid seek position' : 'Invalid skip amount' };
    if (action === 'seek') {
      target = Math.max(0, value);
    } else {
      try {
        const state = await ytCommand('S', 6000);
        const smtc = state && state.smtc && state.smtc.found ? state.smtc : null;
        const chrome = smtc && /^Chrome/i.test(String(smtc.app || '')) ? smtc : null;
        if (chrome) observeTimeline(chrome, (parseYtUrl(String(state.url || '')) || {}).videoId || '');
      } catch {
        return { ok: false, error: 'YouTube in Chrome did not respond' };
      }
      const dur = ytTimeline.duration || 0;
      target = estimateTimelinePosition() + value;
      if (target < 0) target = 0;
      if (dur > 0 && target > dur - 1) target = Math.max(0, dur - 1);
    }
    command = `C seek ${target.toFixed(3)}`;
  }
  try {
    const result = await ytCommand(command, 5000);
    if (!result || !result.ok) return { ok: false, error: (result && result.error) || 'Chrome did not accept the action' };
    if (target !== null) anchorTimelineTarget(target);
    return { ok: true };
  } catch {
    return { ok: false, error: 'YouTube in Chrome did not respond' };
  }
}

async function powerAction(action) {
  switch (action) {
    case 'lock':
      spawn('rundll32.exe', ['user32.dll,LockWorkStation'], { detached: true, stdio: 'ignore', windowsHide: true }).unref();
      return { ok: true };
    case 'sleep': {
      const script = `Add-Type -AssemblyName System.Windows.Forms; [System.Windows.Forms.Application]::SetSuspendState([System.Windows.Forms.PowerState]::Suspend, $false, $false)`;
      const result = await ps(script, 8000);
      if (!result.ok) return { ok: false, error: friendlyError(result.error) };
      return { ok: true };
    }
    case 'restart':
    case 'shutdown': {
      const flag = action === 'restart' ? '/r' : '/s';
      const result = await runExe('shutdown.exe', [flag, '/t', '5', '/c', 'PC Remote request'], 8000);
      if (!result.ok) return { ok: false, error: (result.error || result.stdout).slice(0, 300) };
      return { ok: true };
    }
    case 'cancel': {
      const result = await runExe('shutdown.exe', ['/a'], 8000);
      if (!result.ok) return { ok: false, error: /no shutdown/i.test(result.stderr + result.error) ? 'No shutdown or restart is pending' : (result.error || result.stderr).slice(0, 300) };
      return { ok: true };
    }
    case 'abort':
      return { ok: true };
    default:
      return { ok: false, error: 'Unknown power action' };
  }
}

function readJson(req) {
  return new Promise((resolve, reject) => {
    let size = 0;
    const chunks = [];
    req.on('data', (chunk) => {
      size += chunk.length;
      if (size > 64 * 1024) { reject(new Error('Request body too large')); req.destroy(); return; }
      chunks.push(chunk);
    });
    req.on('end', () => {
      if (!chunks.length) { resolve({}); return; }
      try { resolve(JSON.parse(Buffer.concat(chunks).toString('utf8'))); } catch { reject(new Error('Invalid JSON body')); }
    });
    req.on('error', reject);
  });
}

function respond(res, code, body) {
  const data = JSON.stringify(body);
  res.writeHead(code, {
    'content-type': 'application/json; charset=utf-8',
    'cache-control': 'no-store',
    'content-length': Buffer.byteLength(data),
  });
  res.end(data);
}

function networkAdapters() {
  const out = [];
  for (const [name, list] of Object.entries(os.networkInterfaces())) {
    for (const item of list || []) {
      if (item.family !== 'IPv4' || item.internal) continue;
      const mac = String(item.mac || '').toUpperCase();
      const usable = mac && mac !== '00:00:00:00:00:00' && mac !== 'FF:FF:FF:FF:FF:FF' ? mac : '';
      out.push({ name, address: item.address, mac: usable });
    }
  }
  return out;
}

const VIRTUAL_ADAPTER = /virtual|vethernet|vmware|virtualbox|hyper-v|wsl|tailscale|zerotier|bluetooth|npcap|loopback|mumu|docker/i;

function primaryMac(adapters = networkAdapters()) {
  const usable = adapters.filter((item) => item.mac && !VIRTUAL_ADAPTER.test(item.name));
  return (usable.find((item) => /ethernet|eth|lan|wi-?fi|wlan/i.test(item.name)) || usable[0] || { mac: '' }).mac;
}

let lastClient = null;

function authorized(req) {
  const given = String(req.headers['x-pc-token'] || '');
  const a = Buffer.from(given);
  const b = Buffer.from(TOKEN);
  const ok = a.length === b.length && crypto.timingSafeEqual(a, b);
  if (ok) {
    const address = String(req.socket.remoteAddress || '').replace(/^::ffff:/, '');
    if (address && !address.startsWith('127.') && address !== '::1') lastClient = { address, at: Date.now() };
  }
  return ok;
}

function log(line) {
  const now = new Date();
  const stamp = now.toTimeString().slice(0, 8);
  console.log(`[${stamp}] ${line}`);
}

const server = http.createServer(async (req, res) => {
  const started = Date.now();
  const url = new URL(req.url || '/', 'http://localhost');
  const route = `${req.method} ${url.pathname}`;
  let status = 200;
  const reply = (code, body) => { status = code; respond(res, code, body); };
  try {
    if (req.method === 'GET' && url.pathname === '/ping') {
      reply(200, { ok: true, app: 'pc-agent', version: VERSION, name: os.hostname(), mac: primaryMac() });
      return;
    }
    if (!authorized(req)) {
      reply(401, { ok: false, error: 'Wrong pairing code' });
      return;
    }
    if (req.method === 'GET' && url.pathname === '/api/app/latest') {
      reply(200, latestApp());
      return;
    }
    if (req.method === 'GET' && url.pathname === '/api/app/download') {
      const manifest = readManifest();
      const file = path.join(APP_DIR, APP_APK_NAME);
      let stat = null;
      try { stat = fs.statSync(file); } catch {}
      if (!manifest || !stat) { reply(404, { ok: false, error: 'No app build published' }); return; }
      const filename = `PC-Remote-${manifest.versionName || manifest.versionCode}.apk`.replace(/[^A-Za-z0-9._-]/g, '_');
      res.writeHead(200, {
        'content-type': 'application/vnd.android.package-archive',
        'content-length': String(stat.size),
        'content-disposition': `attachment; filename="${filename}"`,
        'cache-control': 'no-store',
        'x-content-type-options': 'nosniff',
      });
      const stream = fs.createReadStream(file);
      stream.on('error', () => res.destroy());
      res.on('close', () => stream.destroy());
      stream.pipe(res);
      log(`app download ${filename}`);
      return;
    }
    if (req.method === 'GET' && url.pathname === '/api/status') {
      const adapters = networkAdapters();
      reply(200, {
        ok: true,
        name: os.hostname(),
        user: os.userInfo().username,
        platform: process.platform,
        version: VERSION,
        uptimeSeconds: Math.round(os.uptime()),
        chromeRunning: await chromeRunning(),
        mac: primaryMac(adapters),
        addresses: adapters.map((item) => ({ name: item.name, address: item.address, mac: item.mac })),
        lastClient,
      });
      return;
    }
    if (req.method === 'GET' && url.pathname === '/api/apps') {
      const built = buildRegistry();
      reply(200, { ok: true, quick: built.quick, apps: built.apps });
      return;
    }
    if (req.method === 'GET' && url.pathname === '/api/processes') {
      const result = await listProcesses();
      reply(result.ok ? 200 : 500, result);
      return;
    }
    if (req.method === 'POST' && url.pathname === '/api/open') {
      const body = await readJson(req);
      let entry = null;
      if (body.id) {
        if (!registry.size) buildRegistry();
        entry = registry.get(String(body.id)) || null;
        if (!entry) { reply(404, { ok: false, error: 'App is no longer in the list, refresh apps' }); return; }
      } else if (body.target) {
        entry = { name: path.basename(String(body.target)).replace(/\.(exe|lnk)$/i, ''), target: String(body.target) };
      } else {
        reply(400, { ok: false, error: 'Missing app id or target' });
        return;
      }
      const result = await launchTarget(entry.target);
      if (!result.ok) { reply(500, result); return; }
      log(`launched ${entry.name}`);
      reply(200, { ok: true, launched: entry.name });
      return;
    }
    if (req.method === 'POST' && url.pathname === '/api/close') {
      const body = await readJson(req);
      const result = await closeTarget(body);
      if (!result.ok) { reply(400, result); return; }
      log(`closed ${body.pid || body.name}${body.force ? ' (force)' : ''}`);
      reply(200, { ok: true });
      return;
    }
    if (req.method === 'POST' && url.pathname === '/api/chrome/newtab') {
      const result = await chromeNewTab();
      if (!result.ok) { reply(500, result); return; }
      log(`chrome new tab (${result.mode})`);
      reply(200, { ok: true, mode: result.mode });
      return;
    }
    if (req.method === 'POST' && url.pathname === '/api/chrome/open') {
      const body = await readJson(req);
      const result = await chromeOpenUrl(body.url);
      if (!result.ok) { reply(400, result); return; }
      log(`chrome open ${String(body.url).slice(0, 80)}`);
      reply(200, { ok: true });
      return;
    }
    if (req.method === 'POST' && url.pathname === '/api/power') {
      const body = await readJson(req);
      const result = await powerAction(String(body.action || ''));
      if (!result.ok) { reply(400, result); return; }
      log(`power ${body.action}`);
      reply(200, { ok: true });
      return;
    }
    if (req.method === 'POST' && url.pathname === '/api/input/mouse') {
      const body = await readJson(req);
      const result = inputMouse(body);
      if (!result.ok) { reply(400, result); return; }
      reply(200, { ok: true });
      return;
    }
    if (req.method === 'POST' && url.pathname === '/api/input/key') {
      const body = await readJson(req);
      const result = inputKey(body);
      if (!result.ok) { reply(400, result); return; }
      reply(200, { ok: true });
      return;
    }
    if (req.method === 'POST' && url.pathname === '/api/media') {
      const body = await readJson(req);
      const result = mediaAction(body.action);
      if (!result.ok) { reply(400, result); return; }
      reply(200, { ok: true });
      return;
    }
    if (req.method === 'GET' && url.pathname === '/api/music/search') {
      const result = await youtubeSearch(url.searchParams.get('q') || '');
      if (!result.ok) { reply(400, result); return; }
      reply(200, result);
      return;
    }
    if (req.method === 'GET' && url.pathname === '/api/music/now') {
      const result = await musicNow();
      if (!result.ok) { reply(400, result); return; }
      reply(200, result);
      return;
    }
    if (req.method === 'POST' && url.pathname === '/api/music/control') {
      const body = await readJson(req);
      const result = await musicControl(body);
      if (!result.ok) { reply(400, result); return; }
      reply(200, { ok: true });
      return;
    }
    if (req.method === 'POST' && url.pathname === '/api/music/play') {
      const body = await readJson(req);
      const result = await musicPlay(body.id, body.list, body.index);
      if (!result.ok) { reply(400, result); return; }
      log(`music play ${result.id}${result.list ? ` (list ${result.list})` : ''} (${result.started ? 'started' : 'opened only'}: ${result.detail || '?'})`);
      reply(200, result);
      return;
    }
    reply(404, { ok: false, error: 'Not found' });
  } catch (error) {
    reply(400, { ok: false, error: String(error.message || error) });
  } finally {
    const quiet = status < 400 && (url.pathname.startsWith('/api/input/') || url.pathname === '/api/media' || url.pathname === '/api/music/now' || url.pathname === '/api/music/control');
    if (!quiet) log(`${route} ${status} ${Date.now() - started}ms`);
  }
});

function lanAddresses() {
  return networkAdapters().map((item) => ({ name: item.name, address: item.address }));
}

function startDiscovery() {
  const socket = dgram.createSocket({ type: 'udp4', reuseAddr: true });
  socket.on('error', (error) => {
    console.error(`Auto search (UDP ${DISCOVERY_PORT}) unavailable: ${error.code || error.message}`);
    try { socket.close(); } catch {}
  });
  socket.on('message', (message, rinfo) => {
    if (message.length > 512 || message.toString('utf8').trim() !== DISCOVERY_MAGIC) return;
    const adapters = networkAdapters();
    const payload = Buffer.from(JSON.stringify({
      app: 'pc-remote-agent',
      version: VERSION,
      name: os.hostname(),
      port: PORT,
      mac: primaryMac(adapters),
      adapters,
    }));
    socket.send(payload, rinfo.port, rinfo.address);
  });
  socket.bind(DISCOVERY_PORT, '0.0.0.0', () => {
    console.log(`Auto search: answering on UDP ${DISCOVERY_PORT}`);
  });
}

server.on('error', (error) => {
  console.error(`PC Agent failed to start: ${error.message}`);
  process.exit(1);
});

server.listen(PORT, '0.0.0.0', () => {
  console.log('');
  console.log(`PC Agent v${VERSION} is running`);
  console.log(`Port: ${PORT}`);
  const addresses = lanAddresses();
  for (const item of addresses) console.log(`  http://${item.address}:${PORT}  (${item.name})`);
  console.log('');
  console.log(`Pairing code: ${TOKEN}`);
  console.log('Open the PC Remote app on your phone, enter one of the addresses above,');
  console.log('the port, and this pairing code. Keep this window open while using the app.');
  console.log('');
  startDiscovery();
  startInputHelper();
});

process.on('exit', () => {
  try { if (inputProc) inputProc.kill(); } catch {}
});
