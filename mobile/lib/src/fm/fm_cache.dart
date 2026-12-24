import 'dart:convert';
import 'dart:math';

import 'package:path/path.dart';
import 'package:sqflite/sqflite.dart';

import '../core/text.dart';

/// Playcount and love state of one track (playcount null = unknown).
class FmStats {
  final int? playcount;
  final bool loved;
  const FmStats(this.playcount, this.loved);
}

/// One row of the server's /api/stats answer.
class FmStatRow {
  final String artist;
  final String title;
  final int playcount;
  final bool loved;
  const FmStatRow(this.artist, this.title, this.playcount, this.loved);
}

class PendingItem {
  final int id;
  final String kind;
  final Map<String, Object?> payload;
  const PendingItem(this.id, this.kind, this.payload);
}

/// Local mirror of the FM server stats for an instant UI, plus the offline
/// queue of scrobbles and loves that the server has not seen yet. Port of
/// Sources/FmCache.swift. Titles always go through [cleanQueryTitle].
class FmCache {
  final Database _db;
  FmCache._(this._db);

  /// [path] overrides the database file (tests use [inMemoryDatabasePath]).
  static Future<FmCache> open({String? path}) async {
    final db = await openDatabase(
      path ?? join(await getDatabasesPath(), 'fmcache.db'),
      version: 1,
      singleInstance: path != inMemoryDatabasePath, // tests open several in-memory databases
      onCreate: (db, v) async {
        // `k` is the Unicode-lowercased artist + title: SQLite NOCASE knows ASCII only
        await db.execute('''
          CREATE TABLE track_stats(
            k TEXT PRIMARY KEY,
            artist TEXT NOT NULL, title TEXT NOT NULL,
            playcount INTEGER DEFAULT 0, loved INTEGER DEFAULT 0,
            cached_at INTEGER DEFAULT 0)''');
        await db.execute('''
          CREATE TABLE pending(
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            kind TEXT NOT NULL, payload TEXT NOT NULL, created_at INTEGER NOT NULL)''');
      },
    );
    return FmCache._(db);
  }

  Future<void> close() => _db.close();

  /// Lookup key; also what Library uses to match tracks with stats.
  static String key(String artist, String title) =>
      '${artist.toLowerCase()}\u0001${cleanQueryTitle(title).toLowerCase()}';

  Future<FmStats?> get(String artist, String title) async {
    final r = await _db.query('track_stats',
        columns: ['playcount', 'loved'], where: 'k=?', whereArgs: [key(artist, title)]);
    if (r.isEmpty) return null;
    final pc = r.first['playcount'] as int?;
    return FmStats(pc != null && pc >= 0 ? pc : null, r.first['loved'] == 1);
  }

  Future<int?> peek(String artist, String title) async => (await get(artist, title))?.playcount;

  /// Every known stat, by [key]. Loved rows count even without a playcount.
  Future<Map<String, FmStats>> all() async {
    final r = await _db.query('track_stats',
        columns: ['k', 'playcount', 'loved'], where: 'playcount >= 0 OR loved=1');
    return {
      for (final e in r)
        e['k'] as String: FmStats(max((e['playcount'] as int?) ?? 0, 0), e['loved'] == 1)
    };
  }

  /// Null arguments keep the stored value (a new row starts at 0 / false).
  Future<void> set(String artist, String title,
      {int? playcount, bool? loved}) async {
    await _db.transaction((txn) => _set(txn, artist, title, playcount, loved));
  }

  static Future<void> _set(DatabaseExecutor x, String artist, String title,
      int? playcount, bool? loved) async {
    final k = key(artist, title);
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final upd = await x.rawUpdate(
        'UPDATE track_stats SET playcount=COALESCE(?,playcount), loved=COALESCE(?,loved), cached_at=? WHERE k=?',
        [playcount, loved == null ? null : (loved ? 1 : 0), now, k]);
    if (upd == 0) {
      await x.insert('track_stats', {
        'k': k,
        'artist': artist,
        'title': cleanQueryTitle(title),
        'playcount': playcount ?? 0,
        'loved': loved == true ? 1 : 0,
        'cached_at': now,
      });
    }
  }

  /// Merges /api/stats: playcount = max(local, server), loved = the server's.
  /// Rows missing from [rows] are untouched. A love that is still queued, or
  /// that the caller says changed meanwhile ([keepLoved], keys), stays as is.
  Future<void> mergeFromServer(List<FmStatRow> rows,
      {Set<String> keepLoved = const {}}) async {
    final local = await all();
    final queued = <String>{};
    for (final p in await pendingItems()) {
      if (p.kind != 'love') continue;
      queued.add(key('${p.payload['artist']}', '${p.payload['title']}'));
    }
    await _db.transaction((txn) async {
      for (final r in rows) {
        final k = key(r.artist, r.title);
        final l = local[k]?.playcount ?? 0;
        final keep = local[k] != null && (queued.contains(k) || keepLoved.contains(k));
        await _set(txn, r.artist, r.title, l > r.playcount ? l : r.playcount,
            keep ? local[k]!.loved : r.loved);
      }
    });
  }

  // Offline queue

  Future<void> enqueue(String kind, Map<String, Object?> payload) =>
      _db.insert('pending', {
        'kind': kind,
        'payload': jsonEncode(payload),
        'created_at': DateTime.now().millisecondsSinceEpoch ~/ 1000,
      });

  PendingItem _item(Map<String, Object?> e) {
    Map<String, Object?> p = {};
    try {
      final j = jsonDecode(e['payload'] as String);
      if (j is Map<String, dynamic>) p = j;
    } catch (_) {}
    return PendingItem(e['id'] as int, e['kind'] as String, p);
  }

  /// Oldest first.
  Future<List<PendingItem>> pendingItems() async =>
      (await _db.query('pending', orderBy: 'id')).map(_item).toList();

  Future<PendingItem?> firstPending() async {
    final r = await _db.query('pending', orderBy: 'id', limit: 1);
    return r.isEmpty ? null : _item(r.first);
  }

  Future<void> removePending(int id) => _db.delete('pending', where: 'id=?', whereArgs: [id]);

  Future<int> pendingCount() async =>
      Sqflite.firstIntValue(await _db.rawQuery('SELECT COUNT(*) FROM pending')) ?? 0;
}
