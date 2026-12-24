/// One timed lyric line; [time] in seconds.
class LyricLine {
  final double time;
  final String text;
  const LyricLine(this.time, this.text);
}

final _stamp = RegExp(r'\[(\d+):(\d+(?:\.\d+)?)\]');

/// `[mm:ss.xx] text` lines; a line with several stamps becomes several
/// entries. Lines without text and tags like `[ar:...]` are dropped.
List<LyricLine> parseLrc(String s) {
  final out = <LyricLine>[];
  for (final raw in s.split('\n')) {
    final times = [
      for (final m in _stamp.allMatches(raw))
        int.parse(m[1]!) * 60 + double.parse(m[2]!)
    ];
    final text = raw.replaceAll(_stamp, '').trim();
    if (text.isEmpty) continue;
    for (final t in times) {
      out.add(LyricLine(t, text));
    }
  }
  // List.sort is not stable: keep file order for equal times
  final order = {for (var i = 0; i < out.length; i++) out[i]: i};
  out.sort((a, b) {
    final c = a.time.compareTo(b.time);
    return c != 0 ? c : order[a]!.compareTo(order[b]!);
  });
  return out;
}

/// Back to LRC text (what the cache stores), two decimals.
String formatLrc(List<LyricLine> lines) => lines.map((l) {
      final m = l.time ~/ 60;
      final sec = (l.time - m * 60).toStringAsFixed(2).padLeft(5, '0');
      return '[${m.toString().padLeft(2, '0')}:$sec] ${l.text}';
    }).join('\n');

/// Index of the line to highlight: the last with time <= position + 0.15 s
/// (the eye wants the line a moment early); -1 before the first.
int activeLineIndex(List<LyricLine> lines, Duration position) {
  final t = position.inMicroseconds / 1e6 + 0.15;
  var lo = 0, hi = lines.length; // first index with time > t
  while (lo < hi) {
    final mid = (lo + hi) >> 1;
    if (lines[mid].time <= t) {
      lo = mid + 1;
    } else {
      hi = mid;
    }
  }
  return lo - 1;
}
