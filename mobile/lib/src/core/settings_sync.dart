import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart' show rootBundle;

import '../transport/ssh_session.dart';
import 'diagnostics.dart';
import 'settings.dart';

/// Keeps the shared settings (see [syncKeys]) equal on the Mac and the phone
/// through `shared/settings.py` on the music server. The request goes through
/// stdin (it holds tokens); nothing secret is ever logged.
///
/// Rules: one sync at a time (a change that arrives during a run triggers
/// another); a server value is taken when its stamp is newer than ours, or
/// when it differs and our stamp is 0; and only if the user has not touched
/// that key since the request left. A failed sync leaves everything as it was.
class SettingsSync {
  final AppSettings settings;
  final Future<String> Function(String cmd, String stdin) _run;
  final Future<String> Function() _loadScript;
  final DateTime Function() _now;
  final Duration debounce;

  StreamSubscription<String>? _sub;
  Timer? _timer;
  bool _running = false;
  bool _again = false;
  DateTime? _lastStart;
  int _gen = 0;

  SettingsSync(
    this.settings, {
    Future<String> Function(String cmd, String stdin)? run,
    Future<String> Function()? loadScript,
    DateTime Function()? now,
    this.debounce = const Duration(seconds: 1),
  })  : _run = run ??
            ((cmd, stdin) => SshSession.instance
                .exec(cmd, stdin: stdin, timeout: const Duration(seconds: 20))),
        _loadScript =
            loadScript ?? (() => rootBundle.loadString('assets/settings.py')),
        _now = now ?? DateTime.now {
    _sub = settings.userChanges.listen((_) => _schedule());
  }

  static const command = 'python3 - --sync';

  void _schedule() {
    _timer?.cancel();
    _timer = Timer(debounce, () => unawaited(sync()));
  }

  /// SSH just came up.
  Future<void> onConnected() => sync();

  /// The app came to the foreground: at most once a minute.
  Future<void> onForeground() => sync(minGap: const Duration(minutes: 1));

  /// Settings or the output chooser opened: at most once per 10 s.
  Future<void> onOpened() => sync(minGap: const Duration(seconds: 10));

  /// Forgets what is waiting and what is running (disconnect): a result that
  /// is still on its way is dropped.
  void cancel() {
    _gen++;
    _timer?.cancel();
    _timer = null;
    _again = false;
  }

  void dispose() {
    cancel();
    _sub?.cancel();
  }

  /// Runs a sync now (or right after the running one). Never throws.
  Future<void> sync({Duration? minGap}) async {
    final last = _lastStart;
    if (minGap != null && last != null && _now().difference(last) < minGap) {
      return;
    }
    if (_running) {
      _again = true;
      return;
    }
    _running = true;
    try {
      do {
        _again = false;
        _lastStart = _now();
        await _once();
      } while (_again);
    } finally {
      _running = false;
    }
  }

  Future<void> _once() async {
    final gen = _gen;
    try {
      final revs = {for (final k in syncKeys) k: settings.syncRev(k)};
      final req = {
        for (final k in syncKeys)
          k: {'v': settings.syncValue(k), 't': settings.syncStamp(k)},
      };
      final payload = base64.encode(utf8.encode(jsonEncode(req)));
      final script = await _loadScript();
      final out = await _run(command, 'FBS_PAYLOAD = "$payload"\n$script');
      if (gen != _gen) return;
      final take = <String, ({String v, double t})>{};
      for (final line in const LineSplitter().convert(out).reversed) {
        final s = line.trim();
        if (!s.startsWith('{')) continue;
        final j = jsonDecode(s);
        if (j is! Map) throw const FormatException('answer');
        for (final k in syncKeys) {
          final e = j[k];
          if (e is! Map || e['v'] is! String || e['t'] is! num) continue;
          final v = e['v'] as String, t = (e['t'] as num).toDouble();
          final lt = settings.syncStamp(k);
          if (settings.syncRev(k) != revs[k]) continue; // the user was faster
          if (t > lt || (v != settings.syncValue(k) && lt == 0)) {
            take[k] = (v: v, t: t);
          }
        }
        await settings.applySynced(take);
        return;
      }
      throw const FormatException('no answer');
    } catch (e) {
      // no values here, ever
      Diag.instance.log('settings sync failed (${e.runtimeType})');
    }
  }
}
