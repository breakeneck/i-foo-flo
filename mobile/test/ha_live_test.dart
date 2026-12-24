// Runs only against a disposable Home Assistant with the `demo:` integration:
//   HA_URL=http://127.0.0.1:18123 HA_TOKEN_FILE=... flutter test test/ha_live_test.dart
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:foofloo/src/ha/ha_client.dart';

void main() {
  final url = Platform.environment['HA_URL'];
  test('real Home Assistant: list, live volume, state, bad token', () async {
    final token = File(Platform.environment['HA_TOKEN_FILE']!).readAsStringSync().trim();
    final ha = HaClient();
    addTearDown(ha.dispose);
    ha.configure(url!, token);
    Future<void> until(bool Function() f) async {
      for (var i = 0; i < 100 && !f(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(f(), isTrue, reason: '${ha.status.value.phase} ${ha.status.value.text}');
    }

    await until(() => ha.status.value.isOnline && ha.mediaPlayers.value.isNotEmpty);
    final id = ha.mediaPlayers.value.values.firstWhere((e) => e.volume != null && e.isAvailable).id;
    await ha.callService('media_player', 'media_play', entityId: id);
    await until(() => ha.mediaPlayers.value[id]!.isPlaying);
    for (final v in [0.31, 0.62]) {
      await ha.callService('media_player', 'volume_set', entityId: id, data: {'volume_level': v});
      await until(() => ((ha.mediaPlayers.value[id]!.volume ?? 0) - v).abs() < 0.001);
    }
    await ha.callService('media_player', 'media_pause', entityId: id);
    await until(() => ha.mediaPlayers.value[id]!.state == 'paused');
    await expectLater(ha.callService('media_player', 'no_such', entityId: id), throwsA(isA<HaException>()));
    await expectLater(ha.check(url, 'wrong'), throwsA(isA<HaException>()));
    expect(await ha.check(url, token), greaterThan(0));
  }, skip: url == null ? 'needs HA_URL' : false);
}
