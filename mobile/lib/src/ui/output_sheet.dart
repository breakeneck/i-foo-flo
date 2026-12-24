import 'package:flutter/material.dart';

import '../app.dart';
import '../ha/ha_client.dart';
import '../playback/audio_output.dart';
import 'player_bar.dart' show VolumeRow;
import 'settings_screen.dart';

Future<void> showOutputSheet(BuildContext context, App app) {
  app.sync?.onOpened();
  return showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (sheet) => _OutputSheet(app: app, host: context),
  );
}

String _haState(String s) => switch (s) {
      'playing' => 'грає',
      'paused' => 'пауза',
      'buffering' => 'завантажує',
      'idle' || 'standby' || 'off' || 'on' => 'вільна',
      'unavailable' || 'unknown' => 'недоступна',
      _ => s,
    };

/// Plain words for a Home Assistant problem; null when there is none to say.
String? haProblem(HaStatus s) => switch (s.phase) {
      HaPhase.off => null,
      HaPhase.connecting => 'З’єднуюсь із Home Assistant…',
      HaPhase.online => null,
      HaPhase.authFailed =>
        'Home Assistant не прийняв токен. Створіть новий і вставте його в налаштуваннях.',
      HaPhase.unreachable =>
        'Home Assistant недоступний${s.text == null ? '' : ': ${s.text}'}. Перевірте адресу й мережу.',
    };

class _OutputSheet extends StatelessWidget {
  final App app;
  final BuildContext host;
  const _OutputSheet({required this.app, required this.host});

  void _openSettings(BuildContext context) {
    Navigator.of(context).pop();
    Navigator.of(host).push(MaterialPageRoute<void>(
        builder: (_) => SettingsScreen(app: app, focusHa: true)));
  }

  @override
  Widget build(BuildContext context) {
    final p = app.player;
    final theme = Theme.of(context);
    return ListenableBuilder(
      listenable: Listenable.merge([p, app.ha.mediaPlayers, app.ha.status]),
      builder: (context, _) {
        final status = app.ha.status.value;
        final entities = app.ha.mediaPlayers.value;
        final outs = p.outputs;
        final problem = haProblem(status);
        final notSet = status.phase == HaPhase.off && outs.every((o) => !o.isRemote);
        return SafeArea(
          child: SingleChildScrollView(
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Text('Де грати', style: theme.textTheme.titleMedium),
                ),
              ),
              for (final o in outs) _row(context, o, entities[o.id]),
              if (notSet)
                ListTile(
                  leading: const Icon(Icons.speaker_group_outlined),
                  title: const Text('Колонки через Home Assistant'),
                  subtitle: const Text(
                      'Щоб грати на колонці, вкажіть адресу й токен Home Assistant у налаштуваннях.'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => _openSettings(context),
                )
              else if (problem != null)
                ListTile(
                  leading: Icon(Icons.error_outline, color: theme.colorScheme.error),
                  title: Text(problem),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => _openSettings(context),
                )
              else if (status.isOnline && !outs.any((o) => o.isRemote))
                const ListTile(
                  leading: Icon(Icons.info_outline),
                  title: Text('Home Assistant не показав жодної колонки.'),
                ),
              if (p.notice != null)
                ListTile(
                  leading: Icon(Icons.info_outline, color: theme.colorScheme.tertiary),
                  title: Text(p.notice!),
                ),
              const Divider(height: 16),
              if (p.output.isRemote)
                Padding(
                  padding: const EdgeInsets.fromLTRB(8, 0, 16, 8),
                  child: VolumeRow(player: p),
                )
              else
                const Padding(
                  padding: EdgeInsets.fromLTRB(16, 0, 16, 12),
                  child: Text('Гучність телефона міняють кнопки збоку.'),
                ),
            ]),
          ),
        );
      },
    );
  }

  Widget _row(BuildContext context, AudioOutput o, HaEntity? e) {
    final p = app.player;
    final active = identical(o, p.output) || o.id == p.output.id;
    final theme = Theme.of(context);
    String sub;
    if (!o.isRemote) {
      sub = 'Цей телефон';
    } else if (active && o.state.value.phase == OutputPhase.error) {
      sub = o.state.value.message ?? 'помилка';
    } else {
      sub = e == null ? 'готова' : _haState(e.state);
    }
    final off = o.isRemote && e != null && !e.isAvailable;
    return ListTile(
      enabled: !off || active,
      leading: Icon(o.isRemote ? Icons.speaker : Icons.phone_android,
          color: active ? theme.colorScheme.primary : null),
      title: Text(o.name,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: active ? TextStyle(color: theme.colorScheme.primary) : null),
      subtitle: Text(sub, maxLines: 1, overflow: TextOverflow.ellipsis),
      trailing: active ? Icon(Icons.check, color: theme.colorScheme.primary) : null,
      onTap: () {
        if (!active) p.selectOutput(o.id);
        Navigator.of(context).pop();
      },
    );
  }
}
