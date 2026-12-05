import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:foofloo/src/transport/setup_qr.dart';
import 'package:foofloo/src/transport/ssh_keys.dart';
import 'package:foofloo/src/transport/ssh_session.dart';

class MemStore implements SshConfigStore {
  SshConfig cfg;
  final pins = <String, String>{};
  MemStore(this.cfg);
  @override
  Future<SshConfig> load() async => cfg.copyWith(
      pinnedFingerprint: pins['${cfg.host}:${cfg.port}'], clearPin: !pins.containsKey('${cfg.host}:${cfg.port}'));
  @override
  Future<void> save(SshConfig c) async => cfg = c;
  @override
  Future<String?> pinned(String h, int p) async => pins['$h:$p'];
  @override
  Future<void> pin(String h, int p, String f) async => pins['$h:$p'] = f;
  @override
  Future<void> forgetPin(String h, int p) async => pins.remove('$h:$p');
  @override
  Future<void> saveFm(String? s, String? t) async {}
}

class FakeLink implements SshLink {
  bool closed = false;
  bool pingFails = false;
  final _done = Completer<void>();
  @override
  bool get isClosed => closed;
  @override
  Future<void> get done => _done.future;
  @override
  Future<void> ping() async {
    if (pingFails) throw StateError('ping failed');
  }

  @override
  Future<SSHSession> execute(String cmd) => throw UnimplementedError();
  @override
  Future<SftpClient> sftp() => throw UnimplementedError();
  @override
  void close() {
    closed = true;
    if (!_done.isCompleted) _done.complete();
  }
}

Future<void> until(bool Function() ok) async {
  for (var i = 0; i < 400 && !ok(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  expect(ok(), isTrue, reason: 'condition not reached in time');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('shQuote matches Swift sqt', () {
    expect(shQuote('abc'), "'abc'");
    expect(shQuote(''), "''");
    expect(shQuote("it's"), "'it'\\''s'");
    expect(shQuote("a b/c;d"), "'a b/c;d'");
  });

  test('backoff is min(30, 1+2n)', () {
    expect([for (var n = 1; n <= 16; n++) sshBackoff(n).inSeconds],
        [3, 5, 7, 9, 11, 13, 15, 17, 19, 21, 23, 25, 27, 29, 30, 30]);
  });

  group('keys and QR', () {
    final k = generateEd25519Key('foofloo@test');
    test('generated key round-trips through dartssh2', () {
      expect(k.privatePem, contains('BEGIN OPENSSH PRIVATE KEY'));
      expect(k.publicLine, startsWith('ssh-ed25519 AAAA'));
      expect(k.publicLine, endsWith(' foofloo@test'));
      expect(publicLineFromPem(k.privatePem), k.publicLine);
      // signing works with the parsed key
      final pair = SSHKeyPair.fromPem(k.privatePem).first;
      expect(pair.sign(Uint8List.fromList([1, 2, 3])), isNotNull);
    });

    String qr(Map<String, Object?> m) => jsonEncode(m);
    final base = {
      'v': 1,
      'host': 'h.example',
      'port': 2222,
      'user': 'u',
      'root': '/m',
      'key': k.privatePem,
      'fmServer': 'https://fm.example',
      'fmToken': 't',
    };

    test('parses a full payload', () {
      final c = parseSetupQr(qr(base))!;
      expect(c.host, 'h.example');
      expect(c.port, 2222);
      expect(c.user, 'u');
      expect(c.root, '/m');
      expect(c.fmServer, 'https://fm.example');
      expect(c.fmToken, 't');
      expect(publicLineFromPem(c.key), k.publicLine);
    });

    test('defaults for optional fields', () {
      final c = parseSetupQr(qr({'v': 1, 'host': 'h', 'key': k.privatePem}))!;
      expect(c.port, 22);
      expect(c.user, 'server');
      expect(c.root, '/home/server/hdd/media/Music');
      expect(c.fmToken, isNull);
    });

    test('rejects bad payloads', () {
      expect(parseSetupQr('nope'), isNull);
      expect(parseSetupQr('[]'), isNull);
      expect(parseSetupQr(qr({...base, 'v': 2})), isNull);
      expect(parseSetupQr(qr({...base, 'host': ''})), isNull);
      expect(parseSetupQr(qr({...base, 'port': 70000})), isNull);
      expect(parseSetupQr(qr({...base, 'key': 'not a key'})), isNull);
      expect(parseSetupQr(qr({...base}..remove('key'))), isNull);
    });
  });

  group('state machine', () {
    late MemStore store;
    late List<FakeLink> links;
    late int connects;
    late bool failConnect;
    late StreamController<Object?> net;
    late SshSession s;
    String fpToOffer = 'SHA256:aaa';

    SshSession make({bool keepBg = false}) {
      return SshSession(
        store: store,
        networkChanges: net.stream,
        keepAliveInterval: const Duration(milliseconds: 30),
        pingTimeout: const Duration(milliseconds: 100),
        connectTimeout: const Duration(milliseconds: 200),
        backoff: (_) => const Duration(milliseconds: 20),
        connector: (cfg, verify) async {
          connects++;
          if (failConnect) throw StateError('refused');
          final ok = await verify('ssh-ed25519', Uint8List.fromList(utf8.encode(fpToOffer)));
          if (!ok) throw SSHHostkeyError('Hostkey verification failed');
          final l = FakeLink();
          links.add(l);
          return l;
        },
      );
    }

    setUp(() {
      store = MemStore(const SshConfig(host: 'h', privateKey: 'k'));
      links = [];
      connects = 0;
      failConnect = false;
      fpToOffer = 'SHA256:aaa';
      net = StreamController<Object?>.broadcast();
      s = make();
    });
    tearDown(() async {
      await s.dispose();
      await net.close();
    });

    test('connecting -> online, TOFU pins the key', () async {
      expect(s.state.value.phase, SshPhase.connecting);
      await s.start();
      await until(() => s.state.value.phase == SshPhase.online);
      expect(s.config.pinnedFingerprint, 'SHA256:aaa');
      expect(store.pins['h:22'], 'SHA256:aaa');
      expect(s.configured.value, isTrue);
    });

    test('unconfigured: monitor stays idle', () async {
      store.cfg = const SshConfig();
      await s.start();
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(connects, 0);
      expect(s.configured.value, isFalse);
    });

    test('failure -> reconnecting(n) -> online, onReconnected fires', () async {
      failConnect = true;
      var back = 0;
      s.onReconnected = () => back++;
      await s.start();
      await until(() => s.state.value.phase == SshPhase.reconnecting && s.state.value.attempt >= 3);
      expect(s.state.value.error, isNotNull);
      failConnect = false;
      await until(() => s.state.value.phase == SshPhase.online);
      expect(back, 1);
      expect(s.state.value.error, isNull);
    });

    test('dead link (ping fails) is replaced', () async {
      await s.start();
      await until(() => s.state.value.phase == SshPhase.online);
      links.first.pingFails = true;
      await until(() => links.length >= 2);
      expect(links.first.closed, isTrue);
      await until(() => s.state.value.phase == SshPhase.online);
    });

    test('network change checks immediately', () async {
      final slow = SshSession(
        store: store,
        networkChanges: net.stream,
        keepAliveInterval: const Duration(minutes: 10),
        backoff: (_) => const Duration(minutes: 10),
        connector: (cfg, verify) async {
          connects++;
          await verify('ssh-ed25519', Uint8List.fromList(utf8.encode(fpToOffer)));
          final l = FakeLink();
          links.add(l);
          return l;
        },
      );
      await slow.start();
      await until(() => slow.state.value.phase == SshPhase.online);
      links.first.pingFails = true;
      net.add(['wifi']);
      await until(() => links.length == 2);
      await slow.dispose();
    });

    test('pause stops the monitor, resume restarts it', () async {
      await s.start();
      await until(() => s.state.value.phase == SshPhase.online);
      s.pause();
      expect(links.first.closed, isTrue);
      final n = connects;
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(connects, n);
      s.resume();
      await until(() => connects == n + 1);
      await until(() => s.state.value.phase == SshPhase.online);
    });

    test('keepAliveInBackground ignores pause', () async {
      await s.start();
      await until(() => s.state.value.phase == SshPhase.online);
      s.keepAliveInBackground = true;
      s.pause();
      expect(s.isPaused, isFalse);
      expect(links.first.closed, isFalse);
    });

    test('host key mismatch is a hard error, not retried or accepted', () async {
      store.pins['h:22'] = 'SHA256:aaa';
      fpToOffer = 'SHA256:evil';
      await s.start();
      await until(() => s.state.value.error != null);
      expect(s.state.value.error, contains('Ключ сервера змінився'));
      final n = connects;
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(connects, n); // loop stopped
      expect(s.config.pinnedFingerprint, 'SHA256:aaa'); // not replaced
      // after forgetting, the new key is pinned (TOFU again)
      await s.forgetHostKey();
      await until(() => s.state.value.phase == SshPhase.online);
      expect(s.config.pinnedFingerprint, 'SHA256:evil');
    });
  });
}
