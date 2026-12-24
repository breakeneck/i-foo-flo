// Fake parts for the demo and the widget tests: no network, no plugins.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:foofloo/src/app.dart';
import 'package:foofloo/src/core/settings.dart';
import 'package:foofloo/src/core/track.dart';
import 'package:foofloo/src/fm/fm_cache.dart';
import 'package:foofloo/src/fm/fm_client.dart';
import 'package:foofloo/src/ha/cast_server.dart';
import 'package:foofloo/src/ha/ha_client.dart';
import 'package:foofloo/src/library/library.dart';
import 'package:foofloo/src/library/library_db.dart';
import 'package:foofloo/src/lyrics/lyrics_cache.dart';
import 'package:foofloo/src/lyrics/lyrics_controller.dart';
import 'package:foofloo/src/lyrics/lyrics_fetch.dart';
import 'package:foofloo/src/lyrics/notes.dart';
import 'package:foofloo/src/playback/audio_output.dart';
import 'package:foofloo/src/playback/player_controller.dart';
import 'package:foofloo/src/transport/ssh_session.dart';
import 'package:shared_preferences/shared_preferences.dart';

const demoRoot = '/music';

class MemSecrets implements SecretStore {
  final map = <String, String>{};
  @override
  Future<String?> read(String key) async => map[key];
  @override
  Future<void> write(String key, String value) async => map[key] = value;
  @override
  Future<void> delete(String key) async => map.remove(key);
}

class MemSshStore implements SshConfigStore {
  SshConfig config = const SshConfig();
  @override
  Future<SshConfig> load() async => config;
  @override
  Future<void> save(SshConfig c) async => config = c;
  @override
  Future<String?> pinned(String host, int port) async => null;
  @override
  Future<void> pin(String host, int port, String fingerprint) async {}
  @override
  Future<void> forgetPin(String host, int port) async {}
  @override
  Future<void> saveFm(String? server, String? token) async {}
}

class MemLibraryDb extends LibraryDb {
  List<Track> tracks;
  MemLibraryDb(this.tracks);
  @override
  Future<void> open({String? path}) async {}
  @override
  Future<void> close() async {}
  @override
  Future<List<Track>> loadAll() async => tracks;
  @override
  Future<bool> replaceAll(List<Track> t) async => t.isNotEmpty;
  @override
  Future<bool> mergeFolder(String folder, List<Track> fresh) async => fresh.isNotEmpty;
  @override
  Future<void> clear() async => tracks = [];
  @override
  Future<int> trackCount() async => tracks.length;
}

class MemFmCache implements FmCache {
  final stats = <String, FmStats>{};
  final pending = <PendingItem>[];
  @override
  Future<void> close() async {}
  @override
  Future<FmStats?> get(String artist, String title) async =>
      stats[FmCache.key(artist, title)];
  @override
  Future<int?> peek(String artist, String title) async =>
      stats[FmCache.key(artist, title)]?.playcount;
  @override
  Future<Map<String, FmStats>> all() async => Map.of(stats);
  @override
  Future<void> set(String artist, String title, {int? playcount, bool? loved}) async {
    final k = FmCache.key(artist, title);
    final o = stats[k];
    stats[k] = FmStats(playcount ?? o?.playcount, loved ?? o?.loved ?? false);
  }

  @override
  Future<void> mergeFromServer(List<FmStatRow> rows,
          {Set<String> keepLoved = const {}}) async {}
  @override
  Future<void> enqueue(String kind, Map<String, Object?> payload) async =>
      pending.add(PendingItem(pending.length + 1, kind, payload));
  @override
  Future<List<PendingItem>> pendingItems() async => List.of(pending);
  @override
  Future<PendingItem?> firstPending() async => pending.isEmpty ? null : pending.first;
  @override
  Future<void> removePending(int id) async => pending.removeWhere((p) => p.id == id);
  @override
  Future<int> pendingCount() async => pending.length;
}

class MemLyricsCache extends LyricsCache {
  @override
  Future<void> open({String? path}) async {}
  @override
  Future<void> close() async {}
  @override
  Future<CachedLyrics?> get(String artist, String title) async => null;
  @override
  Future<void> put(String artist, String title,
      {String synced = '', String plain = '', String source = ''}) async {}
  @override
  Future<Map<String, String>?> getNotes(String artist, String title) async => null;
  @override
  Future<void> putNotes(String artist, String title, Map<String, String> notes) async {}
}

class NoFetcher extends LyricsFetcher {
  @override
  Future<LyricsResult?> fetch(
          {required String artist,
          required String title,
          String album = '',
          int duration = 0}) async =>
      null;
}

class NoCast implements CastUrls {
  @override
  Future<Uri> urlFor(Track track) async => throw StateError('demo');
  @override
  void invalidate() {}
}

/// An output that plays nothing but keeps honest time.
class FakeOutput implements AudioOutput {
  @override
  final String id;
  @override
  final String name;
  @override
  final bool isRemote;
  final _state = ValueNotifier(OutputState(
      phase: OutputPhase.idle, position: Duration.zero, at: DateTime.now()));
  final _volume = ValueNotifier<double?>(null);
  final _ended = StreamController<void>.broadcast();
  Track? loaded;

  FakeOutput(this.id, this.name, {this.isRemote = false, double? volume}) {
    _volume.value = volume;
  }

  void _set(OutputPhase p, Duration pos) => _state.value = OutputState(
      phase: p, position: pos, at: DateTime.now(),
      duration: loaded == null ? null : Duration(seconds: loaded!.duration));

  @override
  ValueListenable<OutputState> get state => _state;
  @override
  ValueListenable<double?> get volume => _volume;
  @override
  Stream<void> get ended => _ended.stream;
  @override
  Track? adopt(Track? Function(String path) find) => null;
  @override
  Future<void> load(Track track,
      {Duration start = Duration.zero, bool autoplay = true}) async {
    loaded = track;
    _set(autoplay ? OutputPhase.playing : OutputPhase.paused, start);
  }

  @override
  Future<void> play() async => _set(OutputPhase.playing, _state.value.positionNow());
  @override
  Future<void> pause() async => _set(OutputPhase.paused, _state.value.positionNow());
  @override
  Future<void> stop() async => _set(OutputPhase.idle, Duration.zero);
  @override
  Future<void> seek(Duration position) async => _set(_state.value.phase, position);
  @override
  Future<void> setVolume(double value) async => _volume.value = value;
  @override
  Future<void> dispose() async {
    await _ended.close();
  }
}

String _lrc(List<String> lines, {int step = 6}) => [
      for (var i = 0; i < lines.length; i++)
        '[${(i * step) ~/ 60}:${((i * step) % 60).toString().padLeft(2, '0')}.00] ${lines[i]}'
    ].join('\n');

const _lyricLines = [
  'Тихо спить вечірнє місто',
  'Місяць сходить над мостом',
  'Я іду дорогою додому',
  'Де чекає мене тепло',
  'And the night is long and bright',
  'Лунає пісня над ріками',
  'Серце б’ється в унісон',
  'Не зупиняйся, іди вперед',
  'Кожен крок — як новий початок',
  'Світло на горизонті',
  'Ми знову разом, як колись',
  'Тиша — і знову ніч',
];

List<Track> demoTracks() {
  final out = <Track>[];
  void album(String dir, String artist, String album, List<String> titles,
      {String ext = 'mp3', bool lyrics = false}) {
    for (var i = 0; i < titles.length; i++) {
      final n = (i + 1).toString().padLeft(2, '0');
      out.add(Track(
        path: '$demoRoot/$dir/$n - ${titles[i]}.$ext',
        title: titles[i],
        artist: artist,
        album: album,
        folder: album,
        duration: 150 + (out.length * 37) % 200,
        lyrics: lyrics && i == 0 ? _lrc(_lyricLines) : null,
      ));
    }
  }

  album('Рок/Кіно/Група крові', 'Кіно', 'Група крові',
      ['Группа крови', 'Закрой за мной дверь', 'Пачка сигарет', 'Звезда по имени Солнце', 'Спокойная ночь'],
      lyrics: true);
  album('Рок/Океан Ельзи/Вночі', 'Океан Ельзи', 'Вночі',
      ['Відпусти', 'Ти — це все', 'Обійми', 'Не йди', 'Без тебе'], ext: 'flac');
  album('Pop/ABBA/Gold: Greatest Hits', 'ABBA', 'Gold: Greatest Hits',
      ['Dancing Queen', 'Mamma Mia', 'Take a Chance on Me', 'Waterloo', 'Fernando', 'SOS', 'Chiquitita', 'Super Trouper']);
  album('Pop/Queen/Greatest Hits II', 'Queen', 'Greatest Hits II',
      ['A Kind of Magic', 'Under Pressure', 'Radio Ga Ga', 'I Want It All', 'Breakthru', 'The Invisible Man'],
      ext: 'flac');
  album('Classic/Бетховен/Симфонії/№5 до мінор, op. 67', 'Людвіг ван Бетховен',
      'Симфонія №5',
      ['Allegro con brio', 'Andante con moto', 'Scherzo. Allegro', 'Allegro — Presto']);
  album(
      'World/An Extremely Long Artist Name Collective feat. Another Very Long Guest Name/The Complete Collected Studio Sessions (Remastered Deluxe Edition 2024)',
      'An Extremely Long Artist Name Collective feat. Another Very Long Guest Name',
      'The Complete Collected Studio Sessions (Remastered Deluxe Edition 2024)',
      [
        'A Song With An Unreasonably Long Title That Goes On And On Without Any Sign Of Ending',
        'Коротка',
        'Пісня з дуже довгою назвою українською мовою, яка не вміщається в один рядок',
      ],
      lyrics: true);
  album('Фолк/Гуляйполе', 'Гайдамаки', 'Гуляйполе',
      ['Гуляйполе', 'Весна', 'Як на війні', 'Ой на горі', 'Мамо', 'Колискова', 'Тарас', 'Дзвони']);
  album('Jazz/Miles Davis/Kind of Blue', 'Miles Davis', 'Kind of Blue',
      ['So What', 'Freddie Freeloader', 'Blue in Green', 'All Blues', 'Flamenco Sketches'],
      ext: 'flac');
  album('Jazz/Ella Fitzgerald', 'Ella Fitzgerald', 'Ella Sings',
      ['Summertime', 'Cheek to Cheek', 'Dream a Little Dream', 'Misty', 'Come Rain or Come Shine', 'Night and Day']);
  album('Різне', 'Різні виконавці', 'Збірка', ['Трек без номера', 'Another One', 'Ще один']);
  return out;
}

/// Everything fake, from settings to the player. [speakers] are Home
/// Assistant-like outputs next to the phone.
Future<App> buildDemoApp({
  Map<String, Object> prefs = const {},
  bool withLyricsNotes = true,
  SshSession? ssh,
}) async {
  // ignore: invalid_use_of_visible_for_testing_member
  SharedPreferences.setMockInitialValues(prefs);
  final settings = await AppSettings.load(secrets: MemSecrets());
  final tracks = demoTracks();
  final cache = MemFmCache();
  for (var i = 0; i < tracks.length; i += 3) {
    final t = tracks[i];
    await cache.set(t.artist, t.title, playcount: 1 + i % 9, loved: i % 4 == 0);
  }
  final library = Library(MemLibraryDb(tracks), cache, settings,
      scan: (folder, progress) async => tracks, root: () => demoRoot);
  await library.open();
  final fm = FmClient(settings, cache);
  final speakers = [
    FakeOutput('media_player.spalnia', 'Спальня', isRemote: true, volume: 0.35),
    FakeOutput('media_player.kitchen', 'Кухня · Google Home Mini', isRemote: true, volume: 0.6),
  ];
  final player = PlayerController(
    settings: settings,
    library: library,
    fm: fm,
    phone: FakeOutput('phone', 'Телефон'),
    haOutputs: ValueNotifier<List<AudioOutput>>(speakers),
  );
  final lc = MemLyricsCache();
  final lyrics = LyricsController(
    player,
    () => player.current,
    cache: lc,
    notes: NotesService(lc,
        run: (cmd) async => withLyricsNotes ? _notesJson : '{}',
        loadScript: () async => ''),
    fetcher: NoFetcher(),
    knownDuration: () => player.duration?.inSeconds ?? 0,
  );
  return App(
    settings: settings,
    library: library,
    fm: fm,
    fmCache: cache,
    player: player,
    lyrics: lyrics,
    ha: HaClient(),
    cast: NoCast(),
    ssh: ssh ?? SshSession(store: MemSshStore()),
  );
}

final _notesJson = jsonEncode({
  kInterpretation: 'Пісня про дорогу додому вночі: самотність, тепло і надія.',
  kTranslation: _lrc([
    'Quietly sleeps the evening city',
    'The moon rises over the bridge',
    'I walk the road home',
    'Where warmth is waiting for me',
    'І ніч довга і світла',
    'The song sounds above the rivers',
    'The heart beats in unison',
    "Don't stop, keep going",
    'Every step is a new beginning',
    'Light on the horizon',
    'We are together again, like before',
    'Silence, and night again',
  ]),
  kWords: 'місто | city\nдорога | road\nтепло | warmth',
});
