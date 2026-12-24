import 'dart:async';

import 'package:dartssh2/dartssh2.dart';
import 'package:just_audio/just_audio.dart';

import '../core/diagnostics.dart';
import 'sftp_pipeline.dart';
import 'ssh_session.dart';

/// Content type by file extension (ExoPlayer needs a correct one).
String audioContentType(String path) {
  final dot = path.lastIndexOf('.');
  final ext = dot < 0 ? '' : path.substring(dot + 1).toLowerCase();
  switch (ext) {
    case 'mp3':
      return 'audio/mpeg';
    case 'flac':
      return 'audio/flac';
    case 'm4a':
    case 'm4b':
    case 'alac':
      return 'audio/mp4';
    case 'aac':
      return 'audio/aac';
    case 'ogg':
      return 'audio/ogg';
    case 'opus':
      return 'audio/opus';
    case 'wav':
      return 'audio/wav';
    case 'aiff':
    case 'aif':
      return 'audio/aiff';
    default:
      return 'audio/mpeg';
  }
}

/// Resolves a player range request ([start] inclusive, [end] exclusive, both
/// optional) against [length]; the result is clamped to the file.
({int start, int end}) resolveRange(int? start, int? end, int length) {
  final s = (start ?? 0).clamp(0, length);
  final e = (end ?? length).clamp(s, length);
  return (start: s, end: e);
}

/// just_audio source that reads a file from the music server over SFTP on the
/// shared SSH connection: `request(start, end)` is an offset read, so seeking
/// needs no `tail | head` tricks.
///
/// The handle and the size are fetched once (stat and open in parallel) and
/// shared by every range request of this source; [close] releases the handle.
class SftpAudioSource extends StreamAudioSource {
  final String path;
  final SshSession _session;
  final Duration onlineWait;
  final Duration freshGrace;
  Future<({SftpFile file, int length})>? _open;
  final Stopwatch _age = Stopwatch()..start();

  SftpAudioSource(this.path,
      {super.tag,
      SshSession? session,
      this.onlineWait = const Duration(seconds: 15),
      this.freshGrace = const Duration(seconds: 2)})
      : _session = session ?? SshSession.instance;

  /// Starts opening in the background so the player's first request finds it
  /// ready.
  void warmUp() => unawaited(_handle().then((_) {}, onError: (_) {}));

  Future<({SftpFile file, int length})> _handle() {
    final cached = _open;
    if (cached != null) return cached;
    final f = _openOnce();
    _open = f;
    f.then((_) {}, onError: (_) {
      if (identical(_open, f)) _open = null; // the next request tries again
    });
    return f;
  }

  Future<({SftpFile file, int length})> _openOnce() async {
    for (var attempt = 0;; attempt++) {
      try {
        final sftp = await _session.sftp;
        // Both requests go out together; a failure of one must not leak the
        // handle of the other.
        final statF = sftp.stat(path);
        final openF = sftp.open(path);
        SftpFile? file;
        try {
          final attrs = await statF;
          file = await openF;
          final n = attrs.size;
          if (n == null) throw SshException('Невідомий розмір файлу: $path');
          Diag.instance.log('sftp opened $path ($n bytes) '
              '${_age.elapsedMilliseconds} ms after creation');
          return (file: file, length: n);
        } catch (_) {
          file ??= await openF.then<SftpFile?>((f) => f, onError: (_) => null);
          if (file != null) unawaited(file.close().catchError((_) {}));
          rethrow;
        }
      } catch (e) {
        if (attempt > 0 || e is SshException || !shouldResetChannel(e)) {
          rethrow;
        }
        Diag.instance.log('sftp open failed, reopening channel: $e');
        _session.resetSftp();
      }
    }
  }

  Future<void> close() async {
    final f = _open;
    _open = null;
    if (f == null) return;
    try {
      await (await f).file.close();
    } catch (_) {}
  }

  /// Waits for a connection that is really alive after a failure: asks the
  /// monitor to check at once and does not trust an `online` that was true
  /// before the failure, until the check has had time to notice.
  Future<void> _waitFresh() async {
    _session.checkNow();
    final started = DateTime.now();
    final deadline = started.add(onlineWait);
    var sawDown = _session.state.value.phase != SshPhase.online;
    while (DateTime.now().isBefore(deadline)) {
      final online = _session.state.value.phase == SshPhase.online;
      if (!online) sawDown = true;
      if (online &&
          (sawDown || DateTime.now().difference(started) > freshGrace)) {
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
  }

  @override
  Future<StreamAudioResponse> request([int? start, int? end]) async {
    final length = (await _handle()).length;
    final r = resolveRange(start, end, length);
    Diag.instance.log('sftp request $path ${r.start}-${r.end} of $length, '
        '${_age.elapsedMilliseconds} ms after creation');
    return StreamAudioResponse(
      sourceLength: length,
      contentLength: r.end - r.start,
      offset: r.start,
      stream: _read(r.start, r.end),
      contentType: audioContentType(path),
    );
  }

  /// Streams [start, end). If the channel dies mid-read it waits for a live
  /// connection and continues from the offset already delivered; as long as
  /// bytes keep arriving between failures it goes on, [maxStalls] failures in
  /// a row without a single new byte end it.
  Stream<List<int>> _read(int start, int end) async* {
    var pos = start;
    var stalls = 0;
    var first = true;
    while (pos < end) {
      final before = pos;
      try {
        final h = await _handle();
        await for (final chunk in pipelinedRead(h.file, pos, end)) {
          if (first) {
            first = false;
            Diag.instance.log('sftp first bytes of $start-$end, '
                '${_age.elapsedMilliseconds} ms after creation');
          }
          pos += chunk.length;
          yield chunk;
        }
        return;
      } catch (e) {
        if (!shouldResetChannel(e)) rethrow;
        stalls = pos > before ? 1 : stalls + 1;
        if (stalls > maxStalls) rethrow;
        Diag.instance.log('sftp read failed at $pos, retry $stalls: $e');
        _open = null;
        _session.resetSftp();
        await _waitFresh();
      }
    }
  }

  static const maxStalls = 3;
}

/// A server answer such as "no such file" is final; only a dead channel or
/// connection is worth a new channel.
bool shouldResetChannel(Object e) => e is! SftpStatusError;
