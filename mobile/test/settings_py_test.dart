import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

// Runs the real shared/settings.py the way the apps do: `python3 - --sync`
// with `FBS_PAYLOAD = "<base64>"` and the script on stdin.

void main() {
  late Directory tmp;
  late String file;
  final script = File('../shared/settings.py').readAsStringSync();

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('fbs_settings');
    file = '${tmp.path}/sub/settings.json';
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  Future<ProcessResult> run(Object? req, {String? path}) async {
    final p = await Process.start('python3', ['-I', '-', '--sync'],
        environment: {'FOOFLO_SETTINGS': path ?? file});
    final payload = base64.encode(utf8.encode(jsonEncode(req)));
    p.stdin.write('FBS_PAYLOAD = "$payload"\n$script');
    await p.stdin.close();
    final out = p.stdout.transform(utf8.decoder).join();
    final err = p.stderr.transform(utf8.decoder).join();
    final code = await p.exitCode;
    return ProcessResult(p.pid, code, await out, await err);
  }

  Map<String, dynamic> answer(ProcessResult r) {
    expect(r.exitCode, 0, reason: '${r.stderr}');
    final last = (r.stdout as String).trim().split('\n').last;
    return jsonDecode(last) as Map<String, dynamic>;
  }

  Map<String, dynamic> e(String v, num t) => {'v': v, 't': t};
  int mode(String p) => FileStat.statSync(p).mode & 511;

  test('bundled settings.py is identical to shared/settings.py', () {
    expect(File('assets/settings.py').readAsStringSync(), script,
        reason: 'run: cp shared/settings.py mobile/assets/settings.py');
  });

  test('creates the directory 0700 and the file 0600; merges per key', () async {
    var a = answer(await run({'ha_url': e('http://a', 100), 'ha_token': e('tok', 100)}));
    expect(a['ha_url'], e('http://a', 100));
    expect(mode('${tmp.path}/sub'), 448); // 0700
    expect(mode(file), 384); // 0600
    // newer wins, older loses
    a = answer(await run({'ha_url': e('http://b', 200), 'ha_token': e('old', 50)}));
    expect(a['ha_url'], e('http://b', 200));
    expect(a['ha_token'], e('tok', 100));
    expect(mode(file), 384);
    // a request without keys just reads
    a = answer(await run({}));
    expect(a.keys.toSet(), {'ha_url', 'ha_token'});
  });

  test('a tie keeps the server entry', () async {
    await run({'ha_url': e('server', 100)});
    final a = answer(await run({'ha_url': e('phone', 100)}));
    expect(a['ha_url'], e('server', 100));
  });

  test('clearing (empty v, t>0) is stored and wins', () async {
    await run({'ha_token': e('tok', 100)});
    final a = answer(await run({'ha_token': e('', 200)}));
    expect(a['ha_token'], e('', 200));
    expect(answer(await run({'ha_token': e('tok', 150)}))['ha_token'], e('', 200));
  });

  test('t=0: empty ignored; a value only when the server has none', () async {
    var a = answer(await run({'fm_token': e('', 0), 'fm_server': e('https://x', 0)}));
    expect(a.containsKey('fm_token'), isFalse);
    expect(a['fm_server'], e('https://x', 0));
    a = answer(await run({'fm_server': e('https://y', 0)}));
    expect(a['fm_server'], e('https://x', 0));
    await run({'ha_url': e('http://s', 100)});
    a = answer(await run({'ha_url': e('http://zero', 0)}));
    expect(a['ha_url'], e('http://s', 100));
  });

  test('a t far in the future is clamped to now', () async {
    final before = DateTime.now().millisecondsSinceEpoch / 1000;
    final a = answer(await run({'ha_url': e('http://f', 9999999999)}));
    final t = (a['ha_url']['t'] as num).toDouble();
    expect(t, inInclusiveRange(before - 1, before + 60));
    // within a day is kept as it is
    final soon = before + 3600;
    expect(answer(await run({'ha_token': e('x', soon)}))['ha_token']['t'], soon);
  });

  test('an unknown key in the request: exit 1, nothing written', () async {
    final r = await run({'ha_url': e('http://a', 100), 'evil': e('x', 1)});
    expect(r.exitCode, 1);
    expect(File(file).existsSync(), isFalse);
    final bad = await run({'ha_url': 'not an entry'});
    expect(bad.exitCode, 1);
    expect(File(file).existsSync(), isFalse);
  });

  test('unknown keys already in the file are kept', () async {
    Directory('${tmp.path}/sub').createSync();
    File(file).writeAsStringSync(jsonEncode({'future': {'x': 1}, 'ha_url': e('a', 10)}));
    answer(await run({'ha_url': e('b', 20)}));
    final d = jsonDecode(File(file).readAsStringSync()) as Map<String, dynamic>;
    expect(d['future'], {'x': 1});
    expect(d['ha_url'], e('b', 20));
  });

  test('a corrupt file: exit 1, untouched, no value on stderr', () async {
    Directory('${tmp.path}/sub').createSync();
    File(file).writeAsStringSync('{"ha_token": {"v": "SECRET-TOKEN", "t": ');
    final r = await run({'ha_token': e('SECRET-TOKEN', 100)});
    expect(r.exitCode, 1);
    expect(File(file).readAsStringSync(), '{"ha_token": {"v": "SECRET-TOKEN", "t": ');
    expect(r.stderr, isNotEmpty);
    expect(r.stderr, isNot(contains('SECRET-TOKEN')));
    expect(r.stdout, isNot(contains('SECRET-TOKEN')));
    // wrong shape inside valid JSON is corrupt too
    File(file).writeAsStringSync('{"ha_token": "SECRET-TOKEN"}');
    final r2 = await run({'ha_url': e('a', 1)});
    expect(r2.exitCode, 1);
    expect(r2.stderr, isNot(contains('SECRET-TOKEN')));
  });

  test('a bad payload prints no value either', () async {
    final r = await run({'ha_token': {'v': 'SECRET-TOKEN', 't': 'soon'}});
    expect(r.exitCode, 1);
    expect(r.stderr, isNot(contains('SECRET-TOKEN')));
  });

  test('concurrent syncs do not lose updates', () async {
    final rs = await Future.wait([
      for (var i = 0; i < 8; i++) run({syncKeysFor(i): e('v$i', 100.0 + i)}),
    ]);
    for (final r in rs) {
      expect(r.exitCode, 0, reason: '${r.stderr}');
    }
    final a = answer(await run({}));
    // i=0..7 map onto 5 keys: the highest t per key wins
    final best = <String, int>{};
    for (var i = 0; i < 8; i++) {
      best[syncKeysFor(i)] = i;
    }
    for (final k in best.keys) {
      expect(a[k], e('v${best[k]}', 100.0 + best[k]!));
    }
    expect(mode(file), 384);
    expect(Directory('${tmp.path}/sub').listSync().map((f) => f.path.split('/').last),
        unorderedEquals(['settings.json', 'settings.json.lock']));
  });
}

String syncKeysFor(int i) =>
    const ['ha_url', 'ha_token', 'fm_server', 'fm_token', 'genius_token'][i % 5];
