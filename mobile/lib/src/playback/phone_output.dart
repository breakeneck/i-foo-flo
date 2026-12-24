import 'dart:async';

import 'package:audio_session/audio_session.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:just_audio/just_audio.dart';

import '../core/diagnostics.dart';
import '../core/track.dart';
import '../transport/sftp_audio_source.dart';
import '../transport/ssh_session.dart';
import 'audio_output.dart';

/// The part of the player that [PhoneOutput] needs; tests replace it.
abstract class PhoneEngine {
  /// Fires on every playback event or player state change.
  Stream<void> get changes;

  /// Playback errors reported by the platform player.
  Stream<Object> get errors;

  /// A call or another app took the audio focus, or the headphones were
  /// unplugged.
  Stream<void> get interruptions;

  ProcessingState get processingState;
  bool get playing;
  Duration get position;
  Duration? get duration;

  /// Replaces the loaded file; completes when it is ready to play. Throws
  /// when it cannot be opened, or when a newer [open] cut it off.
  Future<void> open(String path, Duration? initial);
  Future<void> play();
  Future<void> pause();
  Future<void> stop();
  Future<void> seek(Duration position);
  Future<void> dispose();
}

class JustAudioEngine implements PhoneEngine {
  final AudioPlayer _player;
  final SshSession? _session;
  SftpAudioSource? _source;

  JustAudioEngine({AudioPlayer? player, SshSession? session})
      : _session = session,
        _player = player ??
            AudioPlayer(
              audioLoadConfiguration: const AudioLoadConfiguration(
                androidLoadControl: AndroidLoadControl(
                  // Start after 1 s of audio instead of 2.5 s; keep 30 s ahead
                  // (a 50 s buffer only costs CPU for the SSH decryption).
                  minBufferDuration: Duration(seconds: 15),
                  maxBufferDuration: Duration(seconds: 30),
                  bufferForPlaybackDuration: Duration(seconds: 1),
                  bufferForPlaybackAfterRebufferDuration: Duration(seconds: 3),
                ),
              ),
            ) {
    unawaited(_configureSession());
  }

  Future<void> _configureSession() async {
    try {
      final s = await AudioSession.instance;
      await s.configure(const AudioSessionConfiguration.music());
    } catch (e) {
      Diag.instance.log('audio session: $e');
    }
  }

  @override
  Stream<void> get changes {
    late StreamController<void> c;
    final subs = <StreamSubscription<void>>[];
    c = StreamController<void>.broadcast(
      onListen: () {
        subs.add(_player.playbackEventStream.listen((_) => c.add(null),
            onError: (_) {}));
        subs.add(_player.playerStateStream.listen((_) => c.add(null),
            onError: (_) {}));
      },
      onCancel: () {
        for (final s in subs) {
          s.cancel();
        }
      },
    );
    return c.stream;
  }

  @override
  Stream<Object> get errors {
    late StreamController<Object> c;
    final subs = <StreamSubscription<Object?>>[];
    c = StreamController<Object>.broadcast(
      onListen: () {
        void err(Object e, StackTrace _) => c.add(e);
        subs.add(_player.playbackEventStream.listen((_) {}, onError: err));
        subs.add(_player.playerStateStream.listen((_) {}, onError: err));
      },
      onCancel: () {
        for (final s in subs) {
          s.cancel();
        }
      },
    );
    return c.stream;
  }

  @override
  Stream<void> get interruptions async* {
    final s = await AudioSession.instance;
    yield* Stream.multi((m) {
      final a = s.interruptionEventStream.where((e) => e.begin).listen(
          (_) => m.add(null));
      final b = s.becomingNoisyEventStream.listen((_) => m.add(null));
      m.onCancel = () {
        a.cancel();
        b.cancel();
      };
    });
  }

  @override
  ProcessingState get processingState => _player.processingState;
  @override
  bool get playing => _player.playing;
  @override
  Duration get position => _player.position;
  @override
  Duration? get duration => _player.duration;

  @override
  Future<void> open(String path, Duration? initial) async {
    final old = _source;
    final source = SftpAudioSource(path, tag: path, session: _session);
    _source = source;
    source.warmUp();
    try {
      await _player.setAudioSource(source, initialPosition: initial);
    } finally {
      unawaited(old?.close());
    }
  }

  @override
  Future<void> play() => _player.play();
  @override
  Future<void> pause() => _player.pause();
  @override
  Future<void> stop() async {
    final src = _source;
    _source = null;
    try {
      await _player.stop();
    } finally {
      unawaited(src?.close());
    }
  }

  @override
  Future<void> seek(Duration position) => _player.seek(position);

  @override
  Future<void> dispose() async {
    await _player.dispose();
    await _source?.close();
  }
}

/// Plays on the phone itself: just_audio fed over SFTP. Focus, interruptions
/// (calls) and "headphones unplugged" are handled by just_audio through
/// audio_session; the resulting pause shows up in [state].
class PhoneOutput implements AudioOutput {
  final PhoneEngine _engine;
  final SshSession _ssh;
  final Duration keepAliveAfterPause;
  final List<StreamSubscription<Object?>> _subs = [];

  PhoneOutput({
    PhoneEngine? engine,
    SshSession? session,
    this.keepAliveAfterPause = const Duration(minutes: 5),
  })  : _engine = engine ?? JustAudioEngine(session: session),
        _ssh = session ?? SshSession.instance {
    _subs.add(_engine.changes.listen((_) => _onChange()));
    _subs.add(_engine.errors.listen(_onStreamError));
    _subs.add(_engine.interruptions.listen((_) {
      // A pause that arrives while loading must win over the autoplay.
      if (_loading) _wantPlay = false;
    }));
  }

  @override
  String get id => 'phone';
  @override
  String get name => 'Телефон';
  @override
  bool get isRemote => false;

  final _state = ValueNotifier<OutputState>(OutputState(
      phase: OutputPhase.idle, position: Duration.zero, at: DateTime.now()));
  @override
  ValueListenable<OutputState> get state => _state;

  /// The phone has no volume of its own: the system buttons do it.
  final _volume = ValueNotifier<double?>(null);
  @override
  ValueListenable<double?> get volume => _volume;

  final _ended = StreamController<void>.broadcast();
  @override
  Stream<void> get ended => _ended.stream;

  @override
  Track? adopt(Track? Function(String path) find) => null;

  int _gen = 0;
  bool _hasSource = false;
  bool _loading = false;

  /// What the user last asked for; only matters while loading, where a pause
  /// (button or interruption) must beat the autoplay.
  bool _wantPlay = false;
  bool _completedSent = false;
  String? _loadError;

  /// A playback error while audio is still buffered: not shown until the
  /// player really stops, dropped when it plays again.
  String? _streamError;
  bool _streamErrorShown = false;
  Timer? _keepAliveTimer;

  @override
  Future<void> load(Track track,
      {Duration start = Duration.zero, bool autoplay = true}) async {
    final gen = ++_gen;
    _loadError = null;
    _streamError = null;
    _streamErrorShown = false;
    _completedSent = false;
    _wantPlay = autoplay;
    _loading = true;
    _hasSource = false;
    _publish(OutputPhase.loading, start, null);
    try {
      await _engine.open(track.path, start == Duration.zero ? null : start);
    } catch (e) {
      // A newer load (or stop) cut this one off: the player aborts the old
      // request, which surfaces here as "Connection aborted" and the like.
      if (gen != _gen) return;
      _loading = false;
      Diag.instance.log('phone load failed: $e');
      _loadError = 'Не вдалося відкрити трек: ${_describe(e)}';
      _emit();
      return;
    }
    if (gen != _gen) return;
    _loading = false;
    _hasSource = true;
    if (_wantPlay) unawaited(_engine.play().catchError((_) {}));
    _emit();
  }

  @override
  Future<void> play() async {
    _wantPlay = true;
    _loadError = null;
    _streamError = null;
    _streamErrorShown = false;
    if (!_loading) {
      // After the end just_audio would sit on "completed": start over.
      if (_engine.processingState == ProcessingState.completed) {
        await _engine.seek(Duration.zero);
      }
      _rearm();
      unawaited(_engine.play().catchError((_) {}));
    }
    _emit();
  }

  @override
  Future<void> pause() async {
    _wantPlay = false;
    await _engine.pause();
    _emit();
  }

  @override
  Future<void> stop() async {
    _gen++; // cancels a load in progress
    _wantPlay = false;
    _loading = false;
    _hasSource = false;
    _loadError = null;
    _streamError = null;
    _streamErrorShown = false;
    try {
      await _engine.stop();
    } catch (_) {}
    _publish(OutputPhase.idle, Duration.zero, null);
  }

  @override
  Future<void> seek(Duration position) async {
    if (!_hasSource) return;
    await _engine.seek(position);
    _rearm();
    _emit();
  }

  @override
  Future<void> setVolume(double value) async {}

  @override
  Future<void> dispose() async {
    _gen++;
    _keepAliveTimer?.cancel();
    _release();
    for (final s in _subs) {
      await s.cancel();
    }
    await _engine.dispose();
    await _ended.close();
  }

  // ---- state ----

  /// `ended` may fire again once the player is out of "completed" (a stop
  /// mode replays the same loaded track). Not while it still sits there.
  void _rearm() {
    if (_engine.processingState != ProcessingState.completed) {
      _completedSent = false;
    }
  }

  void _onChange() {
    final ps = _engine.processingState;
    _rearm();
    if (ps == ProcessingState.completed) {
      if (!_loading && !_completedSent) {
        _completedSent = true;
        // just_audio keeps `playing` true after the end; a seek would restart it
        unawaited(_engine.pause().catchError((_) {}));
        _ended.add(null);
      }
    }
    _emit();
  }

  void _onStreamError(Object e) {
    // While a load runs its own future reports the failure.
    if (_loading) return;
    Diag.instance.log('phone player error: $e');
    _streamError = 'Помилка відтворення: ${_describe(e)}';
    _streamErrorShown = false;
    _emit();
  }

  bool get _engineStopped {
    if (!_engine.playing) return true;
    final ps = _engine.processingState;
    return ps == ProcessingState.idle ||
        ps == ProcessingState.loading ||
        ps == ProcessingState.buffering;
  }

  void _emit() {
    if (_streamError != null) {
      if (_engineStopped) {
        _streamErrorShown = true;
      } else if (_streamErrorShown) {
        _streamError = null; // it plays again
        _streamErrorShown = false;
      }
    }
    final OutputPhase phase;
    if (_loadError != null || (_streamError != null && _streamErrorShown)) {
      phase = OutputPhase.error;
    } else if (_loading) {
      phase = OutputPhase.loading;
    } else {
      switch (_engine.processingState) {
        case ProcessingState.idle:
          phase = _hasSource ? OutputPhase.paused : OutputPhase.idle;
        case ProcessingState.loading:
        case ProcessingState.buffering:
          phase = _engine.playing ? OutputPhase.loading : OutputPhase.paused;
        case ProcessingState.ready:
          phase = _engine.playing ? OutputPhase.playing : OutputPhase.paused;
        case ProcessingState.completed:
          phase = OutputPhase.paused;
      }
    }
    _publish(phase, _engine.position, _engine.duration);
  }

  void _publish(OutputPhase phase, Duration position, Duration? duration) {
    _state.value = OutputState(
      phase: phase,
      position: position,
      at: DateTime.now(),
      duration: duration,
      message: phase == OutputPhase.error ? (_loadError ?? _streamError) : null,
    );
    _applyKeepAlive(phase);
  }

  /// The SSH link must stay up while sound is coming from it; after a pause
  /// it is given a few minutes, so a short break does not cost a reconnect.
  void _applyKeepAlive(OutputPhase phase) {
    switch (phase) {
      case OutputPhase.playing:
      case OutputPhase.loading:
        _keepAliveTimer?.cancel();
        _keepAliveTimer = null;
        _ssh.keepAliveInBackground = true;
      case OutputPhase.paused:
        if (_keepAliveTimer == null && _ssh.keepAliveInBackground) {
          _keepAliveTimer = Timer(keepAliveAfterPause, () {
            _keepAliveTimer = null;
            _release();
          });
        }
      case OutputPhase.idle:
      case OutputPhase.error:
        _keepAliveTimer?.cancel();
        _keepAliveTimer = null;
        _release();
    }
  }

  /// Lets the SSH monitor sleep again; if the app is already in the
  /// background that happens now, otherwise at its next pause.
  void _release() {
    if (!_ssh.keepAliveInBackground) return;
    _ssh.keepAliveInBackground = false;
    final life = WidgetsBinding.instance.lifecycleState;
    if (life != null && life != AppLifecycleState.resumed) _ssh.pause();
  }

  static String _describe(Object e) {
    if (e is PlayerException) return e.message ?? 'код ${e.code}';
    return '$e';
  }
}
