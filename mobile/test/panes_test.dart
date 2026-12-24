import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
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
import 'package:foofloo/src/ui/folders_pane.dart';
import 'package:foofloo/src/ui/lyrics_pane.dart';
import 'package:foofloo/src/ui/playlist_pane.dart';
import 'package:http/testing.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _NoSecrets implements SecretStore {
  @override
  Future<String?> read(String key) async => null;
  @override
  Future<void> write(String key, String value) async {}
  @override
  Future<void> delete(String key) async {}
}

/// An output that only records what it was asked to do.
class FakeOutput implements AudioOutput {
  final loaded = <Track>[];
  Duration? sought;
  final st = ValueNotifier(OutputState(
      phase: OutputPhase.idle, position: Duration.zero, at: DateTime.now()));
  final vol = ValueNotifier<double?>(null);

  void setPos(Duration p, {OutputPhase phase = OutputPhase.paused}) =>
      st.value = OutputState(phase: phase, position: p, at: DateTime.now());

  @override
  Track? adopt(Track? Function(String path) find) => null;
  @override
  String get id => 'phone';
  @override
  String get name => 'Телефон';
  @override
  bool get isRemote => false;
  @override
  ValueListenable<OutputState> get state => st;
  @override
  ValueListenable<double?> get volume => vol;
  @override
  Stream<void> get ended => const Stream.empty();
  @override
  Future<void> load(Track track, {Duration start = Duration.zero, bool autoplay = true}) async {
    loaded.add(track);
    setPos(start);
  }

  @override
  Future<void> play() async {}
  @override
  Future<void> pause() async {}
  @override
  Future<void> stop() async {}
  @override
  Future<void> seek(Duration position) async {
    sought = position;
    setPos(position);
  }

  @override
  Future<void> setVolume(double value) async {}
  @override
  Future<void> dispose() async {}
}

/// No database: lyrics and notes come from memory.
class MemLyricsCache extends LyricsCache {
  @override
  Future<CachedLyrics?> get(String artist, String title) async => null;
  @override
  Future<void> put(String artist, String title,
      {String synced = "", String plain = "", String source = ""}) async {}
  @override
  Future<Map<String, String>?> getNotes(String artist, String title) async => null;
  @override
  Future<void> putNotes(String artist, String title, Map<String, String> notes) async {}
}

const _lrc = '[00:01.00] Hello world\n[00:05.00] Second line\n[00:10.00] Third line';
const _notesJson = '{"INTERPRETATION":"Про **щось** важливе",'
    '"TRANSLATION":"[00:01.00] Привіт світе\\n[00:05.00] Другий рядок\\n[00:10.00] Третій рядок\\n---\\nПримітка",'
    '"WORD_TRANSLATIONS":"hello | привіт"}';

Track tr(String p, String title, String artist, {String? lyrics}) =>
    Track(path: p, title: title, artist: artist, album: 'Album', duration: 200, lyrics: lyrics);

void main() {
  late FakeOutput out;
  late AppSettings settings;
  late LibraryDb db;
  late FmCache cache;
  late Library lib;
  late App app;
  late Track first;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    SharedPreferences.setMockInitialValues({});
    settings = await AppSettings.load(secrets: _NoSecrets());
    db = LibraryDb();
    await db.open(path: inMemoryDatabasePath);
    cache = await FmCache.open(path: inMemoryDatabasePath);
    first = tr('/m/Artist/Album/01 - Alfa.mp3', 'Alfa', 'Artist', lyrics: _lrc);
    lib = Library(db, cache, settings, root: () => '/m', scan: (f, p) async => [
          first,
          tr('/m/Artist/Album/02 - Bravo.mp3', 'Bravo', 'Artist'),
          tr('/m/Other/CD 1/01 - Charlie.mp3', 'Charlie', 'Other'),
        ]);
    await lib.rescan();
    out = FakeOutput();
    final fm = FmClient(settings, cache, client: MockClient((_) async => http.Response('{}', 404)));
    final player = PlayerController(
        settings: settings,
        library: lib,
        fm: fm,
        phone: out,
        haOutputs: ValueNotifier<List<AudioOutput>>(const []));
    final lyricsCache = MemLyricsCache();
    final lyrics = LyricsController(player, () => player.current,
        cache: lyricsCache,
        notes: NotesService(lyricsCache, run: (_) async => _notesJson, loadScript: () async => '#'),
        fetcher: LyricsFetcher(client: MockClient((_) async => http.Response('{}', 404))));
    app = App(
        settings: settings,
        library: lib,
        fm: fm,
        fmCache: cache,
        player: player,
        lyrics: lyrics,
        ha: HaClient(),
        cast: CastServer());
  });

  setUp(() {
    lib.search = '';
    lib.folderFilter = null;
    lib.folderSearch = '';
    settings.aiMode = '';
    settings.expandedFolders = {};
    out.loaded.clear();
    out.sought = null;
    app.player.clearQueue();
  });

  Future<void> show(WidgetTester t, Widget w,
      {Size size = const Size(400, 800), double textScale = 1.0}) async {
    t.view.physicalSize = size;
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    // HomeShell owns this flag; the pane alone does not set it
    if (w is LyricsPane) app.lyrics.active = true;
    await t.pumpWidget(MaterialApp(
      builder: (c, child) => MediaQuery(
          data: MediaQuery.of(c).copyWith(textScaler: TextScaler.linear(textScale)), child: child!),
      home: Scaffold(body: w),
    ));
    await t.pump();
  }

  group('playlist', () {
    testWidgets('rows and group headers', (t) async {
      await show(t, PlaylistPane(app: app));
      expect(find.text('Artist  ›  Album'), findsOneWidget);
      expect(find.text('Other  ›  CD 1'), findsOneWidget);
      expect(find.text('Alfa'), findsOneWidget);
      expect(find.text('Charlie'), findsOneWidget);
      expect(find.text('3:20'), findsWidgets);
    });

    testWidgets('search narrows the list and clear brings it back', (t) async {
      await show(t, PlaylistPane(app: app));
      await t.enterText(find.byType(TextField), 'bravo');
      await t.pump();
      expect(find.text('Bravo'), findsOneWidget);
      expect(find.text('Alfa'), findsNothing);
      await t.tap(find.byTooltip('Очистити'));
      await t.pump();
      expect(lib.search, '');
      expect(find.text('Alfa'), findsOneWidget);
    });

    testWidgets('folder chip removes the filter', (t) async {
      lib.folderFilter = '/m/Other/CD 1';
      await show(t, PlaylistPane(app: app));
      expect(find.text('Alfa'), findsNothing);
      expect(find.text('Other  ›  CD 1'), findsWidgets);
      await t.tap(find.byTooltip('Прибрати фільтр папки'));
      await t.pump();
      expect(lib.folderFilter, isNull);
      expect(find.text('Alfa'), findsOneWidget);
    });

    testWidgets('tap plays, menu actions reach the player', (t) async {
      await show(t, PlaylistPane(app: app));
      await t.tap(find.text('Bravo'));
      await t.pump();
      expect(out.loaded.last.title, 'Bravo');

      Future<void> menu(String item) async {
        await t.longPress(find.text('Charlie'));
        await t.pumpAndSettle();
        await t.tap(find.text(item));
        await t.pumpAndSettle();
      }

      await menu('Додати в чергу');
      expect(app.player.queue.map((e) => e.title), ['Charlie']);
      await menu('Грати наступним');
      expect(app.player.queue.first.title, 'Charlie');
      await menu('Грати');
      expect(out.loaded.last.title, 'Charlie');
      await menu('Показати папку');
      expect(lib.folderFilter, '/m/Other/CD 1');
    });

    testWidgets('menu hides FM items while FM is off, shows properties', (t) async {
      await show(t, PlaylistPane(app: app));
      await t.longPress(find.text('Alfa'));
      await t.pumpAndSettle();
      expect(find.text('Виконавець — інформація'), findsNothing);
      await t.tap(find.text('Властивості'));
      await t.pumpAndSettle();
      expect(find.text('/m/Artist/Album/01 - Alfa.mp3'), findsOneWidget);
    });

    testWidgets('no overflow at 320 px and text scale 1.3', (t) async {
      await show(t, PlaylistPane(app: app), size: const Size(320, 640), textScale: 1.3);
      expect(t.takeException(), isNull);
      settings.compact = true;
      await t.pump();
      expect(t.takeException(), isNull);
      settings.compact = false;
    });
  });

  group('folders', () {
    testWidgets('tree expands and a choice filters', (t) async {
      var chosen = 0;
      await show(t, FoldersPane(app: app, onFolderChosen: () => chosen++));
      expect(find.text('Artist'), findsOneWidget);
      expect(find.text('Album'), findsNothing);
      await t.tap(find.byTooltip('Розгорнути').first);
      await t.pump();
      expect(find.text('Album'), findsOneWidget);
      await t.tap(find.text('Album'));
      await t.pump();
      expect(lib.folderFilter, '/m/Artist/Album');
      expect(chosen, 1);
      await t.tap(find.text('Уся бібліотека'));
      await t.pump();
      expect(lib.folderFilter, isNull);
      expect(chosen, 2);
    });

    testWidgets('filter field narrows the tree; 320 px does not overflow', (t) async {
      await show(t, FoldersPane(app: app, onFolderChosen: () {}),
          size: const Size(320, 640), textScale: 1.3);
      await t.enterText(find.byType(TextField), 'cd 1');
      await t.pump();
      expect(find.text('Other'), findsOneWidget);
      expect(find.text('Artist'), findsNothing);
      expect(t.takeException(), isNull);
    });
  });

  group('lyrics', () {
    Future<void> playFirst(WidgetTester t) async {
      await app.player.playTrack(first);
      await t.pump();
    }

    FontWeight? weight(WidgetTester t, String s) => t.widget<Text>(find.text(s)).style!.fontWeight;

    testWidgets('active line follows the position', (t) async {
      await playFirst(t);
      await show(t, LyricsPane(app: app));
      await t.pump(const Duration(milliseconds: 50));
      out.setPos(const Duration(seconds: 2));
      await t.pumpAndSettle();
      expect(weight(t, 'Hello world'), FontWeight.w700);
      expect(weight(t, 'Second line'), FontWeight.w400);
      out.setPos(const Duration(seconds: 6));
      await t.pumpAndSettle();
      expect(weight(t, 'Hello world'), FontWeight.w400);
      expect(weight(t, 'Second line'), FontWeight.w700);
    });

    testWidgets('long press on a line seeks there', (t) async {
      await playFirst(t);
      await show(t, LyricsPane(app: app));
      await t.pump(const Duration(milliseconds: 50));
      await t.longPress(find.text('Third line'));
      await t.pump();
      expect(out.sought, const Duration(seconds: 10));
    });

    testWidgets('tap on a word shows its translation', (t) async {
      await playFirst(t);
      await show(t, LyricsPane(app: app));
      await t.pump(const Duration(milliseconds: 100));
      await t.pumpAndSettle();
      final c = t.getCenter(find.text('Hello world'));
      await t.tapAt(c - const Offset(60, 0));
      await t.pumpAndSettle();
      expect(find.text('привіт'), findsOneWidget);
    });

    testWidgets('AI panel is below in portrait', (t) async {
      settings.aiMode = 'interpretation';
      await playFirst(t);
      await show(t, LyricsPane(app: app));
      await t.pumpAndSettle();
      final line = t.getTopLeft(find.text('Hello world'));
      final note = t.getTopLeft(find.textContaining('важливе', findRichText: true));
      expect(note.dy, greaterThan(line.dy + 100));
    });

    testWidgets('AI panel is beside in landscape', (t) async {
      settings.aiMode = 'interpretation';
      await playFirst(t);
      await show(t, LyricsPane(app: app), size: const Size(900, 400));
      await t.pumpAndSettle();
      final line = t.getTopLeft(find.text('Hello world'));
      final note = t.getTopLeft(find.textContaining('важливе', findRichText: true));
      expect(note.dx, greaterThan(line.dx + 300));
    });

    testWidgets('translation panel shows lines and notes; toggle closes', (t) async {
      settings.aiMode = 'translation';
      await playFirst(t);
      await show(t, LyricsPane(app: app));
      await t.pumpAndSettle();
      expect(find.text('Привіт світе'), findsOneWidget);
      await t.tap(find.text('Переклад'));
      await t.pumpAndSettle();
      expect(settings.aiMode, '');
      expect(find.text('Привіт світе'), findsNothing);
    });

    testWidgets('missing note says it is made in FooFlo Desktop', (t) async {
      settings.aiMode = 'chat';
      await playFirst(t);
      await show(t, LyricsPane(app: app));
      await t.pumpAndSettle();
      expect(find.textContaining('FooFlo Desktop'), findsOneWidget);
    });

    testWidgets('no lyrics offers a retry', (t) async {
      await app.player.playTrack(tr('/m/x.flac', 'Nowhere', 'Nobody'));
      await show(t, LyricsPane(app: app));
      await t.pumpAndSettle();
      expect(find.text('Текст не знайдено'), findsOneWidget);
      expect(find.text('Спробувати знову'), findsOneWidget);
    });

    testWidgets('no overflow at 320 px and text scale 1.3, both panes open', (t) async {
      settings.aiMode = 'translation';
      await playFirst(t);
      await show(t, LyricsPane(app: app), size: const Size(320, 640), textScale: 1.3);
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
      settings.aiMode = 'chat';
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
    });
  });
}
