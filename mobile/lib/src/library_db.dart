import 'package:path/path.dart';
import 'package:sqflite/sqflite.dart';

import 'scanner.dart';

/// Local mirror of the server library (the desktop `library.json` snapshot
/// role): it is shown immediately at start, a successful full scan replaces
/// it in one transaction, an empty or failed scan leaves it untouched.
/// Folders for the tree are derived from track paths, so only folders that
/// contain tracks exist.
class LibraryDb {
  static const schemaVersion = 2;
  late final Database _db;

  /// [path] overrides the database file (tests use [inMemoryDatabasePath]).
  Future<void> open({String? path}) async {
    _db = await openDatabase(
      path ?? join(await getDatabasesPath(), 'foofloo.db'),
      version: schemaVersion,
      onCreate: (db, v) => _create(db),
      // v1 (HTTP agent: mt/sz fingerprints, dirs table) -> drop, full rescan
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

  /// Replaces the whole track set with [tracks] in one transaction. Returns
  /// false (and changes nothing) when [tracks] is empty.
  Future<bool> replaceAll(List<ScanTrack> tracks) async {
    if (tracks.isEmpty) return false;
    await _db.transaction((txn) async {
      await txn.delete('tracks');
      final batch = txn.batch();
      for (final t in tracks) {
        batch.insert(
            'tracks',
            {
              'path': t.path,
              'title': t.title,
              'artist': t.artist,
              'album': t.album,
              'folder': t.folder,
              'duration': t.duration,
              'lyrics': t.lyrics,
            },
            conflictAlgorithm: ConflictAlgorithm.replace);
      }
      await batch.commit(noResult: true);
    });
    return true;
  }

  Future<void> clear() => _db.delete('tracks');

  static String _like(String dir) => '${dir
          .replaceAll(r'\', r'\\')
          .replaceAll('%', r'\%')
          .replaceAll('_', r'\_')}/%';

  /// All tracks under dir recursively (desktop getAllByPath behaviour).
  Future<List<Map>> tracksUnder(String dir) async {
    return _db.query('tracks',
        where: r"path LIKE ? ESCAPE '\'",
        whereArgs: [_like(dir)],
        orderBy: 'path COLLATE NOCASE, title COLLATE NOCASE');
  }

  /// Immediate subfolders of [dir] that have at least one track below them.
  Future<List<String>> subDirs(String dir) async {
    final rows = await _db.query('tracks',
        columns: ['path'],
        where: r"path LIKE ? ESCAPE '\'",
        whereArgs: [_like(dir)]);
    final prefix = dir == '/' ? '/' : '$dir/';
    final out = <String>{};
    for (final r in rows) {
      final rest = (r['path'] as String).substring(prefix.length);
      final i = rest.indexOf('/');
      if (i > 0) out.add(prefix + rest.substring(0, i)); // files in dir itself have no '/'
    }
    return out.toList()..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
  }

  Future<int> trackCount() async {
    final r = await _db.rawQuery('SELECT COUNT(*) c FROM tracks');
    return r.first['c'] as int;
  }
}
