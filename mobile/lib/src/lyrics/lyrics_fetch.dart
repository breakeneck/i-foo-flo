import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'lrc.dart';

class LyricsResult {
  final List<LyricLine> synced;
  final String? plain;
  final String source;

  /// An earlier provider failed on the network, so a better answer may exist.
  /// Do not cache such a result.
  final bool partial;
  const LyricsResult(this.synced, this.plain, this.source,
      {this.partial = false});

  bool get hasSynced => synced.isNotEmpty;
  LyricsResult asPartial() =>
      LyricsResult(synced, plain, source, partial: true);
}

/// Nothing found AND a provider could not be reached: "not found" would be a
/// lie, so the caller must not cache anything.
class LyricsNetworkError implements Exception {
  final String message;
  const LyricsNetworkError(this.message);
  @override
  String toString() => message;
}

const lyricsUserAgent = 'FooFlo/1.0 (music player)';
const _browserUa = 'Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 '
    '(KHTML, like Gecko) Chrome/126.0 Mobile Safari/537.36';

/// LRCLIB get, LRCLIB search, lyrics.ovh, Genius (only with a token): the
/// same chain as the desktop `Lyrics.fetch`.
class LyricsFetcher {
  final http.Client _client;
  final String Function() _geniusToken;
  final Duration timeout;

  LyricsFetcher({
    http.Client? client,
    String Function()? geniusToken,
    this.timeout = const Duration(seconds: 8),
  })  : _client = client ?? http.Client(),
        _geniusToken = geniusToken ?? (() => '');

  /// null = not found anywhere. Throws [LyricsNetworkError] when nothing was
  /// found and some provider was unreachable.
  Future<LyricsResult?> fetch({
    required String artist,
    required String title,
    String album = '',
    int duration = 0,
  }) async {
    var failed = false;
    final steps = <Future<LyricsResult?> Function()>[
      () => _lrclibGet(artist, title, album, duration),
      () => _lrclibSearch(artist, title),
      () => _lyricsOvh(artist, title),
      () => _genius(artist, title),
    ];
    for (final step in steps) {
      try {
        final r = await step();
        if (r != null) return failed ? r.asPartial() : r;
      } on _Unreachable {
        failed = true;
      }
    }
    if (failed) {
      throw const LyricsNetworkError('Не вдалося зв\'язатися із сервісами текстів');
    }
    return null;
  }

  /// Decoded JSON, null for "not found" (404 and other 4xx), throws
  /// [_Unreachable] for network trouble, timeouts, 5xx/429 and broken bodies.
  Future<dynamic> _json(Uri url, {Map<String, String>? headers}) async {
    final http.Response r;
    try {
      r = await _client.get(url, headers: {
        'User-Agent': lyricsUserAgent,
        ...?headers,
      }).timeout(timeout);
    } catch (_) {
      throw _Unreachable();
    }
    if (r.statusCode == 429 || r.statusCode >= 500) throw _Unreachable();
    if (r.statusCode != 200) return null;
    try {
      return jsonDecode(utf8.decode(r.bodyBytes));
    } catch (_) {
      throw _Unreachable();
    }
  }

  LyricsResult? _decode(Object? obj) {
    if (obj is! Map) return null;
    final s = obj['syncedLyrics'], p = obj['plainLyrics'];
    final synced = s is String && s.isNotEmpty ? parseLrc(s) : <LyricLine>[];
    final plain = p is String && p.trim().isNotEmpty ? p : null;
    if (synced.isEmpty && plain == null) return null;
    return LyricsResult(synced, plain, 'LRCLIB');
  }

  Future<LyricsResult?> _lrclibGet(
      String artist, String title, String album, int duration) async {
    final url = Uri.https('lrclib.net', '/api/get', {
      'artist_name': artist,
      'track_name': title,
      'album_name': album,
      if (duration > 0) 'duration': '$duration',
    });
    return _decode(await _json(url));
  }

  Future<LyricsResult?> _lrclibSearch(String artist, String title) async {
    final url = Uri.https('lrclib.net', '/api/search',
        {'artist_name': artist, 'track_name': title});
    final arr = await _json(url);
    if (arr is! List) return null;
    final items = arr.whereType<Map>().toList();
    for (final o in items) {
      final s = o['syncedLyrics'];
      if (s is String && s.isNotEmpty) {
        final r = _decode(o);
        if (r != null) return r;
      }
    }
    for (final o in items) {
      final r = _decode(o);
      if (r != null) return r;
    }
    return null;
  }

  Future<LyricsResult?> _lyricsOvh(String artist, String title) async {
    final url = Uri.parse('https://api.lyrics.ovh/v1/'
        '${Uri.encodeComponent(artist)}/${Uri.encodeComponent(title)}');
    final obj = await _json(url);
    final text = (obj is Map) ? obj['lyrics'] : null;
    if (text is! String || text.trim().isEmpty) return null;
    return LyricsResult(const [], text.trim(), 'lyrics.ovh');
  }

  Future<LyricsResult?> _genius(String artist, String title) async {
    final token = _geniusToken().trim();
    if (token.isEmpty) return null;
    final search = Uri.https('api.genius.com', '/search', {'q': '$artist $title'});
    final obj = await _json(search, headers: {
      'Authorization': 'Bearer $token',
      'User-Agent': _browserUa,
    });
    final resp = obj is Map ? obj['response'] : null;
    final hits = resp is Map ? resp['hits'] : null;
    if (hits is! List || hits.isEmpty || hits.first is! Map) return null;
    final result = (hits.first as Map)['result'];
    final pageUrl = result is Map ? result['url'] : null;
    if (pageUrl is! String) return null;
    final http.Response page;
    try {
      page = await _client
          .get(Uri.parse(pageUrl), headers: {'User-Agent': _browserUa}).timeout(timeout);
    } catch (_) {
      throw _Unreachable();
    }
    if (page.statusCode >= 500) throw _Unreachable();
    if (page.statusCode != 200) return null;
    final text = scrapeGenius(utf8.decode(page.bodyBytes, allowMalformed: true));
    return text == null ? null : LyricsResult(const [], text, 'Genius');
  }
}

class _Unreachable implements Exception {}

/// Text of the `Lyrics__Container` blocks of a Genius page, null when absent.
String? scrapeGenius(String html) {
  final parts = <String>[];
  var from = 0;
  while (true) {
    final start = html.indexOf('class="Lyrics__Container', from);
    if (start < 0) break;
    final open = html.indexOf('>', start);
    if (open < 0) break;
    final end = html.indexOf('</div>', open);
    if (end < 0) break;
    parts.add(html.substring(open + 1, end));
    from = end;
  }
  if (parts.isEmpty) return null;
  var body = parts.join('\n').replaceAll(RegExp(r'<br\s*/?>'), '\n');
  body = body.replaceAll(RegExp(r'<[^>]+>'), '');
  body = body
      .replaceAll('&amp;', '&')
      .replaceAll('&quot;', '"')
      .replaceAll('&#x27;', "'")
      .replaceAll('&#39;', "'")
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>');
  body = body.trim();
  return body.isEmpty ? null : body;
}
