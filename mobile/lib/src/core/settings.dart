import 'dart:async';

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

/// All user settings. Every setter saves at once and notifies listeners,
/// except [setLastPlayed], which is called every few seconds and is silent.
class AppSettings extends ChangeNotifier {
  final SharedPreferences _p;
  final SecretStore _secrets;

  String _haToken = '';
  String _fmToken = '';
  String _geniusToken = '';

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
  set haUrl(String v) => _set('ha_url', v);
  set fmServer(String v) => _set('fm_server', v);
  set fmEnabled(bool v) => _set('fm_enabled', v);

  /// Resume point. Silent: no notification, it changes every few seconds.
  void setLastPlayed(String? path, int positionMs) {
    _put('last_track', path);
    _put('last_position_ms', positionMs);
  }

  // Secrets

  String get haToken => _haToken;
  String get fmToken => _fmToken;
  String get geniusToken => _geniusToken;

  Future<void> setHaToken(String v) async {
    _haToken = v;
    notifyListeners();
    await _saveSecret('ha_token', v);
  }

  Future<void> setFmToken(String v) async {
    _fmToken = v;
    notifyListeners();
    await _saveSecret('fm_token', v);
  }

  Future<void> setGeniusToken(String v) async {
    _geniusToken = v;
    notifyListeners();
    await _saveSecret('genius_token', v);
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
