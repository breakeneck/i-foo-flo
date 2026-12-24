import 'package:flutter/foundation.dart';

import '../core/track.dart';

enum OutputPhase { idle, loading, playing, paused, error }

/// Snapshot of what an output is doing. [position] was true at [at]; use
/// [positionNow] for the live value.
@immutable
class OutputState {
  final OutputPhase phase;
  final Duration position;
  final DateTime at;

  /// Null while unknown.
  final Duration? duration;

  /// Readable (Ukrainian) text, set for [OutputPhase.error] and when the
  /// output was taken over by someone else.
  final String? message;

  const OutputState({
    required this.phase,
    required this.position,
    required this.at,
    this.duration,
    this.message,
  });

  Duration positionNow([DateTime? now]) {
    var p = position;
    if (phase == OutputPhase.playing) {
      p += (now ?? DateTime.now()).difference(at);
    }
    final d = duration;
    if (d != null && p > d) p = d;
    return p < Duration.zero ? Duration.zero : p;
  }
}

/// Where sound comes out: the phone itself, or a Home Assistant media_player.
/// The player controller owns queue, modes and scrobbling; an output only
/// plays one track at a time.
abstract class AudioOutput {
  /// 'phone' or the Home Assistant entity id.
  String get id;
  String get name;
  bool get isRemote;

  ValueListenable<OutputState> get state;

  /// 0..1; null when the output has no volume of its own (phone: the system
  /// volume buttons do it) or it is not known yet.
  ValueListenable<double?> get volume;

  /// Fires once when the loaded track played to its end (not on stop/seek).
  Stream<void> get ended;

  /// After an app restart: when this output is already playing (or paused in)
  /// one of our tracks, takes control of it without touching the sound and
  /// returns it. [find] looks a track up by path. Null = nothing of ours.
  Track? adopt(Track? Function(String path) find);

  /// Replaces whatever is loaded. A newer call wins over one still running:
  /// the older one completes without error and without touching the state.
  Future<void> load(Track track,
      {Duration start = Duration.zero, bool autoplay = true});
  Future<void> play();
  Future<void> pause();
  Future<void> stop();
  Future<void> seek(Duration position);
  Future<void> setVolume(double value);
  Future<void> dispose();
}
