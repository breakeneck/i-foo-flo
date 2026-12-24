import 'package:flutter/material.dart';

import '../app.dart';
import '../core/text.dart';

Future<void> showQueueSheet(BuildContext context, App app) {
  return showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (sheet) => _QueueSheet(app: app),
  );
}

class _QueueSheet extends StatelessWidget {
  final App app;
  const _QueueSheet({required this.app});

  @override
  Widget build(BuildContext context) {
    final p = app.player;
    final theme = Theme.of(context);
    return ConstrainedBox(
      constraints:
          BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.7),
      child: ListenableBuilder(
        listenable: p,
        builder: (context, _) {
          final q = p.queue;
          // Same track queued twice needs distinct keys, and after a removal the
          // entry that moves up must not inherit the dismissed one's key: the
          // length is part of the key.
          final seen = <String, int>{};
          final keys = [
            for (final t in q)
              ValueKey('${t.path}#${seen.update(t.path, (n) => n + 1, ifAbsent: () => 0)}@${q.length}')
          ];
          return Column(mainAxisSize: MainAxisSize.min, children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 8, 0),
              child: Row(children: [
                Expanded(
                  child: Text(q.isEmpty ? 'Черга' : 'Черга · ${q.length}',
                      style: theme.textTheme.titleMedium),
                ),
                TextButton.icon(
                  onPressed: q.isEmpty ? null : p.clearQueue,
                  icon: const Icon(Icons.clear_all),
                  label: const Text('Очистити'),
                ),
              ]),
            ),
            if (q.isEmpty)
              const Padding(
                padding: EdgeInsets.all(24),
                child: Text(
                  'Черга порожня. У меню треку є «Грати наступним» і «Додати в чергу».',
                  textAlign: TextAlign.center,
                ),
              )
            else
              Flexible(
                child: ReorderableListView.builder(
                  shrinkWrap: true,
                  itemCount: q.length,
                  onReorder: (from, to) {
                    if (to > from) to--;
                    p.moveInQueue(from, to);
                  },
                  itemBuilder: (context, i) {
                    final t = q[i];
                    return Dismissible(
                      key: keys[i],
                      background: Container(
                        color: theme.colorScheme.errorContainer,
                        alignment: Alignment.centerLeft,
                        padding: const EdgeInsets.only(left: 16),
                        child: Icon(Icons.delete_outline,
                            color: theme.colorScheme.onErrorContainer),
                      ),
                      secondaryBackground: Container(
                        color: theme.colorScheme.errorContainer,
                        alignment: Alignment.centerRight,
                        padding: const EdgeInsets.only(right: 16),
                        child: Icon(Icons.delete_outline,
                            color: theme.colorScheme.onErrorContainer),
                      ),
                      onDismissed: (_) => p.removeFromQueue(i),
                      child: ListTile(
                        minVerticalPadding: 4,
                        leading: Text('${i + 1}', style: theme.textTheme.labelLarge),
                        title: Text(t.displayTitle,
                            maxLines: 1, overflow: TextOverflow.ellipsis),
                        subtitle: Text(
                            [t.artist, if (t.duration > 0) formatDuration(Duration(seconds: t.duration))]
                                .where((s) => s.isNotEmpty)
                                .join(' · '),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis),
                        trailing: ReorderableDragStartListener(
                          index: i,
                          child: const SizedBox(
                              width: 44, height: 44, child: Icon(Icons.drag_handle)),
                        ),
                        onTap: () {
                          Navigator.of(context).pop();
                          p.playQueued(i);
                        },
                      ),
                    );
                  },
                ),
              ),
            const SizedBox(height: 8),
          ]);
        },
      ),
    );
  }
}
