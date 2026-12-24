import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:foofloo/src/core/settings.dart';
import 'package:foofloo/src/core/track.dart';
import 'package:foofloo/src/fm/fm_cache.dart';
import 'package:foofloo/src/fm/fm_client.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Secrets implements SecretStore {
  final m = <String, String>{'fm_token': 'secret-token'};
  @override
  Future<String?> read(String key) async => m[key];
  @override
  Future<void> write(String key, String value) async => m[key] = value;
  @override
  Future<void> delete(String key) async => m.remove(key);
}

const _track = Track(path: '/m/a.mp3', title: '01. Song (1999)', artist: 'Артист', album: 'Al', duration: 200);

void main() {
  late FmCache cache;
  late AppSettings settings;
  late List<http.Request> seen;
  late int Function(http.Request) respond; // status code per request
  late String Function(http.Request) bodyOf;
  late FmClient fm;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({'fm_server': 'https://fm.test/'});
    settings = await AppSettings.load(secrets: _Secrets());
    cache = await FmCache.open(path: inMemoryDatabasePath);
    seen = [];
    respond = (_) => 200;
    bodyOf = (_) => '{}';
    fm = FmClient(settings, cache, client: MockClient((req) async {
      seen.add(req);
      return http.Response.bytes(utf8.encode(bodyOf(req)), respond(req),
          headers: {'content-type': 'application/json; charset=utf-8'});
    }));
  });
  tearDown(() => cache.close());

  // scrobble() starts a flush in the background; let it end before the test goes on
  Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 100));

  Future<void> queue(int n) async {
    for (var i = 0; i < n; i++) {
      await fm.scrobble(_track, DateTime.fromMillisecondsSinceEpoch(1000 * (i + 1)));
    }
    await settle();
  }

  test('queue is sent FIFO, with auth header, cleaned title and trimmed base url', () async {
    respond = (_) => 500; // hold everything while queuing
    await queue(2);
    await fm.setLoved(_track, true);
    await settle();
    expect(await cache.pendingCount(), 3);
    seen.clear();
    respond = (_) => 200;
    await fm.flush();
    expect(await cache.pendingCount(), 0);
    expect(seen.map((r) => r.url.path), ['/api/scrobble', '/api/scrobble', '/api/love']);
    expect(seen.map((r) => r.url.host).toSet(), {'fm.test'});
    final first = jsonDecode(seen.first.body) as Map;
    expect(first['ts'], 1);
    expect(first['title'], 'Song');
    expect(seen.first.headers['Authorization'], 'Bearer secret-token');
    expect((jsonDecode(seen.last.body) as Map)['loved'], true);
  });

  for (final code in [401, 404, 429, 500, 503]) {
    test('$code keeps the item and stops', () async {
      respond = (_) => code;
      await queue(3);
      await fm.flush();
      expect(await cache.pendingCount(), 3);
      expect(seen.where((r) => r.url.path == '/api/scrobble').length, greaterThanOrEqualTo(1));
      final before = seen.length;
      await fm.flush();
      expect(seen.length - before, 1, reason: 'one attempt, then stop');
    });
  }

  test('other 4xx drops the item and goes on', () async {
    respond = (_) => 500;
    await queue(3);
    seen.clear();
    var n = 0;
    respond = (_) => ++n == 1 ? 400 : 200;
    await fm.flush();
    expect(await cache.pendingCount(), 0);
    expect(seen.length, 3);
  });

  test('a network failure keeps the queue', () async {
    final failing = FmClient(settings, cache, client: MockClient((_) async => throw http.ClientException('down')));
    await failing.scrobble(_track, DateTime.now());
    await failing.flush();
    expect(await cache.pendingCount(), 1);
    expect(failing.status, FmStatus.unreachable);
  });

  test('unknown kinds are dropped', () async {
    await cache.enqueue('weird', {});
    await fm.flush();
    expect(await cache.pendingCount(), 0);
    expect(seen, isEmpty);
  });

  test('status follows the answers', () async {
    respond = (_) => 401;
    await fm.lookup('a', 'b');
    expect(fm.status, FmStatus.authFailed);
    respond = (_) => 404;
    await fm.lookup('a', 'b');
    expect(fm.status, FmStatus.unreachable);
    respond = (_) => 200;
    await fm.lookup('a', 'b');
    expect(fm.status, FmStatus.ok);
  });

  test('stats merge: max playcount, server love; absent rows untouched', () async {
    await cache.set('Артист', 'Пісня', playcount: 10, loved: false);
    await cache.set('Other', 'Keep', playcount: 3, loved: true);
    await cache.mergeFromServer([
      const FmStatRow('артист', 'ПІСНЯ', 4, true), // other case: same key
      const FmStatRow('New', 'One', 2, false),
    ]);
    final a = (await cache.get('Артист', 'Пісня'))!;
    expect((a.playcount, a.loved), (10, true));
    expect((await cache.get('New', 'One'))!.playcount, 2);
    final k = (await cache.get('Other', 'Keep'))!;
    expect((k.playcount, k.loved), (3, true));
    expect((await cache.get('АРТИСТ', '01. пісня (2001)'))!.playcount, 10);
  });

  test('merge keeps a queued love and one set while the pull was running', () async {
    await cache.set('A', 'Queued', playcount: 1, loved: true);
    await cache.enqueue('love', {'artist': 'A', 'title': 'Queued', 'loved': true});
    await cache.set('A', 'Fresh', playcount: 1, loved: true);
    await cache.mergeFromServer([
      const FmStatRow('A', 'Queued', 1, false),
      const FmStatRow('A', 'Fresh', 1, false),
      const FmStatRow('A', 'Other', 1, false),
    ], keepLoved: {FmCache.key('A', 'Fresh')});
    expect((await cache.get('A', 'Queued'))!.loved, isTrue);
    expect((await cache.get('A', 'Fresh'))!.loved, isTrue);
    expect((await cache.get('A', 'Other'))!.loved, isFalse);
  });

  test('sync pulls stats only when the queue is empty', () async {
    bodyOf = (r) => r.url.path == '/api/stats'
        ? jsonEncode({
            'tracks': [
              {'artist': 'Артист', 'title': 'Song', 'playcount': 7, 'loved': true},
              {'bad': 1}
            ]
          })
        : '{}';
    respond = (r) => r.url.path == '/api/scrobble' ? 500 : 200;
    await queue(1);
    seen.clear();
    await fm.sync();
    expect(seen.where((r) => r.url.path == '/api/stats'), isEmpty);
    expect(await cache.get('Артист', 'Song'), isNull);

    respond = (_) => 200;
    var pulled = 0;
    fm.onStatsPulled = () => pulled++;
    await fm.sync();
    expect(seen.last.url.path, '/api/stats');
    expect(pulled, 1);
    expect((await cache.get('Артист', 'Song'))!.playcount, 7);
  });

  test('an empty stats answer is ignored', () async {
    bodyOf = (_) => '{"tracks": []}';
    var pulled = 0;
    fm.onStatsPulled = () => pulled++;
    await fm.sync();
    expect(pulled, 0);
  });

  test('info: cached answer, never lowers a local playcount', () async {
    await cache.set('Артист', 'Song', playcount: 5, loved: false);
    expect((await fm.info(_track))!.playcount, 5);
    expect(seen, isEmpty);
    bodyOf = (_) => '{"playcount": 2, "loved": true}';
    final r = (await fm.info(_track, force: true))!;
    expect((r.playcount, r.loved), (5, true));
  });

  test('disabled without a token or when switched off', () async {
    await settings.setFmToken('');
    await fm.scrobble(_track, DateTime.now());
    fm.nowPlaying(_track);
    expect(await cache.pendingCount(), 0);
    expect(seen, isEmpty);
    expect(await fm.check(), 'не вказано токен');
  });

  test('page urls are percent-encoded and use the cleaned title', () {
    expect(fm.trackPage('A b', '03 - Пісня')!.toString(),
        'https://fm.test/track/A%20b/%D0%9F%D1%96%D1%81%D0%BD%D1%8F?embed=1');
    expect(fm.artistPage('AC/DC')!.toString(), 'https://fm.test/artist/AC%2FDC?embed=1');
  });

  test('check reasons', () async {
    respond = (_) => 401;
    expect(await fm.check(), contains('401'));
    respond = (_) => 502;
    expect(await fm.check(), contains('502'));
    respond = (_) => 200;
    expect(await fm.check(), isNull);
  });
}
