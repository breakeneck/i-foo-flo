import 'dart:async';

import 'package:dartssh2/dartssh2.dart';
import 'package:just_audio/just_audio.dart';

import '../diagnostics.dart';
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
class SftpAudioSource extends StreamAudioSource {
  final String path;
  final SshSession _session;
  final Duration onlineWait;
  int? _length;

  SftpAudioSource(this.path,
      {super.tag,
      SshSession? session,
      this.onlineWait = const Duration(seconds: 15)})
      : _session = session ?? SshSession.instance;

  Future<SftpClient> _client() => _session.sftp;

  Future<int> _size() async {
    final cached = _length;
    if (cached != null) return cached;
    for (var attempt = 0;; attempt++) {
      try {
        final st = await (await _client()).stat(path);
        final n = st.size;
        if (n == null) throw SshException('Невідомий розмір файлу: $path');
        return _length = n;
      } catch (e) {
        if (attempt > 0) rethrow;
        Diag.instance.log('sftp stat failed, reopening channel: $e');
        _session.resetSftp();
      }
    }
  }

  Future<void> _waitOnline() async {
    final deadline = DateTime.now().add(onlineWait);
    while (_session.state.value.phase != SshPhase.online &&
        DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
  }

  @override
  Future<StreamAudioResponse> request([int? start, int? end]) async {
    final length = await _size();
    final r = resolveRange(start, end, length);
    Diag.instance.log('sftp request $path ${r.start}-${r.end} of $length');
    return StreamAudioResponse(
      sourceLength: length,
      contentLength: r.end - r.start,
      offset: r.start,
      stream: _read(r.start, r.end),
      contentType: audioContentType(path),
    );
  }

  /// Streams [start, end). If the channel dies mid-read, waits for the
  /// connection and continues once from the offset already delivered.
  Stream<List<int>> _read(int start, int end) async* {
    var pos = start;
    var retried = false;
    while (pos < end) {
      SftpFile? file;
      try {
        file = await (await _client()).open(path);
        await for (final chunk in file.read(offset: pos, length: end - pos)) {
          pos += chunk.length;
          yield chunk;
        }
        return;
      } catch (e) {
        if (retried) rethrow;
        retried = true;
        Diag.instance.log('sftp read failed at $pos, retrying: $e');
        _session.resetSftp();
        await _waitOnline();
      } finally {
        try {
          await file?.close();
        } catch (_) {}
      }
    }
  }
}
