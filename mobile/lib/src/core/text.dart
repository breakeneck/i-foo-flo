/// Strips a leading '01. ' / '07 - ' track number and a trailing '(1999)'
/// year: the FM server and the lyrics sites do not index them. 1:1 with
/// cleanQueryTitle in Sources/FmServer.swift (vectors: shared/query_title_vectors.json).
String cleanQueryTitle(String s) {
  var t = s.replaceFirst(RegExp(r'^\s*\d{1,3}\s*[.\-_]\s*'), '');
  t = t.replaceFirst(RegExp(r'\s*\((?:19|20)\d{2}\)\s*$'), '');
  // Foundation's .whitespaces: spaces and tabs only
  return t.replaceAll(RegExp(r'^[ \t]+|[ \t]+$'), '');
}

/// m:ss like the desktop (minutes are not wrapped into hours).
String formatDuration(Duration d) {
  if (d.isNegative) return '0:00';
  final s = d.inSeconds;
  return '${s ~/ 60}:${(s % 60).toString().padLeft(2, '0')}';
}

/// Case-insensitive, digit runs compare by value (2 < 10).
int naturalCompare(String a, String b) =>
    naturalCompareLower(a.toLowerCase(), b.toLowerCase());

/// [naturalCompare] for strings that are already lowercased (precomputed sort keys).
int naturalCompareLower(String a, String b) {
  var i = 0, j = 0;
  while (i < a.length && j < b.length) {
    final x = a.codeUnitAt(i), y = b.codeUnitAt(j);
    if (_digit(x) && _digit(y)) {
      var i0 = i, j0 = j;
      while (i0 < a.length && a.codeUnitAt(i0) == 0x30) {
        i0++;
      }
      while (j0 < b.length && b.codeUnitAt(j0) == 0x30) {
        j0++;
      }
      var i1 = i0, j1 = j0;
      while (i1 < a.length && _digit(a.codeUnitAt(i1))) {
        i1++;
      }
      while (j1 < b.length && _digit(b.codeUnitAt(j1))) {
        j1++;
      }
      final la = i1 - i0, lb = j1 - j0;
      if (la != lb) return la < lb ? -1 : 1;
      for (var k = 0; k < la; k++) {
        final c = a.codeUnitAt(i0 + k) - b.codeUnitAt(j0 + k);
        if (c != 0) return c < 0 ? -1 : 1;
      }
      i = i1;
      j = j1;
    } else {
      if (x != y) return x < y ? -1 : 1;
      i++;
      j++;
    }
  }
  final ra = a.length - i, rb = b.length - j;
  return ra == rb ? 0 : (ra < rb ? -1 : 1);
}

bool _digit(int c) => c >= 0x30 && c <= 0x39;
