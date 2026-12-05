import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

/// Where the build machine publishes `latest.json` (see tools/publish_apk.sh).
const updateBaseUrl = 'https://lastfm.iskcon.lutsk.ua/dl/foofloo';

/// A published build, as described by `latest.json`.
class UpdateInfo {
  const UpdateInfo({
    required this.versionCode,
    required this.versionName,
    required this.url,
    required this.size,
    required this.sha256,
    required this.notes,
  });

  final int versionCode;
  final String versionName;
  final String url;
  final int size;
  final String sha256;
  final String notes;

  /// Throws [FormatException] when a required field is missing or malformed.
  factory UpdateInfo.fromJson(Object? json) {
    if (json is! Map) throw const FormatException('latest.json is not an object');
    final code = json['version_code'];
    final url = json['url'];
    final size = json['size'];
    final sha = json['sha256'];
    if (code is! num || url is! String || size is! num || sha is! String) {
      throw const FormatException('latest.json: missing fields');
    }
    return UpdateInfo(
      versionCode: code.toInt(),
      versionName: json['version_name'] as String? ?? '',
      url: url,
      size: size.toInt(),
      sha256: sha.toLowerCase(),
      notes: (json['notes'] as String? ?? '').trim(),
    );
  }

  bool isNewerThan(int installedCode) => versionCode > installedCode;
}

/// Thrown for a failed download or a size/hash mismatch.
class UpdateException implements Exception {
  UpdateException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Checks size and sha256 of [file]; deletes it and throws on mismatch.
Future<void> verifyApk(File file, {required int size, required String sha256Hex}) async {
  final actualSize = await file.length();
  if (actualSize != size) {
    await file.delete();
    throw UpdateException('Розмір не збігається ($actualSize із $size байт)');
  }
  final digest = await sha256.bind(file.openRead()).first;
  if (digest.toString() != sha256Hex.toLowerCase()) {
    await file.delete();
    throw UpdateException('Контрольна сума не збігається');
  }
}

enum InstallResult { started, needsPermission }

/// Side-loaded (non-store) Android updates: compare the installed
/// versionCode with the published latest build, download it, verify it and
/// hand it to the system installer.
class Updater {
  Updater({http.Client? client, this.baseUrl = updateBaseUrl})
      : _http = client ?? http.Client();

  final http.Client _http;
  final String baseUrl;
  static const _channel = MethodChannel('ua.lutsk.foofloo/updater');

  static bool get supported => !kIsWeb && Platform.isAndroid;

  static Future<int> installedVersionCode() async =>
      await _channel.invokeMethod<int>('versionCode') ?? 0;

  static Future<String> installedVersionName() async =>
      await _channel.invokeMethod<String>('versionName') ?? '';

  /// Returns the newer build, or null when up to date.
  Future<UpdateInfo?> check() async {
    if (!supported) return null;
    final current = await installedVersionCode();
    final res = await _http
        .get(Uri.parse('$baseUrl/latest.json'))
        .timeout(const Duration(seconds: 15));
    if (res.statusCode != 200) {
      throw UpdateException('Сервер оновлень відповів ${res.statusCode}');
    }
    final info = UpdateInfo.fromJson(jsonDecode(utf8.decode(res.bodyBytes)));
    return info.isNewerThan(current) ? info : null;
  }

  /// Downloads into cacheDir/updates (shared with the installer through the
  /// FileProvider declared in AndroidManifest.xml) and verifies it.
  Future<File> download(UpdateInfo info,
      {void Function(double progress)? onProgress}) async {
    final dir = Directory('${(await getTemporaryDirectory()).path}/updates');
    if (dir.existsSync()) dir.deleteSync(recursive: true);
    dir.createSync(recursive: true);
    final file = File('${dir.path}/foofloo-${info.versionCode}.apk');

    final response = await _http.send(http.Request('GET', Uri.parse(info.url)));
    if (response.statusCode != 200) {
      throw UpdateException('Завантаження: HTTP ${response.statusCode}');
    }
    final total = response.contentLength ?? info.size;
    final sink = file.openWrite();
    var received = 0;
    try {
      await for (final chunk in response.stream) {
        sink.add(chunk);
        received += chunk.length;
        if (total > 0) onProgress?.call(received / total);
      }
    } finally {
      await sink.close();
    }
    await verifyApk(file, size: info.size, sha256Hex: info.sha256);
    return file;
  }

  Future<InstallResult> install(File apk) async {
    final r = await _channel.invokeMethod<String>('install', {'path': apk.path});
    return r == 'permission' ? InstallResult.needsPermission : InstallResult.started;
  }
}
