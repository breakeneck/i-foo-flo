import 'dart:async';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:foofloo/src/core/track.dart';
import 'package:foofloo/src/playback/audio_output.dart';
import 'package:foofloo/src/playback/phone_output.dart';
import 'package:foofloo/src/transport/sftp_audio_source.dart';
import 'package:foofloo/src/transport/ssh_session.dart';
import 'package:just_audio/just_audio.dart' show ProcessingState;

class FakeEngine implements PhoneEngine {
  final _changes = StreamController<void>.broadcast(sync: true);
  final _errors = StreamController<Object>.broadcast(sync: true);
  final _interruptions = StreamController<void>.broadcast(sync: true);
  @override
  Stream<void> get changes => _changes.stream;
  @override
  Stream<Object> get errors => _errors.stream;
  @override
  Stream<void> get interruptions => _interruptions.stream;

  @override
  ProcessingState processingState = ProcessingState.idle;
  @override
  bool playing = false;
  @override
  Duration position = Duration.zero;
  @override
  Duration? duration = const Duration(seconds: 200);

  final opened = <String>[];
  Completer<void>? openGate;
  Object? openError;
  int _gen = 0;

  void _changed() => _changes.add(null);

  @override
  Future<void> open(String path, Duration? initial) async {
    final gen = ++_gen;
    opened.add(path);
    processingState = ProcessingState.loading;
    final g = openGate;
    openGate = null;
    _changed();
    if (g != null) await g.future;
    // like just_audio: a newer open aborts the older one with an error
    if (gen != _gen) throw StateError('Connection aborted');
    final e = openError;
    openError = null;
    if (e != null) throw e;
    processingState = ProcessingState.ready;
    playing = false;
    position = initial ?? Duration.zero;
    _changed();
  }

  @override
  Future<void> play() async {
    if (processingState == ProcessingState.completed) {
      processingState = ProcessingState.ready;
      position = Duration.zero;
    }
    playing = true;
    _changed();
  }

  @override
  Future<void> pause() async {
    playing = false;
    _changed();
  }

  @override
  Future<void> stop() async {
    _gen++;
    playing = false;
    processingState = ProcessingState.idle;
    _changed();
  }

  @override
  Future<void> seek(Duration p) async {
    if (processingState == ProcessingState.completed) {
      processingState = ProcessingState.ready;
    }
    position = p;
    _changed();
  }

  @override
  Future<void> dispose() async {}

  void complete() {
    processingState = ProcessingState.completed; // `playing` stays true
    _changed();
  }

  void set(ProcessingState s) {
    processingState = s;
    _changed();
  }

  void error(Object e) => _errors.add(e);
  void interrupt() => _interruptions.add(null);
}

const track = Track(path: '/m/a.mp3', title: 'a', duration: 200);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FakeEngine engine;
  late SshSession ssh;
  late PhoneOutput out;
  late int ended;

  PhoneOutput make({Duration keep = const Duration(minutes: 5)}) {
    final o = PhoneOutput(engine: engine, session: ssh, keepAliveAfterPause: keep);
    o.ended.listen((_) => ended++);
    return o;
  }

  setUp(() {
    engine = FakeEngine();
    ssh = SshSession();
    ended = 0;
    out = make();
  });

  Future<void> tick() => pumpEventQueue();

  test('ended fires again when a finished track is replayed', () async {
    await out.load(track);
    engine.complete();
    await tick();
    expect(ended, 1);
    expect(engine.playing, isFalse); // paused by us: a seek must not restart it
    // stop mode: the controller seeks to the start and plays the same track
    await out.seek(Duration.zero);
    await out.play();
    expect(out.state.value.phase, OutputPhase.playing);
    engine.complete();
    await tick();
    expect(ended, 2);
    // and once more, with play alone (no seek)
    await out.play();
    engine.complete();
    await tick();
    expect(ended, 3);
  });

  test('ended fires once per completion', () async {
    await out.load(track);
    engine.complete();
    engine.complete(); // position events while it sits on "completed"
    await tick();
    expect(ended, 1);
  });

  test('a superseded load is silent', () async {
    final gate = Completer<void>();
    engine.openGate = gate;
    final first = out.load(track);
    await tick();
    final second = out.load(const Track(path: '/m/b.mp3'));
    await second;
    gate.complete(); // the first open now fails with "Connection aborted"
    await first;
    expect(out.state.value.phase, OutputPhase.playing);
    expect(out.state.value.message, isNull);
    expect(engine.opened, ['/m/a.mp3', '/m/b.mp3']);
  });

  test('a failing load reports an error state', () async {
    engine.openError = StateError('no such file');
    await out.load(track);
    expect(out.state.value.phase, OutputPhase.error);
    expect(out.state.value.message, contains('no such file'));
  });

  test('a pause while loading wins over autoplay', () async {
    final gate = Completer<void>();
    engine.openGate = gate;
    final f = out.load(track);
    await tick();
    await out.pause();
    gate.complete();
    await f;
    expect(engine.playing, isFalse);
    expect(out.state.value.phase, OutputPhase.paused);
  });

  test('an interruption while loading wins over autoplay', () async {
    final gate = Completer<void>();
    engine.openGate = gate;
    final f = out.load(track);
    await tick();
    engine.interrupt();
    gate.complete();
    await f;
    expect(engine.playing, isFalse);
    expect(out.state.value.phase, OutputPhase.paused);
  });

  group('a stream error with audio still buffered', () {
    test('is shown only when the player really stops', () async {
      await out.load(track);
      engine.set(ProcessingState.ready);
      expect(out.state.value.phase, OutputPhase.playing);
      engine.error('Connection aborted');
      await tick();
      expect(out.state.value.phase, OutputPhase.playing); // 30 s buffered
      expect(ssh.keepAliveInBackground, isTrue);
      engine.set(ProcessingState.buffering); // the buffer ran dry
      expect(out.state.value.phase, OutputPhase.error);
      expect(out.state.value.message, contains('Connection aborted'));
      expect(ssh.keepAliveInBackground, isFalse);
    });

    test('is dropped when it plays again', () async {
      await out.load(track);
      engine.error('x');
      engine.set(ProcessingState.buffering);
      expect(out.state.value.phase, OutputPhase.error);
      engine.set(ProcessingState.ready);
      expect(out.state.value.phase, OutputPhase.playing);
      expect(out.state.value.message, isNull);
    });
  });

  test('SSH is kept alive while playing, released a while after a pause',
      () async {
    out = make(keep: const Duration(milliseconds: 40));
    await out.load(track);
    expect(ssh.keepAliveInBackground, isTrue);
    await out.pause();
    expect(ssh.keepAliveInBackground, isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(ssh.keepAliveInBackground, isFalse);
  });

  test('stop releases SSH at once', () async {
    await out.load(track);
    await out.stop();
    expect(out.state.value.phase, OutputPhase.idle);
    expect(ssh.keepAliveInBackground, isFalse);
  });

  test('only a dead channel is worth a new one', () {
    expect(shouldResetChannel(StateError('socket closed')), isTrue);
    expect(shouldResetChannel(SftpStatusError(2, 'No such file')), isFalse);
  });
}
