import 'dart:async';
import 'dart:collection';
import 'dart:math';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';

/// Reads [start, end) of [file] with [window] read requests in flight from the
/// very first round trip. `SftpFile.read` starts with one request and adds one
/// per reply, which costs several round trips before the link is full.
/// Delivers in order. The window only bounds the requests in flight; a slow
/// consumer is not a reason for the reads to stop (just_audio's local proxy
/// does not push back), so up to window x chunk bytes sit in memory.
Stream<Uint8List> pipelinedRead(SftpFile file, int start, int end,
    {int chunk = 32 * 1024, int window = 32}) async* {
  final pending = ListQueue<({int len, Future<List<Uint8List>> fut})>();
  var next = start;

  void fill() {
    while (pending.length < window && next < end) {
      final len = min(chunk, end - next);
      // One request per piece: chunkSize == length, so no inner pipeline.
      final fut = file
          .read(offset: next, length: len, chunkSize: len, maxPendingRequests: 1)
          .toList();
      fut.ignore(); // an abandoned read (stream cancelled) must not be reported
      pending.addLast((len: len, fut: fut));
      next += len;
    }
  }

  fill();
  while (pending.isNotEmpty) {
    final p = pending.removeFirst();
    final pieces = await p.fut;
    fill();
    var got = 0;
    for (final d in pieces) {
      got += d.length;
      yield d;
    }
    if (got < p.len) return; // EOF: the file is shorter than announced
  }
}
