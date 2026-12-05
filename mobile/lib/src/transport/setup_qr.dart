import 'dart:convert';

import 'package:dartssh2/dartssh2.dart';

/// Default connection values (no host: it is never hard-coded).
const defaultSshPort = 22;
const defaultSshUser = 'server';
const defaultSshRoot = '/home/server/hdd/media/Music';

/// Payload of the setup QR shown by the desktop app ("Підключити телефон"):
///
/// ```json
/// {"v":1,"host":"…","port":22,"user":"server","root":"/…/Music",
///  "key":"<OpenSSH private key PEM>","fmServer":"https://…","fmToken":"…"}
/// ```
/// Required: `v` == 1, `host`, `key` (unencrypted OpenSSH PEM). Optional:
/// `port` (default 22, number or numeric string), `user`, `root`, `fmServer`,
/// `fmToken`. Unknown fields are ignored.
class SetupConfig {
  final String host;
  final int port;
  final String user;
  final String root;
  final String key;
  final String? fmServer;
  final String? fmToken;
  const SetupConfig({
    required this.host,
    required this.port,
    required this.user,
    required this.root,
    required this.key,
    this.fmServer,
    this.fmToken,
  });
}

/// Parses the QR text; returns null for anything that is not a valid payload.
SetupConfig? parseSetupQr(String text) {
  try {
    final j = jsonDecode(text.trim());
    if (j is! Map || j['v'] != 1) return null;
    final host = _str(j['host']);
    final key = _str(j['key']);
    if (host == null || key == null) return null;
    final portRaw = j['port'];
    final port = portRaw == null
        ? defaultSshPort
        : portRaw is int
            ? portRaw
            : int.tryParse('$portRaw');
    if (port == null || port < 1 || port > 65535) return null;
    final pairs = SSHKeyPair.fromPem(key);
    if (pairs.isEmpty) return null;
    return SetupConfig(
      host: host,
      port: port,
      user: _str(j['user']) ?? defaultSshUser,
      root: _str(j['root']) ?? defaultSshRoot,
      key: key,
      fmServer: _str(j['fmServer']),
      fmToken: _str(j['fmToken']),
    );
  } catch (_) {
    return null;
  }
}

String? _str(Object? v) {
  if (v is! String) return null;
  final s = v.trim();
  return s.isEmpty ? null : s;
}
