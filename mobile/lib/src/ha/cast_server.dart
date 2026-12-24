import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart' show rootBundle;

import '../core/track.dart';
import '../transport/ssh_session.dart';

/// What [HaOutput] needs: a URL the speaker can fetch a track from.
abstract class CastUrls {
  Future<Uri> urlFor(Track track);

  /// The last URL did not work: start the server again next time.
  void invalidate();
}

class _Info {
  final Uri base;
  final String secret;
  const _Info(this.base, this.secret);
}

/// Starts `shared/cast_server.py` on the music server (over SSH, like the
/// scanner) and signs URLs for it.
class CastServer implements CastUrls {
  final String Function() _root;
  final Future<String> Function(String cmd) _run;
  final Future<String> Function() _loadScript;
  final DateTime Function() _now;
  final String Function() _configKey;
  final Duration validity;

  /// Our device id; goes into the URL as `?by=`. The server ignores it.
  final String? Function() _deviceId;

  CastServer({
    String? Function()? deviceId,
    String Function()? root,
    Future<String> Function(String cmd)? run,
    Future<String> Function()? loadScript,
    DateTime Function()? now,
    String Function()? configKey,
    this.validity = const Duration(hours: 24),
  })  : _deviceId = deviceId ?? (() => null),
        _root = root ?? (() => SshSession.instance.config.root),
        _run = run ?? ((cmd) => SshSession.instance.exec(cmd)),
        _loadScript =
            loadScript ?? (() => rootBundle.loadString('assets/cast_server.py')),
        _now = now ?? DateTime.now,
        _configKey = configKey ?? _sshKey;

  Future<_Info>? _info;
  String? _infoKey;

  /// Any change of server, user, key or music root invalidates the saved
  /// base URL and secret.
  static String _sshKey() {
    final c = SshSession.instance.config;
    return '${c.host}|${c.port}|${c.user}|${c.root}|${c.privateKey.hashCode}';
  }

  /// Same heredoc form as the scanner.
  static String buildCommand(String script, String root) =>
      "python3 - ${shQuote(root)} <<'FBS_PY'\n$script\nFBS_PY";

  Future<_Info> _start() async {
    final out = await _run(buildCommand(await _loadScript(), _root()));
    for (final line in const LineSplitter().convert(out).reversed) {
      final s = line.trim();
      if (!s.startsWith('{')) continue;
      try {
        final j = jsonDecode(s);
        if (j is Map && j['base'] is String && j['secret'] is String) {
          return _Info(Uri.parse(j['base'] as String), j['secret'] as String);
        }
      } catch (_) {}
    }
    throw const SshException('Сервер для колонки не відповів');
  }

  @override
  Future<Uri> urlFor(Track track) async {
    final key = '${_configKey()}|${_root()}';
    if (_infoKey != key) _info = null;
    _infoKey = key;
    final f = _info ??= _start();
    final _Info info;
    try {
      info = await f;
    } catch (_) {
      if (identical(_info, f)) _info = null;
      rethrow;
    }
    return sign(info.base, info.secret, track.path,
        _now().add(validity).millisecondsSinceEpoch ~/ 1000,
        by: _deviceId());
  }

  @override
  void invalidate() => _info = null;

  /// `<base>/<sig>/<exp>/<base64url(path)>.<ext>`, see cast_server.py.
  static Uri sign(Uri base, String secret, String path, int exp, {String? by}) {
    final mac = Hmac(sha256, utf8.encode(secret))
        .convert(utf8.encode('$exp\n$path'))
        .toString();
    final name = base64Url.encode(utf8.encode(path)).replaceAll('=', '');
    final dot = path.lastIndexOf('.');
    final ext = dot < 0
        ? ''
        : path.substring(dot + 1).toLowerCase().replaceAll(RegExp('[^a-z0-9]'), '');
    return base.replace(
        path: '/$mac/$exp/$name${ext.isEmpty ? '' : '.$ext'}',
        queryParameters: by == null || by.isEmpty ? null : {'by': by});
  }
}
