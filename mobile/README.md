# FooFlo

Phone client for the foobar-swift music setup (Flutter; Android is the
published build, `ios/` exists but is not finished). The music library lives
on a server and FooFlo reaches it over SSH only. It plays on the phone or on
any speaker of Home Assistant.

Design, module contracts and the reasons behind them: `docs/MOBILE.md`.

## Architecture

```
phone                                  music server
┌──────────────────────┐   one SSH   ┌──────────────────────────────┐
│ ui/                  │ connection  │ exec: scan.py, notes.py      │
│ PlayerController     │ ──────────► │ sftp: audio files            │
│  ├ PhoneOutput       │             │ exec: cast_server.py ──┐     │
│  └ HaOutput          │             └────────────────────────┼─────┘
└──────────┬───────────┘                    signed LAN URLs   │
           │ WebSocket   ┌────────────────┐  play_media   ┌───▼─────┐
           └───────────► │ Home Assistant │ ────────────► │ speaker │
                         └────────────────┘               └─────────┘
```

`lib/src/`:

- `transport/` - `SshSession`, SFTP audio source with read-ahead, setup QR
- `library/` - scan, local sqflite mirror, folders, search, sorting
- `playback/` - `PlayerController` (order, queue, stop modes, scrobbling)
  above exchangeable `AudioOutput`s; lock-screen handler
- `ha/` - Home Assistant WebSocket client, launcher of the cast server
- `lyrics/` - synced lyrics, translation and other AI notes (read-only; from `notes.db` on the music server via `notes.py`, plus old file tags)
- `fm/` - statistics server client with an offline queue
- `ui/` - three panes (folders, playlist, lyrics) and the player bar

The scripts in `assets/` are copies of `shared/`; tests check that they are
identical. After a change: `cp shared/{scan,notes,cast_server}.py mobile/assets/`.

## Tests and demo

```bash
flutter analyze && flutter test
flutter run -t tool/demo_main.dart   # the interface with fake data
HA_URL=... HA_TOKEN_FILE=... flutter test test/ha_live_test.dart
```

The last one drives real media players: use a throwaway Home Assistant.

## Speakers through Home Assistant

Settings -> Home Assistant: address and a long-lived access token (profile ->
Security), preferably of a separate non-admin user. The token is kept in the
phone's secure storage. The speaker fetches the file from the music server
itself, so both must be on the same LAN (TCP 45700-45719 on the server).

## Setup flow

1. Mac: foobar -> Settings -> Library -> "Підключити телефон" shows a QR
   (host, port, user, library root, a fresh restricted SSH key, FM server).
2. FooFlo, first start: "Сканувати QR-код", point the camera at it. The
   config is saved, the app opens the library and scans it.
3. Settings has "Сканувати QR знову" and "Від'єднати" (back to the first-run
   screen). "Ввести вручну" on the first screen opens the manual SSH form.

Access is the server's SSH port, at home or away; no VPN, no extra service.

## Build and publish

Run on the build machine (Linux, from a clone of this repo):

```bash
PUBLISH_HOST=<ssh alias of the web server> mobile/tools/publish_apk.sh
```

Optional env: `JAVA_HOME`, `ANDROID_HOME`, `FLUTTER`, `GRADLE_OPTS`,
`PUBLISH_DIR`, `PUBLIC_BASE`, `NOTES` (default: subject of the last commit
touching `mobile/`), `ALLOW_DIRTY=1`. The build number is
`git rev-list --count HEAD`, the version name comes from `pubspec.yaml`.

The script builds a release APK (signed with the build machine's debug key,
so it installs over the existing app), uploads `foofloo-<code>.apk`, then
`latest.json`, and keeps the 3 newest APKs on the server.

How updates reach the phone: on start FooFlo silently fetches
`<PUBLIC_BASE>/latest.json`; if its `version_code` is higher than the
installed one it offers the update (also available from Settings, "Перевірити
оновлення"). The APK is downloaded, checked against the size and sha256 from
the manifest, and handed to the system installer; on first use Android asks
to allow installs from FooFlo.
