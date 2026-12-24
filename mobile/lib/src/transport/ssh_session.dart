import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import 'ssh_store.dart';

export 'ssh_store.dart';

/// Same as Swift `sqt`: single quotes, `'` becomes `'\''`.
String shQuote(String s) => "'${s.replaceAll("'", "'\\''")}'";

/// Reconnect pause after the n-th failed attempt (n >= 1), as in the
/// desktop `SshMonitor`: min(30, 1 + 2n) seconds.
Duration sshBackoff(int attempt) =>
    Duration(seconds: (1 + 2 * attempt) < 30 ? 1 + 2 * attempt : 30);

enum SshPhase { connecting, online, reconnecting }

/// Connection state (like `SshMonitor.State`) plus the last error text.
class SshState {
  final SshPhase phase;
  final int attempt; // only meaningful for reconnecting
  final String? error;
  const SshState(this.phase, {this.attempt = 0, this.error});

  @override
  bool operator ==(Object other) =>
      other is SshState &&
      other.phase == phase &&
      other.attempt == attempt &&
      other.error == error;
  @override
  int get hashCode => Object.hash(phase, attempt, error);
  @override
  String toString() => 'SshState($phase, $attempt, $error)';
}

class SshException implements Exception {
  final String message;
  const SshException(this.message);
  @override
  String toString() => message;
}

/// Pinned host key differs from the one the server presented. Never
/// auto-accepted: the user has to forget the pinned key explicitly.
class SshHostKeyMismatch extends SshException {
  SshHostKeyMismatch(String expected, String got)
      : super('Ключ сервера змінився! Збережено $expected, сервер показав '
            '$got. Можливо, це підміна сервера (MITM). Якщо сервер '
            'переустановлено, натисніть «Забути ключ сервера».');
}

/// What [SshSession] needs from a live connection; the real one wraps an
/// `SSHClient`, tests use a fake.
abstract class SshLink {
  bool get isClosed;
  Future<void> get done;
  Future<void> ping();
  Future<SSHSession> execute(String cmd);
  Future<SftpClient> sftp();
  void close();
}

/// Opens a connection and authenticates. [verify] must be passed to
/// dartssh2 as `onVerifyHostKey`.
typedef SshConnector = Future<SshLink> Function(
    SshConfig cfg, SSHHostkeyVerifyHandler verify);

class _DartsshLink implements SshLink {
  final SSHClient client;
  _DartsshLink(this.client);
  @override
  bool get isClosed => client.isClosed;
  @override
  Future<void> get done => client.done;
  @override
  Future<void> ping() => client.ping();
  @override
  Future<SSHSession> execute(String cmd) => client.execute(cmd);
  @override
  Future<SftpClient> sftp() => client.sftp();
  @override
  void close() => client.close();
}

Future<SshLink> dartsshConnect(
    SshConfig cfg, SSHHostkeyVerifyHandler verify) async {
  final socket = await SSHSocket.connect(cfg.host, cfg.port,
      timeout: const Duration(seconds: 10));
  final client = SSHClient(
    socket,
    username: cfg.user,
    identities: SSHKeyPair.fromPem(cfg.privateKey),
    onVerifyHostKey: verify,
    keepAliveInterval: null, // SshSession pings itself and handles failures
  );
  try {
    await client.authenticated;
  } catch (_) {
    client.close();
    rethrow;
  }
  return _DartsshLink(client);
}

/// One long-lived SSH connection for the whole app, with a monitor that
/// mirrors the desktop `SshMonitor` (connecting / online / reconnecting(n)).
class SshSession with WidgetsBindingObserver {
  static final SshSession instance = SshSession();

  final SshConnector _connector;
  final SshConfigStore _store;
  final Stream<Object?>? _networkChanges;
  final Duration keepAliveInterval;
  final Duration pingTimeout;
  final Duration connectTimeout;
  final Duration Function(int attempt) _backoff;

  SshSession({
    SshConnector? connector,
    SshConfigStore? store,
    Stream<Object?>? networkChanges,
    this.keepAliveInterval = const Duration(seconds: 15),
    this.pingTimeout = const Duration(seconds: 8),
    this.connectTimeout = const Duration(seconds: 20),
    Duration Function(int attempt)? backoff,
  })  : _connector = connector ?? dartsshConnect,
        _store = store ?? PrefsSshStore(),
        _networkChanges = networkChanges,
        _backoff = backoff ?? sshBackoff;

  final ValueNotifier<SshState> state =
      ValueNotifier(const SshState(SshPhase.connecting));

  /// True when host and key are set (the library header shows the dot).
  final ValueNotifier<bool> configured = ValueNotifier(false);

  /// The link came back after being down.
  VoidCallback? onReconnected;

  SshConfig config = const SshConfig();

  SshLink? _link;
  Future<SshLink>? _connecting;
  SftpClient? _sftp;
  SshLink? _sftpFor;
  SshHostKeyMismatch? _mismatch;

  int _gen = 0; // bumped to cancel the running monitor loop
  int _attempt = 0;
  bool _paused = false;
  bool _started = false;
  bool _keepAliveInBackground = false;
  Completer<void>? _wake;
  StreamSubscription<Object?>? _netSub;

  /// Playback sets this while audio is playing so the monitor keeps running
  /// with the app in the background.
  bool get keepAliveInBackground => _keepAliveInBackground;
  set keepAliveInBackground(bool v) {
    _keepAliveInBackground = v;
    if (v && _paused) resume();
  }

  bool get isPaused => _paused;

  // ---- lifecycle ----

  /// Loads the saved config, hooks app lifecycle and network changes, and
  /// starts the monitor if SSH is configured.
  Future<void> start() async {
    if (_started) return;
    _started = true;
    WidgetsBinding.instance.addObserver(this);
    final nc = _networkChanges ?? Connectivity().onConnectivityChanged;
    _netSub = nc.listen((_) => _onNetworkChange());
    config = await _store.load();
    _applyConfigured();
    if (config.usable && !_paused) _startLoop();
  }

  Future<void> dispose() async {
    _started = false;
    _gen++;
    _wakeUp();
    WidgetsBinding.instance.removeObserver(this);
    await _netSub?.cancel();
    _drop();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.resumed:
        resume();
      case AppLifecycleState.paused:
      case AppLifecycleState.hidden:
      case AppLifecycleState.detached:
        pause();
      case AppLifecycleState.inactive:
        break; // dialogs, permission prompts, split screen: stay up
    }
  }

  /// Stops the monitor and drops the connection (Android kills the socket in
  /// the background anyway). No-op while [keepAliveInBackground] is set.
  void pause() {
    if (_keepAliveInBackground || _paused) return;
    _paused = true;
    _gen++;
    _wakeUp();
    _drop();
  }

  void resume() {
    if (!_paused) return;
    _paused = false;
    if (_started && config.usable) _startLoop();
  }

  /// Check right now (manual reconnect, network change, something failed).
  void checkNow() {
    if (!_started || _paused || !config.usable) return;
    _startLoop();
  }

  void _onNetworkChange() => checkNow();

  // ---- configuration ----

  /// Saves [c] and reconnects with it. Keeps the pinned host key only when
  /// host and port are unchanged.
  Future<void> configure(SshConfig c) async {
    final sameHost = c.host == config.host && c.port == config.port;
    if (!sameHost) {
      c = SshConfig(
          host: c.host,
          port: c.port,
          user: c.user,
          root: c.root,
          privateKey: c.privateKey,
          pinnedFingerprint: await _store.pinned(c.host, c.port));
    } else {
      c = c.copyWith(pinnedFingerprint: config.pinnedFingerprint);
    }
    await _store.save(c);
    final connChanged = !sameHost ||
        c.user != config.user ||
        c.privateKey != config.privateKey;
    config = c;
    _applyConfigured();
    if (connChanged) {
      _gen++;
      _wakeUp();
      _drop();
      _attempt = 0;
      _mismatch = null;
    }
    if (c.usable && _started && !_paused) {
      _startLoop();
    } else if (!c.usable) {
      _gen++;
      _wakeUp();
    }
  }

  Future<void> forgetHostKey() async {
    await _store.forgetPin(config.host, config.port);
    config = config.copyWith(clearPin: true);
    _mismatch = null;
    _drop();
    checkNow();
  }

  void _applyConfigured() {
    configured.value = config.usable;
  }

  // ---- connection ----

  Future<bool> _verify(String type, Uint8List fp) async {
    final got = utf8.decode(fp);
    final pinned = config.pinnedFingerprint;
    if (pinned == null) {
      // TOFU: first connection pins the key
      await _store.pin(config.host, config.port, got);
      config = config.copyWith(pinnedFingerprint: got);
      return true;
    }
    if (pinned == got) return true;
    _mismatch = SshHostKeyMismatch(pinned, got);
    return false;
  }

  /// The live link, connecting first if there is none. Concurrent callers
  /// share one connection attempt.
  Future<SshLink> link() {
    final l = _link;
    if (l != null && !l.isClosed) return Future.value(l);
    return _connecting ??= _connect().whenComplete(() => _connecting = null);
  }

  Future<SshLink> _connect() async {
    if (!config.usable) {
      throw const SshException('SSH не налаштовано: потрібні хост і ключ');
    }
    _mismatch = null;
    final attempt = _connector(config, _verify);
    final SshLink l;
    try {
      l = await attempt.timeout(connectTimeout);
    } on TimeoutException {
      attempt.then((late) => late.close(), onError: (_) {});
      throw const SshException('Час очікування підключення вийшов');
    } catch (e) {
      if (_mismatch != null) throw _mismatch!;
      throw SshException(describeSshError(e));
    }
    _link = l;
    void closed([Object? _]) {
      if (identical(_link, l)) {
        _link = null;
        _wakeUp(); // notice a dropped link immediately
      }
    }

    l.done.then(closed, onError: closed);
    return l;
  }

  void _drop() {
    final l = _link;
    _link = null;
    _sftp = null;
    _sftpFor = null;
    if (l != null && !l.isClosed) l.close();
  }

  // ---- monitor ----

  void _set(SshState s) {
    if (state.value != s) state.value = s;
  }

  void _startLoop() {
    final g = ++_gen;
    _wakeUp();
    final l = _link;
    if (l == null || l.isClosed) {
      if (_attempt == 0) _set(const SshState(SshPhase.connecting));
    }
    _loop(g);
  }

  Future<void> _loop(int g) async {
    while (g == _gen) {
      final err = await _check(g);
      if (g != _gen) return;
      Duration pause;
      if (err != null) {
        _attempt++;
        _set(SshState(SshPhase.reconnecting,
            attempt: _attempt, error: describeSshError(err)));
        if (err is SshHostKeyMismatch) return; // hard error: no retry loop
        pause = _backoff(_attempt);
      } else {
        final wasDown = _attempt > 0;
        _attempt = 0;
        _set(const SshState(SshPhase.online));
        if (wasDown) onReconnected?.call();
        pause = keepAliveInterval;
      }
      await _sleep(pause);
    }
  }

  /// Pings the live link, or connects if there is none / the ping failed.
  Future<Object?> _check(int g) async {
    try {
      final l = _link;
      if (l != null && !l.isClosed) {
        try {
          await l.ping().timeout(pingTimeout);
          return null;
        } catch (_) {
          if (g == _gen) _drop();
        }
      }
      await link();
      return null;
    } catch (e) {
      if (g == _gen) _drop();
      return e;
    }
  }

  Future<void> _sleep(Duration d) {
    final c = Completer<void>();
    final t = Timer(d, () {
      if (!c.isCompleted) c.complete();
    });
    _wake = c;
    return c.future.whenComplete(t.cancel);
  }

  void _wakeUp() {
    final c = _wake;
    if (c != null && !c.isCompleted) c.complete();
  }

  // ---- commands ----

  /// Runs [cmd], returns stdout. Throws [SshException] on non-zero exit or
  /// timeout, with the stderr tail in the message. [stdin], when given, is
  /// sent before stdin is closed (secrets must go this way, never into [cmd]:
  /// the command line is visible in `ps` on the server).
  Future<String> exec(String cmd,
      {Duration timeout = const Duration(seconds: 30), String? stdin}) async {
    final l = await link();
    final s = await l.execute(cmd);
    final out = BytesBuilder(copy: false);
    final err = BytesBuilder(copy: false);
    final subs = [s.stdout.listen(out.add), s.stderr.listen(err.add)];
    if (stdin != null) s.stdin.add(Uint8List.fromList(utf8.encode(stdin)));
    unawaited(s.stdin.close());
    try {
      final code = await () async {
        await Future.wait([for (final x in subs) x.asFuture<void>()]);
        return s.waitForExit();
      }()
          .timeout(timeout);
      if (code != 0) {
        throw SshException(_failText(cmd, code, err.takeBytes()));
      }
      return utf8.decode(out.takeBytes(), allowMalformed: true);
    } on TimeoutException {
      throw SshException('Команда не завершилась за ${timeout.inSeconds} с: '
          '${_short(cmd)}');
    } finally {
      for (final x in subs) {
        unawaited(x.cancel());
      }
      s.close();
    }
  }

  /// Streams stdout lines as they arrive. [stdin] (e.g. a Python script for
  /// `python3 -`) is sent first, then stdin is closed. Throws [SshException]
  /// at the end on non-zero exit. Cancelling the subscription closes the
  /// channel.
  Stream<String> execLines(String cmd, {String? stdin}) async* {
    final l = await link();
    final s = await l.execute(cmd);
    final err = BytesBuilder(copy: false);
    final errSub = s.stderr.listen(err.add);
    try {
      if (stdin != null) s.stdin.add(Uint8List.fromList(utf8.encode(stdin)));
      unawaited(s.stdin.close());
      yield* s.stdout
          .cast<List<int>>()
          .transform(const Utf8Decoder(allowMalformed: true))
          .transform(const LineSplitter());
      final code = await s.waitForExit(timeout: const Duration(seconds: 10));
      if (code != 0) {
        throw SshException(_failText(cmd, code, err.takeBytes()));
      }
    } finally {
      unawaited(errSub.cancel());
      s.close();
    }
  }

  /// SFTP client on the shared connection (cached per link).
  Future<SftpClient> get sftp async {
    final l = await link();
    if (_sftp == null || !identical(_sftpFor, l)) {
      _sftp = await l.sftp();
      _sftpFor = l;
    }
    return _sftp!;
  }

  /// Forgets the cached SFTP channel (it died while the connection is
  /// alive); the next [sftp] call opens a fresh one.
  void resetSftp() {
    final old = _sftp;
    _sftp = null;
    _sftpFor = null;
    // Closed, or every reset leaks a channel until the server's MaxSessions.
    if (old != null) unawaited(old.close().then((_) {}, onError: (_) {}));
  }

  static String _short(String cmd) =>
      cmd.length > 80 ? '${cmd.substring(0, 80)}…' : cmd;

  static String _failText(String cmd, int? code, Uint8List stderr) {
    var tail = utf8.decode(stderr, allowMalformed: true).trim();
    if (tail.length > 400) tail = tail.substring(tail.length - 400);
    final c = code == null ? 'без коду виходу' : 'код $code';
    return 'Команда завершилась ($c): ${_short(cmd)}'
        '${tail.isEmpty ? '' : '\n$tail'}';
  }
}

/// Human readable (Ukrainian) text for a connect/auth error.
String describeSshError(Object e) {
  if (e is SshException) return e.message;
  if (e is SSHAuthFailError) {
    return 'Сервер не прийняв ключ. Додайте публічний ключ у '
        '~/.ssh/authorized_keys на сервері.';
  }
  if (e is SSHHostkeyError) return 'Ключ сервера не пройшов перевірку';
  if (e is SocketException) {
    return 'Немає зв\'язку з сервером: ${e.message}'
        '${e.osError == null ? '' : ' (${e.osError!.message})'}';
  }
  if (e is TimeoutException) return 'Час очікування вийшов';
  return '$e';
}
