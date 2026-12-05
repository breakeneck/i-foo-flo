# FooFlo

Android client for the fooqt remote music setup: the music library lives on
a server, `server/remote_agent.py` scans it locally and streams audio over
HTTP; FooFlo is a thin client — pairing, library mirror (sqflite), drill-down
browser, playback via `just_audio` (Range requests handled by the agent).

## Architecture

```
Android (Flutter)                    music server (ha)
┌────────────────┐   HTTP token   ┌──────────────────────┐
│ pairing screen │ ─────────────► │ remote_agent.py      │
│ sqflite mirror │ ◄─ /scan       │  readdir + tag parse │
│ just_audio     │ ◄─ /progress   │  /file (Range)       │
└────────────────┘ ◄─ /file        └──────────────────────┘
        ▲ probe/register
        │
   desktop FooQt (master token, /pair button)
```

- `server/remote_agent.py` — fork of foobar-qt's agent, v1.4.0. Adds pairing:
  `POST /pair` (master token) → one-time 6-digit code (60 s, 5 attempts);
  `POST /register` (no token) → per-device client token stored in
  `devices.json` (0600). `--pair` CLI flag mints a code via `.pair` state
  file for the running agent. Refuses to start without a master token.
- `lib/src/api_client.dart` — protocol client
- `lib/src/library_db.dart` — local mirror: tracks/dirs + known-fingerprint
  map for incremental rescans, purge of removed roots
- `lib/src/pairing_screen.dart` / `library_screen.dart` — UI

## Pairing flow

1. Desktop FooQt menu → "Pair device" (or on the server:
   `python3 ~/.local/lib/fooqt/remote_agent.py --pair`) → 6-digit code.
2. FooFlo: enter agent URL + code → client token saved in Keystore.
3. Revoke: `GET /devices` + `POST /revoke {"token": ...}` with master token,
   or edit `devices.json`.

## Access paths

- LAN: run the agent with `--bind 0.0.0.0` inside the 192.168.88.x subnet.
- Remote: WireGuard to the LAN, or SSH tunnel (`ssh -L 45601:127.0.0.1:45601 ha`).
- Never expose the port to WAN.

## Build and publish

Run on the build machine (Linux, from a clone of this repo):

```bash
PUBLISH_HOST=<ssh alias of the web server> mobile/tools/publish_apk.sh
```

Optional env: `JAVA_HOME`, `ANDROID_HOME`, `FLUTTER`, `GRADLE_OPTS`,
`PUBLISH_DIR`, `PUBLIC_BASE`, `NOTES` (default: subject of the last commit
touching `mobile/`), `ALLOW_DIRTY=1`. The build number is
`git rev-list --count HEAD`, the version name comes from `pubspec.yaml`.

The script builds a debug APK (signed with the build machine's debug key, so
it installs over the existing app), uploads `foofloo-<code>.apk`, then
`latest.json`, and keeps the 3 newest APKs on the server.

How updates reach the phone: on start FooFlo silently fetches
`<PUBLIC_BASE>/latest.json`; if its `version_code` is higher than the
installed one it offers the update (also available from Settings, "Перевірити
оновлення"). The APK is downloaded, checked against the size and sha256 from
the manifest, and handed to the system installer; on first use Android asks
to allow installs from FooFlo.

## Roadmap

- playlist queue + "stop after current"
- lyrics / lastfm scrobbling (via the thin bridge or direct APIs)
- hotkeys for tablets with keyboards (RawKeyboard)
- desktop FooQt: "Pair device" dialog calling POST /pair