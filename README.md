# PC Agent

Node.js remote-control agent for a Windows PC, part of **PC Remote** — control your PC from your phone on the same Wi-Fi.

| Part | Repository | What it is |
| --- | --- | --- |
| **PC Agent** | this repo | HTTP + auto-search server that runs on the PC |
| **PC Remote Desktop** | [pc-remote-desktop](https://github.com/Widana12/pc-remote-desktop) | Windows tray app that runs this agent for you, shows the pairing code and adds power buttons — no Node install needed |
| **PC Remote** | [pc-control-android-app](https://github.com/Widana12/pc-control-android-app) | Android app that controls the PC |

The agent is a single file, [server.mjs](server.mjs), with no npm dependencies (Node 24 built-ins only). It lets the phone:

- find the PC on the network and get its MAC address (**auto search**) for one-tap pairing and Wake-on-LAN
- launch and close apps, list installed apps and running processes
- control the mouse and keyboard (trackpad, typing, shortcuts) and send media keys
- open Chrome tabs and URLs, and play a YouTube search in Chrome on the PC (reusing the one YouTube tab instead of opening a new tab every time)
- follow and control YouTube playback in Chrome: what is playing now, play/pause, previous/next, seek and ±10 s skip, the up-next track and the mix/playlist queue as it actually appears in YouTube's playlist panel
- power-control the PC: lock, sleep, restart, shut down
- update the Android app itself through the in-app updater

Input and Chrome interactions are done by the helper PowerShell scripts:

- [input-helper.ps1](input-helper.ps1) — synthetic mouse moves/clicks/scroll, text typing, key presses and media keys via `SendInput`
- [music-play.ps1](music-play.ps1) — plays a YouTube video from the phone in the existing YouTube tab in Chrome on the PC (navigates it in place, so no new tab is opened on every play; opens one tab only when Chrome has no YouTube tab yet, and closes the old tab if navigation had to fall back to a new tab), then starts playback when it has not started by itself (YouTube's Play button via UI Automation, or a click on the player when Chrome is in the foreground)
- [yt-helper.ps1](yt-helper.ps1) — long-lived helper: reads the YouTube address from Chrome's address bar and the rendered playlist queue from the YouTube page (UI Automation), reads the media session (Windows SMTC) while Chrome is playing, and sends play/pause/next/previous/seek to Chrome through SMTC

Voicemeeter control moved to the separate **Voicemeeter Remote** apps ([voicemeeter-agent](https://github.com/Widana12/voicemeeter-agent), [voicemeeter-remote-desktop](https://github.com/Widana12/voicemeeter-remote-desktop), [voicemeeter-remote-android](https://github.com/Widana12/voicemeeter-remote-android)). PC Agent 1.6.0 no longer includes it.

## Quick start

Requires Windows and Node 24 on the PC (`start-pc-agent.cmd` prefers `..\.tools\node-v24.22.1-win-x64\node.exe` if present, otherwise `node` from `PATH`).

The easiest setup is the desktop tray app, **PC Remote Desktop** ([pc-remote-desktop](https://github.com/Widana12/pc-remote-desktop)): it bundles this agent and runs it for you, with no separate Node install.

To run the console agent directly:

1. Run `start-pc-agent.cmd` (or `node server.mjs`).
2. On first run it creates `config.json` with a random 8-character pairing code; the console prints the LAN URLs, port and pairing code.
3. In the PC Remote app, tap **Auto search for PC** — it fills the address, port and MAC address automatically — then enter the pairing code shown on the PC.

- `install-autostart.cmd` creates a minimized Startup shortcut (`PC Agent.lnk`) pointing at `start-pc-agent.cmd`; `uninstall-autostart.cmd` removes it.
- Windows Firewall may ask to allow Node — allow it on **Private** networks: TCP `8787` (HTTP) and UDP `8788` (auto search). The agent is LAN-only; do not expose these ports to the internet.

## Auto search

The agent answers discovery probes on **UDP 8788** (`PC_DISCOVERY_PORT` overrides the port). The phone broadcasts the magic string `PCREMOTE_DISCOVER_V1` to the subnet and the agent replies with JSON:

```json
{
  "app": "pc-remote-agent",
  "version": "1.7.2",
  "name": "DESKTOP-…",
  "port": 8787,
  "mac": "9C:6B:00:56:81:21",
  "adapters": [{ "name": "Ethernet", "address": "192.168.0.9", "mac": "9C:6B:00:56:81:21" }]
}
```

The phone uses `name`, `port`, `mac` and the adapter address to fill in the connection form; the MAC is also what Wake-on-LAN needs to turn the PC on from off. If UDP broadcast is blocked (guest Wi-Fi, firewall), the phone falls back to probing `GET /ping` on port 8787 across the local `/24`.

`PC_AGENT_CONFIG` points the agent at a different `config.json` (the desktop app keeps its own at `%APPDATA%\PC Remote\config.json`).

## Pairing code and config.json

`config.json` is created automatically next to `server.mjs` (and ignored by git) when it is missing or the `token` is empty/short:

```json
{ "port": 8787, "token": "a1b2c3d4" }
```

- `token` is the pairing code the phone must send. It is generated randomly (`crypto.randomBytes`), so every PC gets its own code.
- `port` defaults to `8787`; change it if something else already uses that port.
- Delete `config.json` and restart the agent to get a new pairing code (the phone must be paired again).

## HTTP API

Every `/api/*` request must send the header `x-pc-token: <token>` (compared in constant time); otherwise the agent answers `401 {"ok":false,"error":"Wrong pairing code"}`. `GET /ping` and the UDP discovery responder are the only unauthenticated routes.

| Method | Path | Purpose |
| --- | --- | --- |
| GET | `/ping` | Health check / discovery fallback: `{ ok, app: "pc-agent", version, name, mac }` |
| GET | `/api/status` | PC name, user, platform, agent version, uptime, whether Chrome is running, `mac`, `addresses`, `lastClient` (last non-loopback authorized request: `{ address, at }`) |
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
| POST | `/api/music/play` | `{ id, list?, index? }`: play the video in the existing YouTube tab in Chrome on the PC (navigates that tab in place — no new tab; opens one only when Chrome has no YouTube tab yet), inside playlist/mix `list` at queue position `index` when given, and start playback (`music-play.ps1`); returns `{ started, reused, detail }` |
| GET | `/api/music/now` | What is playing in Chrome: `{ active, playing, status, title, artist, videoId, listId, position, duration, mix, upNext, canNext, canPrev, canSeek }`. `mix` is the queue actually rendered in YouTube's playlist panel (`id`, `title`, `items[{ id, title, channel, duration, index, current }]`, `upNext`), so the order matches what next/previous play; `null` when no playlist/queue panel is open. Position is extrapolated between Chrome's timeline updates |
| POST | `/api/music/control` | `{ action }`: `toggle`, `play`, `pause`, `next`, `prev`, `seek` (with `position` seconds), `skip` (with `seconds`, ± relative) — sent to Chrome through SMTC (`yt-helper.ps1`) |
| GET | `/api/app/latest` | In-app updater manifest from `app/manifest.json` |
| GET | `/api/app/download` | Streams `app/pc-remote.apk` for the in-app updater |

Input, media and YouTube playback calls are high-frequency, so successful `/api/input/*`, `/api/media`, `/api/music/now` and `/api/music/control` requests are not written to the console log.

## Publishing an app update

`app/manifest.json` (tracked) and `app/pc-remote.apk` (ignored by git) are what the phone's in-app updater downloads. Build the Android app, then publish:

```bat
publish-apk.cmd [apk-path] ["release notes"]
```

This copies the APK to `app/pc-remote.apk` and rewrites `app/manifest.json` (`versionCode`, `versionName`, `sha256`, `notes`, `publishedAt`). The phone checks `GET /api/app/latest` and downloads from `GET /api/app/download`.

## Files

| File | Purpose |
| --- | --- |
| `server.mjs` | HTTP server, auth, UDP discovery, app registry, process control, Chrome/power/music helpers, updater endpoints |
| `input-helper.ps1` | Long-lived PowerShell helper that executes queued mouse/keyboard/type commands |
| `music-play.ps1` | UIAutomation helper: navigates the existing YouTube tab to the video (or opens one tab), focuses Chrome and clicks the player when playback has not started |
| `yt-helper.ps1` | Long-lived UIAutomation + SMTC helper: reads Chrome's YouTube address, the rendered playlist queue and the media session, sends playback controls |
| `start-pc-agent.cmd` | Starts the agent in a "PC Agent" console window |
| `install-autostart.cmd` / `uninstall-autostart.cmd` | Manage the Startup shortcut |
| `publish-apk.cmd` / `publish-apk.mjs` | Publish an APK build for the in-app updater |
| `app/manifest.json`, `app/pc-remote.apk` | Latest published app build served to the phone |
| `config.json` | Port + pairing code (generated, gitignored) |

## Security

The agent is designed for a trusted home LAN: it accepts unencrypted HTTP on port 8787 and grants full control of the PC (apps, keyboard, mouse, power) to anyone who has the pairing code. Do not port-forward it, put it on a public network, or reuse the same code on untrusted networks. Use **New code** in the desktop app (or edit `config.json`) if the code was ever shared.
