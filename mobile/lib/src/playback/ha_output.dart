import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../core/track.dart';
import '../ha/cast_server.dart';
import '../ha/ha_client.dart';
import 'audio_output.dart';

/// Plays on a Home Assistant media_player: the speaker fetches the track
/// from the music server (signed URL), we only send commands and follow the
/// entity's state.
class HaOutput implements AudioOutput {
  final HaApi ha;
  final CastUrls cast;
  final String entityId;
  final String? _fallbackName;

  /// This installation's device id. A playing cast URL is adopted only when
  /// its `by` is this id (null: any, for tests of a single device).
  final String? ownId;

  /// The speaker must report our track as playing within this time; one
  /// automatic retry with a fresh server follows before an error is shown.
  final Duration loadTimeout;
  final Duration volumeInterval;

  /// Incoming volume is ignored this long after a local change.
  final Duration echoWindow;
  final Duration endTolerance;

  /// A track that should have ended longer ago than this is not "ended".
  final Duration staleEnd;

  HaOutput({
    required this.ha,
    required this.cast,
    required this.entityId,
    String? name,
    this.ownId,
    this.loadTimeout = const Duration(seconds: 10),
    this.volumeInterval = const Duration(milliseconds: 150),
    this.echoWindow = const Duration(seconds: 1),
    this.endTolerance = const Duration(seconds: 5),
    this.staleEnd = const Duration(minutes: 2),
  }) : _fallbackName = name {
    ha.mediaPlayers.addListener(_onEntities);
    _updateVolume();
  }

  final _state = ValueNotifier<OutputState>(OutputState(
      phase: OutputPhase.idle, position: Duration.zero, at: DateTime.now()));
  final _volume = ValueNotifier<double?>(null);
  final _ended = StreamController<void>.broadcast();

  @override
  String get id => entityId;
  @override
  String get name =>
      ha.mediaPlayers.value[entityId]?.name ?? _fallbackName ?? entityId;
  @override
  bool get isRemote => true;
  @override
  ValueListenable<OutputState> get state => _state;
  @override
  ValueListenable<double?> get volume => _volume;
  @override
  Stream<void> get ended => _ended.stream;

  Track? _track;
  int _gen = 0;

  // The URL we asked the speaker to play and that has not shown up yet.
  Uri? _requested;
  // Our URL that the speaker was seen holding (playing, paused, buffering).
  // Commands go to the speaker only while it holds one of these.
  Uri? _held;
  // A URL that was cancelled (stop) after it was already sent: stop it if
  // it starts anyway.
  Uri? _doomed;
  bool _inFlight = false;
  bool _finished = false;
  bool _retried = false;
  Duration? _wantStart;
  bool _pauseOnStart = false;
  Timer? _loadTimer;
  DateTime? _ignorePositionUntil;

  static bool _samePath(String? contentId, Uri? u) {
    if (u == null || contentId == null) return false;
    if (contentId == u.toString()) return true;
    final c = Uri.tryParse(contentId);
    // Another device signs its own URL for the same track: not ours.
    return c != null &&
        c.path == u.path &&
        c.queryParameters['by'] == u.queryParameters['by'];
  }

  bool _holdsOurs(HaEntity? e) =>
      e != null && (_samePath(e.contentId, _held) || _samePath(e.contentId, _requested));

  static bool _activeState(String s) =>
      s == 'playing' || s == 'paused' || s == 'buffering';

  // ---- state helpers ----

  void _set(OutputPhase phase,
      {Duration? position, Duration? duration, String? message}) {
    final old = _state.value;
    final now = DateTime.now();
    final pos = position ?? old.positionNow(now);
    final dur = duration ?? old.duration ?? _durationOf(_track);
    final moved = (pos - old.positionNow(now)).abs() > const Duration(seconds: 1);
    if (phase == old.phase &&
        !moved &&
        dur == old.duration &&
        message == old.message) {
      return;
    }
    _state.value = OutputState(
        phase: phase, position: pos, at: now, duration: dur, message: message);
  }

  Duration? _durationOf(Track? t) =>
      t != null && t.duration > 0 ? Duration(seconds: t.duration) : null;

  // ---- AudioOutput ----

  @override
  Track? adopt(Track? Function(String path) find) {
    final e = ha.mediaPlayers.value[entityId];
    if (e == null || !_activeState(e.state)) return null;
    final id = e.contentId;
    final u = id == null ? null : Uri.tryParse(id);
    if (u == null || u.pathSegments.length != 3) return null;
    if (ownId != null && u.queryParameters['by'] != ownId) return null;
    var name = u.pathSegments[2];
    final dot = name.lastIndexOf('.');
    if (dot >= 0) name = name.substring(0, dot);
    final String path;
    try {
      path = utf8.decode(base64Url.decode(base64Url.normalize(name)));
    } catch (_) {
      return null;
    }
    final t = find(path);
    if (t == null) return null;
    _gen++;
    _loadTimer?.cancel();
    _track = t;
    _held = u;
    _requested = null;
    _inFlight = false;
    _doomed = null;
    _finished = false;
    _wantStart = null;
    _pauseOnStart = false;
    final phase = e.state == 'playing'
        ? OutputPhase.playing
        : e.state == 'paused'
            ? OutputPhase.paused
            : OutputPhase.loading;
    _state.value = OutputState(
        phase: phase,
        position: e.positionAt(DateTime.now()) ?? Duration.zero,
        at: DateTime.now(),
        duration: e.duration ?? _durationOf(t));
    return t;
  }

  @override
  Future<void> load(Track track,
          {Duration start = Duration.zero, bool autoplay = true}) =>
      _load(track, start, autoplay, retried: false);

  Future<void> _load(Track track, Duration start, bool autoplay,
      {required bool retried}) async {
    final gen = ++_gen;
    _loadTimer?.cancel();
    _track = track;
    _requested = null;
    _inFlight = true;
    _doomed = null;
    _finished = false;
    _retried = retried;
    _wantStart = start > Duration.zero ? start : null;
    _pauseOnStart = !autoplay;
    _ignorePositionUntil = null;
    _state.value = OutputState(
        phase: OutputPhase.loading,
        position: start,
        at: DateTime.now(),
        duration: _durationOf(track));
    final Uri url;
    try {
      url = await cast.urlFor(track);
    } catch (e) {
      if (gen == _gen) {
        _inFlight = false;
        _fail('Не вдалося підготувати посилання для колонки: $e');
      }
      return;
    }
    if (gen != _gen) return;
    _inFlight = false;
    _requested = url;
    try {
      await ha.callService('media_player', 'play_media',
          entityId: entityId,
          data: {
            'media_content_id': url.toString(),
            'media_content_type': 'music',
            'extra': {
              'title': track.displayTitle,
              'metadata': {
                'metadataType': 3,
                'title': track.displayTitle,
                'artist': track.artist,
                'albumName': track.album,
              },
              if (start > Duration.zero) 'current_time': start.inSeconds,
            },
          });
    } catch (e) {
      if (gen == _gen) {
        _requested = null;
        _fail('Home Assistant не зміг запустити трек: $e');
      }
      return;
    }
    if (gen != _gen) return;
    _armLoadTimer(gen, track, start);
    _onEntities(); // the speaker may have answered already
  }

  void _armLoadTimer(int gen, Track track, Duration start) {
    _loadTimer?.cancel();
    _loadTimer = Timer(loadTimeout, () {
      if (gen != _gen || _requested == null) return;
      if (!ha.status.value.isOnline) {
        _armLoadTimer(gen, track, start); // not the speaker's fault
        return;
      }
      cast.invalidate(); // maybe the server restarted: start a fresh one
      if (!_retried) {
        unawaited(_load(track, start, !_pauseOnStart, retried: true));
        return;
      }
      // _requested stays: if the speaker starts it late and nothing newer was
      // asked for, it is accepted.
      _fail('Колонка не почала грати. Перевірте, що вона бачить сервер '
          'з музикою.');
    });
  }

  void _fail(String message) {
    _loadTimer?.cancel();
    final old = _state.value;
    _state.value = OutputState(
        phase: OutputPhase.error,
        position: old.positionNow(),
        at: DateTime.now(),
        duration: old.duration,
        message: message);
  }

  @override
  Future<void> play() async {
    _pauseOnStart = false;
    if (_awaiting) {
      _set(OutputPhase.loading, position: _state.value.positionNow());
      return;
    }
    final e = ha.mediaPlayers.value[entityId];
    if (_held != null && _holdsOurs(e)) {
      _set(OutputPhase.playing, position: _state.value.positionNow());
      await _call('media_play');
      return;
    }
    final t = _track;
    if (t != null) {
      var from = _state.value.positionNow();
      final d = _state.value.duration;
      if (d != null && from >= d - endTolerance) from = Duration.zero;
      await load(t, start: from);
    }
  }

  @override
  Future<void> pause() async {
    _set(OutputPhase.paused, position: _state.value.positionNow());
    if (_awaiting) {
      _pauseOnStart = true; // pause as soon as our track starts
      return;
    }
    if (_holdsOurs(ha.mediaPlayers.value[entityId])) {
      await _call('media_pause');
    }
  }

  // A load is running (link being made, or sent and not started yet).
  bool get _awaiting => _inFlight || _requested != null;

  @override
  Future<void> stop() async {
    _gen++; // a load still running must not start anything
    _loadTimer?.cancel();
    final e = ha.mediaPlayers.value[entityId];
    final req = _requested;
    final holds = _holdsOurs(e) && e != null && _activeState(e.state);
    _requested = null;
    _inFlight = false;
    _held = null;
    _pauseOnStart = false;
    _state.value = OutputState(
        phase: OutputPhase.idle, position: Duration.zero, at: DateTime.now());
    if (holds) {
      await _call('media_stop');
    }
    // sent already but not started yet: stop it when it shows up
    if (req != null && !(holds && _samePath(e.contentId, req))) _doomed = req;
  }

  @override
  Future<void> seek(Duration position) async {
    _ignorePositionUntil = DateTime.now().add(echoWindow);
    final old = _state.value;
    _state.value = OutputState(
        phase: old.phase == OutputPhase.idle ? OutputPhase.paused : old.phase,
        position: position,
        at: DateTime.now(),
        duration: old.duration,
        message: old.message);
    if (_awaiting) {
      _wantStart = position;
      return;
    }
    if (_holdsOurs(ha.mediaPlayers.value[entityId])) {
      await _call('media_seek', data: {'seek_position': position.inSeconds});
    }
  }

  Future<void> _call(String service, {Map<String, dynamic>? data}) async {
    try {
      await ha.callService('media_player', service,
          entityId: entityId, data: data);
    } catch (e) {
      final old = _state.value;
      _state.value = OutputState(
          phase: old.phase,
          position: old.position,
          at: old.at,
          duration: old.duration,
          message: 'Колонка не виконала команду: $e');
    }
  }

  // ---- volume ----

  DateTime? _lastVolumeChange;
  DateTime? _lastVolumeSent;
  double? _pendingVolume;
  Timer? _volumeTimer;

  @override
  Future<void> setVolume(double value) async {
    value = value.clamp(0.0, 1.0);
    _lastVolumeChange = DateTime.now();
    _volume.value = value;
    _pendingVolume = value;
    _scheduleVolume();
  }

  void _scheduleVolume() {
    if (_volumeTimer != null) return; // the timer sends the latest value
    final last = _lastVolumeSent;
    final wait = last == null
        ? Duration.zero
        : volumeInterval - DateTime.now().difference(last);
    if (wait <= Duration.zero) {
      _sendVolume();
    } else {
      _volumeTimer = Timer(wait, () {
        _volumeTimer = null;
        _sendVolume();
      });
    }
  }

  void _sendVolume() {
    final v = _pendingVolume;
    if (v == null) return;
    _pendingVolume = null;
    _lastVolumeSent = DateTime.now();
    ha
        .callService('media_player', 'volume_set',
            entityId: entityId, data: {'volume_level': v})
        .catchError((_) {});
  }

  void _updateVolume() {
    final v = ha.mediaPlayers.value[entityId]?.volume;
    final at = _lastVolumeChange;
    if (at != null && DateTime.now().difference(at) < echoWindow) return;
    if (_pendingVolume != null) return;
    if (_volume.value != v) _volume.value = v;
  }

  // ---- following the entity ----

  void _onEntities() {
    _updateVolume();
    final e = ha.mediaPlayers.value[entityId];
    final doomed = _doomed;
    if (doomed != null && e != null && _samePath(e.contentId, doomed) &&
        _activeState(e.state)) {
      _doomed = null;
      unawaited(_call('media_stop'));
      return;
    }
    if (_requested == null && _held == null) return;
    if (e == null || !e.isAvailable) {
      if (_held != null && _requested == null) {
        _set(OutputPhase.paused,
            message: e == null
                ? 'Колонка зникла з Home Assistant'
                : 'Колонка недоступна');
      }
      return;
    }
    final req = _requested;
    if (req != null) {
      // Until our new URL shows up the entity still shows the previous content.
      if (!(_samePath(e.contentId, req) && _activeState(e.state))) return;
      _held = req;
      _requested = null;
      _loadTimer?.cancel();
    }
    final held = _held!;
    final ours = _samePath(e.contentId, held);
    final active = _activeState(e.state);

    if (active && !ours && (e.contentId ?? '').isNotEmpty) {
      _takenOver('Колонку перехопили: там грає інше. Натисніть ▶, щоб повернути.');
      return;
    }

    switch (e.state) {
      case 'playing':
        if (_pauseOnStart) {
          _pauseOnStart = false;
          _set(OutputPhase.paused,
              position: e.positionAt(DateTime.now()) ?? _state.value.positionNow(),
              duration: e.duration);
          unawaited(_call('media_pause'));
        } else {
          _follow(e, OutputPhase.playing);
        }
        _fixStartPosition(e);
      case 'paused':
        _pauseOnStart = false;
        _follow(e, OutputPhase.paused);
        _fixStartPosition(e);
      case 'buffering':
        _follow(e, OutputPhase.loading);
      default: // idle, off, standby
        _stoppedOnSpeaker(e);
    }
  }

  void _follow(HaEntity e, OutputPhase phase) {
    final ignore = _ignorePositionUntil;
    final skip = ignore != null && DateTime.now().isBefore(ignore);
    final p = skip ? null : e.positionAt(DateTime.now());
    _set(phase,
        position: p ?? _state.value.positionNow(),
        duration: e.duration ?? _state.value.duration ?? _durationOf(_track),
        message: null);
  }

  // The speaker started from 0 although we asked for a later position.
  void _fixStartPosition(HaEntity e) {
    final want = _wantStart;
    if (want == null) return;
    _wantStart = null;
    final p = e.positionAt(DateTime.now());
    if (p != null && p < want - const Duration(seconds: 3)) {
      unawaited(seek(want));
    }
  }

  void _stoppedOnSpeaker(HaEntity e) {
    final old = _state.value;
    final dur = old.duration;
    final now = DateTime.now();
    final pos = old.positionNow(now);
    final atEnd = dur == null || dur == Duration.zero || pos >= dur - endTolerance;
    final wasPlaying =
        old.phase == OutputPhase.playing || old.phase == OutputPhase.loading;
    // When it should have ended, by what we knew last. Long ago means we were
    // away (no link) and the music stopped by itself: do not advance now.
    final due = dur == null || old.phase != OutputPhase.playing
        ? now
        : old.at.add(dur - old.position);
    final stale = now.difference(due) > staleEnd;
    _held = null;
    if (atEnd && wasPlaying && !_finished) {
      if (stale) {
        _state.value = OutputState(
            phase: OutputPhase.paused,
            position: Duration.zero,
            at: now,
            duration: dur,
            message: 'Трек закінчився, поки не було зв\'язку з колонкою.');
        return;
      }
      _finished = true;
      _state.value = OutputState(
          phase: OutputPhase.paused,
          position: dur ?? pos,
          at: now,
          duration: dur);
      _ended.add(null);
    } else if (!_finished) {
      _takenOver('Відтворення на колонці зупинили ззовні.');
    }
  }

  void _takenOver(String message) {
    _held = null;
    _set(OutputPhase.paused,
        position: _state.value.positionNow(), message: message);
  }

  @override
  Future<void> dispose() async {
    _gen++;
    _loadTimer?.cancel();
    _volumeTimer?.cancel();
    ha.mediaPlayers.removeListener(_onEntities);
    await _ended.close();
  }
}
