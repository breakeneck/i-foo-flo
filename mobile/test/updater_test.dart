import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:foofloo/src/update/updater.dart';

void main() {
  final json = {
    'version_code': 42,
    'version_name': '0.1.0',
    'url': 'https://example.org/foofloo-42.apk',
    'size': 3,
    'sha256': 'ABC',
    'notes': ' hi ',
    'built_at': '2026-01-01T00:00:00Z',
  };

  test('parses manifest', () {
    final i = UpdateInfo.fromJson(json);
    expect(i.versionCode, 42);
    expect(i.versionName, '0.1.0');
    expect(i.sha256, 'abc');
    expect(i.notes, 'hi');
  });

  test('rejects malformed manifest', () {
    expect(() => UpdateInfo.fromJson([]), throwsFormatException);
    expect(() => UpdateInfo.fromJson({...json}..remove('url')), throwsFormatException);
  });

  test('isNewerThan', () {
    final i = UpdateInfo.fromJson(json);
    expect(i.isNewerThan(41), isTrue);
    expect(i.isNewerThan(42), isFalse);
    expect(i.isNewerThan(43), isFalse);
  });

  group('verifyApk', () {
    late Directory dir;
    late File f;
    final bytes = [1, 2, 3];
    setUp(() {
      dir = Directory.systemTemp.createTempSync('upd');
      f = File('${dir.path}/a.apk')..writeAsBytesSync(bytes);
    });
    tearDown(() => dir.deleteSync(recursive: true));

    test('accepts a matching file', () async {
      await verifyApk(f, size: 3, sha256Hex: sha256.convert(bytes).toString().toUpperCase());
      expect(f.existsSync(), isTrue);
    });

    test('deletes on hash mismatch', () async {
      await expectLater(verifyApk(f, size: 3, sha256Hex: 'deadbeef'), throwsA(isA<UpdateException>()));
      expect(f.existsSync(), isFalse);
    });

    test('deletes on size mismatch', () async {
      await expectLater(
          verifyApk(f, size: 4, sha256Hex: sha256.convert(bytes).toString()), throwsA(isA<UpdateException>()));
      expect(f.existsSync(), isFalse);
    });
  });
}
