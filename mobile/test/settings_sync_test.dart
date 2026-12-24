import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:foofloo/src/core/diagnostics.dart';
import 'package:foofloo/src/core/settings.dart';
import 'package:foofloo/src/core/settings_sync.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Secrets implements SecretStore {
  final m = <String, String>{};
  @override
  Future<String?> read(String key) async => m[key];
  @override
  Future<void> write(String key, String value) async => m[key] = value;
  @override
  Future<void> delete(String key) async => m.remove(key);
}

String _answer(Map<String, List<Object>> m) =>
    'noise\n${jsonEncode({for (final e in m.entries) e.key: {'v': e.value[0], 't': e.value[1]}})}\n';

void main() {
  late AppSettings s;
  late SettingsSync sync;
  late DateTime now;
  late List<String> cmds;
  late List<Map<String, dynamic>> reqs;
  late List<String> stdins;
  late Future<String> Function() reply;

  Future<void> setUpSettings(Map<String, Object> prefs, [Map<String, String>? secrets]) async {
    SharedPreferences.setMockInitialValues(prefs);
    final sec = _Secrets()..m.addAll(secrets ?? {});
    s = await AppSettings.load(secrets: sec);
    s.clock = () => now;
    sync = SettingsSync(
      s,
      debounce: const Duration(milliseconds: 20),
      now: () => now,
      loadScript: () async => '# script',
      run: (cmd, stdin) {
        cmds.add(cmd);
        stdins.add(stdin);
        final first = stdin.split('\n').first;
        final b64 = RegExp(r'"(.*)"').firstMatch(first)!.group(1)!;
        reqs.add(jsonDecode(utf8.decode(base64.decode(b64))) as Map<String, dynamic>);
        return reply();
      },
    );
  }

  setUp(() {
    now = DateTime.fromMillisecondsSinceEpoch(1000000 * 1000);
    cmds = [];
    reqs = [];
    stdins = [];
    reply = () async => _answer({});
    Diag.instance.lines.clear();
  });
  tearDown(() => sync.dispose());

  test('the request goes through stdin, never the command line', () async {
    await setUpSettings({'ha_url': 'http://ha:8123'}, {'ha_token': 'SECRET-TOKEN'});
    await sync.sync();
    expect(cmds.single, 'python3 - --sync');
    expect(stdins.single, startsWith('FBS_PAYLOAD = "'));
    expect(stdins.single, endsWith('\n# script'));
    expect(reqs.single['ha_token'], {'v': 'SECRET-TOKEN', 't': 0});
    expect(reqs.single['ha_url'], {'v': 'http://ha:8123', 't': 0});
    expect(reqs.single.keys, containsAll(syncKeys));
  });

  test('values that were there before have t=0; a user change stamps now', () async {
    await setUpSettings({'ha_url': 'http://old'});
    expect(s.syncStamp('ha_url'), 0);
    s.haUrl = 'http://old'; // same value: nothing
    expect(s.syncStamp('ha_url'), 0);
    s.haUrl = 'http://new';
    expect(s.syncStamp('ha_url'), 1000000);
    await s.setHaToken('x');
    expect(s.syncStamp('ha_token'), 1000000);
    now = now.add(const Duration(seconds: 5));
    await s.setHaToken('x');
    expect(s.syncStamp('ha_token'), 1000000); // not really different
    // stamps survive a restart
    final again = await AppSettings.load(secrets: _Secrets());
    expect(again.syncStamp('ha_url'), 1000000);
  });

  test('take rules: newer, tie, older, t=0 with another value', () async {
    await setUpSettings({'ha_url': 'http://local', 'fm_server': 'https://fm'},
        {'ha_token': 'tok', 'fm_token': 'fmt'});
    s.haUrl = 'http://mine'; // t=1000000
    await s.setHaToken('mine'); // t=1000000
    reply = () async => _answer({
          'ha_url': ['http://srv', 1000000.0], // tie: local stays
          'ha_token': ['srv-tok', 999999.0], // older: local stays
          'fm_server': ['https://other', 5.0], // local t=0, differs: taken
          'fm_token': ['fmt', 7.0], // same value, newer: only the stamp
          'genius_token': ['g', 0.0], // t=0, local empty and t=0: differs, taken
        });
    await sync.sync();
    expect(s.haUrl, 'http://mine');
    expect(s.haToken, 'mine');
    expect(s.fmServer, 'https://other');
    expect(s.syncStamp('fm_server'), 5);
    expect(s.syncStamp('fm_token'), 7);
    expect(s.geniusToken, 'g');
    expect(s.syncStamp('genius_token'), 0);
  });

  test('newer value is applied silently: no echo sync, no t=now', () async {
    await setUpSettings({});
    final changes = <String>[];
    s.userChanges.listen(changes.add);
    final applied = <Set<String>>[];
    s.syncedKeys.listen(applied.add);
    var notified = 0;
    s.addListener(() => notified++);
    reply = () async => _answer({
          'ha_url': ['http://srv', 2000000.0],
          'ha_token': ['', 2000001.0], // a deliberate clearing spreads too
        });
    await s.setHaToken('old');
    now = now.add(const Duration(seconds: 1));
    await Future<void>.delayed(const Duration(milliseconds: 100)); // debounce fires
    expect(cmds.length, 1);
    expect(s.haUrl, 'http://srv');
    expect(s.syncStamp('ha_url'), 2000000);
    expect(s.haToken, '');
    expect(s.syncStamp('ha_token'), 2000001);
    expect(changes, ['ha_token']);
    expect(applied.single, {'ha_url', 'ha_token'});
    expect(notified, greaterThan(0));
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(cmds.length, 1, reason: 'applying must not trigger another sync');
  });

  test('a key the user changed while the sync ran is not overwritten, and another sync follows', () async {
    await setUpSettings({});
    final gate = Completer<String>();
    var n = 0;
    reply = () {
      n++;
      return n == 1 ? gate.future : Future.value(_answer({}));
    };
    final first = sync.sync();
    await Future<void>.delayed(Duration.zero);
    s.haUrl = 'http://typed'; // during the run
    gate.complete(_answer({
      'ha_url': ['http://srv', 9000000.0],
      'fm_token': ['t', 9000000.0],
    }));
    await first;
    expect(s.haUrl, 'http://typed');
    expect(s.fmToken, 't'); // other keys are taken
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(cmds.length, 2);
    expect(reqs[1]['ha_url'], {'v': 'http://typed', 't': 1000000});
  });

  test('one sync at a time; a request during a run runs again after it', () async {
    await setUpSettings({});
    final gate = Completer<String>();
    var n = 0;
    reply = () => ++n == 1 ? gate.future : Future.value(_answer({}));
    final a = sync.sync();
    final b = sync.sync();
    await Future<void>.delayed(Duration.zero);
    expect(cmds.length, 1);
    gate.complete(_answer({}));
    await Future.wait([a, b]);
    expect(cmds.length, 2);
  });

  test('minimum gaps: foreground 1 minute, opened 10 seconds', () async {
    await setUpSettings({});
    await sync.onConnected();
    await sync.onOpened();
    expect(cmds.length, 1);
    now = now.add(const Duration(seconds: 11));
    await sync.onOpened();
    expect(cmds.length, 2);
    now = now.add(const Duration(seconds: 30));
    await sync.onForeground();
    expect(cmds.length, 2);
    now = now.add(const Duration(seconds: 31));
    await sync.onForeground();
    expect(cmds.length, 3);
  });

  test('a failure keeps local values, logs no values, the next try works', () async {
    await setUpSettings({'ha_url': 'http://u'}, {'ha_token': 'SECRET-TOKEN'});
    reply = () async => throw StateError('boom SECRET-TOKEN');
    await sync.sync();
    expect(s.haUrl, 'http://u');
    expect(s.haToken, 'SECRET-TOKEN');
    expect(Diag.instance.lines.join('\n'), isNot(contains('SECRET-TOKEN')));
    expect(Diag.instance.lines.join('\n'), contains('settings sync failed'));
    reply = () async => 'garbage';
    await sync.sync(); // unreadable answer: also a failure
    expect(s.haUrl, 'http://u');
    reply = () async => _answer({'ha_url': ['http://srv', 5.0]});
    await sync.sync();
    expect(s.haUrl, 'http://srv');
  });

  test('the QR sets values with t=0 and never triggers a sync', () async {
    await setUpSettings({});
    final changes = <String>[];
    s.userChanges.listen(changes.add);
    await s.applyLocal('fm_server', 'https://qr');
    await s.applyLocal('fm_token', 'qrtok');
    expect(s.fmServer, 'https://qr');
    expect(s.fmToken, 'qrtok');
    expect(s.syncStamp('fm_token'), 0);
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(changes, isEmpty);
    expect(cmds, isEmpty);
  });

  test('disconnect wipes values and stamps and does not spread', () async {
    await setUpSettings({'ha_url': 'http://u'}, {'ha_token': 'tok'});
    s.haUrl = 'http://changed'; // a pending debounce
    final gate = Completer<String>();
    reply = () => gate.future;
    final running = sync.sync();
    await Future<void>.delayed(Duration.zero);
    // what App.disconnect does
    sync.cancel();
    for (final k in syncKeys) {
      await s.applyLocal(k, '');
    }
    gate.complete(_answer({'ha_url': ['http://srv', 9000000.0]}));
    await running;
    await Future<void>.delayed(const Duration(milliseconds: 80));
    for (final k in syncKeys) {
      expect(s.syncValue(k), '');
      expect(s.syncStamp(k), 0);
    }
    expect(s.fmServer, defaultFmServer);
    expect(cmds.length, 1, reason: 'no sync after the wipe, no stale answer applied');
  });

  test('device id: 8 hex, stable', () async {
    await setUpSettings({});
    expect(s.deviceId, matches(RegExp(r'^[0-9a-f]{8}$')));
    expect(s.deviceId, s.deviceId);
    final again = await AppSettings.load(secrets: _Secrets());
    expect(again.deviceId, s.deviceId);
  });
}
