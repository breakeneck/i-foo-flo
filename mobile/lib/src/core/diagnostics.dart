import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../transport/ssh_session.dart';

/// Debug diagnostics: a bounded in-memory log, uncaught-error capture, and a
/// report appended to a log file on the music server over SSH.
class Diag {
  static final Diag instance = Diag._();
  Diag._();

  static const maxLines = 500;

  final List<String> lines = [];
  final DateTime started = DateTime.now();
  String device = 'unknown';

  void log(String msg) {
    final t = DateTime.now().difference(started).inMilliseconds / 1000.0;
    lines.add('[${t.toStringAsFixed(2)}s] $msg');
    if (lines.length > maxLines) lines.removeRange(0, lines.length - maxLines);
    debugPrint('FOOFLOO: ${lines.last}');
  }

  /// Sends the buffered lines to the server. Without SSH, or when it fails,
  /// the lines stay in the buffer.
  Future<void> flush({String? reason}) async {
    if (reason != null) log('flush: $reason');
    if (!SshSession.instance.configured.value) return;
    try {
      final text = '=== ${DateTime.now().toIso8601String()} $device\n'
          '${lines.join('\n')}\n';
      await SshSession.instance
          .execLines('mkdir -p ~/.cache && cat >> ~/.cache/foofloo-diag.log',
              stdin: text)
          .drain<void>()
          .timeout(const Duration(seconds: 8));
      lines.clear();
    } catch (e) {
      log('ssh report failed: $e');
    }
  }

  /// Wrap runApp: every uncaught async error gets logged and reported.
  static void runGuarded(void Function() body) {
    runZonedGuarded(() {
      body();
    }, (e, st) {
      instance.log('UNCAUGHT: $e');
      instance.log('STACK: ${st.toString().split('\n').take(6).join(' | ')}');
      instance.flush(reason: 'uncaught error');
    });
  }
}

/// Model name of this device (best effort).
Future<String> deviceName() async {
  try {
    final out = await Process.run('getprop', ['ro.product.model']);
    final m = (out.stdout as String).trim();
    if (m.isNotEmpty) return m;
  } catch (_) {}
  return Platform.localHostname;
}
