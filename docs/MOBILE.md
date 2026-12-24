# FooFlo mobile: design (rewrite of 2026-12-24)

Flutter app in `mobile/`, Android now. The iPhone project in `mobile/ios/` compiles, but the app does not run there yet
(it crashed at start in the simulator on 2026-12-24, not looked into). It does what FooFlo Desktop (`Sources/`) does,
with a phone layout, and can play on any Home Assistant `media_player` (Google Home Mini and others).
The desktop code is the reference for behaviour: when in doubt, do what it does.
`docs/ANDROID_PLAN.md` is history; where it differs, this file wins.

## Decisions

1. **Transport:** SSH only (`lib/src/transport/`, kept from the previous version). The phone key is
   `restrict`ed: exec and SFTP work, port forwarding does not.
2. **Playing on a speaker goes through Home Assistant**, not the Cast SDK: any speaker HA knows works,
   on Android and iPhone alike, at home and away.
3. **The speaker fetches audio from the music server, not from the phone.** The phone starts
   `shared/cast_server.py` on the server over SSH (same way as `scan.py`), gets a LAN base URL and a
   secret, and signs a URL per track. The phone may sleep or lose Wi-Fi without cutting the sound.
4. **HA is used over its WebSocket API** (`/api/websocket`, long-lived token), with
   `subscribe_entities`: volume, state and position are pushed, never polled.
5. **One player controller, exchangeable outputs.** Queue, shuffle, stop modes, scrobbling, lyrics sync
   and the lock screen live above `AudioOutput` and work the same on every output.
6. **`audio_service` with our own handler**; its remote playback info makes the phone's volume buttons
   control the speaker while casting (Android; iOS has no such API, the slider is there).
7. **AI notes are read-only on the phone.** They live in `notes.db` (SQLite) on the music server,
   written by the desktop over SSH with `shared/notes.py`, never into music files and not into the FM
   server; old notes still in file tags are read too (the database wins). Generation needs the `claude` CLI, which only the Mac has.
8. State: plain `ChangeNotifier`/`ValueNotifier`, no state package. UI text is Ukrainian, code and
   comments English. No public IPs, SSH ports or tokens in the repo.

## Layout

Portrait: three pages side by side, **folders | playlist | lyrics**; the app opens on the playlist and
the other two are out of sight until swiped or tapped in. The **player bar sits below the pages and
never moves**, so play controls are reachable from everywhere. Ways back to the playlist: swipe, the
always visible three-icon switcher, the system back button/gesture, choosing a folder.
In portrait the lyrics page splits **vertically** (lyrics above, AI panel below, draggable divider);
in landscape side by side. Landscape phone: playlist and lyrics next to each other, folders slide over;
width >= 1000: all three panes, like the desktop.

## Modules (`mobile/lib/src/`) and their public API

Files `core/track.dart` and `playback/audio_output.dart` are the fixed contracts. Singletons are created
in `app.dart` (`class App`) and passed by constructor; no module reaches for another one's internals.

- `core/settings.dart` `AppSettings extends ChangeNotifier`: `static Future<AppSettings> load()`; typed
  getters/setters over shared_preferences, saved on set, notifying. Fields: `themeMode, compact, shuffle,
  stopAfter (StopAfter.off/once/always), sortKey (String?), sortAsc, showGroups, folderFilter (String?),
  search, expandedFolders (Set<String>), lastTrackPath, lastPositionMs, queuePaths (List<String>), aiMode
  (String), aiSplit (double), outputId, haUrl, fmServer, fmEnabled`.
  Secrets (flutter_secure_storage): `haToken, fmToken, geniusToken`, loaded at start, `setHaToken()` etc.
  Existing keys stay valid: `theme` (ThemeMode name), `compact`, `fm_server`, secure `fm_token`.
- `core/text.dart`: `cleanQueryTitle` (1:1 with Sources/FmServer.swift, tested with
  `shared/query_title_vectors.json`), `formatDuration(Duration)`, `naturalCompare(a, b)` (case-insensitive,
  digits by value, so 2 < 10).
- `library/library.dart` `Library extends ChangeNotifier`: `Library(LibraryDb, FmCache, AppSettings)`;
  `Future<void> open()` (snapshot from the DB), `Future<void> rescan([String? folder])`, `scanning`,
  `status` (text), `all`, `visible` (List<Track>: folder filter + search + sort, desktop rules from
  PlaylistTable.swift), `rows` (List<LibraryRow>: `HeaderRow(title, dir)` / `TrackRow(track, index into
  visible)`), `folderFilter`, `search`, `setSort`, `byPath(String)`, `folders(String parent)` (sub-folders
  with tracks, natural order), `folderSearch`, `applyStats(path, playcount, loved)`, `reloadStats()`.
  Filtering happens in memory (~3000 tracks).
- `fm/fm_cache.dart`, `fm/fm_client.dart`: ports of FmCache.swift / FmServer.swift (offline queue, FIFO,
  same error rules). No `/api/import`. `FmClient extends ChangeNotifier`: `status, pendingCount, nowPlaying(),
  scrobble(), setLoved(), info(track), sync()` (flush, then stats when the queue is empty; also on app
  resume, at most every 10 min), `check()`, `artistPage/albumPage/trackPage` URIs, `onStatsPulled`.
- `ha/ha_client.dart` `HaClient`: `configure(url, token)`, `status` (ValueListenable: off, connecting,
  online, authFailed, unreachable(+text)), `mediaPlayers` (ValueListenable<Map<String, HaEntity>>, live),
  `callService(domain, service, {entityId, data})` (awaits the result, throws `HaException`), `check(url,
  token)` for the settings page. Reconnects with backoff, pings, reacts to resume.
- `ha/cast_server.dart` `CastServer`: `Future<Uri> urlFor(Track)`: starts/reuses the server script over
  SSH, caches base URL + secret, signs. `invalidate()` when a load fails.
- `playback/phone_output.dart` (just_audio + `transport/sftp_audio_source.dart`),
  `playback/ha_output.dart`, both `AudioOutput`.
- `playback/player_controller.dart` `PlayerController extends ChangeNotifier`: `current` (Track?),
  `state` (ValueListenable<OutputState> of the active output), `output`, `outputs` (List<AudioOutput>:
  phone + every HA media player, live), `selectOutput(id)` (carries track, position and play state over),
  `volume`/`setVolume`, `playTrack(Track)`, `toggle()`, `next()`, `previous()`, `random()`, `seek()`,
  `shuffle`, `stopAfter`, `queue` (List<Track>), `enqueue`, `playNext`, `removeFromQueue(i)`, `moveInQueue`,
  `clearQueue`, `playQueued(i)`, `toggleLove([Track])`, `restore()`, `error` (last message).
  Rules 1:1 with Playback.swift/Queue.swift. Persists through AppSettings.
- `playback/audio_handler.dart`: `audio_service` handler over PlayerController (lock screen, headset,
  interruptions/becoming noisy through audio_session: phone output only).
- `lyrics/lrc.dart, lyrics_fetch.dart, lyrics_cache.dart, notes.dart, lyrics_controller.dart`:
  `LyricsController extends ChangeNotifier`: follows `PlayerController.current`; `lyrics` (synced lines or
  plain, source), `loading`, `searchFor(artist, title)`, `activeLine(Duration)`, `notes`
  (interpretation, translation lines + notes, chat, words), `wordTranslation(word)`.
- `ui/`: `home_shell.dart` (pages/panes), `folders_pane.dart`, `playlist_pane.dart`, `lyrics_pane.dart`,
  `player_bar.dart`, `queue_sheet.dart`, `output_sheet.dart`, `info_page.dart` (WebView of the FM server),
  `settings_screen.dart`, and the kept setup/connection screens.

## Casting details

- `shared/cast_server.py` (stdlib only; `mobile/assets/` holds a copy, a test compares them). Started as
  `python3 - <root> <<heredoc`. Prints one JSON line `{"base","secret","version"}` and leaves a detached
  daemon behind; a running daemon of the same version and root is reused (state file in `~/.cache`,
  mode 0600). Exits by itself after 12 h without requests. Port: first free of 45700-45719.
- URL: `<base>/<sig>/<exp>/<base64url(path)>.<ext>`, `sig` = hex HMAC-SHA256(secret, `exp + "\n" + path`),
  valid 24 h. Only regular audio files whose real path is under the real root. GET + HEAD, Range/206/416,
  correct Content-Type. Nothing else is served; no directory listing, no path in error messages.
- HA: `media_player.play_media` with `media_content_type: music`, `extra: {title, metadata:{metadataType:3,
  title, artist, albumName}, current_time?}`. If the speaker started from 0 although a start position was
  asked for, seek once it plays.
- End of track = our URL was playing, the entity went to idle/off/standby, and the position was within 5 s
  of the duration (or the duration is unknown). Any other stop, or a foreign media_content_id, is an
  external stop/takeover: state paused with a message, no auto-advance.
- Volume: while dragging send at most one `volume_set` per 150 ms plus the final value; ignore incoming
  volume for 1 s after a local change, so the slider does not jump back. Remote changes (voice, the
  speaker's own buttons) move the slider at once.

## Спільні налаштування Мака й телефона

Адреса Home Assistant, токен Home Assistant, сервер і токен статистики та токен Genius
зберігаються на сервері з музикою у `~/.config/fooflo/settings.json` (каталог 0700, файл 0600;
шлях можна змінити змінною `FOOFLO_SETTINGS`). Збережене на одному пристрої з'являється на іншому.

- Синхронізує `shared/settings.py` (копія в `mobile/assets/`): `python3 - --sync`, запит іде через
  stdin як `FBS_PAYLOAD = "<base64 JSON>"` (токени не потрапляють у командний рядок). Для кожного ключа
  `{v, t}`; виграє більший `t`, при рівності лишається серверне. Порожнє значення з `t>0` означає
  свідоме очищення і теж поширюється; `t=0` — "час невідомий" (значення з QR і старі значення).
- Клієнт ставить `t = зараз` лише коли користувач сам змінив значення в налаштуваннях. Значення з
  синхронізації застосовується тихо (без нового `t`, без зворотної відправки) і одразу переналаштовує
  Home Assistant і статистику; відкриті поля оновлюються, якщо їх не редагують.
- Синхронізація: після появи SSH, при поверненні в застосунок (не частіше разу на хвилину), при
  відкритті налаштувань або вибору виходу (не частіше разу на 10 с), через ~1 с після зміни.
  Помилка нічого не ламає: локальні значення лишаються, у журнал значення не потрапляють.
- «Від'єднати» стирає значення й їхні `t` на телефоні і ніколи не поширює це стирання.

Кілька пристроїв, одна колонка: кожне встановлення має випадковий id (8 hex), URL треку має
`?by=<id>` (`cast_server.py` ігнорує query). Після перезапуску застосунок підхоплює трек, що
грає, лише зі своїм `by`; чужий URL (або наш, але не завантажений цим застосунком) вважається
перехопленням колонки: відтворення на паузі з повідомленням, тож два пристрої не перемикають
треки одночасно.
