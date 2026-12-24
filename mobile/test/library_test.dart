import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart' show ThemeMode;
import 'package:flutter_test/flutter_test.dart';
import 'package:foofloo/src/core/settings.dart';
import 'package:foofloo/src/core/track.dart';
import 'package:foofloo/src/fm/fm_cache.dart';
import 'package:foofloo/src/library/library.dart';
import 'package:foofloo/src/library/library_db.dart';
import 'package:foofloo/src/library/scanner.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:foofloo/src/transport/sftp_audio_source.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Track t(String p, {String title = 't', String artist = 'a'}) =>
    Track(path: p, title: title, artist: artist, album: 'b', folder: 'f');

void main() {
  test('bundled scan.py is identical to shared/scan.py', () {
    final asset = File('assets/scan.py').readAsStringSync();
    final shared = File('../shared/scan.py').readAsStringSync();
    expect(asset, shared,
        reason: 'run: cp shared/scan.py mobile/assets/scan.py');
  });

  group('scan lines', () {
    test('parses all fields', () {
      final x = parseScanLine(jsonEncode({
        'p': '/m/A/B/01 - x.mp3',
        'artist': 'A',
        'title': 'x',
        'album': 'B',
        'folder': 'B',
        'duration': 215,
        'lyrics': 'la',
      }))!;
      expect(x.path, '/m/A/B/01 - x.mp3');
      expect(x.artist, 'A');
      expect(x.title, 'x');
      expect(x.album, 'B');
      expect(x.folder, 'B');
      expect(x.duration, 215);
      expect(x.lyrics, 'la');
    });

    test('missing fields default, lyrics stays null', () {
      final x = parseScanLine('{"p":"/m/x.flac"}')!;
      expect(x.title, '');
      expect(x.duration, 0);
      expect(x.lyrics, isNull);
    });

    test('garbage and path-less lines are skipped', () {
      expect(parseScanLine(''), isNull);
      expect(parseScanLine('Traceback (most recent call last):'), isNull);
      expect(parseScanLine('{"title":"x"}'), isNull);
      expect(parseScanLine('{broken'), isNull);
    });

    test('command uses the desktop heredoc form with quoting', () {
      expect(buildScanCommand('print(1)', "/m/it's"),
          "python3 - '/m/it'\\''s' <<'FBS_PY'\nprint(1)\nFBS_PY");
      expect(buildScanCommand('x', '/m', '/m/A'),
          "python3 - '/m' '/m/A' <<'FBS_PY'\nx\nFBS_PY");
    });

    test('scanLibrary streams, counts and skips junk', () async {
      final seen = <int>[];
      String? cmd;
      final out = await scanLibrary(
        root: '/m',
        loadScript: () async => 'S',
        onProgress: seen.add,
        run: (c) {
          cmd = c;
          return Stream.fromIterable([
            '{"p":"/m/a.mp3","title":"a"}',
            'noise',
            '{"p":"/m/b.mp3","title":"b"}',
          ]);
        },
      );
      expect(out.map((e) => e.path), ['/m/a.mp3', '/m/b.mp3']);
      expect(seen.last, 2);
      expect(cmd, startsWith("python3 - '/m' <<'FBS_PY'"));
    });

    test('scanLibrary propagates stream errors', () async {
      expect(
          scanLibrary(
              root: '/m',
              loadScript: () async => 'S',
              run: (_) => Stream.error(StateError('ssh down'))),
          throwsStateError);
    });
  });

  group('library db', () {
    late LibraryDb db;
    setUpAll(() {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
    });
    setUp(() async {
      db = LibraryDb();
      await db.open(path: inMemoryDatabasePath);
    });
    tearDown(() => db.close());

    test('replaceAll swaps the whole set', () async {
      expect(await db.replaceAll([t('/m/A/1.mp3'), t('/m/A/2.mp3')]), isTrue);
      expect(await db.trackCount(), 2);
      expect(await db.replaceAll([t('/m/B/3.mp3')]), isTrue);
      expect(await db.trackCount(), 1);
      expect((await db.loadAll()).single.path, '/m/B/3.mp3');
    });

    test('empty scan erases nothing', () async {
      await db.replaceAll([t('/m/A/1.mp3')]);
      expect(await db.replaceAll([]), isFalse);
      expect(await db.trackCount(), 1);
    });

    test('loadAll returns what was saved', () async {
      await db.replaceAll([
        Track(path: '/m/A/1.mp3', title: 'x', artist: 'ar', album: 'al', folder: 'f', duration: 7, lyrics: 'la')
      ]);
      final x = (await db.loadAll()).single;
      expect((x.path, x.title, x.artist, x.album, x.folder, x.duration, x.lyrics),
          ('/m/A/1.mp3', 'x', 'ar', 'al', 'f', 7, 'la'));
    });

    test('mergeFolder replaces one folder and keeps the rest', () async {
      await db.replaceAll([t('/m/A/1.mp3'), t('/m/A/CD 1/2.mp3'), t('/m/B/3.mp3'), t('/m/A2/4.mp3')]);
      expect(await db.mergeFolder('/m/A', [t('/m/A/9.mp3')]), isTrue);
      final paths = (await db.loadAll()).map((e) => e.path).toSet();
      expect(paths, {'/m/A/9.mp3', '/m/B/3.mp3', '/m/A2/4.mp3'});
    });

    test('empty folder rescan erases nothing', () async {
      await db.replaceAll([t('/m/A/1.mp3')]);
      expect(await db.mergeFolder('/m/A', []), isFalse);
      expect(await db.trackCount(), 1);
    });

    test('LIKE wildcards in folder names are literal', () async {
      await db.replaceAll([t('/m/100%/1.mp3'), t('/m/1000/2.mp3')]);
      await db.mergeFolder('/m/100%', [t('/m/100%/5.mp3')]);
      expect((await db.loadAll()).map((e) => e.path).toSet(), {'/m/100%/5.mp3', '/m/1000/2.mp3'});
    });
  });

  group('library', () {
    late LibraryDb db;
    late FmCache cache;
    late AppSettings settings;
    late Library lib;
    List<Track> scanResult = [];
    String? scanArg;

    setUpAll(() {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
    });

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      settings = await AppSettings.load(secrets: _NoSecrets());
      db = LibraryDb();
      await db.open(path: inMemoryDatabasePath);
      cache = await FmCache.open(path: inMemoryDatabasePath);
      scanResult = [];
      lib = Library(db, cache, settings,
          root: () => '/m', scan: (f, p) async {
            scanArg = f;
            return scanResult;
          });
      scanResult = [
        t('/m/Artist/10 - b.mp3', title: 'Bravo', artist: 'Artist'),
        t('/m/Artist/2 - a.mp3', title: 'Alfa', artist: 'Artist'),
        t('/m/Other/CD 1/1.mp3', title: 'Пісня', artist: 'Інший'),
        t('/m/Other/CD 2/1.mp3', title: 'Charlie', artist: 'Other'),
      ];
      await lib.rescan();
    });
    tearDown(() async {
      await db.close();
      await cache.close();
    });

    test('default order is the natural path order, with groups', () {
      expect(lib.visible.map((e) => e.title), ['Alfa', 'Bravo', 'Пісня', 'Charlie']);
      final rows = lib.rows;
      expect((rows[0] as HeaderRow).title, 'Artist');
      expect((rows[3] as HeaderRow).title, 'Other  ›  CD 1');
      expect((rows[1] as TrackRow).index, 0);
      expect((rows.last as TrackRow).track.title, 'Charlie');
    });

    test('search is case-insensitive (Unicode) over title, artist, album', () {
      lib.search = 'ПІС';
      expect(lib.visible.map((e) => e.title), ['Пісня']);
      lib.search = 'artist';
      expect(lib.visible.length, 2);
      lib.search = 'zzz';
      expect(lib.visible, isEmpty);
      expect(lib.rows, isEmpty);
    });

    test('folder filter takes the folder and below, not a sibling prefix', () {
      lib.folderFilter = '/m/Other';
      expect(lib.visible.length, 2);
      lib.folderFilter = '/m/Art';
      expect(lib.visible, isEmpty);
    });

    test('sort by title, descending, and groups hide for a column sort', () {
      lib.setSort('title', asc: false);
      expect(lib.visible.map((e) => e.title), ['Пісня', 'Charlie', 'Bravo', 'Alfa']);
      expect(lib.rows.every((r) => r is TrackRow), isTrue);
      lib.setSort('path', asc: false);
      expect((lib.rows.first as HeaderRow).title, 'Other  ›  CD 2');
    });

    test('results are cached until something changes', () {
      final a = lib.visible;
      expect(identical(a, lib.visible), isTrue);
      lib.search = 'a';
      expect(identical(a, lib.visible), isFalse);
    });

    test('stats: applyStats and sorting by plays', () async {
      lib.applyStats('/m/Artist/10 - b.mp3', 5, true);
      expect(lib.byPath('/m/Artist/10 - b.mp3')!.playcount, 5);
      lib.setSort('plays', asc: false);
      expect(lib.visible.first.title, 'Bravo');
      await cache.set('Інший', 'Пісня', playcount: 9, loved: true);
      await lib.reloadStats();
      expect(lib.visible.first.title, 'Пісня');
      expect(lib.visible.first.loved, isTrue);
    });

    test('folders and folder search', () {
      expect(lib.folders('/m'), ['/m/Artist', '/m/Other']);
      expect(lib.folders('/m/Other'), ['/m/Other/CD 1', '/m/Other/CD 2']);
      lib.folderSearch = 'cd 2';
      expect(lib.folders('/m'), ['/m/Other']);
      expect(lib.folders('/m/Other'), ['/m/Other/CD 2']);
      lib.folderSearch = 'other';
      expect(lib.folders('/m/Other').length, 2);
      lib.folderSearch = '';
      expect(lib.folders('/m').length, 2);
    });

    test('folder rescan merges, an empty scan changes nothing', () async {
      scanResult = [t('/m/Other/CD 1/9.mp3', title: 'New')];
      await lib.rescan('/m/Other');
      expect(scanArg, '/m/Other');
      expect(lib.all.map((e) => e.title).toSet(), {'Alfa', 'Bravo', 'New'});
      expect(await db.trackCount(), 3);
      scanResult = [];
      await lib.rescan();
      expect(lib.all.length, 3);
      expect(await db.trackCount(), 3);
      expect(lib.scanning, isFalse);
    });

    test('a failing scan keeps the library and reports', () async {
      final bad = Library(db, cache, settings,
          root: () => '/m', scan: (f, p) async => throw StateError('ssh down'));
      await bad.open();
      expect(bad.all.length, 4);
      await bad.rescan();
      expect(bad.all.length, 4);
      expect(bad.status, contains('ssh down'));
    });

    test('open() shows the snapshot', () async {
      final l2 = Library(db, cache, settings, root: () => '/m');
      await l2.open();
      expect(l2.all.length, 4);
    });
  });

  group('settings', () {
    test('defaults, round trip, old keys', () async {
      SharedPreferences.setMockInitialValues({'theme': 'light', 'compact': true, 'fm_server': 'https://x'});
      final secrets = _NoSecrets()..m['fm_token'] = 'tok';
      final s = await AppSettings.load(secrets: secrets);
      expect(s.themeMode, ThemeMode.light);
      expect(s.compact, isTrue);
      expect(s.fmServer, 'https://x');
      expect(s.fmToken, 'tok');
      expect(s.stopAfter, StopAfter.off);
      expect(s.outputId, 'phone');
      s.stopAfter = StopAfter.always;
      s.expandedFolders = {'/a', '/b'};
      s.setLastPlayed('/a/1.mp3', 1234);
      await s.setHaToken('ha');
      expect(secrets.m['ha_token'], 'ha');
      final s2 = await AppSettings.load(secrets: secrets);
      expect(s2.stopAfter, StopAfter.always);
      expect(s2.expandedFolders, {'/a', '/b'});
      expect((s2.lastTrackPath, s2.lastPositionMs), ('/a/1.mp3', 1234));
      expect(s2.haToken, 'ha');
    });

    test('a hanging or failing secure store does not block', () async {
      SharedPreferences.setMockInitialValues({});
      final s = await AppSettings.load(
          secrets: _HangingSecrets(), secretsTimeout: const Duration(milliseconds: 50));
      expect(s.fmToken, '');
      final f = await AppSettings.load(secrets: _FailingSecrets());
      expect(f.haToken, '');
      await f.setHaToken('x');
      expect(f.haToken, 'x');
    });
  });

  group('sftp source helpers', () {
    test('content types', () {
      expect(audioContentType('/a/b.MP3'), 'audio/mpeg');
      expect(audioContentType('/a/b.flac'), 'audio/flac');
      expect(audioContentType('/a/b.m4a'), 'audio/mp4');
      expect(audioContentType('/a/b.ogg'), 'audio/ogg');
      expect(audioContentType('/a/b.opus'), 'audio/opus');
      expect(audioContentType('/a/b.wav'), 'audio/wav');
    });

    test('range resolution', () {
      expect(resolveRange(null, null, 100), (start: 0, end: 100));
      expect(resolveRange(10, 50, 100), (start: 10, end: 50));
      expect(resolveRange(90, 500, 100), (start: 90, end: 100));
      expect(resolveRange(200, null, 100), (start: 100, end: 100));
    });
  });
}

class _NoSecrets implements SecretStore {
  final m = <String, String>{};
  @override
  Future<String?> read(String key) async => m[key];
  @override
  Future<void> write(String key, String value) async => m[key] = value;
  @override
  Future<void> delete(String key) async => m.remove(key);
}

class _HangingSecrets extends _NoSecrets {
  @override
  Future<String?> read(String key) => Completer<String?>().future;
}

class _FailingSecrets extends _NoSecrets {
  @override
  Future<String?> read(String key) async => throw StateError('keystore');
  @override
  Future<void> write(String key, String value) async => throw StateError('keystore');
}
