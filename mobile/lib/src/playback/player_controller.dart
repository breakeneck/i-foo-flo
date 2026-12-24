import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../core/diagnostics.dart';
import '../core/settings.dart';
import '../core/track.dart';
import '../fm/fm_client.dart';
import '../library/library.dart';
import 'audio_output.dart';

/// Queue, order, stop modes, scrobbling and the active output. Rules follow
/// the desktop (Playback.swift, Queue.swift); the output only plays sound.
class PlayerController extends ChangeNotifier {
  final AppSettings settings;
  final Library library;
  final FmClient fm;
  final AudioOutput phone;
  final ValueListenable<List<AudioOutput>> haOutputs;
  final DateTime Function() _clock;
  final Random _random;

  PlayerController({
    required this.settings,
    required this.library,
    required this.fm,
    required this.phone,
    required this.haOutputs,
    DateTime Function()? clock,
    Random? random,
  })  : _clock = clock ?? DateTime.now,
        _random = random ?? Random(),
        _out = phone {
    _attach(phone);
    haOutputs.addListener(_onHaOutputs);
  }

  AudioOutput _out;
  Track? _current;
  final List<Track> _queue = [];

  /// Bumped by every action that replaces what plays; an older action that
  /// finds it changed after an await stops quietly.
  int _gen = 0;

  /// We loaded [current] on [_out] (false after a restore: a speaker may be
  /// playing something, and we must not touch it until the user acts).
  bool _loaded = false;
  Duration _startPos = Duration.zero;
  Duration? _failedAt;
  String? _error;
  bool _disposed = false;

  /// The user wants sound (set by play, cleared by pause or an external
  /// pause); survives output switches that happen before the new output has
  /// reported anything.
  bool _intent = false;
  bool _loadInFlight = false;

  /// A seek asked for while the track was still loading.
  Duration? _pendingSeek;

  /// Saved speaker that was not there at restore time, and the [_gen] it is
  /// valid for: if the user does anything meanwhile it is dropped.
  String? _restoreId;
  int _restoreGen = 0;
  Completer<void>? _restoreWait;

  // Current listen: reset when a track starts or a finished one is replayed.
  DateTime? _listenStart;
  DateTime? _playingSince;
  Duration _played = Duration.zero;
  bool _scrobbled = false;
  bool _announced = false;

  Timer? _timer;
  final Set<Future<void>> _recording = {};
  DateTime _lastSave = DateTime.fromMillisecondsSinceEpoch(0);
  StreamSubscription<void>? _endedSub;

  // ---- what the UI reads ----

  AudioOutput get output => _out;
  ValueListenable<OutputState> get state => _out.state;

  /// The phone first, then every Home Assistant media player.
  List<AudioOutput> get outputs => [phone, ...haOutputs.value];

  /// Current track with the live play count and love flag; the duration is
  /// the real one once the output has told it.
  Track? get current {
    final c = _current;
    if (c == null) return null;
    final l = library.byPath(c.path);
    return l == null ? c : c.copyWith(playcount: l.playcount, loved: l.loved);
  }

  String? get error => _error;

  /// A message of the output that is not an error (a speaker taken over by
  /// someone else, for instance).
  String? get notice {
    final s = _out.state.value;
    return s.phase == OutputPhase.error ? null : s.message;
  }

  List<Track> get queue => List.unmodifiable(_queue);

  /// Sound is coming, or about to (a track is loading).
  bool get isPlaying {
    final p = _out.state.value.phase;
    return p == OutputPhase.playing || p == OutputPhase.loading;
  }

  Duration get position {
    final pending = _pendingSeek;
    if (pending != null) return pending;
    final s = _out.state.value;
    return s.phase == OutputPhase.idle ? _startPos : s.positionNow();
  }

  /// Tags first, the output's own figure when the tags have none.
  Duration? get duration {
    final c = _current;
    if (c != null && c.duration > 0) return Duration(seconds: c.duration);
    return _out.state.value.duration;
  }

  double? get volume => _out.volume.value;
  Future<void> setVolume(double v) => _out.setVolume(v);

  bool get shuffle => settings.shuffle;
  set shuffle(bool v) {
    settings.shuffle = v;
    notifyListeners();
  }

  StopAfter get stopAfter => settings.stopAfter;

  /// "once" and "always" exclude each other: setting one replaces the other.
  set stopAfter(StopAfter v) {
    settings.stopAfter = v;
    notifyListeners();
  }

  // ---- output wiring ----

  void _attach(AudioOutput o) {
    o.state.addListener(_onState);
    o.volume.addListener(notifyListeners);
    _endedSub = o.ended.listen((_) => _onEnded(o));
  }

  void _detach(AudioOutput o) {
    o.state.removeListener(_onState);
    o.volume.removeListener(notifyListeners);
    _endedSub?.cancel();
    _endedSub = null;
  }

  void _onState() {
    final s = _out.state.value;
    _accumulate(s.phase == OutputPhase.playing);
    final c = _current;
    final d = s.duration;
    // Not before the load is done: until then the figure may be the last track's.
    if (_loaded && c != null && c.duration == 0 && d != null && d > Duration.zero) {
      _current = c.copyWith(duration: d.inSeconds);
    }
    switch (s.phase) {
      case OutputPhase.playing:
        _intent = true;
        _error = null;
        _failedAt = null;
        _listenStart ??= _clock();
        _announce();
        _ensureTimer();
      case OutputPhase.error:
        _intent = false;
        _error = s.message ?? 'Помилка відтворення';
        _failedAt ??= s.position;
      case OutputPhase.paused:
        _intent = false;
        _saveSession(force: true);
      case OutputPhase.loading:
      case OutputPhase.idle:
        break;
    }
    _maybeScrobble();
    notifyListeners();
  }

  void _announce() {
    final c = _current;
    if (_announced || c == null) return;
    _announced = true;
    if (c.artist.isNotEmpty) fm.nowPlaying(c);
  }

  // ---- playing ----

  /// Starts [t] from the beginning (or [start]).
  Future<void> playTrack(Track t,
      {Duration start = Duration.zero, bool autoplay = true}) async {
    final gen = ++_gen;
    final out = _out;
    _maybeScrobble();
    _accumulate(false);
    _resetListen();
    _current = t;
    _loaded = false;
    _error = null;
    _failedAt = null;
    _startPos = start;
    _pendingSeek = null;
    _intent = autoplay;
    _loadInFlight = true;
    _saveSession(force: true);
    notifyListeners();
    await _loadOn(out, gen, t, start, autoplay);
  }

  /// Loads [t] on [out] for action [gen]; a superseded load ends quietly.
  Future<void> _loadOn(
      AudioOutput out, int gen, Track t, Duration start, bool autoplay) async {
    try {
      await out.load(t, start: start, autoplay: autoplay);
    } catch (e) {
      if (gen != _gen) return;
      _loadInFlight = false;
      _fail(out, e, start);
      return;
    }
    if (gen != _gen) return;
    _loadInFlight = false;
    _loaded = true;
    final seekTo = _pendingSeek;
    _pendingSeek = null;
    if (seekTo != null) {
      _startPos = seekTo;
      try {
        await out.seek(seekTo);
      } catch (e) {
        Diag.instance.log('seek after load: $e');
      }
      if (gen != _gen) return;
    }
    _onState();
  }

  void _fail(AudioOutput out, Object e, Duration at) {
    Diag.instance.log('play failed: $e');
    final s = out.state.value;
    _error = s.phase == OutputPhase.error && s.message != null
        ? s.message
        : 'Не вдалося відкрити трек: $e';
    _failedAt ??= at;
    notifyListeners();
  }

  /// Play/pause. After an error it reopens the track where it died.
  Future<void> toggle() async {
    final c = _current;
    if (c == null) {
      final v = library.visible;
      if (v.isNotEmpty) await playTrack(v.first);
      return;
    }
    if (_error != null) {
      await playTrack(c, start: _failedAt ?? position);
      return;
    }
    final out = _out;
    if (_loadInFlight) {
      // Loading: pause wins, and a second press resumes the same load.
      _intent = !_intent;
      await (_intent ? out.play() : out.pause());
    } else if (isPlaying) {
      _intent = false;
      await out.pause();
      _maybeScrobble();
      _saveSession(force: true);
    } else if (!_loaded) {
      await playTrack(c, start: position);
    } else {
      _intent = true;
      await out.play();
    }
  }

  Future<void> next() async {
    if (_queue.isNotEmpty) {
      await playTrack(_queue.removeAt(0));
      _saveQueue();
      return;
    }
    final t = _pickNext();
    if (t != null) await playTrack(t);
  }

  Future<void> previous() async {
    if (position > const Duration(seconds: 3)) {
      await seek(Duration.zero);
      return;
    }
    final list = library.visible;
    if (list.isEmpty) return;
    final i = max(_indexOfCurrent() - 1, 0);
    await playTrack(list[i]);
  }

  Future<void> random() async {
    final list = library.visible;
    if (list.isEmpty) return;
    await playTrack(list[_random.nextInt(list.length)]);
  }

  /// null = nothing to play in that direction (end of the list).
  Track? _pickNext() {
    final list = library.visible;
    if (list.isEmpty) return null;
    final cur = _indexOfCurrent();
    if (shuffle) {
      var i = _random.nextInt(list.length);
      if (list.length > 1 && i == cur) i = (i + 1) % list.length;
      return list[i];
    }
    final i = cur + 1;
    return i >= list.length ? null : list[i];
  }

  int _indexOfCurrent() {
    final c = _current;
    if (c == null) return -1;
    return library.visible.indexWhere((t) => t.path == c.path);
  }

  Future<void> seek(Duration p) async {
    if (_current == null) return;
    if (_loadInFlight) {
      _pendingSeek = p; // applied when the load is done
      notifyListeners();
      return;
    }
    if (_out.state.value.phase == OutputPhase.idle || !_loaded) {
      _startPos = p; // applied by the next load
      notifyListeners();
    } else {
      await _out.seek(p);
    }
    _saveSession(force: true, at: p);
  }

  // ---- end of track ----

  void _onEnded(AudioOutput o) {
    if (!identical(o, _out)) return;
    _accumulate(false);
    _maybeScrobble();
    switch (settings.stopAfter) {
      case StopAfter.once:
        settings.stopAfter = StopAfter.off; // released by itself
        unawaited(_stopAtStart());
      case StopAfter.always:
        unawaited(_stopAtStart());
      case StopAfter.off:
        unawaited(_advance());
    }
    notifyListeners();
  }

  Future<void> _advance() async {
    final gen = _gen;
    if (_queue.isNotEmpty) {
      final t = _queue.removeAt(0);
      _saveQueue();
      await playTrack(t);
      return;
    }
    final t = _pickNext();
    if (gen != _gen) return;
    if (t == null) {
      await _stopAtStart();
    } else {
      await playTrack(t);
    }
  }

  /// The finished track stays loaded, paused at 0:00; playing it again is a
  /// new listen.
  Future<void> _stopAtStart() async {
    final gen = _gen;
    final out = _out;
    _resetListen();
    _startPos = Duration.zero;
    _intent = false;
    try {
      // An idle speaker needs no commands (and would start something).
      if (out.state.value.phase != OutputPhase.idle) {
        await out.pause();
        await out.seek(Duration.zero);
      }
    } catch (e) {
      Diag.instance.log('stop at start: $e');
    }
    if (gen != _gen) return;
    _saveSession(force: true, at: Duration.zero);
    notifyListeners();
  }

  // ---- scrobbling ----

  void _accumulate(bool playingNow) {
    final n = _clock();
    final since = _playingSince;
    if (since != null) _played += n.difference(since);
    _playingSince = playingNow ? n : null;
  }

  void _resetListen() {
    _listenStart = null;
    _playingSince = null;
    _played = Duration.zero;
    _scrobbled = false;
    _announced = false;
  }

  /// Once per listen, after min(50% of the track, 240 s) really played.
  void _maybeScrobble() {
    final c = _current;
    final start = _listenStart;
    final d = duration;
    if (c == null || start == null || _scrobbled || d == null || d <= Duration.zero) {
      return;
    }
    final need = Duration(milliseconds: min(d.inMilliseconds ~/ 2, 240000));
    if (_played < need) return;
    _scrobbled = true;
    final f = _recordListen(c, start);
    _recording.add(f);
    f.whenComplete(() => _recording.remove(f));
  }

  Future<void> _recordListen(Track t, DateTime start) async {
    try {
      // Local +1 at once; the server value catches up on the next stats pull.
      final pc = (await fm.cache.peek(t.artist, t.title) ?? t.playcount) + 1;
      await fm.cache.set(t.artist, t.title, playcount: pc);
      library.applyStats(t.path, pc, library.byPath(t.path)?.loved ?? t.loved);
      await fm.scrobble(t, start);
    } catch (e) {
      Diag.instance.log('scrobble failed: $e');
    }
    notifyListeners();
  }

  /// Completes when the scrobbles in flight are written.
  @visibleForTesting
  Future<void> settled() => Future.wait(_recording.toList());

  void _ensureTimer() {
    _timer ??= Timer.periodic(const Duration(seconds: 1), (_) => tick());
  }

  /// Once a second while playing: counts played time, scrobbles, saves the
  /// position. Public so tests can drive it with their own clock.
  @visibleForTesting
  void tick() {
    if (_disposed) return;
    final playing = _out.state.value.phase == OutputPhase.playing;
    _accumulate(playing);
    _maybeScrobble();
    if (playing) {
      _saveSession();
      notifyListeners();
    } else {
      _timer?.cancel();
      _timer = null;
    }
  }

  // ---- queue ----

  void enqueue(Track t) {
    _queue.add(t);
    _queueChanged();
  }

  void playNext(Track t) {
    _queue.insert(0, t);
    _queueChanged();
  }

  void removeFromQueue(int i) {
    if (i < 0 || i >= _queue.length) return;
    _queue.removeAt(i);
    _queueChanged();
  }

  void moveInQueue(int from, int to) {
    if (from < 0 || from >= _queue.length) return;
    final t = _queue.removeAt(from);
    _queue.insert(to.clamp(0, _queue.length), t);
    _queueChanged();
  }

  void clearQueue() {
    _queue.clear();
    _queueChanged();
  }

  /// Plays the queued track [i]; it leaves the queue.
  Future<void> playQueued(int i) async {
    if (i < 0 || i >= _queue.length) return;
    final t = _queue.removeAt(i);
    _saveQueue();
    notifyListeners();
    await playTrack(t);
  }

  void _queueChanged() {
    _saveQueue();
    notifyListeners();
  }

  void _saveQueue() => settings.queuePaths = [for (final t in _queue) t.path];

  // ---- love ----

  /// False when statistics are off (nothing was changed).
  Future<bool> toggleLove([Track? t]) async {
    t ??= current;
    if (t == null) return false;
    final live = library.byPath(t.path) ?? t;
    final target = !live.loved;
    if (!await fm.setLoved(live, target)) return false;
    library.applyStats(t.path, live.playcount, target);
    notifyListeners();
    return true;
  }

  // ---- outputs ----

  /// Moves playback to [id], keeping track, position and play state; the old
  /// output is stopped (not awaited: a speaker may take long to answer). A
  /// paused track is only noted: nothing is loaded, so no sound, until play.
  Future<void> selectOutput(String id) async {
    if (id == _out.id) return;
    final target = outputs.where((o) => o.id == id).firstOrNull;
    if (target == null) return;
    final gen = ++_gen;
    final old = _out;
    final wasPlaying = _intent && _error == null;
    final pos = _pendingSeek ??
        (_error != null ? (_failedAt ?? position) : position);
    // A duration learnt from the old output is its own; the new one tells anew.
    final known = _current == null ? null : library.byPath(_current!.path);
    if (known != null) _current = _current!.copyWith(duration: known.duration);
    final track = _current;
    _accumulate(false);
    _detach(old);
    _out = target;
    _attach(target);
    _loaded = false;
    _loadInFlight = false;
    _pendingSeek = null;
    _startPos = pos;
    _restoreId = null;
    _finishRestoreWait();
    settings.outputId = id;
    notifyListeners();
    unawaited(old
        .stop()
        .timeout(const Duration(seconds: 3))
        .catchError((Object e) => Diag.instance.log('stop ${old.id}: $e')));
    if (track == null || !wasPlaying) return;
    _error = null;
    _failedAt = null;
    _loadInFlight = true;
    await _loadOn(target, gen, track, pos, true);
  }

  // ---- session ----

  void _saveSession({bool force = false, Duration? at}) {
    final c = _current;
    if (c == null) return;
    final now = _clock();
    if (!force && now.difference(_lastSave) < const Duration(seconds: 2)) return;
    _lastSave = now;
    settings.setLastPlayed(c.path, (at ?? position).inMilliseconds);
  }

  /// Brings back the last track (paused at its position) and the queue at
  /// once, then the output. On a speaker nothing is started or stopped: it is
  /// only attached, and [AudioOutput.adopt] takes over what it plays. A
  /// speaker that is not there yet is waited for ([wait]; the wait ends the
  /// call, not the watching): when it shows up and the user has done nothing
  /// meanwhile, it is switched to; otherwise the phone stays.
  Future<void> restore({Duration wait = const Duration(seconds: 5)}) async {
    final gen = _gen;
    _queue
      ..clear()
      ..addAll([
        for (final p in settings.queuePaths) ?library.byPath(p),
      ]);
    final path = settings.lastTrackPath;
    final t = path == null ? null : library.byPath(path);
    if (t != null) {
      _current = t;
      _loaded = false;
      var pos = Duration(milliseconds: settings.lastPositionMs);
      if (t.duration > 0 && pos.inSeconds > t.duration - 3) pos = Duration.zero;
      _startPos = pos;
    }
    notifyListeners();

    final saved = settings.outputId;
    if (saved == phone.id) return;
    _restoreId = saved;
    _restoreGen = gen;
    _tryRestoreOutput();
    final wait0 = _restoreWait = Completer<void>();
    if (_restoreId == null) return;
    final timer = Timer(wait, () {
      if (!wait0.isCompleted) wait0.complete();
    });
    await wait0.future;
    timer.cancel();
  }

  void _finishRestoreWait() {
    final w = _restoreWait;
    if (w != null && !w.isCompleted) w.complete();
  }

  void _onHaOutputs() {
    _tryRestoreOutput();
    notifyListeners();
  }

  void _tryRestoreOutput() {
    final id = _restoreId;
    if (id == null) return;
    if (_gen != _restoreGen) {
      _restoreId = null; // the user acted: the saved speaker is not for us
      _finishRestoreWait();
      return;
    }
    final o = haOutputs.value.where((o) => o.id == id).firstOrNull;
    if (o == null) return;
    _restoreId = null;
    _finishRestoreWait();
    _detach(_out);
    _out = o;
    _attach(o);
    final adopted = o.adopt(library.byPath);
    if (adopted != null) {
      _current = adopted;
      _loaded = true;
      _resetListen();
      // What played before the restart is not counted a second time.
      _scrobbled = true;
      _announced = true;
    }
    _onState();
  }

  @override
  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _detach(_out);
    haOutputs.removeListener(_onHaOutputs);
    _maybeScrobble();
    super.dispose();
  }
}
