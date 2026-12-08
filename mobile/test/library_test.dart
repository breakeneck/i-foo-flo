import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:foofloo/src/library_db.dart';
import 'package:foofloo/src/scanner.dart';
import 'package:foofloo/src/transport/sftp_audio_source.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

ScanTrack t(String p, {String title = 't'}) =>
    ScanTrack(path: p, title: title, artist: 'a', album: 'b', folder: 'f');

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
      expect((await db.tracksUnder('/m')).single['path'], '/m/B/3.mp3');
    });

    test('empty scan erases nothing', () async {
      await db.replaceAll([t('/m/A/1.mp3')]);
      expect(await db.replaceAll([]), isFalse);
      expect(await db.trackCount(), 1);
    });

    test('dirs derive from track paths, files in root excluded', () async {
      await db.replaceAll([
        t('/m/x.mp3'),
        t('/m/A/1.mp3'),
        t('/m/A/CD 1/2.mp3'),
        t('/m/b/3.mp3'),
      ]);
      expect(await db.subDirs('/m'), ['/m/A', '/m/b']);
      expect(await db.subDirs('/m/A'), ['/m/A/CD 1']);
      expect(await db.subDirs('/m/b'), isEmpty);
    });

    test('LIKE wildcards in folder names are literal', () async {
      await db.replaceAll([t('/m/100%/1.mp3'), t('/m/1000/2.mp3')]);
      expect((await db.tracksUnder('/m/100%')).length, 1);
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
