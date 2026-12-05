import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'setup_qr.dart';

/// Everything the SSH layer needs to connect.
class SshConfig {
  final String host;
  final int port;
  final String user;
  final String root;

  /// OpenSSH ed25519 private key PEM ('' = none yet).
  final String privateKey;

  /// Pinned host key (`SHA256:<base64>`), null until first connect (TOFU).
  final String? pinnedFingerprint;

  const SshConfig({
    this.host = '',
    this.port = defaultSshPort,
    this.user = defaultSshUser,
    this.root = defaultSshRoot,
    this.privateKey = '',
    this.pinnedFingerprint,
  });

  bool get usable => host.isNotEmpty && privateKey.isNotEmpty;

  SshConfig copyWith({
    String? host,
    int? port,
    String? user,
    String? root,
    String? privateKey,
    String? pinnedFingerprint,
    bool clearPin = false,
  }) =>
      SshConfig(
        host: host ?? this.host,
        port: port ?? this.port,
        user: user ?? this.user,
        root: root ?? this.root,
        privateKey: privateKey ?? this.privateKey,
        pinnedFingerprint:
            clearPin ? null : (pinnedFingerprint ?? this.pinnedFingerprint),
      );
}

/// Persistence for [SshConfig]. Abstract so tests can use memory.
abstract class SshConfigStore {
  Future<SshConfig> load();

  /// Saves host/port/user/root and the key. The pinned fingerprint is kept
  /// per host:port, so changing the host does not reuse another host's pin.
  Future<void> save(SshConfig c);
  Future<String?> pinned(String host, int port);
  Future<void> pin(String host, int port, String fingerprint);
  Future<void> forgetPin(String host, int port);
  Future<void> saveFm(String? server, String? token);
}

/// Host/port/user/root in shared_preferences; private key and FM token in
/// flutter_secure_storage.
class PrefsSshStore implements SshConfigStore {
  static const _secure = FlutterSecureStorage();
  static String _pinKey(String h, int p) => 'ssh_hostkey:$h:$p';

  @override
  Future<SshConfig> load() async {
    final p = await SharedPreferences.getInstance();
    String key = '';
    try {
      key = await _secure.read(key: 'ssh_key') ?? '';
    } catch (_) {}
    final host = p.getString('ssh_host') ?? '';
    final port = p.getInt('ssh_port') ?? defaultSshPort;
    return SshConfig(
      host: host,
      port: port,
      user: p.getString('ssh_user') ?? defaultSshUser,
      root: p.getString('ssh_root') ?? defaultSshRoot,
      privateKey: key,
      pinnedFingerprint: p.getString(_pinKey(host, port)),
    );
  }

  @override
  Future<void> save(SshConfig c) async {
    final p = await SharedPreferences.getInstance();
    await p.setString('ssh_host', c.host);
    await p.setInt('ssh_port', c.port);
    await p.setString('ssh_user', c.user);
    await p.setString('ssh_root', c.root);
    if (c.privateKey.isEmpty) {
      await _secure.delete(key: 'ssh_key');
    } else {
      await _secure.write(key: 'ssh_key', value: c.privateKey);
    }
  }

  @override
  Future<String?> pinned(String host, int port) async =>
      (await SharedPreferences.getInstance()).getString(_pinKey(host, port));

  @override
  Future<void> pin(String host, int port, String fingerprint) async {
    final p = await SharedPreferences.getInstance();
    await p.setString(_pinKey(host, port), fingerprint);
  }

  @override
  Future<void> forgetPin(String host, int port) async {
    final p = await SharedPreferences.getInstance();
    await p.remove(_pinKey(host, port));
  }

  @override
  Future<void> saveFm(String? server, String? token) async {
    final p = await SharedPreferences.getInstance();
    if (server != null) await p.setString('fm_server', server);
    if (token != null) await _secure.write(key: 'fm_token', value: token);
  }
}
