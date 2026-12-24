import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart' show rootBundle;

import '../core/track.dart';
import '../transport/ssh_session.dart';
import 'lyrics_cache.dart';

/// Tag keys of the AI notes, as written by the desktop (LyricsAI.Kind.tagKey).
const kInterpretation = 'INTERPRETATION';
const kTranslation = 'TRANSLATION';
const kChat = 'AI_CHAT';
const kWords = 'WORD_TRANSLATIONS';

/// What the file tags hold for one song. Read only: the phone never writes.
class SongNotes {
  final String interpretation;
  final String translation;
  final String chat;
  final String wordsRaw;

  /// Parsed [wordsRaw]: normalised word -> translation.
  final Map<String, String> words;

  /// [translation] without LRC stamps, line per lyric line.
  final List<String> translationLines;

  /// What follows `---` in the translation.
  final String translationNotes;

  SongNotes._(this.interpretation, this.translation, this.chat, this.wordsRaw,
      this.words, this.translationLines, this.translationNotes);

  factory SongNotes.fromMap(Map<String, String> m) {
    final tr = m[kTranslation] ?? '';
    final split = splitTranslation(tr);
    final raw = m[kWords] ?? '';
    return SongNotes._(m[kInterpretation] ?? '', tr, m[kChat] ?? '', raw,
        parseWords(raw), split.lines, split.notes);
  }

  static final empty = SongNotes.fromMap(const {});

  bool get isEmpty =>
      interpretation.trim().isEmpty &&
      translation.trim().isEmpty &&
      chat.trim().isEmpty &&
      words.isEmpty;

  String? wordTranslation(String word) =>
      wordTranslationIn(word, words);
}

/// `word | translation` lines -> map; the first entry of a word wins.
Map<String, String> parseWords(String s) {
  final d = <String, String>{};
  for (final line in s.split('\n')) {
    final bar = line.indexOf('|');
    if (bar < 0) continue;
    final w = normWord(line.substring(0, bar));
    final t = line.substring(bar + 1).trim();
    if (w.isNotEmpty && t.isNotEmpty) d.putIfAbsent(w, () => t);
  }
  return d;
}

final _edge = RegExp(r'[\p{P}\p{Z}\t]', unicode: true);

/// Lower case, curly apostrophe to straight, backticks dropped, surrounding
/// punctuation and spaces trimmed (inner and edge `'` and `-` are kept).
String normWord(String s) {
  final t = s.toLowerCase().replaceAll('’', "'").replaceAll('`', '');
  bool trim(String c) => c != "'" && c != '-' && _edge.hasMatch(c);
  var a = 0, b = t.length;
  while (a < b && trim(t[a])) {
    a++;
  }
  while (b > a && trim(t[b - 1])) {
    b--;
  }
  return t.substring(a, b);
}

/// Glossary entry; `l'amour` / `peut-être` fall back to their parts.
String? wordTranslationIn(String word, Map<String, String> dict) {
  final w = normWord(word);
  final t = dict[w];
  if (t != null) return t;
  final parts =
      w.split(RegExp(r"['\-]")).where((p) => p.isNotEmpty).toList();
  if (parts.length < 2) return null;
  final found = <String>[];
  for (final p in parts) {
    final x = dict[p] ?? dict["$p'"];
    if (x != null) found.add('$p — $x');
  }
  return found.isEmpty ? null : found.join('\n');
}

final _lrcStamp = RegExp(r'^\[\d+:\d+(?:[.:]\d+)?\]\s?');

/// Stored translation -> display lines (LRC stamps stripped) + notes after `---`.
({List<String> lines, String notes}) splitTranslation(String s) {
  var lines = s.split('\n');
  var notes = '';
  final sep = lines.indexOf('---');
  if (sep >= 0) {
    notes = lines.sublist(sep + 1).join('\n').trim();
    lines = lines.sublist(0, sep);
  }
  lines = [for (final l in lines) l.replaceFirst(_lrcStamp, '')];
  while (lines.isNotEmpty && lines.last.trim().isEmpty) {
    lines.removeLast();
  }
  return (lines: lines, notes: notes);
}

/// Start and end (exclusive) of the word around [i]: letters, digits and
/// inner `'` `’` `-`; null when [i] is not on a word.
(int, int)? wordRange(String s, int i) {
  final isLetter = RegExp(r'[\p{L}\p{N}]', unicode: true);
  bool isWord(int k) =>
      k >= 0 &&
      k < s.length &&
      (isLetter.hasMatch(s[k]) || s[k] == "'" || s[k] == '’' || s[k] == '-');
  if (!isWord(i)) return null;
  var a = i, b = i;
  while (isWord(a - 1)) {
    a--;
  }
  while (isWord(b + 1)) {
    b++;
  }
  bool mark(int k) => s[k] == "'" || s[k] == '’' || s[k] == '-';
  while (a <= b && mark(a)) {
    a++;
  }
  while (b >= a && mark(b)) {
    b--;
  }
  return a > b ? null : (a, b + 1);
}

typedef NotesRunner = Future<String> Function(String cmd);

/// Reads the notes of a file with `shared/notes.py` over SSH and keeps them
/// in [LyricsCache] so they are there offline.
class NotesService {
  final LyricsCache cache;
  final NotesRunner _run;
  final Future<String> Function() _loadScript;
  final Duration timeout;

  NotesService(
    this.cache, {
    NotesRunner? run,
    Future<String> Function()? loadScript,
    this.timeout = const Duration(seconds: 20),
  })  : _run = run ?? ((c) => SshSession.instance.exec(c, timeout: const Duration(seconds: 20))),
        _loadScript = loadScript ?? (() => rootBundle.loadString('assets/notes.py'));

  /// Only these formats can carry the notes (as on the desktop).
  static bool supports(String path) {
    final p = path.toLowerCase();
    return p.endsWith('.mp3') || p.endsWith('.flac');
  }

  /// Saved copy; null when this song was never read.
  Future<SongNotes?> cached(String artist, String title) async {
    final m = await cache.getNotes(artist, title);
    return m == null ? null : SongNotes.fromMap(m);
  }

  /// Reads the file's tag, replaces the cached copy and returns it. Throws on
  /// SSH or parse failure (the cached copy stays).
  Future<SongNotes> read(Track t) async {
    if (!supports(t.path)) return SongNotes.empty;
    final script = await _loadScript();
    final cmd =
        "python3 - ${shQuote(t.path)} <<'FBS_PY'\n$script\nFBS_PY";
    final out = (await _run(cmd).timeout(timeout)).trim();
    final start = out.lastIndexOf('\n{') + 1;
    final Object? j;
    try {
      j = jsonDecode(out.substring(start));
    } catch (_) {
      throw const FormatException('Сервер повернув не JSON');
    }
    if (j is! Map) throw const FormatException('Сервер повернув не JSON');
    final m = <String, String>{};
    for (final k in const [kInterpretation, kTranslation, kChat, kWords]) {
      final v = j[k];
      if (v is String && v.trim().isNotEmpty) m[k] = v;
    }
    await cache.putNotes(t.artist, t.title, m);
    return SongNotes.fromMap(m);
  }
}
