import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../core/diagnostics.dart';
import '../core/settings.dart';
import '../core/text.dart';
import '../core/track.dart';
import 'fm_cache.dart';

enum FmStatus { idle, ok, unreachable, authFailed }

/// Client of our own scrobble / stats service. Port of Sources/FmServer.swift
/// without /api/import. Scrobbles and loves go through the offline queue in
/// [FmCache] and are sent FIFO. The token is read from [AppSettings] on every
/// request and is never logged.
class FmClient extends ChangeNotifier {
  final AppSettings settings;
  final FmCache cache;
  final http.Client _http;

  FmStatus status = FmStatus.idle;
  int _pending = 0;
  bool _flushing = false;
  bool _syncing = false;
  DateTime? _lastSync;
  Timer? _timer;

  /// Loves set since the running sync began: the server answer predates them.
  final _lovedMeanwhile = <String>{};

  /// Server stats were pulled into the cache: the library should reload them.
  VoidCallback? onStatsPulled;

  FmClient(this.settings, this.cache, {http.Client? client})
      : _http = client ?? http.Client();

  bool get isEnabled => settings.fmEnabled && settings.fmToken.isNotEmpty;

  /// Queue length as of the last operation (see [refreshPending]).
  int get pendingCount => _pending;

  Future<void> refreshPending() async {
    final n = await cache.pendingCount();
    if (n != _pending) {
      _pending = n;
      notifyListeners();
    }
  }

  String get baseUrl {
    var b = settings.fmServer.trim();
    if (b.isEmpty) b = defaultFmServer;
    while (b.endsWith('/')) {
      b = b.substring(0, b.length - 1);
    }
    return b;
  }

  /// Artist photo on the FM server; null when statistics are off.
  Uri? artistImage(String artist) => isEnabled && artist.isNotEmpty
      ? Uri.tryParse('$baseUrl/img/artist/${encode(artist)}')
      : null;

  // Web pages (embedded in a WebView)

  static const _unreserved =
      'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~';

  static String encode(String s) {
    final b = StringBuffer();
    for (final byte in utf8.encode(s)) {
      if (byte < 128 && _unreserved.contains(String.fromCharCode(byte))) {
        b.writeCharCode(byte);
      } else {
        b.write('%${byte.toRadixString(16).toUpperCase().padLeft(2, '0')}');
      }
    }
    return b.toString();
  }

  Uri? _page(String p) => Uri.tryParse('$baseUrl$p?embed=1');
  Uri? artistPage(String artist) => _page('/artist/${encode(artist)}');
  Uri? albumPage(String artist, String album) =>
      _page('/album/${encode(artist)}/${encode(album)}');
  Uri? trackPage(String artist, String title) =>
      _page('/track/${encode(artist)}/${encode(cleanQueryTitle(title))}');

  // HTTP

  void _setStatus(FmStatus s) {
    status = s;
    notifyListeners();
  }

  /// (HTTP status, body) or null on a network failure; updates [status].
  Future<(int, String)?> _request(String method, String path,
      {Map<String, String>? query,
      Map<String, Object?>? body,
      Duration timeout = const Duration(seconds: 20)}) async {
    final uri = Uri.parse(baseUrl + path).replace(queryParameters: query);
    final req = http.Request(method, uri)
      ..headers['Authorization'] = 'Bearer ${settings.fmToken}';
    if (body != null) {
      req.headers['Content-Type'] = 'application/json';
      req.body = jsonEncode(body);
    }
    final http.Response res;
    try {
      // the timeout covers the body too: a stalled body must not block the queue
      res = await (() async => http.Response.fromStream(await _http.send(req)))()
          .timeout(timeout);
    } catch (e) {
      Diag.instance.log('fm $method $path failed: ${e.runtimeType}');
      _setStatus(FmStatus.unreachable);
      return null;
    }
    final c = res.statusCode;
    if (c >= 200 && c < 300) {
      _setStatus(FmStatus.ok);
    } else if (c == 401) {
      _setStatus(FmStatus.authFailed);
    } else if (c == 404 || c >= 500) {
      // 404 is never a real answer of our API: the domain is routed elsewhere
      _setStatus(FmStatus.unreachable);
    } else {
      notifyListeners();
    }
    return (c, utf8.decode(res.bodyBytes, allowMalformed: true));
  }

  // Now playing, scrobble, love

  void nowPlaying(Track t) {
    if (!isEnabled) return;
    unawaited(_request('POST', '/api/nowplaying', body: {
      'artist': t.artist,
      'title': cleanQueryTitle(t.title),
      'album': t.album,
      'duration': t.duration,
    }));
  }

  /// Queues a scrobble. As on the desktop, the caller bumps the local
  /// playcount itself ([FmCache.set]); this only queues and flushes.
  Future<void> scrobble(Track t, DateTime start) async {
    if (!isEnabled) return;
    await cache.enqueue('scrobble', {
      'artist': t.artist,
      'title': cleanQueryTitle(t.title),
      'album': t.album,
      'ts': start.millisecondsSinceEpoch ~/ 1000,
      'duration': t.duration,
    });
    await refreshPending();
    unawaited(flush());
  }

  /// The cache is updated at once, the server learns via the queue.
  /// False when FM is off.
  Future<bool> setLoved(Track t, bool loved) async {
    if (!isEnabled) return false;
    _lovedMeanwhile.add(FmCache.key(t.artist, t.title));
    await cache.set(t.artist, t.title, loved: loved);
    await cache.enqueue('love', {
      'artist': t.artist,
      'title': cleanQueryTitle(t.title),
      'loved': loved,
    });
    await refreshPending();
    unawaited(flush());
    return true;
  }

  // Queue flush (FIFO)

  static String? _endpoint(String kind) => switch (kind) {
        'scrobble' => '/api/scrobble',
        'love' => '/api/love',
        _ => null,
      };

  /// Sends the queue oldest first. A network failure, 401, 404, 429 or 5xx
  /// keeps the item (and everything behind it) for later; any other 4xx drops it.
  Future<void> flush() async {
    if (!isEnabled || _flushing) return;
    _flushing = true;
    try {
      while (true) {
        final item = await cache.firstPending();
        if (item == null) break;
        final path = _endpoint(item.kind);
        if (path == null) {
          Diag.instance.log('fm queue: unknown kind ${item.kind}, dropped');
          await cache.removePending(item.id);
          continue;
        }
        final r = await _request('POST', path, body: item.payload);
        if (r == null) break;
        final code = r.$1;
        if (code >= 200 && code < 300) {
          await cache.removePending(item.id);
        } else if (code == 401 || code == 404 || code == 429 || code >= 500) {
          break;
        } else {
          Diag.instance.log('fm queue: ${item.kind} rejected with $code, dropped');
          await cache.removePending(item.id);
        }
      }
    } finally {
      _flushing = false;
      await refreshPending();
    }
  }

  /// Flushes every 5 minutes while the app runs.
  void startFlushTimer() {
    _timer?.cancel();
    _timer = Timer.periodic(const Duration(minutes: 5), (_) => flush());
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  // Sync

  /// App resume: [sync] unless one ran in the last 10 minutes.
  Future<void> syncIfStale() async {
    final l = _lastSync;
    if (l != null && DateTime.now().difference(l) < const Duration(minutes: 10)) return;
    await sync();
  }

  /// Flushes the queue, then, only when it is empty, pulls the server stats
  /// into the cache (pulling earlier would bring stale numbers).
  Future<void> sync() async {
    if (!isEnabled || _syncing) return;
    _syncing = true;
    try {
      _lastSync = DateTime.now();
      _lovedMeanwhile.clear();
      await flush();
      if (await cache.pendingCount() != 0) return;
      final r = await _request('GET', '/api/stats', timeout: const Duration(seconds: 60));
      if (r == null || r.$1 < 200 || r.$1 >= 300) return;
      final rows = <FmStatRow>[];
      try {
        final obj = jsonDecode(r.$2);
        final tracks = obj is Map ? obj['tracks'] : null;
        if (tracks is! List) return;
        for (final t in tracks) {
          if (t is! Map || t['artist'] is! String || t['title'] is! String) continue;
          rows.add(FmStatRow(t['artist'] as String, t['title'] as String,
              (t['playcount'] as num?)?.toInt() ?? 0, t['loved'] == true));
        }
      } catch (_) {
        return;
      }
      if (rows.isEmpty) return; // an empty answer is ignored entirely
      await cache.mergeFromServer(rows, keepLoved: {..._lovedMeanwhile});
      Diag.instance.log('fm stats pulled: ${rows.length} tracks');
      onStatsPulled?.call();
    } finally {
      _syncing = false;
    }
  }

  // Per-track info

  /// Cached stats; asks GET /api/track when unknown or [force].
  Future<FmStats?> info(Track t, {bool force = false}) async {
    if (!isEnabled) return null;
    final cached = await cache.get(t.artist, t.title);
    if (!force && cached?.playcount != null) return cached;
    final r = await lookup(t.artist, t.title);
    if (r == null) return cached?.playcount != null ? cached : null;
    // queued scrobbles and loves are not on the server yet; never lower a local playcount
    final local = await cache.get(t.artist, t.title);
    final hasQueue = await cache.pendingCount() > 0;
    final pc = (r.playcount ?? 0) > (local?.playcount ?? 0) ? r.playcount! : (local?.playcount ?? 0);
    final loved = (hasQueue && local != null) ? local.loved : r.loved;
    await cache.set(t.artist, t.title, playcount: pc, loved: loved);
    return FmStats(pc, loved);
  }

  /// Raw GET /api/track, no cache side effects.
  Future<FmStats?> lookup(String artist, String title) async {
    if (!isEnabled || artist.isEmpty || title.isEmpty) return null;
    final r = await _request('GET', '/api/track',
        query: {'artist': artist, 'title': cleanQueryTitle(title)});
    if (r == null || r.$1 < 200 || r.$1 >= 300) return null;
    try {
      final o = jsonDecode(r.$2);
      if (o is! Map) return null;
      return FmStats((o['playcount'] as num?)?.toInt() ?? 0, o['loved'] == true);
    } catch (_) {
      return null;
    }
  }

  /// Settings page "Перевірити": null = OK, otherwise the reason.
  Future<String?> check() async {
    if (settings.fmToken.isEmpty) return 'не вказано токен';
    final r = await _request('GET', '/api/stats', timeout: const Duration(seconds: 30));
    if (r == null) return 'сервер недоступний';
    if (r.$1 >= 200 && r.$1 < 300) return null;
    if (r.$1 == 401) return 'токен не прийнято (401)';
    return 'помилка сервера (${r.$1})';
  }
}
