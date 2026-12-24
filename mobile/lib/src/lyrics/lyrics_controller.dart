import 'package:flutter/foundation.dart';

import '../core/text.dart' show cleanQueryTitle;
import '../core/track.dart';
import 'lrc.dart';
import 'lyrics_cache.dart';
import 'lyrics_fetch.dart';
import 'notes.dart';

/// Lyrics and AI notes of the current track. Nothing is fetched while
/// [active] is false (the lyrics page is out of sight); on becoming active it
/// catches up with the current track.
class LyricsController extends ChangeNotifier {
  final Listenable _source;
  final Track? Function() _current;
  final LyricsCache _cache;
  final NotesService _notes;
  final LyricsFetcher _fetcher;
  final int Function()? _knownDuration;

  LyricsController(
    Listenable source,
    Track? Function() current, {
    required LyricsCache cache,
    required NotesService notes,
    LyricsFetcher? fetcher,
    String Function()? geniusToken,
    int Function()? knownDuration,
  })  : _source = source,
        _current = current,
        _cache = cache,
        _notes = notes,
        _fetcher = fetcher ?? LyricsFetcher(geniusToken: geniusToken),
        _knownDuration = knownDuration {
    _source.addListener(_onSource);
    _onSource();
  }

  bool _active = false;
  bool _disposed = false;
  int _seq = 0;

  /// Path of the track [lyrics]/[notes] belong to; null = nothing loaded.
  String? _loadedPath;
  bool _manual = false;

  LyricsResult? lyrics;
  bool loading = false;

  /// Set when nothing was found because the network failed (not cached).
  String? error;

  /// "Artist — Title" of what is shown (the typed query after [searchFor]).
  String header = '';
  SongNotes notes = SongNotes.empty;
  bool notesLoading = false;
  String? notesError;

  bool get active => _active;
  set active(bool v) {
    if (v == _active) return;
    _active = v;
    if (v) _onSource();
  }

  Track? get track => _current();

  bool get notFound => !loading && lyrics == null && error == null;

  void _onSource() {
    final t = _current();
    if (t?.path == _loadedPath) return; // also keeps a typed search on screen
    // the track changed: whatever was shown belongs to another song
    if (!_active) {
      if (_loadedPath != null) {
        _seq++;
        _reset(null);
        _notify();
      }
      return;
    }
    _loadFor(t);
  }

  void _reset(Track? t) {
    _loadedPath = t?.path;
    _manual = false;
    lyrics = null;
    error = null;
    loading = false;
    notes = SongNotes.empty;
    notesLoading = false;
    notesError = null;
    header = t == null
        ? ''
        : (t.artist.isEmpty ? t.displayTitle : '${t.artist} — ${t.displayTitle}');
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  /// Load again (after a network failure).
  void retry() {
    if (_manual) return;
    final t = _current();
    if (t != null && _active) _loadFor(t);
  }

  void _loadFor(Track? t) {
    final seq = ++_seq;
    _reset(t);
    if (t == null) {
      _notify();
      return;
    }
    loading = t.artist.isNotEmpty;
    _notify();
    if (t.artist.isNotEmpty) {
      _resolve(seq, t.artist, cleanQueryTitle(t.title),
          album: t.album,
          duration: t.duration > 0 ? t.duration : (_knownDuration?.call() ?? 0),
          embedded: t.lyrics);
    }
    _loadNotes(seq, t.artist, t.title, t);
  }

  /// The user typed another artist and title.
  Future<void> searchFor(String artist, String title) async {
    final seq = ++_seq;
    _loadedPath = _current()?.path;
    _manual = true;
    lyrics = null;
    error = null;
    loading = true;
    notes = SongNotes.empty;
    notesLoading = false;
    notesError = null;
    header = '$artist — $title';
    _notify();
    final c = _loadNotes(seq, artist, title, null);
    await _resolve(seq, artist, title,
        duration: _knownDuration?.call() ?? 0);
    await c;
  }

  Future<void> _resolve(int seq, String artist, String title,
      {String album = '', int duration = 0, String? embedded}) async {
    LyricsResult? r;
    String? err;
    try {
      r = await _resolveChain(artist, title, album, duration, embedded);
    } on LyricsNetworkError catch (e) {
      err = e.message;
    } catch (e) {
      err = 'Не вдалося завантажити текст';
    }
    if (seq != _seq) return;
    lyrics = r;
    error = err;
    loading = false;
    _notify();
  }

  /// tag-embedded lyrics, then the cache, then the network (then cached)
  Future<LyricsResult?> _resolveChain(String artist, String title,
      String album, int duration, String? embedded) async {
    if (embedded != null && embedded.trim().isNotEmpty) {
      final synced = parseLrc(embedded);
      return synced.isNotEmpty
          ? LyricsResult(synced, null, 'тег файлу')
          : LyricsResult(const [], embedded, 'тег файлу');
    }
    try {
      final c = await _cache.get(artist, title);
      if (c != null) {
        return LyricsResult(
            parseLrc(c.synced),
            c.plain.isEmpty ? null : c.plain,
            c.source.isEmpty ? 'кеш' : '${c.source} (кеш)');
      }
    } catch (_) {
      // a broken cache must not block the network
    }
    final r = await _fetcher.fetch(
        artist: artist, title: title, album: album, duration: duration);
    if (r != null && !r.partial) {
      try {
        await _cache.put(artist, title,
            synced: formatLrc(r.synced), plain: r.plain ?? '', source: r.source);
      } catch (_) {}
    }
    return r;
  }

  /// Saved notes at once, then the file's tag (always re-read, cache updated).
  Future<void> _loadNotes(int seq, String artist, String title, Track? t) async {
    try {
      final c = await _notes.cached(artist, title);
      if (seq != _seq) return;
      if (c != null) {
        notes = c;
        _notify();
      }
    } catch (_) {}
    if (t == null || !NotesService.supports(t.path)) return;
    notesLoading = true;
    _notify();
    try {
      final n = await _notes.read(t);
      if (seq != _seq) return;
      notes = n;
      notesError = null;
    } catch (e) {
      if (seq != _seq) return;
      notesError = 'Не вдалося прочитати нотатки з файлу';
    }
    notesLoading = false;
    _notify();
  }

  /// Index of the line to highlight, -1 before the first or without sync.
  int activeLine(Duration position) {
    final l = lyrics;
    return l == null || l.synced.isEmpty ? -1 : activeLineIndex(l.synced, position);
  }

  /// Plain text lines for the current lyrics (what the translation matches).
  List<String> get lines {
    final l = lyrics;
    if (l == null) return const [];
    if (l.synced.isNotEmpty) return [for (final x in l.synced) x.text];
    return (l.plain ?? '').split('\n');
  }

  String? wordTranslation(String word) => notes.wordTranslation(word);

  @override
  void dispose() {
    _disposed = true;
    _seq++;
    _source.removeListener(_onSource);
    super.dispose();
  }
}
