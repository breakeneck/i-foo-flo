import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

class HaException implements Exception {
  final String message;
  const HaException(this.message);
  @override
  String toString() => message;
}

enum HaPhase { off, connecting, online, authFailed, unreachable }

@immutable
class HaStatus {
  final HaPhase phase;

  /// Readable (Ukrainian) reason for [HaPhase.unreachable] / [HaPhase.authFailed].
  final String? text;
  const HaStatus(this.phase, {this.text});

  bool get isOnline => phase == HaPhase.online;

  @override
  bool operator ==(Object other) =>
      other is HaStatus && other.phase == phase && other.text == text;
  @override
  int get hashCode => Object.hash(phase, text);
  @override
  String toString() => 'HaStatus($phase, $text)';
}

/// One media_player entity as last reported by Home Assistant.
@immutable
class HaEntity {
  final String id;
  final String name;

  /// playing, paused, buffering, idle, off, standby, unavailable, ...
  final String state;
  final double? volume;
  final bool muted;
  final String? contentId;
  final String? title;
  final String? artist;
  final Duration? duration;

  /// Position as of [positionAnchor]; see [positionAt].
  final Duration? position;

  /// When [position] was true, in local clock terms: the server's
  /// media_position_updated_at, or the local receive time when that stamp
  /// does not look right (server clock skew).
  final DateTime? positionAnchor;
  final int supportedFeatures;

  const HaEntity({
    required this.id,
    required this.name,
    required this.state,
    this.volume,
    this.muted = false,
    this.contentId,
    this.title,
    this.artist,
    this.duration,
    this.position,
    this.positionAnchor,
    this.supportedFeatures = 0,
  });

  bool get isPlaying => state == 'playing';
  bool get isAvailable => state != 'unavailable' && state != 'unknown';

  Duration? positionAt(DateTime now) {
    var p = position;
    if (p == null) return null;
    final a = positionAnchor;
    if (isPlaying && a != null) p += now.difference(a);
    final d = duration;
    if (d != null && p > d) p = d;
    return p < Duration.zero ? Duration.zero : p;
  }
}

/// What [HaOutput] needs from Home Assistant; [HaClient] implements it and
/// tests use a fake.
abstract class HaApi {
  ValueListenable<HaStatus> get status;
  ValueListenable<Map<String, HaEntity>> get mediaPlayers;
  Future<void> callService(String domain, String service,
      {String? entityId, Map<String, dynamic>? data});
}

abstract class HaSocket {
  Stream<String> get messages;
  void send(String text);
  Future<void> close();
}

typedef HaConnector = Future<HaSocket> Function(Uri wsUri);

class _IoSocket implements HaSocket {
  final WebSocket ws;
  _IoSocket(this.ws);
  @override
  Stream<String> get messages =>
      ws.where((m) => m is String).cast<String>();
  @override
  void send(String text) => ws.add(text);
  @override
  Future<void> close() => ws.close();
}

Future<HaSocket> ioHaConnector(Uri uri) async =>
    _IoSocket(await WebSocket.connect(uri.toString()));

/// Turns what the user typed into the websocket address. Accepts a missing
/// scheme (http is assumed, and port 8123 when none is given), a trailing
/// slash, and a full `/api/websocket` address. Null for empty input.
Uri? haWebSocketUri(String input) {
  var s = input.trim();
  if (s.isEmpty) return null;
  var defaultPort = false;
  if (!s.contains('://')) {
    s = 'http://$s';
    defaultPort = true;
  }
  final u = Uri.tryParse(s);
  if (u == null || u.host.isEmpty) return null;
  final scheme = switch (u.scheme.toLowerCase()) {
    'http' || 'ws' => 'ws',
    'https' || 'wss' => 'wss',
    _ => null,
  };
  if (scheme == null) return null;
  var path = u.path;
  if (path.endsWith('/')) path = path.substring(0, path.length - 1);
  if (path.endsWith('/api/websocket')) {
    path = path.substring(0, path.length - '/api/websocket'.length);
  }
  return Uri(
    scheme: scheme,
    host: u.host,
    port: u.hasPort ? u.port : (defaultPort ? 8123 : null),
    path: '$path/api/websocket',
  );
}

Duration haBackoff(int attempt) =>
    Duration(seconds: (1 + 2 * attempt) < 30 ? 1 + 2 * attempt : 30);

class _AuthInvalid implements Exception {
  final String message;
  _AuthInvalid(this.message);
}

/// One websocket connection: message ids, pending results, subscriptions.
class _Conn {
  final HaSocket sock;
  _Conn(this.sock);

  int _id = 0;
  final _pending = <int, Completer<dynamic>>{};
  final _events = <int, void Function(Map<String, dynamic>)>{};
  final _auth = Completer<void>();
  final _closed = Completer<void>();
  int? subId;

  /// Token accepted: commands work, even before the first sync finished.
  bool authed = false;

  Future<void> get closed => _closed.future;
  bool get isClosed => _closed.isCompleted;

  void send(Map<String, dynamic> m) => sock.send(jsonEncode(m));

  void onMessage(String raw) {
    final Object? j;
    try {
      j = jsonDecode(raw);
    } catch (_) {
      return;
    }
    if (j is! Map<String, dynamic>) return;
    switch (j['type']) {
      case 'auth_required':
        break; // the token is sent by [authenticate]
      case 'auth_ok':
        if (!_auth.isCompleted) _auth.complete();
      case 'auth_invalid':
        if (!_auth.isCompleted) {
          _auth.completeError(_AuthInvalid('${j['message'] ?? ''}'));
        }
      case 'result':
        final c = _pending[j['id']];
        if (c == null || c.isCompleted) return;
        if (j['success'] == true) {
          c.complete(j['result']);
        } else {
          final e = j['error'];
          final msg = e is Map ? '${e['message'] ?? e['code'] ?? ''}' : '';
          c.completeError(HaException(msg.isEmpty ? 'Помилка Home Assistant' : msg));
        }
      case 'pong':
        final c = _pending[j['id']];
        if (c != null && !c.isCompleted) c.complete(null);
      case 'event':
        final h = _events[j['id']];
        final ev = j['event'];
        if (h != null && ev is Map<String, dynamic>) h(ev);
    }
  }

  void onClosed() {
    if (!_closed.isCompleted) _closed.complete();
    final err = const HaException("З'єднання з Home Assistant закрито");
    for (final c in _pending.values.toList()) {
      if (!c.isCompleted) c.completeError(err);
    }
    _pending.clear();
    if (!_auth.isCompleted) _auth.completeError(err);
  }

  Future<void> authenticate(String token) {
    send({'type': 'auth', 'access_token': token});
    return _auth.future.then((_) => authed = true);
  }

  Future<dynamic> command(Map<String, dynamic> msg,
      {Duration timeout = const Duration(seconds: 20),
      void Function(Map<String, dynamic>)? onEvent}) {
    if (isClosed) {
      return Future.error(const HaException("Немає з'єднання з Home Assistant"));
    }
    final id = ++_id;
    final c = Completer<dynamic>();
    _pending[id] = c;
    if (onEvent != null) _events[id] = onEvent;
    send({...msg, 'id': id});
    return c.future.timeout(timeout, onTimeout: () {
      throw const HaException('Home Assistant не відповідає');
    }).whenComplete(() => _pending.remove(id));
  }
}

class _Raw {
  String state;
  final Map<String, dynamic> attrs;
  DateTime? anchor;
  Object? _stamp;
  _Raw(this.state, this.attrs);

  /// Decides which local time the media position belongs to. A stamp from
  /// the future, or (for live pushes) one far in the past, means the server
  /// clock differs from ours: use the receive time instead.
  void reanchor(DateTime now, bool fresh) {
    final raw = attrs['media_position_updated_at'];
    if (raw == _stamp && anchor != null) return;
    _stamp = raw;
    final t = raw is String ? DateTime.tryParse(raw) : null;
    if (t == null ||
        t.isAfter(now.add(const Duration(seconds: 3))) ||
        (fresh && now.difference(t) > const Duration(seconds: 5)) ||
        now.difference(t) > const Duration(hours: 24)) {
      anchor = now;
    } else {
      anchor = t;
    }
  }

  HaEntity build(String id) {
    Duration? secs(String k) {
      final v = attrs[k];
      return v is num ? Duration(milliseconds: (v * 1000).round()) : null;
    }

    String? text(String k) => attrs[k]?.toString();
    final vol = attrs['volume_level'];
    final feat = attrs['supported_features'];
    final name = text('friendly_name');
    return HaEntity(
      id: id,
      name: name != null && name.isNotEmpty ? name : id,
      state: state,
      volume: vol is num ? vol.toDouble().clamp(0.0, 1.0) : null,
      muted: attrs['is_volume_muted'] == true,
      contentId: text('media_content_id'),
      title: text('media_title'),
      artist: text('media_artist'),
      duration: secs('media_duration'),
      position: secs('media_position'),
      positionAnchor: anchor,
      supportedFeatures: feat is num ? feat.toInt() : 0,
    );
  }
}

/// Home Assistant websocket client: keeps one connection alive (backoff,
/// pings), and mirrors the media_player entities through
/// `subscribe_entities`. Uses only commands a non-admin user may send.
class HaClient implements HaApi {
  final HaConnector _connector;
  final Duration connectTimeout;
  final Duration pingInterval;
  final Duration pingTimeout;
  final Duration Function(int attempt) _backoff;
  final DateTime Function() _now;

  HaClient({
    HaConnector? connector,
    this.connectTimeout = const Duration(seconds: 10),
    this.pingInterval = const Duration(seconds: 30),
    this.pingTimeout = const Duration(seconds: 10),
    Duration Function(int attempt)? backoff,
    DateTime Function()? now,
  })  : _connector = connector ?? ioHaConnector,
        _backoff = backoff ?? haBackoff,
        _now = now ?? DateTime.now;

  final _status = ValueNotifier(const HaStatus(HaPhase.off));
  final _players = ValueNotifier<Map<String, HaEntity>>(const {});

  @override
  ValueListenable<HaStatus> get status => _status;
  @override
  ValueListenable<Map<String, HaEntity>> get mediaPlayers => _players;

  Uri? _uri;
  String _token = '';
  int _gen = 0;
  _Conn? _conn;
  var _raws = <String, _Raw>{};
  Completer<void>? _wake;
  bool _reachedOnline = false;

  void _setStatus(HaStatus s) {
    if (_status.value != s) _status.value = s;
  }

  void _publish() {
    final out = <String, HaEntity>{};
    for (final e in _raws.entries) {
      try {
        out[e.key] = e.value.build(e.key);
      } catch (_) {} // one odd entity must not break the others
    }
    _players.value = out;
  }

  /// Starts (or restarts) the connection. Empty url or token turns it off.
  void configure(String url, String token) {
    final uri = haWebSocketUri(url);
    token = token.trim();
    if (uri == null || token.isEmpty) {
      _stop();
      _setStatus(const HaStatus(HaPhase.off));
      return;
    }
    if (uri == _uri && token == _token && _gen > 0 && _running) return;
    _stop();
    _uri = uri;
    _token = token;
    _running = true;
    _setStatus(const HaStatus(HaPhase.connecting));
    _run(_gen);
  }

  bool _running = false;

  void _stop() {
    _gen++;
    _running = false;
    _wakeUp();
    final c = _conn;
    _conn = null;
    c?.sock.close().catchError((_) {});
    c?.onClosed();
    _raws = {};
    _publish();
  }

  Future<void> dispose() async {
    _stop();
    _status.dispose();
    _players.dispose();
  }

  /// App came back to the foreground: reconnect now or verify the link.
  Future<void> resume() async {
    if (!_running) return;
    final c = _conn;
    if (c == null) {
      _wakeUp();
      return;
    }
    try {
      await c.command({'type': 'ping'}, timeout: const Duration(seconds: 3));
    } catch (_) {
      c.sock.close().catchError((_) {});
    }
  }

  /// Re-reads the list of media players (new speakers show up).
  Future<void> refreshPlayers() async {
    final c = _conn;
    if (c == null || !_status.value.isOnline) return;
    await _sync(c);
  }

  @override
  Future<void> callService(String domain, String service,
      {String? entityId,
      Map<String, dynamic>? data,
      Duration timeout = const Duration(seconds: 20)}) async {
    final c = _conn;
    if (c == null || !c.authed || c.isClosed) {
      throw const HaException("Немає з'єднання з Home Assistant");
    }
    await c.command({
      'type': 'call_service',
      'domain': domain,
      'service': service,
      if (data != null) 'service_data': data,
      if (entityId != null) 'target': {'entity_id': entityId},
    }, timeout: timeout);
  }

  /// One-off test for the settings page; returns how many media players the
  /// token can see. Throws [HaException] with a readable reason.
  Future<int> check(String url, String token) async {
    final uri = haWebSocketUri(url);
    if (uri == null) throw const HaException('Невірна адреса Home Assistant');
    if (token.trim().isEmpty) throw const HaException('Вкажіть токен');
    final HaSocket sock;
    try {
      sock = await _connector(uri).timeout(connectTimeout);
    } catch (e) {
      throw HaException(_describe(e));
    }
    final c = _Conn(sock);
    final sub = sock.messages
        .listen(c.onMessage, onDone: c.onClosed, onError: (_) => c.onClosed());
    try {
      await c.authenticate(token.trim()).timeout(connectTimeout);
      final states = await c.command({'type': 'get_states'});
      return states is List
          ? states
              .where((s) =>
                  s is Map && '${s['entity_id']}'.startsWith('media_player.'))
              .length
          : 0;
    } on _AuthInvalid {
      throw const HaException('Токен не прийнято');
    } catch (e) {
      throw e is HaException ? e : HaException(_describe(e));
    } finally {
      unawaited(sub.cancel());
      sock.close().catchError((_) {});
    }
  }

  // ---- connection loop ----

  Future<void> _run(int gen) async {
    var attempt = 0;
    while (gen == _gen) {
      String? why;
      _reachedOnline = false;
      try {
        final sock = await _connector(_uri!).timeout(connectTimeout);
        if (gen != _gen) {
          sock.close().catchError((_) {});
          return;
        }
        await _session(sock, gen);
      } on _AuthInvalid {
        if (gen == _gen) {
          _setStatus(const HaStatus(HaPhase.authFailed,
              text: 'Токен не прийнято Home Assistant'));
        }
        return; // retrying cannot help
      } catch (e) {
        why = _describe(e);
      }
      if (gen != _gen) return;
      if (_reachedOnline) attempt = 0;
      attempt++;
      _setStatus(HaStatus(HaPhase.unreachable,
          text: why ?? "З'єднання з Home Assistant втрачено"));
      await _sleep(_backoff(attempt));
      if (gen == _gen) _setStatus(const HaStatus(HaPhase.connecting));
    }
  }

  Future<void> _session(HaSocket sock, int gen) async {
    final c = _Conn(sock);
    final sub = sock.messages
        .listen(c.onMessage, onDone: c.onClosed, onError: (_) => c.onClosed());
    _conn = c;
    try {
      await c.authenticate(_token).timeout(connectTimeout);
      await _sync(c);
      _reachedOnline = true;
      if (gen == _gen) _setStatus(const HaStatus(HaPhase.online));
      while (gen == _gen && !c.isClosed) {
        final t = Completer<void>();
        final timer = Timer(pingInterval, t.complete);
        await Future.any([t.future, c.closed]);
        timer.cancel();
        if (gen != _gen || c.isClosed) break;
        try {
          await c.command({'type': 'ping'}, timeout: pingTimeout);
        } catch (_) {
          break;
        }
      }
      if (gen == _gen && !c.isClosed) {
        throw const HaException("З'єднання з Home Assistant втрачено");
      }
      if (gen == _gen) {
        throw const HaException("З'єднання з Home Assistant закрито");
      }
    } finally {
      if (identical(_conn, c)) _conn = null;
      unawaited(sub.cancel());
      c.onClosed();
      sock.close().catchError((_) {});
    }
  }

  /// get_states to learn which entities are media players, then subscribe to
  /// exactly those. (An empty entity_ids list would mean "everything".)
  Future<void> _sync(_Conn c) async {
    final states = await c.command({'type': 'get_states'});
    final now = _now();
    final raws = <String, _Raw>{};
    if (states is List) {
      for (final s in states) {
        if (s is! Map) continue;
        final id = '${s['entity_id']}';
        if (!id.startsWith('media_player.')) continue;
        try {
          raws[id] = _fromState(s, now);
        } catch (_) {}
      }
    }
    if (c.subId != null) {
      final old = c.subId!;
      c.subId = null;
      c._events.remove(old);
      try {
        await c.command({'type': 'unsubscribe_events', 'subscription': old});
      } catch (_) {}
    }
    _raws = raws;
    _publish();
    if (raws.isEmpty) return;
    var first = true;
    final p = c.command({
      'type': 'subscribe_entities',
      'entity_ids': raws.keys.toList()..sort(),
    }, onEvent: (ev) {
      _onEvent(ev, fresh: !first);
      first = false;
    });
    c.subId = c._id;
    await p;
  }

  _Raw _fromState(Map s, DateTime now) {
    final a = s['attributes'];
    final r = _Raw('${s['state']}',
        a is Map ? Map<String, dynamic>.from(a) : <String, dynamic>{});
    r.reanchor(now, false);
    return r;
  }

  void _onEvent(Map<String, dynamic> ev, {required bool fresh}) {
    final now = _now();
    var changed = false;
    final add = ev['a'];
    if (add is Map) {
      for (final e in add.entries) {
        final id = '${e.key}';
        final v = e.value;
        if (!id.startsWith('media_player.') || v is! Map) continue;
        try {
          final r = _Raw('${v['s']}',
              v['a'] is Map ? Map<String, dynamic>.from(v['a']) : {});
          r.reanchor(now, fresh);
          _raws[id] = r;
          changed = true;
        } catch (_) {}
      }
    }
    final diffs = ev['c'];
    if (diffs is Map) {
      for (final e in diffs.entries) {
        final r = _raws['${e.key}'];
        final d = e.value;
        if (r == null || d is! Map) continue;
        final plus = d['+'];
        for (final p in plus is List ? plus : [plus]) {
          if (p is! Map) continue;
          if (p['s'] != null) r.state = '${p['s']}';
          if (p['a'] is Map) r.attrs.addAll(Map<String, dynamic>.from(p['a']));
        }
        final minus = d['-'];
        if (minus is Map && minus['a'] is List) {
          for (final k in minus['a'] as List) {
            r.attrs.remove('$k');
          }
        }
        r.reanchor(now, true);
        changed = true;
      }
    }
    final gone = ev['r'];
    if (gone is List) {
      for (final id in gone) {
        changed = _raws.remove('$id') != null || changed;
      }
    }
    if (changed) _publish();
  }

  Future<void> _sleep(Duration d) {
    final c = Completer<void>();
    final t = Timer(d, () {
      if (!c.isCompleted) c.complete();
    });
    _wake = c;
    return c.future.whenComplete(t.cancel);
  }

  void _wakeUp() {
    final c = _wake;
    if (c != null && !c.isCompleted) c.complete();
  }

  /// Readable text; never contains the token.
  static String _describe(Object e) {
    if (e is HaException) return e.message;
    if (e is TimeoutException) return 'Home Assistant не відповідає';
    if (e is HandshakeException || e is TlsException) {
      return 'Помилка захищеного з\'єднання з Home Assistant';
    }
    if (e is SocketException) {
      return "Немає зв'язку з Home Assistant: ${e.message}";
    }
    if (e is WebSocketException) {
      return 'Home Assistant відхилив підключення: ${e.message}';
    }
    return "Не вдалося з'єднатися з Home Assistant";
  }
}
