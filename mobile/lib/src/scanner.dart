import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart' show rootBundle;

import 'diagnostics.dart';
import 'transport/ssh_session.dart';

/// One track as printed by `shared/scan.py` (one JSON object per line).
/// artist/title/album/folder are already derived from the path and
/// overridden by embedded tags; the client does no parsing of its own.
class ScanTrack {
  final String path;
  final String title;
  final String artist;
  final String album;
  final String folder;
  final int duration;
  final String? lyrics;
  const ScanTrack({
    required this.path,
    this.title = '',
    this.artist = '',
    this.album = '',
    this.folder = '',
    this.duration = 0,
    this.lyrics,
  });
}

/// Parses one output line of `scan.py`; null for blank/garbage lines or
/// objects without a path (the desktop skips those the same way).
ScanTrack? parseScanLine(String line) {
  final s = line.trim();
  if (s.isEmpty || !s.startsWith('{')) return null;
  try {
    final j = jsonDecode(s);
    if (j is! Map) return null;
    final p = j['p'];
    if (p is! String || p.isEmpty) return null;
    String str(String k) => j[k] is String ? j[k] as String : '';
    final d = j['duration'];
    return ScanTrack(
      path: p,
      title: str('title'),
      artist: str('artist'),
      album: str('album'),
      folder: str('folder'),
      duration: d is num ? d.toInt() : 0,
      lyrics: j['lyrics'] is String ? j['lyrics'] as String : null,
    );
  } catch (_) {
    return null;
  }
}

/// Same heredoc form as the desktop `scanRemote` (Library.swift):
/// `python3 - '<root>' ['<sub>'] <<'FBS_PY'\n<script>\nFBS_PY`.
String buildScanCommand(String script, String root, [String? sub]) {
  final args = shQuote(root) + (sub == null ? '' : ' ${shQuote(sub)}');
  return "python3 - $args <<'FBS_PY'\n$script\nFBS_PY";
}

const scanTimeout = Duration(seconds: 300);

Future<String> loadScanScript() => rootBundle.loadString('assets/scan.py');

/// Runs `scan.py` on the server and returns every track it printed.
/// [onProgress] gets the running track count. [sub] limits the walk to one
/// folder (names are still derived relative to [root]). [run] and [loadScript]
/// exist for tests; by default the SSH session and the bundled asset are used.
/// Throws on SSH failure or timeout; an empty list is a valid (suspicious)
/// result that the caller must not treat as "library is empty".
Future<List<ScanTrack>> scanLibrary({
  required String root,
  String? sub,
  void Function(int count)? onProgress,
  Stream<String> Function(String cmd)? run,
  Future<String> Function()? loadScript,
  Duration timeout = scanTimeout,
}) async {
  final script = await (loadScript ?? loadScanScript)();
  final cmd = buildScanCommand(script, root, sub);
  final lines = (run ?? SshSession.instance.execLines)(cmd);
  final out = <ScanTrack>[];
  final sub0 = lines.listen((l) {
    final t = parseScanLine(l);
    if (t == null) return;
    out.add(t);
    if (onProgress != null && out.length % 25 == 0) onProgress(out.length);
  });
  try {
    await sub0.asFuture<void>().timeout(timeout);
  } on TimeoutException {
    throw SshException('Скан не завершився за ${timeout.inSeconds} с');
  } finally {
    unawaited(sub0.cancel());
  }
  onProgress?.call(out.length);
  Diag.instance.log('scan ok: ${out.length} tracks');
  return out;
}
