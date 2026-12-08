# FooFlo

Android client for the foobar-swift music setup: the music library lives on
a server; FooFlo talks to it over SSH only (no agent, no pairing code).
Library scanning runs `shared/scan.py` on the server through an exec channel,
audio is read over SFTP, the library mirror is kept in sqflite, playback is
`just_audio` (+ `just_audio_background`).

## Architecture

```
Android (Flutter)                       music server
┌─────────────────────┐   one SSH     ┌─────────────────────┐
│ setup screen (QR)   │  connection   │ sshd + python3      │
│ SshSession          │ ────────────► │ exec: scan.py       │
│ scanner.dart        │ ◄─ JSON lines │ sftp: audio files   │
│ sqflite mirror      │ ◄─ SFTP reads └─────────────────────┘
│ SftpAudioSource     │
└─────────────────────┘
```

- `lib/src/transport/` - `SshSession` (connect, keepalive, reconnect, exec,
  SFTP), `SftpAudioSource` (just_audio `StreamAudioSource`, range = offset
  read), setup QR parsing, key helpers
- `lib/src/scanner.dart` - runs `assets/scan.py` (a copy of `shared/scan.py`,
  checked by a test) and parses its JSON lines
- `lib/src/library_db.dart` - local mirror `tracks(path, title, artist,
  album, folder, duration, lyrics)`; a full successful scan replaces it in
  one transaction, an empty or failed scan changes nothing; tree folders are
  derived from track paths
- `lib/src/setup_screen.dart` / `setup_flow.dart` / `connection_screen.dart` -
  first-run QR screen, QR camera page, manual SSH setup
- `lib/src/library_screen.dart` - UI

When `shared/scan.py` changes, copy it: `cp shared/scan.py mobile/assets/scan.py`.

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

See `docs/ANDROID_PLAN.md` (audio_service handler, FM statistics, lyrics, ...).
