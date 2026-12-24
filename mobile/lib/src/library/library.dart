import 'dart:async';

import 'package:flutter/foundation.dart';

import '../core/diagnostics.dart';
import '../core/settings.dart';
import '../core/text.dart';
import '../core/track.dart';
import '../fm/fm_cache.dart';
import '../transport/ssh_session.dart';
import 'library_db.dart';
import 'scanner.dart';

/// One row of the playlist: a folder header or a track.
sealed class LibraryRow {
  const LibraryRow();
}

class HeaderRow extends LibraryRow {
  final String title;
  final String dir;
  const HeaderRow(this.title, this.dir);
}

class TrackRow extends LibraryRow {
  final Track track;

  /// Index into [Library.visible].
  final int index;
  const TrackRow(this.track, this.index);
}

/// Sort keys, as in the desktop (PlaylistTable.sortNames): key and Ukrainian name.
const sortNames = <(String, String)>[
  ('title', 'Назва'),
  ('artist', 'Артист'),
  ('album', 'Альбом'),
  ('dur', 'Час'),
  ('plays', 'Прослуховування'),
  ('love', 'Лайки'),
  ('path', 'Шлях'),
];

/// A track with the strings the filter and the sort look at, lowercased once.
class _E {
  Track t;
  final String lt, la, lal, lpath, dir;
  _E(this.t)
      : lt = t.title.toLowerCase(),
        la = t.artist.toLowerCase(),
        lal = t.album.toLowerCase(),
        lpath = t.path.toLowerCase(),
        dir = t.dirPath;
}

typedef ScanFn = Future<List<Track>> Function(String? folder, void Function(int) onProgress);

/// The track list of the app: snapshot in SQLite, rescans over SSH, stats from
/// the FM cache, and the filtered, sorted and grouped views of it. Everything
/// is in memory (about 3000 tracks); the results are cached until the data,
/// the filter or the sort changes, so a keystroke only re-filters.
class Library extends ChangeNotifier {
  final LibraryDb db;
  final FmCache cache;
  final AppSettings settings;
  final ScanFn _scan;
  final String Function() _root;

  Library(this.db, this.cache, this.settings, {ScanFn? scan, String Function()? root})
      : _scan = scan ?? _sshScan,
        _root = root ?? (() => SshSession.instance.config.root),
        _folderFilter = settings.folderFilter,
        _search = settings.search,
        _sortKey = settings.sortKey,
        _sortAsc = settings.sortAsc;

  static Future<List<Track>> _sshScan(String? folder, void Function(int) onProgress) =>
      scanLibrary(root: SshSession.instance.config.root, sub: folder, onProgress: onProgress);

  List<_E> _entries = [];
  Map<String, _E> _byPath = {};
  String? _folderFilter;
  String _search;
  String? _sortKey;
  bool _sortAsc;

  bool scanning = false;
  String status = '';

  // caches, null = stale
  List<_E>? _sorted;
  List<Track>? _visible;
  List<LibraryRow>? _rows;
  bool _rowsGrouped = true;
  List<Track>? _all;
  Map<String, List<String>>? _children;
  final _folderCache = <String, List<String>>{};
  String _folderSearch = '';
  Set<String>? _folderMatches;

  String get root => _root();

  // Data

  /// Shows the snapshot from the database.
  Future<void> open() async {
    _setEntries(await db.loadAll());
    await _hydrate();
    status = _entries.isEmpty ? '' : '${_entries.length} доріжок';
    notifyListeners();
  }

  /// Rescans the whole library, or only [folder]. A scan that fails or finds
  /// nothing leaves the library as it was.
  Future<void> rescan([String? folder]) async {
    if (scanning) return;
    scanning = true;
    status = 'Сканування…';
    notifyListeners();
    try {
      final fresh = await _scan(folder, (n) {
        status = 'Сканування: $n';
        notifyListeners();
      });
      if (fresh.isEmpty) {
        status = 'Сервер не повернув доріжок, бібліотеку не змінено';
        return;
      }
      List<Track> next;
      if (folder == null) {
        await db.replaceAll(fresh);
        next = fresh;
      } else {
        await db.mergeFolder(folder, fresh);
        final prefix = '$folder/';
        next = [
          for (final e in _entries)
            if (!e.t.path.startsWith(prefix)) e.t,
          ...fresh,
        ];
      }
      _setEntries(next);
      await _hydrate();
      status = '${_entries.length} доріжок';
    } catch (e) {
      Diag.instance.log('rescan failed: $e');
      status = 'Помилка сканування: $e';
    } finally {
      scanning = false;
      notifyListeners();
    }
  }

  void _setEntries(List<Track> tracks) {
    _entries = [for (final t in tracks) _E(t)];
    _byPath = {for (final e in _entries) e.t.path: e};
    _all = _sorted = _visible = _rows = _children = _folderMatches = null;
    _folderCache.clear();
  }

  Future<void> _hydrate() async {
    final stats = await cache.all();
    for (final e in _entries) {
      final s = stats[FmCache.key(e.t.artist, e.t.title)];
      e.t = e.t.copyWith(playcount: s?.playcount ?? 0, loved: s?.loved ?? false);
    }
    _invalidateStats();
  }

  /// Takes the stats from the FM cache again (after a pull from the server).
  Future<void> reloadStats() async {
    await _hydrate();
    notifyListeners();
  }

  /// One track's stats changed (scrobble, love).
  void applyStats(String path, int playcount, bool loved) {
    final e = _byPath[path];
    if (e == null) return;
    e.t = e.t.copyWith(playcount: playcount, loved: loved);
    _invalidateStats();
    notifyListeners();
  }

  void _invalidateStats() {
    _all = _visible = _rows = null;
    if (_sortKey == 'plays' || _sortKey == 'love') _sorted = null;
  }

  // Views

  List<Track> get all => _all ??= List.unmodifiable([for (final e in _entries) e.t]);

  Track? byPath(String path) => _byPath[path]?.t;

  String? get folderFilter => _folderFilter;
  set folderFilter(String? v) {
    if (v == _folderFilter) return;
    _folderFilter = v;
    settings.folderFilter = v;
    _visible = _rows = null;
    notifyListeners();
  }

  String get search => _search;
  set search(String v) {
    if (v == _search) return;
    _search = v;
    settings.search = v;
    _visible = _rows = null;
    notifyListeners();
  }

  String? get sortKey => _sortKey;
  bool get sortAsc => _sortAsc;

  /// [key] null = file order.
  void setSort(String? key, {bool asc = true}) {
    if (key == _sortKey && asc == _sortAsc) return;
    _sortKey = key;
    _sortAsc = asc;
    settings.sortKey = key;
    settings.sortAsc = asc;
    _sorted = _visible = _rows = null;
    notifyListeners();
  }

  int _byFullPath(_E a, _E b) => naturalCompareLower(a.lpath, b.lpath);

  List<_E> get _sortedEntries {
    final cached = _sorted;
    if (cached != null) return cached;
    final list = List<_E>.of(_entries);
    final key = _sortKey;
    final sign = _sortAsc ? 1 : -1;
    int cmp(_E a, _E b) {
      final c = switch (key) {
        'plays' => a.t.playcount.compareTo(b.t.playcount),
        'dur' => a.t.duration.compareTo(b.t.duration),
        'love' => (a.t.loved ? 1 : 0).compareTo(b.t.loved ? 1 : 0),
        'artist' => naturalCompareLower(a.la, b.la),
        'album' => naturalCompareLower(a.lal, b.lal),
        'path' => _byFullPath(a, b),
        _ => naturalCompareLower(a.lt, b.lt),
      };
      // ties keep the file order, so the result does not depend on the sort algorithm
      return c != 0 ? c * sign : _byFullPath(a, b);
    }

    list.sort(key == null ? _byFullPath : cmp);
    return _sorted = list;
  }

  /// Folder filter + search + sort, desktop rules (PlaylistTable.applyFilter).
  List<Track> get visible {
    final cached = _visible;
    if (cached != null) return cached;
    final q = _search.trim().toLowerCase();
    final ff = _folderFilter;
    final prefix = ff == null ? null : '$ff/';
    final out = <Track>[];
    for (final e in _sortedEntries) {
      if (ff != null && e.dir != ff && !e.dir.startsWith(prefix!)) continue;
      if (q.isNotEmpty && !(e.lt.contains(q) || e.la.contains(q) || e.lal.contains(q))) continue;
      out.add(e.t);
    }
    return _visible = out;
  }

  bool get _groupsShown =>
      settings.showGroups && (_sortKey == null || _sortKey == 'path');

  /// [visible] with a header before each folder when groups are on. Groups go
  /// in path order (reversed for a descending path sort); inside a group the
  /// tracks keep the active sort.
  List<LibraryRow> get rows {
    final grouped = _groupsShown;
    final cached = _rows;
    if (cached != null && grouped == _rowsGrouped) return cached;
    _rowsGrouped = grouped;
    final vis = visible;
    if (!grouped) {
      return _rows = [for (var i = 0; i < vis.length; i++) TrackRow(vis[i], i)];
    }
    final groups = <String, List<int>>{};
    for (var i = 0; i < vis.length; i++) {
      groups.putIfAbsent(vis[i].dirPath, () => []).add(i);
    }
    final keyed = [for (final d in groups.keys) (d.toLowerCase(), d)]
      ..sort((a, b) => naturalCompareLower(a.$1, b.$1));
    var dirs = [for (final k in keyed) k.$2];
    if (_sortKey == 'path' && !_sortAsc) dirs = dirs.reversed.toList();
    final out = <LibraryRow>[];
    for (final d in dirs) {
      out.add(HeaderRow(_groupTitle(d), d));
      for (final i in groups[d]!) {
        out.add(TrackRow(vis[i], i));
      }
    }
    return _rows = out;
  }

  /// The folder's whole path inside the library ("Artist  ›  Album  ›  CD 1").
  String _groupTitle(String dir) {
    final r = root;
    if (r.isNotEmpty && dir.startsWith('$r/')) {
      return dir.substring(r.length + 1).split('/').join('  ›  ');
    }
    return dir.substring(dir.lastIndexOf('/') + 1);
  }

  // Folder tree

  Map<String, List<String>> get _tree {
    final cached = _children;
    if (cached != null) return cached;
    final r = root;
    final sets = <String, Set<String>>{};
    final seen = <String>{};
    for (final e in _entries) {
      var d = e.dir;
      while (d != r && d.length > 1 && seen.add(d)) {
        final i = d.lastIndexOf('/');
        final p = i <= 0 ? '/' : d.substring(0, i);
        sets.putIfAbsent(p, () => {}).add(d);
        d = p;
      }
    }
    String name(String d) => d.substring(d.lastIndexOf('/') + 1).toLowerCase();
    return _children = {
      for (final en in sets.entries)
        en.key: (en.value.map((d) => (name(d), d)).toList()
              ..sort((a, b) => naturalCompareLower(a.$1, b.$1)))
            .map((x) => x.$2)
            .toList()
    };
  }

  /// Sub-folders of [parent] that have tracks somewhere below, natural order.
  /// With [folderSearch] set: a folder stays when its name matches (with all of
  /// its subtree) or something below it matches.
  List<String> folders(String parent) {
    final all = _tree[parent] ?? const <String>[];
    if (_folderSearch.isEmpty) return all;
    return _folderCache[parent] ??= [for (final d in all) if (_folderMatchSet.contains(d)) d];
  }

  String get folderSearch => _folderSearch;
  set folderSearch(String v) {
    final q = v.trim().toLowerCase();
    if (q == _folderSearch) return;
    _folderSearch = q;
    _folderMatches = null;
    _folderCache.clear();
    notifyListeners();
  }

  Set<String> get _folderMatchSet {
    final cached = _folderMatches;
    if (cached != null) return cached;
    final out = <String>{};
    final tree = _tree;
    final q = _folderSearch;
    void addAll(String d) {
      out.add(d);
      for (final c in tree[d] ?? const <String>[]) {
        addAll(c);
      }
    }

    bool walk(String d) {
      var keep = false;
      if (d.substring(d.lastIndexOf('/') + 1).toLowerCase().contains(q)) {
        addAll(d);
        return true;
      }
      for (final c in tree[d] ?? const <String>[]) {
        if (walk(c)) keep = true;
      }
      if (keep) out.add(d);
      return keep;
    }

    for (final c in tree[root] ?? const <String>[]) {
      walk(c);
    }
    return _folderMatches = out;
  }
}
