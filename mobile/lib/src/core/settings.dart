import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// What happens when the current track ends (desktop: once / always).
enum StopAfter { off, once, always }

/// Secrets live apart from the plain preferences; tests inject a fake.
abstract class SecretStore {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);
}

class KeystoreSecretStore implements SecretStore {
  static const _s = FlutterSecureStorage();
  @override
  Future<String?> read(String key) => _s.read(key: key);
  @override
  Future<void> write(String key, String value) => _s.write(key: key, value: value);
  @override
  Future<void> delete(String key) => _s.delete(key: key);
}

const defaultFmServer = 'https://lastfm.iskcon.lutsk.ua';

/// The settings shared with the Mac through the server (see `settings_sync.dart`).
const syncKeys = ['ha_url', 'ha_token', 'fm_server', 'fm_token', 'genius_token'];

/// All user settings. Every setter saves at once and notifies listeners,
/// except [setLastPlayed], which is called every few seconds and is silent.
class AppSettings extends ChangeNotifier {
  final SharedPreferences _p;
  final SecretStore _secrets;

  String _haToken = '';
  String _fmToken = '';
  String _geniusToken = '';

  /// Per shared key: when the user last changed it (unix seconds, 0 = never
  /// or unknown) and a counter that grows on every local change, so a sync
  /// can tell that the user touched a key while it was running.
  final _stamp = <String, double>{for (final k in syncKeys) k: 0};
  final _rev = <String, int>{for (final k in syncKeys) k: 0};
  final _userChanges = StreamController<String>.broadcast();
  final _synced = StreamController<Set<String>>.broadcast();

  /// Clock for the timestamps; tests replace it.
  DateTime Function() clock = DateTime.now;

  AppSettings._(this._p, this._secrets);

  /// Secure storage can stall or throw on some devices: after [secretsTimeout]
  /// the secrets are simply empty and startup goes on.
  static Future<AppSettings> load({
    SecretStore? secrets,
    Duration secretsTimeout = const Duration(seconds: 3),
  }) async {
    final s = AppSettings._(await SharedPreferences.getInstance(),
        secrets ?? KeystoreSecretStore());
    Future<String> read(String k) async {
      try {
        return await s._secrets.read(k).timeout(secretsTimeout) ?? '';
      } catch (_) {
        return '';
      }
    }

    final v = await Future.wait([read('ha_token'), read('fm_token'), read('genius_token')]);
    s._haToken = v[0];
    s._fmToken = v[1];
    s._geniusToken = v[2];
    for (final k in syncKeys) {
      s._stamp[k] = s._p.getDouble('sync_t_$k') ?? 0;
    }
    return s;
  }

  // Plain preferences

  ThemeMode get themeMode {
    final t = _p.getString('theme');
    return ThemeMode.values.firstWhere((m) => m.name == t, orElse: () => ThemeMode.dark);
  }

  bool get compact => _p.getBool('compact') ?? false;
  bool get shuffle => _p.getBool('shuffle') ?? false;
  StopAfter get stopAfter {
    final t = _p.getString('stop_after');
    return StopAfter.values.firstWhere((m) => m.name == t, orElse: () => StopAfter.off);
  }

  /// Sort column key as in the desktop (title, artist, album, dur, plays, love,
  /// path); null = file order.
  String? get sortKey => _p.getString('sort_key');
  bool get sortAsc => _p.getBool('sort_asc') ?? true;
  bool get showGroups => _p.getBool('show_groups') ?? true;
  String? get folderFilter => _p.getString('folder_filter');
  String get search => _p.getString('search') ?? '';
  Set<String> get expandedFolders => (_p.getStringList('expanded_folders') ?? const []).toSet();
  String? get lastTrackPath => _p.getString('last_track');
  int get lastPositionMs => _p.getInt('last_position_ms') ?? 0;
  List<String> get queuePaths => _p.getStringList('queue_paths') ?? const [];

  /// '' (closed), 'interpretation', 'translation' or 'chat'.
  String get aiMode => _p.getString('ai_mode') ?? '';
  double get aiSplit => _p.getDouble('ai_split') ?? 0.6;

  /// 'phone' or a Home Assistant entity id.
  String get outputId => _p.getString('output_id') ?? 'phone';
  String get haUrl => _p.getString('ha_url') ?? '';
  String get fmServer => _p.getString('fm_server') ?? defaultFmServer;
  bool get fmEnabled => _p.getBool('fm_enabled') ?? true;

  set themeMode(ThemeMode v) => _set('theme', v.name);
  set compact(bool v) => _set('compact', v);
  set shuffle(bool v) => _set('shuffle', v);
  set stopAfter(StopAfter v) => _set('stop_after', v.name);
  set sortKey(String? v) => _set('sort_key', v);
  set sortAsc(bool v) => _set('sort_asc', v);
  set showGroups(bool v) => _set('show_groups', v);
  set folderFilter(String? v) => _set('folder_filter', v);
  set search(String v) => _set('search', v);
  set expandedFolders(Set<String> v) => _set('expanded_folders', v.toList()..sort());
  set queuePaths(List<String> v) => _set('queue_paths', v);
  set aiMode(String v) => _set('ai_mode', v);
  set aiSplit(double v) => _set('ai_split', v);
  set outputId(String v) => _set('output_id', v);
  set haUrl(String v) {
    if (v == haUrl) return;
    _set('ha_url', v);
    _userChanged('ha_url');
  }

  set fmServer(String v) {
    if (v == fmServer) return;
    _set('fm_server', v);
    _userChanged('fm_server');
  }

  set fmEnabled(bool v) => _set('fm_enabled', v);

  /// Random id of this installation (8 hex), kept for good. It goes into the
  /// cast URLs (`?by=`) so several devices can tell whose track a speaker has.
  String get deviceId {
    var id = _p.getString('device_id');
    if (id == null || !RegExp(r'^[0-9a-f]{8}$').hasMatch(id)) {
      final r = Random.secure();
      id = List.generate(8, (_) => r.nextInt(16).toRadixString(16)).join();
      _p.setString('device_id', id);
    }
    return id;
  }

  /// Resume point. Silent: no notification, it changes every few seconds.
  void setLastPlayed(String? path, int positionMs) {
    _put('last_track', path);
    _put('last_position_ms', positionMs);
  }

  // Secrets

  String get haToken => _haToken;
  String get fmToken => _fmToken;
  String get geniusToken => _geniusToken;

  /// The three token setters are for the USER changing a value: a really
  /// different value gets the time stamp "now" and is synced. Values that
  /// arrive from elsewhere go through [applySynced] / [applyLocal].
  Future<void> setHaToken(String v) => _userSecret('ha_token', v);
  Future<void> setFmToken(String v) => _userSecret('fm_token', v);
  Future<void> setGeniusToken(String v) => _userSecret('genius_token', v);

  Future<void> _userSecret(String k, String v) async {
    if (v == syncValue(k)) return;
    _setSecretMem(k, v);
    _userChanged(k);
    notifyListeners();
    await _saveSecret(k, v);
  }

  void _setSecretMem(String k, String v) {
    switch (k) {
      case 'ha_token':
        _haToken = v;
      case 'fm_token':
        _fmToken = v;
      case 'genius_token':
        _geniusToken = v;
    }
  }

  // Shared settings: value + time stamp

  /// The value of a shared key as it goes to the server ('' = not set; an
  /// FM server that was never set is not a value).
  String syncValue(String key) => switch (key) {
        'ha_url' => haUrl,
        'ha_token' => _haToken,
        'fm_server' => _p.getString('fm_server') ?? '',
        'fm_token' => _fmToken,
        'genius_token' => _geniusToken,
        _ => '',
      };

  /// When the user last changed [key], unix seconds; 0 = unknown.
  double syncStamp(String key) => _stamp[key] ?? 0;

  /// Grows whenever [key] is changed locally by anything but a sync.
  int syncRev(String key) => _rev[key] ?? 0;

  /// Keys the user changed (after the change is stored): the sync listens.
  Stream<String> get userChanges => _userChanges.stream;

  /// Keys that were just replaced by a sync: open fields refresh from this.
  Stream<Set<String>> get syncedKeys => _synced.stream;

  void _userChanged(String k) {
    _rev[k] = (_rev[k] ?? 0) + 1;
    _setStamp(k, clock().millisecondsSinceEpoch / 1000.0);
    _userChanges.add(k);
  }

  void _setStamp(String k, double t) {
    _stamp[k] = t;
    _p.setDouble('sync_t_$k', t);
  }

  Future<void> _setRaw(String k, String v) async {
    switch (k) {
      case 'ha_url':
        _put(k, v);
      case 'fm_server':
        // '' means "default"
        _put(k, v.isEmpty ? null : v);
      default:
        _setSecretMem(k, v);
        await _saveSecret(k, v);
    }
  }

  /// A value that came from the server: stored together with its time
  /// stamp, silently (no "now", nothing is sent back).
  Future<void> applySynced(Map<String, ({String v, double t})> entries) async {
    for (final e in entries.entries) {
      await _setRaw(e.key, e.value.v);
      _setStamp(e.key, e.value.t);
    }
    if (entries.isNotEmpty) {
      notifyListeners();
      _synced.add(entries.keys.toSet());
    }
  }

  /// A value that did not come from the user typing: the setup QR, or the
  /// wipe on disconnect. Its time stamp is 0 and it is never synced by
  /// itself; an unfinished sync will not overwrite it.
  Future<void> applyLocal(String key, String v) async {
    _rev[key] = (_rev[key] ?? 0) + 1;
    _setStamp(key, 0);
    await _setRaw(key, v);
    notifyListeners();
  }

  Future<void> _saveSecret(String k, String v) async {
    try {
      if (v.isEmpty) {
        await _secrets.delete(k);
      } else {
        await _secrets.write(k, v);
      }
    } catch (_) {
      // kept in memory for this run; nothing sensible to do
    }
  }

  void _set(String k, Object? v) {
    _put(k, v);
    notifyListeners();
  }

  void _put(String k, Object? v) {
    if (v == null) {
      _p.remove(k);
    } else if (v is String) {
      _p.setString(k, v);
    } else if (v is bool) {
      _p.setBool(k, v);
    } else if (v is int) {
      _p.setInt(k, v);
    } else if (v is double) {
      _p.setDouble(k, v);
    } else if (v is List<String>) {
      _p.setStringList(k, v);
    }
  }
}
