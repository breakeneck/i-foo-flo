import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:foofloo/src/core/track.dart';
import 'package:foofloo/src/lyrics/lrc.dart';
import 'package:foofloo/src/lyrics/lyrics_cache.dart';
import 'package:foofloo/src/lyrics/lyrics_controller.dart';
import 'package:foofloo/src/lyrics/lyrics_fetch.dart';
import 'package:foofloo/src/lyrics/notes.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

http.Response json(Object o, [int code = 200]) => http.Response(
    jsonEncode(o), code,
    headers: {'content-type': 'application/json; charset=utf-8'});

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  group('lrc', () {
    test('several stamps per line, tags and empty lines dropped, sorted', () {
      final l = parseLrc('[ar:X]\n[00:20.50][00:05.0] chorus\n[00:10.25] verse\n'
          '[00:12.00]\n[01:02.5]last');
      expect(l.map((x) => x.text), ['chorus', 'verse', 'chorus', 'last']);
      expect(l.map((x) => x.time), [5.0, 10.25, 20.5, 62.5]);
    });

    test('equal times keep file order', () {
      final l = parseLrc('[00:01.00] a\n[00:01.00] b');
      expect(l.map((x) => x.text), ['a', 'b']);
    });

    test('active line: last with time <= position + 0.15', () {
      final l = parseLrc('[00:05.00] a\n[00:10.00] b');
      int at(double s) =>
          activeLineIndex(l, Duration(microseconds: (s * 1e6).round()));
      expect(at(0), -1);
      expect(at(4.8), -1);
      expect(at(4.86), 0);
      expect(at(9.9), 1);
      expect(at(100), 1);
      expect(activeLineIndex(const [], Duration.zero), -1);
    });

    test('formatLrc round trips', () {
      final l = parseLrc('[01:02.50] x\n[00:00.07] y');
      final back = parseLrc(formatLrc(l));
      expect(back.map((x) => x.text), ['y', 'x']);
      expect(back[0].time, closeTo(0.07, 1e-9));
      expect(back[1].time, closeTo(62.5, 1e-9));
    });
  });

  group('fetch chain', () {
    test('LRCLIB get wins, sends User-Agent and duration', () async {
      final urls = <Uri>[];
      String? ua;
      final f = LyricsFetcher(client: MockClient((r) async {
        urls.add(r.url);
        ua = r.headers['User-Agent'];
        return json({'syncedLyrics': '[00:01.00] hi', 'plainLyrics': 'hi'});
      }));
      final r = await f.fetch(
          artist: 'A', title: 'T', album: 'B', duration: 200);
      expect(r!.source, 'LRCLIB');
      expect(r.hasSynced, isTrue);
      expect(r.partial, isFalse);
      expect(urls.single.queryParameters['duration'], '200');
      expect(ua, 'FooFlo/1.0 (music player)');
    });

    test('falls through get 404 -> search -> ovh -> genius', () async {
      final hosts = <String>[];
      final f = LyricsFetcher(
        geniusToken: () => 'tok',
        client: MockClient((r) async {
          hosts.add('${r.url.host}${r.url.path}');
          if (r.url.path == '/api/get') return json({}, 404);
          if (r.url.path == '/api/search') return json([]);
          if (r.url.host == 'api.lyrics.ovh') return json({}, 404);
          if (r.url.host == 'api.genius.com') {
            expect(r.headers['Authorization'], 'Bearer tok');
            return json({
              'response': {
                'hits': [
                  {'result': {'url': 'https://genius.com/x'}}
                ]
              }
            });
          }
          return http.Response(
              '<div class="Lyrics__Container-sc">one<br/>two &amp; <i>three</i></div>',
              200);
        }),
      );
      final r = await f.fetch(artist: 'A', title: 'T');
      expect(r!.source, 'Genius');
      expect(r.plain, 'one\ntwo & three');
      expect(hosts, [
        'lrclib.net/api/get',
        'lrclib.net/api/search',
        'api.lyrics.ovh/v1/A/T',
        'api.genius.com/search',
        'genius.com/x',
      ]);
    });

    test('search prefers an entry with synced lyrics', () async {
      final f = LyricsFetcher(client: MockClient((r) async {
        if (r.url.path == '/api/get') return json({}, 404);
        return json([
          {'plainLyrics': 'plain only'},
          {'syncedLyrics': '[00:01.00] s', 'plainLyrics': 's'},
        ]);
      }));
      final r = await f.fetch(artist: 'A', title: 'T');
      expect(r!.hasSynced, isTrue);
    });

    test('everything 404: not found (null), no error', () async {
      final f = LyricsFetcher(client: MockClient((r) async => json({}, 404)));
      expect(await f.fetch(artist: 'A', title: 'T'), isNull);
    });

    test('network failure with nothing found throws, not "not found"',
        () async {
      final f = LyricsFetcher(
          client: MockClient((r) async => throw http.ClientException('x')));
      expect(() => f.fetch(artist: 'A', title: 'T'),
          throwsA(isA<LyricsNetworkError>()));
    });

    test('5xx counts as unreachable; timeout too', () async {
      final f = LyricsFetcher(client: MockClient((r) async => json({}, 503)));
      expect(() => f.fetch(artist: 'A', title: 'T'),
          throwsA(isA<LyricsNetworkError>()));
      final slow = LyricsFetcher(
          timeout: const Duration(milliseconds: 20),
          client: MockClient((r) => Completer<http.Response>().future));
      expect(() => slow.fetch(artist: 'A', title: 'T'),
          throwsA(isA<LyricsNetworkError>()));
    });

    test('a result after an earlier failure is marked partial', () async {
      final f = LyricsFetcher(client: MockClient((r) async {
        if (r.url.path == '/api/get') throw http.ClientException('x');
        return json([
          {'plainLyrics': 'p'}
        ]);
      }));
      final r = await f.fetch(artist: 'A', title: 'T');
      expect(r!.partial, isTrue);
    });
  });

  group('cache', () {
    test('unicode keys, 90 days, synced and plain kept apart', () async {
      var now = DateTime(2026, 1, 1);
      final c = LyricsCache(now: () => now);
      await c.open(path: inMemoryDatabasePath);
      await c.put('Океан Ельзи', 'Відпусти', synced: '[00:01.00] a', source: 'L');
      expect((await c.get('ОКЕАН ЕЛЬЗИ', 'відпусти'))!.synced, '[00:01.00] a');
      await c.put('Океан Ельзи', 'Відпусти', plain: 'a', source: 'M');
      final e = (await c.get('океан ельзи', 'ВІДПУСТИ'))!;
      expect(e.synced, '[00:01.00] a'); // an empty value does not wipe
      expect(e.plain, 'a');
      expect(e.source, 'M');
      now = DateTime(2026, 1, 1).add(const Duration(days: 89));
      expect(await c.get('океан ельзи', 'відпусти'), isNotNull);
      now = DateTime(2026, 1, 1).add(const Duration(days: 91));
      expect(await c.get('океан ельзи', 'відпусти'), isNull);
      await c.close();
    });

    test('notes: replace per song, null when never read', () async {
      final c = LyricsCache();
      await c.open(path: inMemoryDatabasePath);
      expect(await c.getNotes('a', 't'), isNull);
      await c.putNotes('A', 'T', {'TRANSLATION': 'x', 'AI_CHAT': 'y'});
      await c.putNotes('a', 't', {'TRANSLATION': 'z'});
      expect(await c.getNotes('a', 't'), {'TRANSLATION': 'z'});
      await c.close();
    });
  });

  group('notes helpers', () {
    test('splitTranslation strips stamps and splits notes', () {
      final r = splitTranslation(
          '[00:01.00]один\n[00:02.5] два\nтри\n\n---\nпримітка 1\nпримітка 2\n');
      expect(r.lines, ['один', 'два', 'три']); // trailing blanks go
      expect(r.notes, 'примітка 1\nпримітка 2');
      final p = splitTranslation('a\nb\n\n');
      expect(p.lines, ['a', 'b']);
      expect(p.notes, '');
    });

    test('parseWords / normWord', () {
      final d = parseWords(
          "Tais | замовкни (taire)\nl' | the\n«Amour», | любов\nbad line\nx |\ntais | other");
      expect(d['tais'], 'замовкни (taire)'); // first wins
      expect(d["l'"], 'the');
      expect(d['amour'], 'любов');
      expect(d.containsKey('x'), isFalse);
      expect(normWord('  Don’t! '), "don't");
      expect(normWord('`Привіт,'), 'привіт');
      expect(normWord("-'x-'"), "-'x-'"); // ' and - are never trimmed
    });

    test("l'amour and peut-être fall back to parts; Cyrillic", () {
      final d = parseWords("l' | the\namour | любов\npeut | може\nêtre | бути\n"
          'привіт | hello');
      expect(wordTranslationIn("L’amour,", d), "l — the\namour — любов");
      expect(wordTranslationIn('peut-être', d), 'peut — може\nêtre — бути');
      expect(wordTranslationIn('ПРИВІТ!', d), 'hello');
      expect(wordTranslationIn('nothing', d), isNull);
      expect(wordTranslationIn("x'y", d), isNull);
    });

    test('wordRange', () {
      const s = "say l'amour, -ok- now";
      final r = wordRange(s, 6)!;
      expect(s.substring(r.$1, r.$2), "l'amour");
      expect(wordRange(s, 11), isNull); // the comma
      final k = wordRange(s, 14)!;
      expect(s.substring(k.$1, k.$2), 'ok');
    });
  });

  test('NotesService: a failed read keeps the cached notes', () async {
    final cache = LyricsCache();
    await cache.open(path: inMemoryDatabasePath);
    await cache.putNotes('A', 'T', {'TRANSLATION': 'saved'});
    final svc = NotesService(cache,
        run: (_) async => throw Exception('exit 1: notes.py: no such file'),
        loadScript: () async => '#');
    await expectLater(
        svc.read(const Track(path: '/m/a.mp3', artist: 'A', title: 'T')),
        throwsException);
    expect((await svc.cached('A', 'T'))!.translation, 'saved');
    // an honest "no notes" ({}) does replace it
    final ok = NotesService(cache, run: (_) async => '{}', loadScript: () async => '#');
    await ok.read(const Track(path: '/m/a.mp3', artist: 'A', title: 'T'));
    expect(await ok.cached('A', 'T'), isNull);
    await cache.close();
  });

  group('controller', () {
    late LyricsCache cache;
    late ValueNotifier<Track?> cur;

    setUp(() async {
      cache = LyricsCache();
      await cache.open(path: inMemoryDatabasePath);
      cur = ValueNotifier(null);
    });
    tearDown(() => cache.close());

    NotesService notes([NotesRunner? run]) => NotesService(cache,
        run: run ?? (_) async => '{}', loadScript: () async => '#');

    Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 30));

    test('nothing is fetched while inactive; catches up when activated',
        () async {
      var calls = 0;
      final c = LyricsController(cur, () => cur.value,
          cache: cache,
          notes: notes(),
          fetcher: LyricsFetcher(client: MockClient((r) async {
            calls++;
            return json({'plainLyrics': 'words'});
          })));
      cur.value = const Track(path: '/m/a.mp3', artist: 'A', title: 'T');
      await settle();
      expect(calls, 0);
      expect(c.lyrics, isNull);
      c.active = true;
      await settle();
      expect(calls, 1);
      expect(c.lyrics!.plain, 'words');
      expect(c.header, 'A — T');
      c.dispose();
    });

    test('embedded tag, then cache, then network which fills the cache',
        () async {
      var calls = 0;
      final c = LyricsController(cur, () => cur.value,
          cache: cache,
          notes: notes(),
          fetcher: LyricsFetcher(client: MockClient((r) async {
            calls++;
            return json({'syncedLyrics': '[00:01.00] net'});
          })));
      c.active = true;
      cur.value = const Track(
          path: '/m/a.mp3', artist: 'A', title: 'T', lyrics: '[00:02.00] tag');
      await settle();
      expect(c.lyrics!.source, 'тег файлу');
      expect(c.lyrics!.synced.single.text, 'tag');
      expect(calls, 0);

      cur.value = const Track(path: '/m/b.mp3', artist: 'A', title: 'T');
      await settle();
      expect(c.lyrics!.source, 'LRCLIB');
      expect(calls, 1);
      cur.value = const Track(path: '/m/c.mp3', artist: 'a', title: 't');
      await settle();
      expect(c.lyrics!.source, 'LRCLIB (кеш)');
      expect(calls, 1);
      c.dispose();
    });

    test('network failure is shown and not cached; not found is not cached',
        () async {
      var down = true;
      final c = LyricsController(cur, () => cur.value,
          cache: cache,
          notes: notes(),
          fetcher: LyricsFetcher(client: MockClient((r) async {
            if (down) throw http.ClientException('offline');
            return json({}, 404);
          })));
      c.active = true;
      cur.value = const Track(path: '/m/a.mp3', artist: 'A', title: 'T');
      await settle();
      expect(c.error, isNotNull);
      expect(c.notFound, isFalse);
      down = false;
      c.retry();
      await settle();
      expect(c.error, isNull);
      expect(c.notFound, isTrue);
      expect(await cache.get('A', 'T'), isNull);
      c.dispose();
    });

    test('a stale result is ignored', () async {
      final gate = Completer<void>();
      final c = LyricsController(cur, () => cur.value,
          cache: cache,
          notes: notes(),
          fetcher: LyricsFetcher(client: MockClient((r) async {
            final a = r.url.queryParameters['artist_name'];
            if (a == 'Slow') await gate.future;
            return json({'plainLyrics': 'from $a'});
          })));
      c.active = true;
      cur.value = const Track(path: '/m/1.mp3', artist: 'Slow', title: 'T');
      await settle();
      cur.value = const Track(path: '/m/2.mp3', artist: 'Fast', title: 'T');
      await settle();
      expect(c.lyrics!.plain, 'from Fast');
      gate.complete();
      await settle();
      expect(c.lyrics!.plain, 'from Fast');
      expect(c.loading, isFalse);
      c.dispose();
    });

    test('notes: cached copy first, file re-read updates the cache', () async {
      await cache.putNotes('A', 'T', {'TRANSLATION': 'old'});
      final c = LyricsController(cur, () => cur.value,
          cache: cache,
          notes: notes((_) async =>
              '{"TRANSLATION": "[00:01.00]новий", "WORD_TRANSLATIONS": "hi | привіт"}\n'),
          fetcher: LyricsFetcher(client: MockClient((r) async => json({}, 404))));
      c.active = true;
      cur.value = const Track(path: '/m/a.mp3', artist: 'A', title: 'T');
      await settle();
      expect(c.notes.translationLines, ['новий']);
      expect(c.wordTranslation('Hi!'), 'привіт');
      expect((await cache.getNotes('A', 'T'))!['TRANSLATION'],
          '[00:01.00]новий');
      c.dispose();
    });

    test('notes: a failed read keeps the cached copy', () async {
      await cache.putNotes('A', 'T', {'TRANSLATION': 'saved'});
      final c = LyricsController(cur, () => cur.value,
          cache: cache,
          notes: notes((_) async => throw Exception('ssh down')),
          fetcher: LyricsFetcher(client: MockClient((r) async => json({}, 404))));
      c.active = true;
      cur.value = const Track(path: '/m/a.mp3', artist: 'A', title: 'T');
      await settle();
      expect(c.notes.translation, 'saved');
      expect(c.notesError, isNotNull);
      expect(c.notesLoading, isFalse);
      c.dispose();
    });

    test('searchFor drops the loading flag of the notes it replaces', () async {
      final gate = Completer<String>();
      final c = LyricsController(cur, () => cur.value,
          cache: cache,
          notes: notes((_) => gate.future),
          fetcher: LyricsFetcher(client: MockClient((r) async => json({}, 404))));
      c.active = true;
      cur.value = const Track(path: '/m/a.mp3', artist: 'A', title: 'T');
      await settle();
      expect(c.notesLoading, isTrue);
      await c.searchFor('Other', 'Song');
      expect(c.notesLoading, isFalse);
      gate.complete('{}');
      await settle();
      c.dispose();
    });

    test('searchFor shows the typed song; a new track replaces it', () async {
      final c = LyricsController(cur, () => cur.value,
          cache: cache,
          notes: notes(),
          fetcher: LyricsFetcher(client: MockClient((r) async =>
              json({'plainLyrics': 'for ${r.url.queryParameters['artist_name']}'}))));
      c.active = true;
      cur.value = const Track(path: '/m/a.mp3', artist: 'A', title: 'T');
      await settle();
      await c.searchFor('Other', 'Song');
      expect(c.lyrics!.plain, 'for Other');
      expect(c.header, 'Other — Song');
      cur.notifyListeners(); // same track: the search stays
      await settle();
      expect(c.lyrics!.plain, 'for Other');
      cur.value = const Track(path: '/m/b.mp3', artist: 'B', title: 'T');
      await settle();
      expect(c.lyrics!.plain, 'for B');
      c.dispose();
    });
  });
}
