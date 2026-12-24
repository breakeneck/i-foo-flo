import 'dart:async';

import 'package:flutter/widgets.dart';

import 'core/diagnostics.dart';
import 'core/settings.dart';
import 'core/settings_sync.dart';
import 'fm/fm_cache.dart';
import 'fm/fm_client.dart';
import 'ha/cast_server.dart';
import 'ha/ha_client.dart';
import 'library/library.dart';
import 'library/library_db.dart';
import 'lyrics/lyrics_cache.dart';
import 'lyrics/lyrics_controller.dart';
import 'lyrics/notes.dart';
import 'playback/audio_handler.dart';
import 'playback/audio_output.dart';
import 'playback/ha_output.dart';
import 'playback/phone_output.dart';
import 'playback/player_controller.dart';
import 'transport/ssh_session.dart';

/// One stable [HaOutput] per Home Assistant media player; the list follows
/// the live entities. Instances are kept, so the active output is never
/// replaced under the controller.
class HaOutputs extends ValueNotifier<List<AudioOutput>> {
  final HaApi ha;
  final CastUrls cast;

  /// Our device id: only a playing cast URL with `?by=` this id is adopted.
  final String? ownId;
  final _byId = <String, HaOutput>{};

  HaOutputs(this.ha, this.cast, {this.ownId}) : super(const []) {
    ha.mediaPlayers.addListener(_update);
    _update();
  }

  void _update() {
    final players = ha.mediaPlayers.value;
    final list = <HaOutput>[
      for (final e in players.values)
        _byId.putIfAbsent(
            e.id,
            () => HaOutput(
                ha: ha, cast: cast, entityId: e.id, name: e.name, ownId: ownId)),
    ]..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    final same = list.length == value.length &&
        [for (var i = 0; i < list.length; i++) identical(list[i], value[i])]
            .every((b) => b);
    if (!same) value = list;
  }

  @override
  void dispose() {
    ha.mediaPlayers.removeListener(_update);
    for (final o in _byId.values) {
      o.dispose();
    }
    super.dispose();
  }
}

/// The singletons of the app, created once and passed down by constructor.
/// The constructor only stores the parts (demo and tests pass fakes);
/// [create] builds the real ones and calls [start].
class App with WidgetsBindingObserver {
  final AppSettings settings;
  final Library library;
  final FmClient fm;
  final FmCache fmCache;
  final PlayerController player;
  final LyricsController lyrics;
  final HaClient ha;
  final CastUrls cast;
  final SshSession ssh;

  /// Shared settings with the Mac; null in tests and the demo.
  final SettingsSync? sync;

  App({
    required this.settings,
    required this.library,
    required this.fm,
    required this.fmCache,
    required this.player,
    required this.lyrics,
    required this.ha,
    required this.cast,
    SshSession? ssh,
    this.sync,
  }) : ssh = ssh ?? SshSession.instance;

  String _haKey = '';
  bool _started = false;
  bool _disconnected = false;

  static Future<App> create() async {
    final settings = await AppSettings.load();
    final db = LibraryDb();
    await db.open();
    final fmCache = await FmCache.open();
    final library = Library(db, fmCache, settings);
    await library.open();
    final fm = FmClient(settings, fmCache);
    final ha = HaClient();
    final cast = CastServer(deviceId: () => settings.deviceId);
    final lyricsCache = LyricsCache();
    await lyricsCache.open();
    final player = PlayerController(
      settings: settings,
      library: library,
      fm: fm,
      phone: PhoneOutput(),
      haOutputs: HaOutputs(ha, cast, ownId: settings.deviceId),
    );
    final lyrics = LyricsController(
      player,
      () => player.current,
      cache: lyricsCache,
      notes: NotesService(lyricsCache),
      geniusToken: () => settings.geniusToken,
      knownDuration: () => player.duration?.inSeconds ?? 0,
    );
    final app = App(
      settings: settings,
      library: library,
      fm: fm,
      fmCache: fmCache,
      player: player,
      lyrics: lyrics,
      ha: ha,
      cast: cast,
      sync: SettingsSync(settings),
    );
    app.start();
    // Neither the lock screen nor the restore may delay the first screen:
    // both run in the background (a missing handler only costs the lock screen).
    unawaited(FlooAudioHandler.attach(player)
        .timeout(const Duration(seconds: 5))
        .then<void>((_) {})
        .catchError((Object e) {
      Diag.instance.log('audio service init failed: $e');
    }));
    unawaited(player.restore().catchError((Object e) {
      Diag.instance.log('restore failed: $e');
    }));
    return app;
  }

  /// Wires the parts together. Safe to call once.
  void start() {
    if (_started) return;
    _started = true;
    fm.onStatsPulled = () => library.reloadStats();
    fm.refreshPending();
    fm.startFlushTimer();
    settings.addListener(_configureHa);
    _configureHa();
    ssh.onReconnected = _onReconnected;
    if (sync != null) {
      ssh.state.addListener(_onSshState);
      if (ssh.state.value.phase == SshPhase.online) unawaited(sync!.onConnected());
    }
    WidgetsBinding.instance.addObserver(this);
    unawaited(fm.syncIfStale());
  }

  void _configureHa() {
    final key = '${settings.haUrl}\n${settings.haToken}';
    if (key == _haKey) return;
    _haKey = key;
    ha.configure(settings.haUrl, settings.haToken);
  }

  SshPhase? _lastPhase;

  void _onSshState() {
    final p = ssh.state.value.phase;
    if (p == SshPhase.online && _lastPhase != SshPhase.online && !_disconnected) {
      unawaited(sync!.onConnected());
    }
    _lastPhase = p;
  }

  void _onReconnected() {
    unawaited(fm.flush());
    if (library.all.isEmpty && !library.scanning) {
      unawaited(library.rescan());
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.resumed:
        unawaited(fm.syncIfStale());
        unawaited(ha.resume());
        if (!_disconnected) unawaited(sync?.onForeground());
      case AppLifecycleState.paused:
      case AppLifecycleState.detached:
        _savePosition();
      case AppLifecycleState.inactive:
      case AppLifecycleState.hidden:
        break;
    }
  }

  void _savePosition() {
    final c = player.current;
    if (c != null && !_disconnected) settings.setLastPlayed(c.path, player.position.inMilliseconds);
  }

  /// "Від'єднати": forgets the server, the library, the queue and every
  /// secret. The gate in main.dart then shows the setup screen.
  Future<void> disconnect() async {
    _disconnected = true;
    sync?.cancel(); // the wipe below must never spread
    try {
      await player.output.stop();
    } catch (_) {}
    player.clearQueue();
    settings.setLastPlayed(null, 0);
    // Not the user setters: a wipe is neither a change to sync nor a
    // time stamp; values and stamps go back to "nothing".
    for (final k in syncKeys) {
      await settings.applyLocal(k, '');
    }
    await library.db.clear();
    await library.open();
    await ssh.configure(const SshConfig());
  }

  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    settings.removeListener(_configureHa);
    if (sync != null) ssh.state.removeListener(_onSshState);
    sync?.dispose();
    if (ssh.onReconnected == _onReconnected) ssh.onReconnected = null;
    _savePosition();
    unawaited(FlooAudioHandler.detach());
    lyrics.dispose();
    player.dispose();
    unawaited(player.phone.dispose());
    final outs = player.haOutputs;
    if (outs is HaOutputs) outs.dispose();
    fm.dispose();
    ha.dispose();
  }
}
