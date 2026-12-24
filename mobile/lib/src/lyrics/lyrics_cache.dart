import 'package:path/path.dart';
import 'package:sqflite/sqflite.dart';

class CachedLyrics {
  /// LRC text, empty when only plain lyrics are known.
  final String synced;
  final String plain;
  final String source;
  const CachedLyrics(this.synced, this.plain, this.source);
}

/// Lyrics (90 days) and the AI notes read from the server (notes.db and old file tags) (kept until the
/// next successful read of that file). Own database file, so the library
/// database can be recreated without losing it.
class LyricsCache {
  static const maxAge = Duration(days: 90);
  late final Database _db;
  final DateTime Function() _now;

  LyricsCache({DateTime Function()? now}) : _now = now ?? DateTime.now;

  /// [path] overrides the file (tests use [inMemoryDatabasePath]).
  Future<void> open({String? path}) async {
    _db = await openDatabase(
      path ?? join(await getDatabasesPath(), 'lyrics.db'),
      version: 1,
      onCreate: (db, v) async {
        await db.execute('''
          CREATE TABLE lyrics(
            artist TEXT NOT NULL, title TEXT NOT NULL,
            synced TEXT NOT NULL DEFAULT '', plain TEXT NOT NULL DEFAULT '',
            source TEXT NOT NULL DEFAULT '', cached_at INTEGER NOT NULL,
            PRIMARY KEY(artist, title))''');
        await db.execute('''
          CREATE TABLE notes(
            kind TEXT NOT NULL, artist TEXT NOT NULL, title TEXT NOT NULL,
            text TEXT NOT NULL, cached_at INTEGER NOT NULL,
            PRIMARY KEY(kind, artist, title))''');
      },
    );
  }

  Future<void> close() => _db.close();

  // SQLite's NOCASE is ASCII only, so keys are lowercased here (Cyrillic too).
  static String key(String s) => s.trim().toLowerCase();

  int get _ms => _now().millisecondsSinceEpoch;

  Future<CachedLyrics?> get(String artist, String title) async {
    final rows = await _db.query('lyrics',
        where: 'artist=? AND title=?',
        whereArgs: [key(artist), key(title)],
        limit: 1);
    if (rows.isEmpty) return null;
    final r = rows.first;
    final age = _ms - (r['cached_at'] as int);
    if (age >= maxAge.inMilliseconds) return null;
    final synced = r['synced'] as String, plain = r['plain'] as String;
    if (synced.isEmpty && plain.isEmpty) return null;
    return CachedLyrics(synced, plain, r['source'] as String);
  }

  /// An empty [synced] or [plain] does not wipe what is already stored.
  Future<void> put(String artist, String title,
      {String synced = '', String plain = '', String source = ''}) async {
    await _db.execute('''
      INSERT INTO lyrics(artist,title,synced,plain,source,cached_at) VALUES(?,?,?,?,?,?)
      ON CONFLICT(artist,title) DO UPDATE SET
        synced=CASE WHEN excluded.synced!='' THEN excluded.synced ELSE lyrics.synced END,
        plain=CASE WHEN excluded.plain!='' THEN excluded.plain ELSE lyrics.plain END,
        source=excluded.source, cached_at=excluded.cached_at''',
        [key(artist), key(title), synced, plain, source, _ms]);
  }

  /// kind -> text; null when this song was never read.
  Future<Map<String, String>?> getNotes(String artist, String title) async {
    final rows = await _db.query('notes',
        where: 'artist=? AND title=?', whereArgs: [key(artist), key(title)]);
    if (rows.isEmpty) return null;
    return {for (final r in rows) r['kind'] as String: r['text'] as String};
  }

  /// Replaces all notes of the song with [notes] (kinds absent from the file
  /// disappear).
  Future<void> putNotes(
      String artist, String title, Map<String, String> notes) async {
    final a = key(artist), t = key(title);
    await _db.transaction((txn) async {
      await txn.delete('notes',
          where: 'artist=? AND title=?', whereArgs: [a, t]);
      for (final e in notes.entries) {
        await txn.insert('notes', {
          'kind': e.key,
          'artist': a,
          'title': t,
          'text': e.value,
          'cached_at': _ms,
        });
      }
    });
  }
}
