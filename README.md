# PC Agent

Node.js HTTP agent for **PC Remote**, the companion Android app ([pc-control-android-app](https://github.com/Widana12/pc-control-android-app)). It runs on a Windows PC on your local network and lets the phone launch and close apps, control the mouse and keyboard, send media keys, open Chrome tabs, play a YouTube search on the PC, and power-control the machine.

Single file [server.mjs](server.mjs) with no npm dependencies. Input and Chrome interactions are done by the helper PowerShell scripts:

- [input-helper.ps1](input-helper.ps1) — synthetic mouse moves/clicks/scroll, text typing, key presses and media keys via `SendInput`
- [music-play.ps1](music-play.ps1) — waits for the new YouTube tab, brings Chrome to the front and clicks the player once so playback starts

## Quick start

Requires Windows and Node 24 on the PC (`start-pc-agent.cmd` prefers `..\.tools\node-v24.22.1-win-x64\node.exe` if present, otherwise `node` from `PATH`).

1. Run `start-pc-agent.cmd` (or `node server.mjs`).
2. On first run it creates `config.json` with a random 8-character pairing code; the console prints the LAN URLs, port and pairing code.
3. In the PC Remote app, enter the PC's IP address, port (default `8787`) and the pairing code.

- `install-autostart.cmd` creates a minimized Startup shortcut (`PC Agent.lnk`) pointing at `start-pc-agent.cmd`; `uninstall-autostart.cmd` removes it.
- Windows Firewall may ask to allow Node — allow it on Private networks. The agent is LAN-only; do not expose port 8787 to the internet.

## config.json

Created automatically next to `server.mjs` and ignored by git:

```json
{ "port": 8787, "token": "a1b2c3d4" }
```

Change `port` if 8787 is taken; `token` is the pairing code required by the app.

## HTTP API

Every `/api/*` request must send the header `x-pc-token: <token>` (otherwise `401 {"ok":false,"error":"Wrong pairing code"}`). `GET /ping` is the only unauthenticated route.

| Method | Path | Purpose |
| --- | --- | --- |
| GET | `/ping` | Health check: `{ ok, app: "pc-agent", version }` |
| GET | `/api/status` | PC name, user, platform, agent version, uptime, whether Chrome is running |
| GET | `/api/apps` | Quick apps and installed apps (from Start menu / registry shortcuts) |
| GET | `/api/processes` | Running processes (`pid`, name, title, memory) |
| POST | `/api/open` | Launch an app: `{ id }` from `/api/apps`, or `{ target }` (path, name or URI) |
| POST | `/api/close` | Close a process: `{ pid, name?, force? }` |
| POST | `/api/chrome/newtab` | Open a new tab in Chrome |
| POST | `/api/chrome/open` | Open `{ url }` in Chrome |
| POST | `/api/power` | `{ action }`: `lock`, `sleep`, `restart`, `shutdown`, `cancel` (restart/shutdown wait 5 s so `cancel` can abort) |
| POST | `/api/input/mouse` | Mouse move, click, button down/up, scroll (via `input-helper.ps1`) |
| POST | `/api/input/key` | Type text or press a key with optional modifiers (via `input-helper.ps1`) |
| POST | `/api/media` | Media keys: `playpause`, `next`, `prev`, `stop`, `mute`, `voldown`, `volup` |
| GET | `/api/music/search?q=` | YouTube search; returns video results (id, title, channel, duration, thumbnail) |
| POST | `/api/music/play` | `{ id }`: open the video in Chrome on the PC and click play (`music-play.ps1`); returns `{ started, detail }` |
| GET | `/api/app/latest` | In-app updater manifest from `app/manifest.json` |
| GET | `/api/app/download` | Streams `app/pc-remote.apk` for the in-app updater |

Input and media calls are high-frequency, so successful `/api/input/*` and `/api/media` requests are not written to the console log.

## Publishing an app update

`app/manifest.json` (tracked) and `app/pc-remote.apk` (ignored by git) are what the phone's in-app updater downloads. Build the Android app, then publish:

```bat
publish-apk.cmd [apk-path] ["release notes"]
```

This copies the APK to `app/pc-remote.apk` and rewrites `app/manifest.json` (`versionCode`, `versionName`, `sha256`, `notes`, `publishedAt`). The phone checks `GET /api/app/latest` and downloads from `GET /api/app/download`.

## Files

| File | Purpose |
| --- | --- |
| `server.mjs` | HTTP server, auth, app registry, process control, Chrome/power/music helpers, updater endpoints |
| `input-helper.ps1` | Long-lived PowerShell helper that executes queued mouse/keyboard/type commands |
| `music-play.ps1` | UIAutomation helper: waits for the YouTube tab, focuses Chrome and clicks the player |
| `start-pc-agent.cmd` | Starts the agent in a "PC Agent" console window |
| `install-autostart.cmd` / `uninstall-autostart.cmd` | Manage the Startup shortcut |
| `publish-apk.cmd` / `publish-apk.mjs` | Publish an APK build for the in-app updater |
| `app/manifest.json`, `app/pc-remote.apk` | Latest published app build served to the phone |
| `config.json` | Port + pairing code (generated, gitignored) |
