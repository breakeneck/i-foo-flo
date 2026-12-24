import 'package:path/path.dart';
import 'package:sqflite/sqflite.dart';

import '../core/track.dart';

/// Local mirror of the server library (the desktop `library.json` snapshot
/// role): shown at once at start. A successful scan replaces it in one
/// transaction; an empty or failed scan never touches it. Playcounts and
/// loves are not stored here (they live in FmCache).
class LibraryDb {
  static const schemaVersion = 2;
  late final Database _db;

  /// [path] overrides the database file (tests use [inMemoryDatabasePath]).
  Future<void> open({String? path}) async {
    _db = await openDatabase(
      path ?? join(await getDatabasesPath(), 'foofloo.db'),
      version: schemaVersion,
      singleInstance: path != inMemoryDatabasePath,
      onCreate: (db, v) => _create(db),
      // v1 (HTTP agent: mt/sz fingerprints, dirs table) -> drop, full rescan.
      // v2 is the current schema, unchanged by the rewrite.
      onUpgrade: (db, from, to) async {
        await db.execute('DROP TABLE IF EXISTS tracks');
        await db.execute('DROP TABLE IF EXISTS dirs');
        await _create(db);
      },
    );
  }

  static Future<void> _create(Database db) => db.execute('''
        CREATE TABLE tracks(
          path TEXT PRIMARY KEY,
          title TEXT, artist TEXT, album TEXT, folder TEXT,
          duration INTEGER, lyrics TEXT)''');

  Future<void> close() => _db.close();

  static Map<String, Object?> _row(Track t) => {
        'path': t.path,
        'title': t.title,
        'artist': t.artist,
        'album': t.album,
        'folder': t.folder,
        'duration': t.duration,
        'lyrics': t.lyrics,
      };

  static Track _track(Map<String, Object?> r) => Track(
        path: r['path'] as String,
        title: (r['title'] as String?) ?? '',
        artist: (r['artist'] as String?) ?? '',
        album: (r['album'] as String?) ?? '',
        folder: (r['folder'] as String?) ?? '',
        duration: (r['duration'] as int?) ?? 0,
        lyrics: r['lyrics'] as String?,
      );

  Future<List<Track>> loadAll() async => (await _db.query('tracks')).map(_track).toList();

  /// Replaces the whole track set with [tracks] in one transaction. Returns
  /// false (and changes nothing) when [tracks] is empty.
  Future<bool> replaceAll(List<Track> tracks) async {
    if (tracks.isEmpty) return false;
    await _db.transaction((txn) async {
      await txn.delete('tracks');
      await _insert(txn, tracks);
    });
    return true;
  }

  /// Rescan of one folder: everything under [folder] is replaced by [fresh],
  /// the rest stays. False (nothing changed) when [fresh] is empty.
  Future<bool> mergeFolder(String folder, List<Track> fresh) async {
    if (fresh.isEmpty) return false;
    await _db.transaction((txn) async {
      await txn.delete('tracks',
          where: r"path LIKE ? ESCAPE '\'", whereArgs: [_like(folder)]);
      await _insert(txn, fresh);
    });
    return true;
  }

  static Future<void> _insert(Transaction txn, List<Track> tracks) async {
    final batch = txn.batch();
    for (final t in tracks) {
      batch.insert('tracks', _row(t), conflictAlgorithm: ConflictAlgorithm.replace);
    }
    await batch.commit(noResult: true);
  }

  Future<void> clear() => _db.delete('tracks');

  static String _like(String dir) => '${dir.replaceAll(r'\', r'\\').replaceAll('%', r'\%').replaceAll('_', r'\_')}/%';

  Future<int> trackCount() async =>
      Sqflite.firstIntValue(await _db.rawQuery('SELECT COUNT(*) FROM tracks')) ?? 0;
}
