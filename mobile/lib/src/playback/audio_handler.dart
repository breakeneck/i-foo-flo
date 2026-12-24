import 'dart:async';

import 'package:audio_service/audio_service.dart';

import '../core/diagnostics.dart';
import '../core/track.dart';
import 'audio_output.dart';
import 'player_controller.dart';

/// Lock screen, notification, headset buttons and (Android) the volume
/// buttons, all over the [PlayerController]. It holds no state of its own:
/// every change of the controller is mirrored into audio_service.
class FlooAudioHandler extends BaseAudioHandler with SeekHandler {
  /// Android drawable name for the love button (e.g. `drawable/ic_heart`).
  /// Without it the notification has no such button. Used by the first
  /// [attach] only: the service is configured once per process.
  final String? loveIcon;

  /// How long a pause may keep the foreground service (and with it the CPU
  /// wake lock) before it is released.
  final Duration releaseAfter;

  /// Range of the remote volume Android shows; 0..1 of the speaker maps to it.
  static const volumeSteps = 50;

  /// Use [attach]; the constructor is public for tests.
  FlooAudioHandler({this.loveIcon, this.releaseAfter = const Duration(minutes: 5)});

  static Future<FlooAudioHandler>? _init;

  /// One handler lives as long as the process (`AudioService.init` may run
  /// only once); the app's [PlayerController] comes and goes. Registers the
  /// service on first use and binds [player] to it. Null if the platform
  /// refuses to start the service (the app then plays without a notification).
  static Future<FlooAudioHandler?> attach(PlayerController player,
      {String? loveIcon}) async {
    try {
      final h = await (_init ??= AudioService.init(
        builder: () => FlooAudioHandler(loveIcon: loveIcon),
        config: const AudioServiceConfig(
          androidNotificationChannelId: 'ua.fooflo.mobile.playback',
          androidNotificationChannelName: 'FooFlo',
          // Kept after a pause (the SSH link needs the process); released by
          // the handler itself after [releaseAfter].
          androidNotificationOngoing: false,
          androidStopForegroundOnPause: false,
        ),
      ));
      h.bind(player);
      return h;
    } catch (e) {
      Diag.instance.log('audio service: $e');
      _init = null;
      return null;
    }
  }

  /// Unbinds the current controller and takes the notification down.
  static Future<void> detach() async {
    final f = _init;
    if (f == null) return;
    try {
      (await f).unbind();
    } catch (_) {}
  }

  PlayerController? _player;
  Timer? _releaseTimer;
  bool _released = false;

  void bind(PlayerController p) {
    unbind();
    _player = p;
    p.addListener(_sync);
    _sync();
  }

  void unbind() {
    final p = _player;
    if (p == null) return;
    p.removeListener(_sync);
    _player = null;
    _releaseTimer?.cancel();
    _releaseTimer = null;
    _released = false;
    _itemKey = null;
    _remote = null;
    mediaItem.add(null);
    // processingState idle makes audio_service stop the service
    playbackState.add(PlaybackState(processingState: AudioProcessingState.idle));
  }

  // ---- mirroring ----

  String? _itemKey;
  bool? _remote;
  int? _remoteVolume;

  void _sync() {
    final player = _player;
    if (player == null) return;
    final t = player.current;
    final s = player.output.state.value;

    final key = t == null
        ? null
        : '${t.path}|${t.duration}|${player.duration?.inSeconds}|${t.loved}';
    if (key != _itemKey) {
      _itemKey = key;
      mediaItem.add(t == null ? null : _item(player, t));
    }

    final playing = s.phase == OutputPhase.playing || s.phase == OutputPhase.loading;
    _scheduleRelease(playing);
    final controls = [
      MediaControl.skipToPrevious,
      playing ? MediaControl.pause : MediaControl.play,
      MediaControl.skipToNext,
      if (loveIcon != null && t != null)
        MediaControl.custom(
          androidIcon: loveIcon!,
          label: t.loved ? 'Прибрати лайк' : 'Лайк',
          name: 'love',
        ),
    ];
    playbackState.add(PlaybackState(
      controls: controls,
      androidCompactActionIndices: const [0, 1, 2],
      systemActions: const {
        MediaAction.seek,
        MediaAction.seekForward,
        MediaAction.seekBackward,
      },
      // `playing` stays true while a speaker plays, so Android keeps the
      // foreground service and the media session alive.
      playing: playing,
      processingState: _released
          ? AudioProcessingState.idle
          : switch (s.phase) {
              OutputPhase.idle => t == null
                  ? AudioProcessingState.idle
                  : AudioProcessingState.ready,
              OutputPhase.loading => AudioProcessingState.loading,
              OutputPhase.error => AudioProcessingState.error,
              _ => AudioProcessingState.ready,
            },
      updatePosition: player.position,
      updateTime: DateTime.now(),
      speed: s.phase == OutputPhase.playing ? 1.0 : 0.0,
    ));

    _syncVolume(player);
  }

  /// With `androidStopForegroundOnPause: false` audio_service keeps the
  /// foreground service and its CPU wake lock for as long as the session
  /// lives. The only call that ends them (AudioService.java: the transition
  /// to processingState idle runs `stop()`) is reporting `idle`, so some
  /// minutes after a pause that is what we report. The app keeps its track;
  /// the next play reports `ready` again and Android restarts the service.
  void _scheduleRelease(bool playing) {
    if (playing) {
      _releaseTimer?.cancel();
      _releaseTimer = null;
      _released = false;
    } else if (_releaseTimer == null && !_released) {
      _releaseTimer = Timer(releaseAfter, () {
        _releaseTimer = null;
        _released = true;
        _sync();
      });
    }
  }

  MediaItem _item(PlayerController player, Track t) {
    final fm = player.fm;
    final art = fm.artistImage(t.artist);
    return MediaItem(
      id: t.path,
      title: t.displayTitle,
      artist: t.artist.isEmpty ? null : t.artist,
      album: t.album.isEmpty ? null : t.album,
      duration: player.duration,
      artUri: art,
    );
  }

  /// A speaker: Android shows (and the volume buttons drive) its volume;
  /// the phone: the system's own.
  void _syncVolume(PlayerController player) {
    final v = player.output.isRemote ? player.volume : null;
    if (v == null) {
      if (_remote != false) {
        _remote = false;
        _remoteVolume = null;
        androidPlaybackInfo.add(LocalAndroidPlaybackInfo());
      }
      return;
    }
    final n = (v * volumeSteps).round().clamp(0, volumeSteps);
    if (_remote == true && _remoteVolume == n) return;
    _remote = true;
    _remoteVolume = n;
    androidPlaybackInfo.add(RemoteAndroidPlaybackInfo(
      volumeControlType: AndroidVolumeControlType.absolute,
      maxVolume: volumeSteps,
      volume: n,
    ));
  }

  // ---- commands from the system ----

  @override
  Future<void> play() async {
    final p = _player;
    if (p != null && !p.isPlaying) await p.toggle();
  }

  @override
  Future<void> pause() async {
    final p = _player;
    if (p != null && p.isPlaying) await p.toggle();
  }

  @override
  Future<void> stop() async {
    await pause();
    await super.stop();
  }

  @override
  Future<void> skipToNext() async => _player?.next();

  @override
  Future<void> skipToPrevious() async => _player?.previous();

  @override
  Future<void> seek(Duration position) async => _player?.seek(position);

  @override
  Future<void> onNotificationDeleted() => stop();

  @override
  Future<void> androidSetRemoteVolume(int volumeIndex) async =>
      _player?.setVolume(volumeIndex / volumeSteps);

  @override
  Future<void> androidAdjustRemoteVolume(AndroidVolumeDirection direction) {
    final p = _player;
    final v = p?.volume;
    if (p == null || v == null) return Future.value();
    final step = direction.index / volumeSteps;
    return p.setVolume((v + step).clamp(0.0, 1.0));
  }

  @override
  Future<dynamic> customAction(String name, [Map<String, dynamic>? extras]) async {
    if (name == 'love') {
      await _player?.toggleLove();
      return;
    }
    return super.customAction(name, extras);
  }
}
