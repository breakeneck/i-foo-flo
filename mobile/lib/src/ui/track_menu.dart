import 'package:flutter/material.dart';

import '../app.dart';
import '../core/text.dart';
import '../core/track.dart';
import 'info_page.dart';

/// Bottom sheet with what can be done to one track.
Future<void> showTrackMenu(BuildContext context, App app, Track track) {
  return showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (sheet) => _TrackMenu(app: app, track: track, host: context),
  );
}

class _TrackMenu extends StatelessWidget {
  final App app;
  final Track track;

  /// The context under the sheet: pages are opened from it after the sheet closes.
  final BuildContext host;
  const _TrackMenu({required this.app, required this.track, required this.host});

  @override
  Widget build(BuildContext context) {
    final t = app.library.byPath(track.path) ?? track;
    final info = app.fm.isEnabled;
    Widget item(IconData icon, String text, VoidCallback run, {bool show = true}) {
      if (!show) return const SizedBox.shrink();
      return ListTile(
        dense: true,
        leading: Icon(icon),
        title: Text(text),
        onTap: () {
          Navigator.of(context).pop();
          run();
        },
      );
    }

    return SafeArea(
      child: SingleChildScrollView(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(
            title: Text(t.displayTitle, maxLines: 1, overflow: TextOverflow.ellipsis),
            subtitle: Text([t.artist, t.album].where((s) => s.isNotEmpty).join(' · '),
                maxLines: 1, overflow: TextOverflow.ellipsis),
          ),
          const Divider(height: 1),
          item(Icons.play_arrow, 'Грати', () => app.player.playTrack(t)),
          item(Icons.queue_play_next, 'Грати наступним', () => app.player.playNext(t)),
          item(Icons.playlist_add, 'Додати в чергу', () => app.player.enqueue(t)),
          item(t.loved ? Icons.favorite : Icons.favorite_border, t.loved ? 'Прибрати лайк' : 'Лайк',
              () => app.player.toggleLove(t)),
          item(Icons.folder_open, 'Показати папку', () => app.library.folderFilter = t.dirPath),
          item(Icons.person_outline, 'Виконавець — інформація',
              () => openInfoPage(host, app.fm.artistPage(t.artist)),
              show: info && t.artist.isNotEmpty),
          item(Icons.album_outlined, 'Альбом — інформація',
              () => openInfoPage(host, app.fm.albumPage(t.artist, t.album)),
              show: info && t.artist.isNotEmpty && t.album.isNotEmpty),
          item(Icons.info_outline, 'Властивості', () => _showProperties(host, t)),
        ]),
      ),
    );
  }
}

void _showProperties(BuildContext context, Track t) {
  Widget row(String k, String v) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 3),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          SizedBox(width: 96, child: Text(k, style: const TextStyle(color: Colors.grey))),
          Expanded(child: SelectableText(v)),
        ]),
      );
  final dot = t.fileName.lastIndexOf('.');
  showDialog<void>(
    context: context,
    builder: (_) => AlertDialog(
      title: const Text('Властивості'),
      content: SingleChildScrollView(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          row('Назва', t.displayTitle),
          row('Виконавець', t.artist),
          row('Альбом', t.album),
          row('Тривалість', t.duration > 0 ? formatDuration(Duration(seconds: t.duration)) : ''),
          row('Формат', dot < 0 ? '' : t.fileName.substring(dot + 1).toUpperCase()),
          row('Прослуховування', '${t.playcount}'),
          row('Файл', t.path),
        ]),
      ),
      actions: [TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Закрити'))],
    ),
  );
}
