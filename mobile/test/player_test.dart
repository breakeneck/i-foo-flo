import 'dart:async';
import 'dart:math';

import 'package:audio_service/audio_service.dart';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:foofloo/src/core/settings.dart';
import 'package:foofloo/src/core/track.dart';
import 'package:foofloo/src/fm/fm_cache.dart';
import 'package:foofloo/src/fm/fm_client.dart';
import 'package:foofloo/src/library/library.dart';
import 'package:foofloo/src/library/library_db.dart';
import 'package:foofloo/src/playback/audio_handler.dart';
import 'package:foofloo/src/playback/audio_output.dart';
import 'package:foofloo/src/playback/player_controller.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class FakeOutput implements AudioOutput {
  FakeOutput(this.id, {this.remote = false, this.reportDuration});
  @override
  final String id;
  final bool remote;
  final Duration? reportDuration;
  @override
  String get name => id;
  @override
  bool get isRemote => remote;

  final _state = ValueNotifier(OutputState(
      phase: OutputPhase.idle, position: Duration.zero, at: DateTime.now()));
  @override
  ValueListenable<OutputState> get state => _state;
  @override
  final ValueNotifier<double?> volume = ValueNotifier(null);
  final _ended = StreamController<void>.broadcast();
  @override
  Stream<void> get ended => _ended.stream;

  final log = <String>[];
  final loads = <({Track track, Duration start, bool autoplay})>[];
  Object? failNext;
  Completer<void>? gate; // makes the next load wait
  Completer<void>? stopGate; // makes stop() hang
  Track? adoptResult;
  int adopts = 0;
  bool _pausedWhileLoading = false;
  int _gen = 0;
  Track? loaded;

  @override
  Track? adopt(Track? Function(String path) find) {
    adopts++;
    final t = adoptResult;
    if (t == null) return null;
    loaded = t;
    return find(t.path);
  }

  /// The speaker already plays [t] (after an app restart).
  void alreadyPlaying(Track t, Duration pos) {
    loaded = t;
    _set(OutputPhase.playing, pos);
  }

  void notice(String m) =>
      _set(_state.value.phase, _state.value.positionNow(), message: m);

  void _set(OutputPhase p, Duration pos, {String? message}) {
    _state.value = OutputState(
        phase: p,
        position: pos,
        at: DateTime.now(),
        duration: reportDuration ??
            (loaded != null && loaded!.duration > 0
                ? Duration(seconds: loaded!.duration)
                : null),
        message: message);
  }

  @override
  Future<void> load(Track track,
      {Duration start = Duration.zero, bool autoplay = true}) async {
    final gen = ++_gen;
    log.add('load ${track.path}');
    loads.add((track: track, start: start, autoplay: autoplay));
    loaded = track;
    final g = gate;
    gate = null;
    final f = failNext;
    failNext = null;
    _pausedWhileLoading = false;
    if (g != null) {
      _set(OutputPhase.loading, start);
      await g.future;
    }
    if (gen != _gen) return; // superseded: silent
    if (f != null) {
      _set(OutputPhase.error, start, message: 'не вдалося');
      throw f;
    }
    final play = autoplay && !_pausedWhileLoading;
    _pausedWhileLoading = false;
    _set(play ? OutputPhase.playing : OutputPhase.paused, start);
  }

  @override
  Future<void> play() async {
    log.add('play');
    _set(OutputPhase.playing, _state.value.positionNow());
  }

  @override
  Future<void> pause() async {
    log.add('pause');
    if (_state.value.phase == OutputPhase.loading) _pausedWhileLoading = true;
    _set(OutputPhase.paused, _state.value.positionNow());
  }

  @override
  Future<void> stop() async {
    log.add('stop');
    final sg = stopGate;
    if (sg != null) await sg.future;
    _gen++;
    loaded = null;
    _set(OutputPhase.idle, Duration.zero);
  }

  @override
  Future<void> seek(Duration p) async {
    log.add('seek ${p.inSeconds}');
    _set(_state.value.phase, p);
  }

  @override
  Future<void> setVolume(double v) async => volume.value = v;
  @override
  Future<void> dispose() async {}

  // test controls
  void finish() {
    _set(OutputPhase.paused, _state.value.duration ?? Duration.zero);
    _ended.add(null);
  }

  void endWhileIdle() {
    _set(OutputPhase.idle, Duration.zero);
    _ended.add(null);
  }

  void externalPause() => _set(OutputPhase.paused, _state.value.positionNow());
  void die() => _set(OutputPhase.error, _state.value.positionNow(),
      message: 'потік обірвався');
}

class _NoSecrets implements SecretStore {
  @override
  Future<String?> read(String key) async => null;
  @override
  Future<void> write(String key, String value) async {}
  @override
  Future<void> delete(String key) async {}
}

Track tr(String n, {int dur = 200, String artist = 'A'}) =>
    Track(path: '/m/$n.mp3', title: n, artist: artist, album: 'B', duration: dur);

void main() {
  late AppSettings settings;
  late LibraryDb db;
  late FmCache cache;
  late Library lib;
  late FmClient fm;
  late FakeOutput phone;
  late FakeOutput speaker;
  late ValueNotifier<List<AudioOutput>> ha;
  late PlayerController c;
  late DateTime now;
  late List<http.Request> requests;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  Future<void> build({
    Map<String, Object> prefs = const {},
    List<Track>? tracks,
    Random? random,
  }) async {
    SharedPreferences.setMockInitialValues(prefs);
    settings = await AppSettings.load(secrets: _NoSecrets());
    await settings.setFmToken('tok');
    db = LibraryDb();
    await db.open(path: inMemoryDatabasePath);
    cache = await FmCache.open(path: inMemoryDatabasePath);
    final list = tracks ?? [tr('1'), tr('2'), tr('3'), tr('4')];
    lib = Library(db, cache, settings, root: () => '/m', scan: (f, p) async => list);
    await lib.rescan();
    requests = [];
    fm = FmClient(settings, cache, client: MockClient((r) async {
      requests.add(r);
      return http.Response('', 500); // keeps scrobbles in the queue
    }));
    phone = FakeOutput('phone');
    speaker = FakeOutput('media_player.mini', remote: true);
    ha = ValueNotifier([speaker]);
    now = DateTime(2026, 1, 1, 12);
    c = PlayerController(
        settings: settings,
        library: lib,
        fm: fm,
        phone: phone,
        haOutputs: ha,
        clock: () => now,
        random: random ?? Random(7));
  }

  // Only for "nothing happened" checks. sqflite answers from another isolate,
  // so anything that must happen is waited for with [until].
  Future<void> settle() async {
    await pumpEventQueue();
    await Future<void>.delayed(const Duration(milliseconds: 30));
  }

  Future<void> until(FutureOr<bool> Function() cond) async {
    final end = DateTime.now().add(const Duration(seconds: 10));
    while (!await cond()) {
      if (DateTime.now().isAfter(end)) fail('condition not reached in 10 s');
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  setUp(() => build());
  tearDown(() async {
    await c.settled(); // scrobbles in flight must not meet a closed database
    await settle();
    c.dispose();
    await db.close();
    await cache.close();
  });

  void advance(int s) {
    now = now.add(Duration(seconds: s));
    c.tick();
  }

  List<String> paths(Iterable<Track> t) => t.map((e) => e.path).toList();

  group('order', () {
    test('next follows the playlist, the last track stops at 0:00', () async {
      await c.playTrack(lib.visible[2]);
      phone.finish();
      await settle();
      expect(c.current!.path, '/m/4.mp3');
      phone.finish();
      await settle();
      // end of the list: the track stays loaded, paused at the start
      expect(c.current!.path, '/m/4.mp3');
      expect(phone.log.last, 'seek 0');
      expect(c.isPlaying, isFalse);
      expect(phone.loads.length, 2);
    });

    test('previous: restarts after 3 s, otherwise goes back', () async {
      await c.playTrack(lib.visible[1]);
      await c.previous();
      expect(c.current!.path, '/m/1.mp3');
      await c.playTrack(lib.visible[2]);
      phone._set(OutputPhase.playing, const Duration(seconds: 10));
      await c.previous();
      expect(c.current!.path, '/m/3.mp3');
      expect(phone.log.last, 'seek 0');
    });

    test('shuffle never repeats the current track', () async {
      c.shuffle = true;
      await c.playTrack(lib.visible[0]);
      final seen = <String>{};
      for (var i = 0; i < 30; i++) {
        final before = c.current!.path;
        await c.next();
        expect(c.current!.path, isNot(before));
        seen.add(c.current!.path);
      }
      expect(seen.length, greaterThan(2));
    });
  });

  group('stop modes', () {
    test('once: stops after this track and releases itself', () async {
      c.stopAfter = StopAfter.once;
      await c.playTrack(lib.visible[0]);
      phone.finish();
      await settle();
      expect(c.current!.path, '/m/1.mp3');
      expect(c.isPlaying, isFalse);
      expect(c.stopAfter, StopAfter.off);
      // pressing play replays the same track (no reload)
      await c.toggle();
      expect(phone.loads.length, 1);
      expect(phone.log.last, 'play');
      phone.finish();
      await settle();
      expect(c.current!.path, '/m/2.mp3'); // the mode was released
    });

    test('always: stops after every track', () async {
      c.stopAfter = StopAfter.always;
      await c.playTrack(lib.visible[0]);
      for (var i = 0; i < 3; i++) {
        phone.finish();
        await settle();
        expect(c.current!.path, '/m/1.mp3');
        expect(c.stopAfter, StopAfter.always);
        await c.toggle();
      }
      expect(phone.loads.length, 1);
    });
  });

  group('queue', () {
    test('queued tracks go first, then the list goes on after them', () async {
      await c.playTrack(lib.visible[0]);
      c.enqueue(lib.visible[3]);
      c.playNext(lib.visible[2]);
      expect(paths(c.queue), ['/m/3.mp3', '/m/4.mp3']);
      phone.finish();
      await settle();
      expect(c.current!.path, '/m/3.mp3');
      phone.finish();
      await settle();
      expect(c.current!.path, '/m/4.mp3');
      expect(c.queue, isEmpty);
      expect(settings.queuePaths, isEmpty);
    });

    test('playQueued takes the track out; move and remove', () async {
      c.enqueue(lib.visible[0]);
      c.enqueue(lib.visible[1]);
      c.enqueue(lib.visible[2]);
      c.moveInQueue(2, 0);
      expect(paths(c.queue), ['/m/3.mp3', '/m/1.mp3', '/m/2.mp3']);
      c.removeFromQueue(1);
      expect(settings.queuePaths, ['/m/3.mp3', '/m/2.mp3']);
      await c.playQueued(1);
      expect(c.current!.path, '/m/2.mp3');
      expect(paths(c.queue), ['/m/3.mp3']);
    });
  });

  group('scrobble', () {
    Future<List<PendingItem>> pending() async =>
        (await cache.pendingItems()).where((p) => p.kind == 'scrobble').toList();

    Future<void> scrobbled(int n) async {
      await until(() async => (await pending()).length == n);
    }

    test('at half the track of really played time, once, ts = start', () async {
      final start = now;
      await c.playTrack(lib.visible[0]); // 200 s -> threshold 100 s
      advance(99);
      await settle();
      expect(await pending(), isEmpty);
      advance(2);
      await scrobbled(1);
      final p = await pending();
      expect(p.single.payload['ts'], start.millisecondsSinceEpoch ~/ 1000);
      await until(() => lib.byPath('/m/1.mp3')!.playcount == 1);
      advance(300);
      phone.finish();
      await settle();
      await c.settled();
      expect((await pending()).length, 1); // once per listen
    });

    test('paused time does not count', () async {
      await c.playTrack(lib.visible[0]);
      advance(60);
      await c.toggle(); // pause
      now = now.add(const Duration(hours: 1));
      await c.toggle(); // play
      advance(30);
      await settle();
      expect(await pending(), isEmpty);
      advance(15);
      await scrobbled(1);
    });

    test('long tracks: 240 s cap', () async {
      await build(tracks: [tr('1', dur: 1200)]);
      await c.playTrack(lib.visible[0]);
      advance(239);
      await settle();
      expect(await pending(), isEmpty);
      advance(2);
      await scrobbled(1);
    });

    test('zero duration in the tags: taken from the output', () async {
      await build(tracks: [tr('1', dur: 0)]);
      final out = FakeOutput('phone', reportDuration: const Duration(seconds: 80));
      c.dispose();
      c = PlayerController(
          settings: settings, library: lib, fm: fm, phone: out, haOutputs: ha,
          clock: () => now);
      await c.playTrack(lib.visible[0]);
      expect(c.duration, const Duration(seconds: 80));
      expect(c.current!.duration, 80);
      advance(41);
      await scrobbled(1);
    });

    test('a duration learnt from one output does not stay on the next', () async {
      await build(tracks: [tr('1', dur: 0)]);
      final out = FakeOutput('phone', reportDuration: const Duration(seconds: 80));
      speaker = FakeOutput('media_player.mini',
          remote: true, reportDuration: const Duration(seconds: 300));
      ha.value = [speaker];
      c.dispose();
      c = PlayerController(
          settings: settings, library: lib, fm: fm, phone: out, haOutputs: ha,
          clock: () => now);
      await c.playTrack(lib.visible[0]);
      await c.selectOutput('media_player.mini');
      expect(c.duration, const Duration(seconds: 300));
      await c.selectOutput('phone');
      expect(c.duration, const Duration(seconds: 80));
    });

    test('a track played to its end counts at the end', () async {
      await c.playTrack(lib.visible[0]);
      advance(100); // exactly the threshold, checked at the end too
      phone.finish();
      await scrobbled(1);
    });

    test('now playing is sent once per listen', () async {
      await c.playTrack(lib.visible[0]);
      await c.toggle();
      await c.toggle();
      await settle();
      expect(requests.where((r) => r.url.path == '/api/nowplaying').length, 1);
      await c.playTrack(lib.visible[1]);
      await until(() =>
          requests.where((r) => r.url.path == '/api/nowplaying').length == 2);
    });
  });

  group('outputs', () {
    test('switching mid-track keeps track, position and play state', () async {
      await c.playTrack(lib.visible[0], start: const Duration(seconds: 30));
      await c.selectOutput('media_player.mini');
      expect(phone.log.last, 'stop');
      expect(c.output.id, 'media_player.mini');
      expect(speaker.loads.single.track.path, '/m/1.mp3');
      expect(speaker.loads.single.start.inSeconds, 30);
      expect(speaker.loads.single.autoplay, isTrue);
      expect(settings.outputId, 'media_player.mini');
      // and back while paused: nothing is loaded (no sound) until play
      await c.toggle();
      await c.selectOutput('phone');
      expect(speaker.log.last, 'stop');
      expect(phone.loads.length, 1);
      expect(c.position.inSeconds, 30);
      await c.toggle();
      expect(phone.loads.last.autoplay, isTrue);
      expect(phone.loads.last.start.inSeconds, 30);
    });

    test('end of track on the old output is ignored', () async {
      await c.playTrack(lib.visible[0]);
      await c.selectOutput('media_player.mini');
      phone.finish();
      await settle();
      expect(c.current!.path, '/m/1.mp3');
      expect(speaker.loads.length, 1);
    });

    test('an external stop makes the controller paused', () async {
      await c.playTrack(lib.visible[0]);
      expect(c.isPlaying, isTrue);
      phone.externalPause();
      expect(c.isPlaying, isFalse);
      await c.toggle(); // resumes, no reload
      expect(phone.loads.length, 1);
      expect(phone.log.last, 'play');
    });

    test('volume goes to the active output', () async {
      await c.selectOutput('media_player.mini');
      await c.setVolume(0.4);
      expect(c.volume, 0.4);
      expect(phone.volume.value, isNull);
    });
  });

  group('restore', () {
    final saved = {
      'last_track': '/m/3.mp3',
      'last_position_ms': 45000,
      'queue_paths': ['/m/2.mp3', '/m/gone.mp3'],
    };

    test('phone: track and position back, paused, nothing loaded yet', () async {
      await build(prefs: saved);
      await c.restore();
      expect(c.current!.path, '/m/3.mp3');
      expect(c.position, const Duration(seconds: 45));
      expect(c.isPlaying, isFalse);
      expect(paths(c.queue), ['/m/2.mp3']);
      expect(phone.log, isEmpty);
      await c.toggle(); // first play opens it at the saved position
      expect(phone.loads.single.start, const Duration(seconds: 45));
    });

    test('speaker: attached only, nothing started or stopped', () async {
      await build(prefs: {...saved, 'queue_paths': <String>[], 'output_id': 'media_player.mini'});
      await c.restore();
      expect(c.output.id, 'media_player.mini');
      expect(speaker.log, isEmpty);
      expect(phone.log, isEmpty);
      expect(c.current!.path, '/m/3.mp3');
    });

    test('missing speaker: phone, paused; the saved choice stays', () async {
      await build(prefs: {...saved, 'output_id': 'media_player.gone'});
      await c.restore(wait: const Duration(milliseconds: 10));
      expect(c.output.id, 'phone');
      expect(phone.log, isEmpty);
      expect(settings.outputId, 'media_player.gone');
    });

    test('a speaker that shows up while waiting is used', () async {
      await build(prefs: {...saved, 'output_id': 'media_player.late'});
      final late = FakeOutput('media_player.late', remote: true);
      final f = c.restore(wait: const Duration(seconds: 5));
      await settle();
      ha.value = [speaker, late];
      await f;
      expect(c.output.id, 'media_player.late');
    });
  });

  group('failure', () {
    test('error is shown, nothing skips, play reopens where it died', () async {
      await c.playTrack(lib.visible[0], start: const Duration(seconds: 12));
      phone.die();
      expect(c.error, 'потік обірвався');
      expect(c.isPlaying, isFalse);
      await settle();
      expect(phone.loads.length, 1); // no skipping
      await c.toggle();
      expect(c.error, isNull);
      expect(phone.loads.length, 2);
      expect(phone.loads.last.track.path, '/m/1.mp3');
      expect(phone.loads.last.start.inSeconds, 12);
    });

    test('a load that throws sets the error and does not advance', () async {
      phone.failNext = StateError('boom');
      await c.playTrack(lib.visible[1]);
      expect(c.error, isNotNull);
      expect(c.current!.path, '/m/2.mp3');
      await settle();
      expect(phone.loads.length, 1);
      await c.toggle();
      expect(c.error, isNull);
      expect(c.isPlaying, isTrue);
    });
  });

  group('superseded actions', () {
    test('a slow load that is overtaken leaves no trace', () async {
      final gate = Completer<void>();
      phone.gate = gate;
      final first = c.playTrack(lib.visible[0]);
      await settle();
      final second = c.playTrack(lib.visible[1]);
      await second;
      gate.complete();
      await first;
      expect(c.current!.path, '/m/2.mp3');
      expect(c.error, isNull);
      expect(c.isPlaying, isTrue);
      expect(phone.loaded!.path, '/m/2.mp3');
    });

    test('a failing overtaken load does not set an error', () async {
      final gate = Completer<void>();
      phone.gate = gate;
      phone.failNext = StateError('Connection aborted');
      final first = c.playTrack(lib.visible[0]);
      await settle();
      await c.playTrack(lib.visible[1]);
      gate.complete();
      await first;
      expect(c.error, isNull);
      expect(c.current!.path, '/m/2.mp3');
    });

    test('switching output during a load: the old load is dropped', () async {
      final gate = Completer<void>();
      phone.gate = gate;
      final first = c.playTrack(lib.visible[0]);
      await settle();
      await c.selectOutput('media_player.mini');
      gate.complete();
      await first;
      expect(c.output.id, 'media_player.mini');
      expect(speaker.loads.single.track.path, '/m/1.mp3');
      expect(c.error, isNull);
    });
  });

  group('restore with a speaker', () {
    final saved = {
      'last_track': '/m/3.mp3',
      'last_position_ms': 45000,
      'queue_paths': ['/m/2.mp3'],
      'output_id': 'media_player.late',
    };

    test('queue and track are back at once; a user action wins', () async {
      await build(prefs: saved);
      final f = c.restore(wait: const Duration(seconds: 30));
      await pumpEventQueue();
      expect(c.current!.path, '/m/3.mp3');
      expect(paths(c.queue), ['/m/2.mp3']);
      // the user starts something before the speaker is found
      await c.playTrack(lib.visible[0]);
      c.enqueue(lib.visible[3]);
      final late = FakeOutput('media_player.late', remote: true);
      ha.value = [speaker, late];
      await f; // the wait ends: the restore was given up
      expect(c.output.id, 'phone');
      expect(c.current!.path, '/m/1.mp3'); // not orphaned
      expect(paths(c.queue), ['/m/2.mp3', '/m/4.mp3']);
      expect(late.adopts, 0);
    });

    test('a speaker that shows up after the wait is adopted', () async {
      await build(prefs: saved);
      await c.restore(wait: const Duration(milliseconds: 10));
      expect(c.output.id, 'phone');
      final late = FakeOutput('media_player.late', remote: true)
        ..adoptResult = lib.visible[1]
        ..alreadyPlaying(lib.visible[1], const Duration(seconds: 70));
      ha.value = [speaker, late];
      expect(c.output.id, 'media_player.late');
      expect(late.adopts, 1);
      expect(c.current!.path, '/m/2.mp3');
      expect(c.isPlaying, isTrue);
      expect(late.log, isEmpty); // not a single command
    });

    test('adopted track: pause, advance and a fresh listen all work', () async {
      await build(prefs: {...saved, 'queue_paths': <String>[], 'output_id': 'media_player.mini'});
      speaker
        ..adoptResult = lib.visible[1]
        ..alreadyPlaying(lib.visible[1], const Duration(seconds: 150));
      await c.restore();
      expect(c.current!.path, '/m/2.mp3');
      expect(c.isPlaying, isTrue);
      advance(300); // what played before is not counted again
      await settle();
      await c.settled();
      expect(await cache.pendingItems(), isEmpty);
      await c.toggle();
      expect(speaker.log, ['pause']);
      await c.toggle();
      speaker.finish();
      await settle();
      expect(speaker.loads.single.track.path, '/m/3.mp3'); // auto-advance
      advance(101);
      await until(() async => (await cache.pendingItems())
          .where((p) => p.kind == 'scrobble')
          .length == 1);
    });
  });

  group('notice, idle speaker, output switching', () {
    test('notice shows a message of a non-error state', () async {
      await c.selectOutput('media_player.mini');
      await c.playTrack(lib.visible[0]);
      speaker.notice('Колонку перехопили');
      expect(c.notice, 'Колонку перехопили');
      expect(c.error, isNull);
    });

    test('stop mode with an idle speaker sends it nothing', () async {
      c.stopAfter = StopAfter.always;
      await c.selectOutput('media_player.mini');
      await c.playTrack(lib.visible[0]);
      speaker.log.clear();
      speaker.endWhileIdle();
      await settle();
      expect(speaker.log, isEmpty);
      expect(c.current!.path, '/m/1.mp3');
    });

    test('a hanging stop() of the old speaker does not block the switch',
        () async {
      await c.selectOutput('media_player.mini');
      await c.playTrack(lib.visible[0]);
      speaker.stopGate = Completer<void>();
      await c.selectOutput('phone').timeout(const Duration(seconds: 2));
      expect(phone.loads.last.autoplay, isTrue);
      speaker.stopGate!.complete();
    });

    test('a quick second switch keeps the wish to play', () async {
      await c.playTrack(lib.visible[0], start: const Duration(seconds: 20));
      final gate = Completer<void>();
      speaker.gate = gate;
      final first = c.selectOutput('media_player.mini'); // speaker is slow
      await pumpEventQueue();
      await c.selectOutput('phone');
      gate.complete();
      await first;
      expect(c.output.id, 'phone');
      expect(phone.loads.last.autoplay, isTrue);
      expect(phone.loads.last.start.inSeconds, 20);
      expect(c.isPlaying, isTrue);
    });

    test('switching while paused loads nothing until play', () async {
      await c.playTrack(lib.visible[0], start: const Duration(seconds: 20));
      await c.toggle(); // pause
      await c.selectOutput('media_player.mini');
      expect(speaker.loads, isEmpty);
      expect(c.isPlaying, isFalse);
      await c.toggle();
      expect(speaker.loads.single.autoplay, isTrue);
      expect(speaker.loads.single.start.inSeconds, 20);
    });

    test('pause while loading wins', () async {
      final gate = Completer<void>();
      phone.gate = gate;
      final f = c.playTrack(lib.visible[0]);
      await pumpEventQueue();
      await c.toggle();
      expect(phone.log, contains('pause'));
      gate.complete();
      await f;
      expect(c.isPlaying, isFalse);
    });

    test('a seek during loading is applied when the load is done', () async {
      final gate = Completer<void>();
      phone.gate = gate;
      final f = c.playTrack(lib.visible[0]);
      await pumpEventQueue();
      await c.seek(const Duration(seconds: 50));
      expect(c.position.inSeconds, 50);
      expect(phone.log, isNot(contains('seek 50')));
      gate.complete();
      await f;
      expect(phone.log.last, 'seek 50');
      expect(c.position.inSeconds, 50);
    });
  });

  group('audio handler', () {
    late FlooAudioHandler h;
    setUp(() {
      h = FlooAudioHandler(releaseAfter: const Duration(milliseconds: 60));
      h.bind(c);
    });
    tearDown(() => h.unbind());

    test('stays playing while a speaker plays; remote volume wired', () async {
      await c.selectOutput('media_player.mini');
      speaker.volume.value = 0.5;
      await c.playTrack(lib.visible[0]);
      expect(h.playbackState.value.playing, isTrue);
      final info = h.androidPlaybackInfo.value as RemoteAndroidPlaybackInfo;
      expect(info.volume, 25);
      await h.androidSetRemoteVolume(10);
      expect(speaker.volume.value, closeTo(0.2, 1e-9));
      expect(h.mediaItem.value!.title, '1');
    });

    test('the foreground service is released after a pause, the track stays',
        () async {
      await c.playTrack(lib.visible[0]);
      await h.pause();
      expect(h.playbackState.value.processingState, AudioProcessingState.ready);
      await until(() =>
          h.playbackState.value.processingState == AudioProcessingState.idle);
      expect(c.current!.path, '/m/1.mp3');
      await h.play();
      expect(h.playbackState.value.processingState, AudioProcessingState.ready);
      expect(h.playbackState.value.playing, isTrue);
    });

    test('unbind takes the notification down; a new controller can bind',
        () async {
      await c.playTrack(lib.visible[0]);
      h.unbind();
      expect(h.mediaItem.value, isNull);
      expect(h.playbackState.value.processingState, AudioProcessingState.idle);
      await h.skipToNext(); // nobody is bound: nothing happens
      expect(phone.loads.length, 1);
      h.bind(c);
      expect(h.mediaItem.value!.title, '1');
    });
  });

  test('love flips the flag in library and controller', () async {
    await c.playTrack(lib.visible[0]);
    expect(await c.toggleLove(), isTrue);
    expect(c.current!.loved, isTrue);
    expect(lib.byPath('/m/1.mp3')!.loved, isTrue);
    expect(await c.toggleLove(), isTrue);
    expect(c.current!.loved, isFalse);
  });
}
