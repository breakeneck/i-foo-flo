import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:foofloo/src/core/track.dart';
import 'package:foofloo/src/ha/cast_server.dart';

Future<bool> hasPython() async {
  try {
    return (await Process.run('python3', ['--version'])).exitCode == 0;
  } catch (_) {
    return false;
  }
}

void main() {
  test('bundled cast_server.py is identical to shared/cast_server.py', () {
    final asset = File('assets/cast_server.py').readAsStringSync();
    final shared = File('../shared/cast_server.py').readAsStringSync();
    expect(asset, shared,
        reason: 'run: cp shared/cast_server.py mobile/assets/cast_server.py');
  });

  group('CastServer', () {
    test('the device id goes into the URL as ?by=', () async {
      final s = CastServer(
        root: () => '/m',
        deviceId: () => 'abcd1234',
        loadScript: () async => '',
        run: (c) async => '{"base":"http://h:1","secret":"k"}',
      );
      final u = await s.urlFor(const Track(path: '/m/a.mp3'));
      expect(u.queryParameters, {'by': 'abcd1234'});
      expect(u.pathSegments.length, 3);
    });

    test('runs the script with the root and signs per track', () async {
      String? cmd;
      var runs = 0;
      final s = CastServer(
        root: () => "/mu'sic",
        loadScript: () async => '# script',
        now: () => DateTime.utc(2026, 1, 1),
        run: (c) async {
          cmd = c;
          runs++;
          return 'noise\n{"base":"http://10.0.0.5:45700","secret":"k","version":1}\n';
        },
      );
      final u = await s.urlFor(const Track(path: '/mu\'sic/A/x é.MP3'));
      await s.urlFor(const Track(path: '/mu\'sic/b.flac'));
      expect(runs, 1);
      expect(cmd, startsWith("python3 - '/mu'\\''sic' <<'FBS_PY'\n# script\n"));
      expect(u.host, '10.0.0.5');
      expect(u.port, 45700);
      final seg = u.pathSegments;
      expect(seg[1], '${DateTime.utc(2026, 1, 2).millisecondsSinceEpoch ~/ 1000}');
      expect(seg[2], endsWith('.mp3'));
      s.invalidate();
      await s.urlFor(const Track(path: '/mu\'sic/b.flac'));
      expect(runs, 2);
    });

    test('changing the SSH config or root drops the saved server', () async {
      var key = 'a';
      var root = '/m';
      var runs = 0;
      final s = CastServer(
        root: () => root,
        configKey: () => key,
        loadScript: () async => '',
        run: (c) async => '{"base":"http://h:${++runs}","secret":"k"}',
      );
      const t = Track(path: '/m/a.mp3');
      await s.urlFor(t);
      await s.urlFor(t);
      expect(runs, 1);
      key = 'b';
      expect((await s.urlFor(t)).port, 2);
      root = '/other';
      expect((await s.urlFor(t)).port, 3);
    });

    test('a failed start is not cached', () async {
      var n = 0;
      final s = CastServer(
        root: () => '/m',
        loadScript: () async => '',
        run: (c) async => ++n == 1 ? 'garbage' : '{"base":"http://h:1","secret":"k"}',
      );
      await expectLater(s.urlFor(const Track(path: '/m/a.mp3')), throwsA(anything));
      expect((await s.urlFor(const Track(path: '/m/a.mp3'))).host, 'h');
    });
  });

  group('cast_server.py (real script)', () {
    late Directory tmp;
    late Directory root;
    late String state;
    late String script;
    final bytes = List<int>.generate(1000, (i) => i % 251);
    final pids = <int>{};
    var python = true;

    setUpAll(() async {
      python = await hasPython();
      if (!python) return;
      tmp = Directory.systemTemp.createTempSync('cast_test');
      root = Directory('${tmp.path}/music')..createSync();
      Directory('${root.path}/sub').createSync();
      File('${root.path}/a.mp3').writeAsBytesSync(bytes);
      File('${root.path}/sub/b.flac').writeAsBytesSync(bytes);
      File('${root.path}/notes.txt').writeAsStringSync('x');
      Directory('${tmp.path}/outside').createSync();
      File('${tmp.path}/outside/secret.mp3').writeAsBytesSync(bytes);
      Link('${root.path}/link.mp3').createSync('${tmp.path}/outside/secret.mp3');
      state = '${tmp.path}/state';
      script = File('../shared/cast_server.py').readAsStringSync();
    });

    tearDownAll(() async {
      if (!python) return;
      // only daemons started by this test, found through its own state dir
      try {
        final st = jsonDecode(File('$state/state.json').readAsStringSync());
        pids.add(st['pid'] as int);
      } catch (_) {}
      for (final p in pids) {
        Process.killPid(p);
      }
      tmp.deleteSync(recursive: true);
    });

    Future<Map<String, dynamic>> launch([Map<String, String>? env]) async {
      final p = await Process.start('python3', ['-', root.path],
          environment: {
            'FOOFLO_CAST_STATE': state,
            'FOOFLO_CAST_HOST': '127.0.0.1',
            ...?env,
          });
      p.stdin.write(script);
      await p.stdin.close();
      final out = p.stdout.transform(utf8.decoder).join();
      final err = p.stderr.transform(utf8.decoder).join();
      // returns only if the daemon let go of the output pipe
      final text = await out.timeout(const Duration(seconds: 15));
      expect(await p.exitCode.timeout(const Duration(seconds: 5)), 0,
          reason: await err);
      final j = jsonDecode(text.trim()) as Map<String, dynamic>;
      final st = jsonDecode(File('$state/state.json').readAsStringSync());
      pids.add(st['pid'] as int);
      return j;
    }

    Uri url(Map<String, dynamic> info, String path,
        {int? exp, String? secret}) {
      return CastServer.sign(
          Uri.parse(info['base'] as String),
          secret ?? info['secret'] as String,
          path,
          exp ?? DateTime.now().millisecondsSinceEpoch ~/ 1000 + 3600);
    }

    Future<HttpClientResponse> req(Uri u,
        {String method = 'GET', String? range}) async {
      final c = HttpClient();
      final r = await c.openUrl(method, u);
      if (range != null) r.headers.set('range', range);
      final resp = await r.close();
      return resp;
    }

    Future<List<int>> body(HttpClientResponse r) async =>
        (await r.fold<List<int>>([], (a, b) => a..addAll(b)));

    test('serves signed URLs, ranges, HEAD; rejects the rest', () async {
      if (!python) return;
      final info = await launch();
      expect(info['version'], 2);
      expect(info['base'], startsWith('http://127.0.0.1:457'));
      final a = url(info, '${root.path}/a.mp3');

      var r = await req(a);
      expect(r.statusCode, 200);
      expect(r.headers.contentType.toString(), 'audio/mpeg');
      expect(await body(r), bytes);

      // a query string (?by=<device id>) is ignored
      r = await req(a.replace(queryParameters: {'by': 'abcd1234'}));
      expect(r.statusCode, 200);
      expect(await body(r), bytes);

      r = await req(a, range: 'bytes=10-19');
      expect(r.statusCode, 206);
      expect(r.headers.value('content-range'), 'bytes 10-19/1000');
      expect(await body(r), bytes.sublist(10, 20));

      r = await req(a, range: 'bytes=990-');
      expect(r.statusCode, 206);
      expect(await body(r), bytes.sublist(990));

      r = await req(a, range: 'bytes=-10');
      expect(r.statusCode, 206);
      expect(await body(r), bytes.sublist(990));

      r = await req(a, method: 'HEAD');
      expect(r.statusCode, 200);
      expect(r.contentLength, 1000);
      expect(await body(r), isEmpty);

      r = await req(a, range: 'bytes=5000-');
      expect(r.statusCode, 416);
      await body(r);

      r = await req(url(info, '${root.path}/sub/b.flac'));
      expect(r.statusCode, 200);
      expect(r.headers.contentType.toString(), 'audio/flac');
      await body(r);

      r = await req(url(info, '${root.path}/a.mp3', secret: 'wrong'));
      expect(r.statusCode, 403);
      await body(r);

      r = await req(url(info, '${root.path}/a.mp3', exp: 1000));
      expect(r.statusCode, 403);
      await body(r);

      // valid signature, but the real path is outside the root
      r = await req(url(info, '${root.path}/link.mp3'));
      expect(r.statusCode, 404);
      expect(utf8.decode(await body(r)), isNot(contains(root.path)));

      r = await req(url(info, '${tmp.path}/outside/secret.mp3'));
      expect(r.statusCode, 404);
      await body(r);

      r = await req(url(info, '${root.path}/notes.txt'));
      expect(r.statusCode, 404);
      await body(r);

      r = await req(Uri.parse('${info['base']}/'));
      expect(r.statusCode, 404);
      await body(r);
    });

    test('a launch while the daemon runs reuses it; parallel launches too',
        () async {
      if (!python) return;
      final first = await launch();
      final pid1 = jsonDecode(File('$state/state.json').readAsStringSync())['pid'];
      final two = await Future.wait([launch(), launch()]);
      for (final j in two) {
        expect(j['secret'], first['secret']);
        expect(j['base'], first['base']);
      }
      final pid2 = jsonDecode(File('$state/state.json').readAsStringSync())['pid'];
      expect(pid2, pid1);
    });

    test('the LAN host is recomputed at every launch, the port is kept',
        () async {
      final first = await launch();
      final again = await launch({'FOOFLO_CAST_HOST': '192.168.50.7'});
      expect(again['secret'], first['secret']);
      final port = Uri.parse(first['base'] as String).port;
      expect(again['base'], 'http://192.168.50.7:$port');
    });

    test('SSH_CONNECTION wins when private; a public address is ignored',
        () async {
      final noHost = {'FOOFLO_CAST_HOST': ''};
      var j = await launch({...noHost, 'SSH_CONNECTION': '1.2.3.4 5555 192.168.77.5 22'});
      expect(Uri.parse(j['base'] as String).host, '192.168.77.5');
      j = await launch({...noHost, 'SSH_CONNECTION': '1.2.3.4 5555 8.8.8.8 22'});
      expect(Uri.parse(j['base'] as String).host, isNot('8.8.8.8'));
    });

    test('new audio types are served', () async {
      final info = await launch();
      for (final n in ['x.m4b', 'x.alac', 'x.caf']) {
        File('${root.path}/$n').writeAsBytesSync(bytes);
        final r = await req(url(info, '${root.path}/$n'));
        expect(r.statusCode, 200, reason: n);
        await body(r);
      }
    });

    test('unsigned requests do not keep an idle daemon alive', () async {
      // a fresh daemon is needed: the env only applies to a new one
      final old = jsonDecode(File('$state/state.json').readAsStringSync());
      Process.killPid(old['pid'] as int);
      await Future<void>.delayed(const Duration(milliseconds: 500));
      final info = await launch({'FOOFLO_CAST_IDLE': '2'});
      final bad = url(info, '${root.path}/a.mp3', secret: 'wrong');
      final end = DateTime.now().add(const Duration(seconds: 5));
      var alive = true;
      while (alive && DateTime.now().isBefore(end)) {
        await Future<void>.delayed(const Duration(milliseconds: 250));
        try {
          final r = await req(bad).timeout(const Duration(seconds: 1));
          await body(r);
        } catch (_) {
          alive = false;
        }
      }
      expect(alive, isFalse);
      // a later launch starts a new one
      final next = await launch();
      expect(next['secret'], isNot(info['secret']));
    });

    test('a dead daemon is replaced', () async {
      if (!python) return;
      final first = await launch();
      final pid = jsonDecode(File('$state/state.json').readAsStringSync())['pid'] as int;
      Process.killPid(pid);
      await Future<void>.delayed(const Duration(milliseconds: 500));
      final second = await launch();
      expect(second['secret'], isNot(first['secret']));
      final r = await req(url(second, '${root.path}/a.mp3'));
      expect(r.statusCode, 200);
      await body(r);
    });
  });
}
