import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:foofloo/src/core/track.dart';
import 'package:foofloo/src/ha/cast_server.dart';
import 'package:foofloo/src/ha/ha_client.dart';
import 'package:foofloo/src/playback/audio_output.dart';
import 'package:foofloo/src/playback/ha_output.dart';

const _tick = Duration(milliseconds: 20);

/// Minimal Home Assistant websocket server.
class FakeHa {
  late HttpServer server;
  final token = 'secret-token';
  var connections = 0;
  final commands = <Map<String, dynamic>>[];
  final sockets = <WebSocket>[];
  List<Map<String, dynamic>> states = [];
  bool rejectAuth = false;
  bool failCalls = false;
  bool answerPing = true;
  int? subId;

  Future<void> start() async {
    server = await HttpServer.bind('127.0.0.1', 0);
    server.transform(WebSocketTransformer()).listen(_serve);
  }

  Uri get url => Uri.parse('http://127.0.0.1:${server.port}/');

  void _serve(WebSocket ws) {
    connections++;
    sockets.add(ws);
    ws.add(jsonEncode({'type': 'auth_required', 'ha_version': '2026.1'}));
    void add(String t) {
      try {
        if (ws.readyState == WebSocket.open) ws.add(t);
      } catch (_) {}
    }

    ws.listen((raw) {
      final m = jsonDecode(raw as String) as Map<String, dynamic>;
      if (m['type'] == 'auth') {
        if (rejectAuth || m['access_token'] != token) {
          add(jsonEncode({'type': 'auth_invalid', 'message': 'Invalid'}));
        } else {
          add(jsonEncode({'type': 'auth_ok'}));
        }
        return;
      }
      commands.add(m);
      final id = m['id'];
      void result(dynamic r) =>
          add(jsonEncode({'id': id, 'type': 'result', 'success': true, 'result': r}));
      switch (m['type']) {
        case 'get_states':
          result(states);
        case 'subscribe_entities':
          subId = id as int;
          result(null);
          final a = {
            for (final s in states)
              if ((m['entity_ids'] as List).contains(s['entity_id']))
                s['entity_id']: {'s': s['state'], 'a': s['attributes']}
          };
          add(jsonEncode({'id': id, 'type': 'event', 'event': {'a': a}}));
        case 'unsubscribe_events':
          result(null);
        case 'ping':
          if (answerPing) add(jsonEncode({'id': id, 'type': 'pong'}));
        case 'call_service':
          if (failCalls) {
            add(jsonEncode({
              'id': id,
              'type': 'result',
              'success': false,
              'error': {'code': 'not_found', 'message': 'Service not found'}
            }));
          } else {
            result({'context': {}});
          }
        default:
          add(jsonEncode({
            'id': id,
            'type': 'result',
            'success': false,
            'error': {'code': 'unauthorized', 'message': 'Unauthorized'}
          }));
      }
    }, onError: (_) {});
  }

  void push(Map<String, dynamic> event) {
    for (final ws in sockets) {
      if (ws.readyState == WebSocket.open && subId != null) {
        ws.add(jsonEncode({'id': subId, 'type': 'event', 'event': event}));
      }
    }
  }

  Future<void> dropClients() async {
    for (final ws in sockets.toList()) {
      await ws.close();
    }
    sockets.clear();
  }

  Future<void> stop() async {
    await dropClients();
    await server.close(force: true);
  }
}

Map<String, dynamic> st(String id, String state, [Map<String, dynamic>? a]) =>
    {'entity_id': id, 'state': state, 'attributes': a ?? {}};

Future<void> until(bool Function() ok, {int ms = 3000}) async {
  final end = DateTime.now().add(Duration(milliseconds: ms));
  while (!ok()) {
    if (DateTime.now().isAfter(end)) fail('condition not reached');
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

HaClient client({HaConnector? connector}) => HaClient(
      connector: connector,
      backoff: (_) => const Duration(milliseconds: 50),
      pingInterval: const Duration(milliseconds: 100),
      pingTimeout: const Duration(milliseconds: 300),
      connectTimeout: const Duration(seconds: 2),
    );

void main() {
  group('haWebSocketUri', () {
    test('forgiving input', () {
      expect(haWebSocketUri('ha.local:8123')!.toString(),
          'ws://ha.local:8123/api/websocket');
      expect(haWebSocketUri('ha.local')!.toString(),
          'ws://ha.local:8123/api/websocket');
      expect(haWebSocketUri(' http://10.0.0.2:8123/ ')!.toString(),
          'ws://10.0.0.2:8123/api/websocket');
      expect(haWebSocketUri('https://ha.example.com/')!.toString(),
          'wss://ha.example.com/api/websocket');
      expect(haWebSocketUri('https://x.org/ha/')!.toString(),
          'wss://x.org/ha/api/websocket');
      expect(haWebSocketUri('ws://h:1/api/websocket')!.toString(),
          'ws://h:1/api/websocket');
      expect(haWebSocketUri('  '), isNull);
      expect(haWebSocketUri('ftp://x'), isNull);
    });
  });

  group('HaClient', () {
    late FakeHa ha;
    late HaClient c;

    setUp(() async {
      ha = FakeHa();
      await ha.start();
      ha.states = [
        st('light.kitchen', 'on'),
        st('media_player.mini', 'playing', {
          'friendly_name': 'Mini',
          'volume_level': 0.3,
          'media_content_id': 'http://x/a',
          'media_position': 10,
          'media_duration': 200,
          'media_position_updated_at': DateTime.now().toUtc().toIso8601String(),
          'supported_features': 12345,
        }),
        st('media_player.tv', 'off'),
      ];
      c = client();
    });
    tearDown(() async {
      await c.dispose();
      await ha.stop();
    });

    test('learns media players only, parses and applies compressed diffs',
        () async {
      c.configure('127.0.0.1:${ha.server.port}', ha.token);
      await until(() => c.status.value.isOnline);
      expect(c.mediaPlayers.value.keys, ['media_player.mini', 'media_player.tv']);
      final sub = ha.commands.firstWhere((m) => m['type'] == 'subscribe_entities');
      expect(sub['entity_ids'], ['media_player.mini', 'media_player.tv']);
      final e = c.mediaPlayers.value['media_player.mini']!;
      expect(e.name, 'Mini');
      expect(e.volume, 0.3);
      expect(e.isPlaying, isTrue);
      expect(e.position, const Duration(seconds: 10));
      expect(e.duration, const Duration(seconds: 200));
      expect(c.mediaPlayers.value['media_player.tv']!.name, 'media_player.tv');

      ha.push({
        'c': {
          'media_player.mini': {
            '+': {
              's': 'paused',
              'a': {'volume_level': 0.5, 'media_title': 'T'}
            },
            '-': {'a': ['media_content_id']},
          }
        },
        'r': ['media_player.tv'],
      });
      await until(() => !c.mediaPlayers.value.containsKey('media_player.tv'));
      final n = c.mediaPlayers.value['media_player.mini']!;
      expect(n.state, 'paused');
      expect(n.volume, 0.5);
      expect(n.title, 'T');
      expect(n.contentId, isNull);
      expect(n.name, 'Mini');

      // only commands a non-admin may send
      const allowed = {'get_states', 'subscribe_entities', 'unsubscribe_events', 'ping', 'call_service'};
      expect(ha.commands.map((m) => m['type']).toSet().difference(allowed), isEmpty);
    });

    test('position anchor: plausible stamp is kept, skewed one is not', () async {
      final far = DateTime.now().toUtc().add(const Duration(minutes: 7));
      ha.states = [
        st('media_player.mini', 'playing', {
          'media_position': 50,
          'media_position_updated_at': far.toIso8601String(),
        }),
      ];
      c.configure(ha.url.toString(), ha.token);
      await until(() => c.status.value.isOnline);
      final e = c.mediaPlayers.value['media_player.mini']!;
      final p = e.positionAt(DateTime.now())!;
      expect(p, lessThan(const Duration(seconds: 53)));
      expect(p, greaterThanOrEqualTo(const Duration(seconds: 50)));

      // live push whose stamp is 2 minutes old: server clock is behind
      final old = DateTime.now().toUtc().subtract(const Duration(minutes: 2));
      ha.push({
        'c': {
          'media_player.mini': {
            '+': {
              'a': {
                'media_position': 5,
                'media_position_updated_at': old.toIso8601String()
              }
            }
          }
        }
      });
      await until(() =>
          c.mediaPlayers.value['media_player.mini']!.position ==
          const Duration(seconds: 5));
      final q = c.mediaPlayers.value['media_player.mini']!.positionAt(DateTime.now())!;
      expect(q, lessThan(const Duration(seconds: 8)));
    });

    test('callService sends target and data; errors become HaException', () async {
      c.configure(ha.url.toString(), ha.token);
      await until(() => c.status.value.isOnline);
      await c.callService('media_player', 'volume_set',
          entityId: 'media_player.mini', data: {'volume_level': 0.4});
      final m = ha.commands.lastWhere((m) => m['type'] == 'call_service');
      expect(m['domain'], 'media_player');
      expect(m['service'], 'volume_set');
      expect(m['service_data'], {'volume_level': 0.4});
      expect(m['target'], {'entity_id': 'media_player.mini'});
      ha.failCalls = true;
      await expectLater(
          c.callService('media_player', 'x', entityId: 'media_player.mini'),
          throwsA(isA<HaException>()
              .having((e) => e.message, 'message', 'Service not found')));
    });

    test('invalid token: authFailed and no retry loop', () async {
      c.configure(ha.url.toString(), 'wrong');
      await until(() => c.status.value.phase == HaPhase.authFailed);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(ha.connections, 1);
      expect(c.status.value.text, isNot(contains('wrong')));
    });

    test('reconnects and refreshes the player list', () async {
      c.configure(ha.url.toString(), ha.token);
      await until(() => c.status.value.isOnline);
      expect(ha.connections, 1);
      ha.states = [...ha.states, st('media_player.new', 'idle')];
      await ha.dropClients();
      await until(() => ha.connections == 2 && c.status.value.isOnline);
      expect(c.mediaPlayers.value.containsKey('media_player.new'), isTrue);
    });

    test('unreachable server: status unreachable, retries', () async {
      final port = ha.server.port;
      await ha.stop();
      c.configure('127.0.0.1:$port', ha.token);
      await until(() => c.status.value.phase == HaPhase.unreachable);
      expect(c.status.value.text, isNotEmpty);
      ha = FakeHa();
      ha.server = await HttpServer.bind('127.0.0.1', port);
      ha.server.transform(WebSocketTransformer()).listen(ha._serve);
      await until(() => c.status.value.isOnline);
    });

    test('silent server (no pong) is dropped and reconnected', () async {
      c.configure(ha.url.toString(), ha.token);
      await until(() => c.status.value.isOnline);
      ha.answerPing = false;
      await until(() => ha.connections >= 2, ms: 20000);
    });

    test('check counts media players, rejects a bad token', () async {
      expect(await c.check(ha.url.toString(), ha.token), 2);
      await expectLater(c.check(ha.url.toString(), 'nope'),
          throwsA(isA<HaException>().having((e) => e.message, 'm', contains('Токен'))));
      await expectLater(c.check('', 'x'), throwsA(isA<HaException>()));
    });

    test('commands work as soon as the token is accepted (before online)',
        () async {
      var tried = false;
      Object? err;
      var okCall = false;
      c.mediaPlayers.addListener(() {
        if (tried || c.status.value.isOnline || c.mediaPlayers.value.isEmpty) return;
        tried = true;
        c
            .callService('media_player', 'media_play',
                entityId: 'media_player.mini')
            .then((_) => okCall = true, onError: (Object e) => err = e);
      });
      c.configure(ha.url.toString(), ha.token);
      await until(() => c.status.value.isOnline);
      await until(() => okCall || err != null);
      expect(tried, isTrue);
      expect(err, isNull);
    });

    test('odd attribute types do not break the sync', () async {
      ha.states = [
        st('media_player.odd', 'playing', {
          'friendly_name': 7,
          'media_content_id': 123,
          'media_title': 5,
          'media_artist': true,
          'supported_features': 3.0,
          'media_position_updated_at': 5,
          'volume_level': 'loud',
        }),
        st('media_player.ok', 'idle'),
      ];
      c.configure(ha.url.toString(), ha.token);
      await until(() => c.status.value.isOnline);
      final e = c.mediaPlayers.value['media_player.odd']!;
      expect(e.contentId, '123');
      expect(e.title, '5');
      expect(e.name, '7');
      expect(e.supportedFeatures, 3);
      expect(c.mediaPlayers.value.containsKey('media_player.ok'), isTrue);
      ha.push({
        'c': {
          'media_player.odd': {
            '+': {'a': {'media_content_id': 456}}
          }
        }
      });
      await until(() => c.mediaPlayers.value['media_player.odd']!.contentId == '456');
    });

    test('empty config turns it off', () async {
      c.configure(ha.url.toString(), ha.token);
      await until(() => c.status.value.isOnline);
      c.configure('', '');
      expect(c.status.value.phase, HaPhase.off);
      expect(c.mediaPlayers.value, isEmpty);
    });
  });

  group('HaOutput', () {
    late FakeApi api;
    late FakeCast cast;
    late HaOutput out;
    const id = 'media_player.mini';
    const track = Track(path: '/m/a.mp3', title: 'Song', artist: 'Art', duration: 100);
    var ended = 0;

    HaOutput make({Duration staleEnd = const Duration(minutes: 2)}) => HaOutput(
          ha: api,
          cast: cast,
          entityId: id,
          loadTimeout: const Duration(milliseconds: 300),
          volumeInterval: const Duration(milliseconds: 100),
          echoWindow: const Duration(milliseconds: 150),
          staleEnd: staleEnd,
        );

    setUp(() {
      api = FakeApi();
      cast = FakeCast();
      api.set(HaEntity(id: id, name: 'Mini', state: 'idle', volume: 0.2));
      out = make();
      ended = 0;
      out.ended.listen((_) => ended++);
    });
    tearDown(() => out.dispose());

    String urlOf() => cast.last.toString();

    Future<void> loadAndPlay({Duration pos = Duration.zero, double? vol}) async {
      await out.load(track);
      api.set(HaEntity(
          id: id,
          name: 'Mini',
          state: 'playing',
          contentId: urlOf(),
          position: pos,
          positionAnchor: DateTime.now(),
          duration: const Duration(seconds: 100),
          volume: vol ?? 0.2));
    }

    test('load sends play_media; entity playing makes it playing', () async {
      expect(out.volume.value, 0.2);
      await out.load(track, start: const Duration(seconds: 7));
      final c = api.calls.single;
      expect(c.service, 'play_media');
      expect(c.entityId, id);
      expect(c.data['media_content_id'], urlOf());
      expect(c.data['media_content_type'], 'music');
      expect((c.data['extra'] as Map)['current_time'], 7);
      expect(out.state.value.phase, OutputPhase.loading);
      // old content is still shown: ignored
      api.set(HaEntity(id: id, name: 'Mini', state: 'playing', contentId: 'http://old/x'));
      expect(out.state.value.phase, OutputPhase.loading);
      api.set(HaEntity(
          id: id,
          name: 'Mini',
          state: 'playing',
          contentId: urlOf(),
          position: const Duration(seconds: 7),
          positionAnchor: DateTime.now(),
          duration: const Duration(seconds: 100)));
      expect(out.state.value.phase, OutputPhase.playing);
      expect(out.state.value.positionNow(), greaterThanOrEqualTo(const Duration(seconds: 7)));
      expect(out.state.value.duration, const Duration(seconds: 100));
    });

    test('end of track: idle near the duration fires ended once', () async {
      await loadAndPlay(pos: const Duration(seconds: 97));
      api.set(HaEntity(id: id, name: 'Mini', state: 'idle', contentId: urlOf()));
      await Future<void>.delayed(_tick);
      expect(ended, 1);
      api.set(HaEntity(id: id, name: 'Mini', state: 'off'));
      await Future<void>.delayed(_tick);
      expect(ended, 1);
    });

    test('stop far from the end is an external stop: paused with a message',
        () async {
      await loadAndPlay(pos: const Duration(seconds: 20));
      api.set(HaEntity(id: id, name: 'Mini', state: 'idle'));
      await Future<void>.delayed(_tick);
      expect(ended, 0);
      expect(out.state.value.phase, OutputPhase.paused);
      expect(out.state.value.message, isNotEmpty);
    });

    test('someone else starts other media: takeover, no ended', () async {
      await loadAndPlay(pos: const Duration(seconds: 20));
      api.set(HaEntity(
          id: id, name: 'Mini', state: 'playing', contentId: 'https://spotify/x'));
      await Future<void>.delayed(_tick);
      expect(ended, 0);
      expect(out.state.value.phase, OutputPhase.paused);
      expect(out.state.value.message, contains('перехопили'));
      // later events of the foreign media change nothing
      api.set(HaEntity(id: id, name: 'Mini', state: 'idle'));
      expect(ended, 0);
    });

    test('pause/play/seek/stop send the services', () async {
      await loadAndPlay(pos: const Duration(seconds: 5));
      await out.pause();
      await out.seek(const Duration(seconds: 42));
      await out.play();
      await out.stop();
      expect(api.calls.map((c) => c.service),
          ['play_media', 'media_pause', 'media_seek', 'media_play', 'media_stop']);
      expect(api.calls[2].data['seek_position'], 42);
      expect(out.state.value.phase, OutputPhase.idle);
      api.set(HaEntity(id: id, name: 'Mini', state: 'idle'));
      expect(ended, 0);
    });

    test('volume: throttled with the final value; echo is ignored', () async {
      for (final v in [0.1, 0.2, 0.3, 0.4, 0.5]) {
        await out.setVolume(v);
      }
      // speaker echoes an intermediate value: slider must not jump
      api.set(HaEntity(id: id, name: 'Mini', state: 'idle', volume: 0.3));
      expect(out.volume.value, 0.5);
      await Future<void>.delayed(const Duration(milliseconds: 250));
      final sets = api.calls.where((c) => c.service == 'volume_set').toList();
      expect(sets.length, lessThanOrEqualTo(2));
      expect(sets.last.data['volume_level'], 0.5);
      // remote change after the window moves the slider
      api.set(HaEntity(id: id, name: 'Mini', state: 'idle', volume: 0.8));
      expect(out.volume.value, 0.8);
    });

    test('a newer load supersedes an older one still running', () async {
      final slow = Completer<Uri>();
      cast.pending.add(slow);
      final first = out.load(track);
      final second = out.load(const Track(path: '/m/b.mp3', title: 'B'));
      await second;
      slow.complete(Uri.parse('http://h/slow.mp3'));
      await first;
      final plays = api.calls.where((c) => c.service == 'play_media').toList();
      expect(plays.length, 1);
      expect(plays.single.data['media_content_id'], contains('b.mp3'));
      expect(out.state.value.phase, OutputPhase.loading);
    });

    test('speaker never starts: one retry with a fresh server, then the error',
        () async {
      await out.load(track);
      await until(() =>
          api.calls.where((c) => c.service == 'play_media').length == 2);
      expect(cast.invalidated, 1);
      expect(out.state.value.phase, OutputPhase.loading);
      await until(() => out.state.value.phase == OutputPhase.error);
      expect(out.state.value.message, contains('Колонка'));
      expect(cast.invalidated, 2);
      expect(api.calls.where((c) => c.service == 'play_media').length, 2);
      // it starts late and nothing newer was asked: accepted
      api.set(HaEntity(
          id: id,
          name: 'Mini',
          state: 'playing',
          contentId: urlOf(),
          position: Duration.zero,
          positionAnchor: DateTime.now()));
      expect(out.state.value.phase, OutputPhase.playing);
    });

    test('adopt takes over our track already playing', () async {
      final u = CastServer.sign(Uri.parse('http://10.0.0.1:45700'), 'k', '/m/a.mp3', 9999999999);
      expect(out.adopt((p) => track), isNull); // speaker idle
      api.set(HaEntity(
          id: id,
          name: 'Mini',
          state: 'playing',
          contentId: 'http://spotify/x',
          position: Duration.zero,
          positionAnchor: DateTime.now()));
      expect(out.adopt((p) => track), isNull); // foreign media
      api.set(HaEntity(
          id: id,
          name: 'Mini',
          state: 'playing',
          contentId: u.toString(),
          position: const Duration(seconds: 30),
          positionAnchor: DateTime.now(),
          duration: const Duration(seconds: 100)));
      String? asked;
      expect(out.adopt((p) {
        asked = p;
        return null;
      }), isNull);
      expect(asked, '/m/a.mp3');
      expect(out.adopt((p) => track), same(track));
      expect(out.state.value.phase, OutputPhase.playing);
      expect(out.state.value.positionNow(), greaterThanOrEqualTo(const Duration(seconds: 30)));
      expect(api.calls, isEmpty); // no network
      await out.pause();
      expect(api.calls.single.service, 'media_pause');
      // and the end is noticed
      api.set(HaEntity(id: id, name: 'Mini', state: 'playing', contentId: u.toString(), position: const Duration(seconds: 99), positionAnchor: DateTime.now(), duration: const Duration(seconds: 100)));
      api.set(HaEntity(id: id, name: 'Mini', state: 'idle'));
      await Future<void>.delayed(_tick);
      expect(ended, 1);
    });

    test('several devices: adopt only our own id; a foreign "by" is a takeover', () async {
      final mine = HaOutput(ha: api, cast: cast, entityId: id, ownId: 'aaaaaaaa');
      addTearDown(mine.dispose);
      final base = Uri.parse('http://10.0.0.1:45700');
      final own = CastServer.sign(base, 'k', '/m/a.mp3', 9999999999, by: 'aaaaaaaa');
      final other = CastServer.sign(base, 'k', '/m/a.mp3', 9999999999, by: 'bbbbbbbb');
      final plain = CastServer.sign(base, 'k', '/m/a.mp3', 9999999999);
      expect(own.toString(), endsWith('?by=aaaaaaaa'));
      HaEntity playing(Uri u) => HaEntity(
          id: id,
          name: 'Mini',
          state: 'playing',
          contentId: u.toString(),
          position: Duration.zero,
          positionAnchor: DateTime.now());
      api.set(playing(other));
      expect(mine.adopt((p) => track), isNull);
      api.set(playing(plain));
      expect(mine.adopt((p) => track), isNull);
      api.set(playing(own));
      expect(mine.adopt((p) => track), same(track));
      // the same track, same path, signed by another device: taken over
      api.set(playing(CastServer.sign(base, 'k', '/m/a.mp3', 9999999999, by: 'bbbbbbbb')));
      await Future<void>.delayed(_tick);
      expect(mine.state.value.phase, OutputPhase.paused);
      expect(mine.state.value.message, contains('перехопили'));
    });

    test('pause during a load wins once the track starts', () async {
      await out.load(track);
      await out.pause();
      expect(api.calls.map((c) => c.service), ['play_media']);
      expect(out.state.value.phase, OutputPhase.paused);
      api.set(HaEntity(
          id: id,
          name: 'Mini',
          state: 'playing',
          contentId: urlOf(),
          position: Duration.zero,
          positionAnchor: DateTime.now()));
      await Future<void>.delayed(_tick);
      expect(api.calls.last.service, 'media_pause');
      expect(out.state.value.phase, OutputPhase.paused);
    });

    test('pause while the link is still being made wins too', () async {
      final slow = Completer<Uri>();
      cast.pending.add(slow);
      final f = out.load(track);
      await out.pause();
      slow.complete(Uri.parse('http://h/1/slow.mp3'));
      await f;
      api.set(HaEntity(
          id: id,
          name: 'Mini',
          state: 'playing',
          contentId: 'http://h/1/slow.mp3',
          position: Duration.zero,
          positionAnchor: DateTime.now()));
      await Future<void>.delayed(_tick);
      expect(api.calls.last.service, 'media_pause');
    });

    test('commands are never sent to media that is not ours', () async {
      await loadAndPlay(pos: const Duration(seconds: 20));
      api.set(HaEntity(
          id: id, name: 'Mini', state: 'playing', contentId: 'https://spotify/x'));
      api.calls.clear();
      await out.pause();
      await out.seek(const Duration(seconds: 5));
      await out.stop();
      expect(api.calls, isEmpty);
    });

    test('stop during a load stops the previous track of ours', () async {
      await loadAndPlay(pos: const Duration(seconds: 20));
      await out.load(const Track(path: '/m/b.mp3'));
      api.calls.clear();
      await out.stop();
      expect(api.calls.single.service, 'media_stop');
    });

    test('our URL starting after stop() is stopped', () async {
      await out.load(track);
      final u = urlOf();
      await out.stop();
      expect(api.calls.map((c) => c.service), ['play_media']);
      api.set(HaEntity(id: id, name: 'Mini', state: 'playing', contentId: u));
      await Future<void>.delayed(_tick);
      expect(api.calls.last.service, 'media_stop');
      expect(out.state.value.phase, OutputPhase.idle);
    });

    test('a stale "ended" after a long outage is not an end', () async {
      final o = make(staleEnd: const Duration(milliseconds: 100));
      var n = 0;
      o.ended.listen((_) => n++);
      await o.load(track);
      api.set(HaEntity(
          id: id,
          name: 'Mini',
          state: 'playing',
          contentId: urlOf(),
          position: const Duration(milliseconds: 99800),
          positionAnchor: DateTime.now(),
          duration: const Duration(seconds: 100)));
      await Future<void>.delayed(const Duration(milliseconds: 500));
      api.set(HaEntity(id: id, name: 'Mini', state: 'idle'));
      await Future<void>.delayed(_tick);
      expect(n, 0);
      expect(o.state.value.phase, OutputPhase.paused);
      expect(o.state.value.position, Duration.zero);
      await o.dispose();
    });

    test('play_media failure: error', () async {
      api.failNext = true;
      await out.load(track);
      expect(out.state.value.phase, OutputPhase.error);
      expect(out.state.value.message, isNotEmpty);
    });

    test('start position is restored when the speaker began from 0', () async {
      await out.load(track, start: const Duration(seconds: 60));
      api.set(HaEntity(
          id: id,
          name: 'Mini',
          state: 'playing',
          contentId: urlOf(),
          position: Duration.zero,
          positionAnchor: DateTime.now()));
      await Future<void>.delayed(_tick);
      final seek = api.calls.where((c) => c.service == 'media_seek').toList();
      expect(seek.single.data['seek_position'], 60);
    });

    test('autoplay false pauses once it plays', () async {
      await out.load(track, autoplay: false);
      api.set(HaEntity(
          id: id,
          name: 'Mini',
          state: 'playing',
          contentId: urlOf(),
          position: Duration.zero,
          positionAnchor: DateTime.now()));
      await Future<void>.delayed(_tick);
      expect(api.calls.last.service, 'media_pause');
      expect(out.state.value.phase, OutputPhase.paused);
    });

    test('HA reconnect mid-track: keeps going, or ends if it ended meanwhile',
        () async {
      await loadAndPlay(pos: const Duration(seconds: 30));
      api.status.value = const HaStatus(HaPhase.unreachable, text: 'x');
      expect(out.state.value.phase, OutputPhase.playing);
      api.status.value = const HaStatus(HaPhase.online);
      api.set(HaEntity(
          id: id,
          name: 'Mini',
          state: 'playing',
          contentId: urlOf(),
          position: const Duration(seconds: 40),
          positionAnchor: DateTime.now(),
          duration: const Duration(seconds: 100)));
      expect(out.state.value.phase, OutputPhase.playing);
      expect(out.state.value.positionNow(), greaterThanOrEqualTo(const Duration(seconds: 39)));
      expect(ended, 0);

      // now the track finishes while we are disconnected
      api.status.value = const HaStatus(HaPhase.unreachable);
      out.state.value; // position was 40; pretend the link was down for a long time
      await out.seek(const Duration(seconds: 99));
      api.status.value = const HaStatus(HaPhase.online);
      api.set(HaEntity(id: id, name: 'Mini', state: 'idle'));
      await Future<void>.delayed(_tick);
      expect(ended, 1);
    });
  });
}

class Call {
  final String service;
  final String? entityId;
  final Map<String, dynamic> data;
  Call(this.service, this.entityId, this.data);
}

class FakeApi implements HaApi {
  @override
  final ValueNotifier<HaStatus> status =
      ValueNotifier(const HaStatus(HaPhase.online));
  @override
  final ValueNotifier<Map<String, HaEntity>> mediaPlayers = ValueNotifier({});
  final calls = <Call>[];
  bool failNext = false;

  void set(HaEntity e) => mediaPlayers.value = {...mediaPlayers.value, e.id: e};

  @override
  Future<void> callService(String domain, String service,
      {String? entityId, Map<String, dynamic>? data}) async {
    if (failNext) {
      failNext = false;
      throw const HaException('boom');
    }
    calls.add(Call(service, entityId, data ?? {}));
  }
}

class FakeCast implements CastUrls {
  final pending = <Completer<Uri>>[];
  Uri last = Uri();
  int invalidated = 0;
  int n = 0;

  @override
  Future<Uri> urlFor(Track t) {
    if (pending.isNotEmpty) return pending.removeAt(0).future;
    last = Uri.parse('http://10.0.0.1:45700/sig/${++n}/${t.fileName}');
    return Future.value(last);
  }

  @override
  void invalidate() => invalidated++;
}
