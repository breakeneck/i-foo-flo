import 'package:flutter/material.dart';
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';

import '../app.dart';
import '../core/text.dart';
import '../core/track.dart';
import '../library/library.dart';
import 'info_page.dart';
import 'track_menu.dart';

/// The track list: search, sort, groups, rescan. Horizontal swipes are left
/// to the page switch, so rows have none of their own.
class PlaylistPane extends StatefulWidget {
  final App app;
  const PlaylistPane({super.key, required this.app});

  @override
  State<PlaylistPane> createState() => PlaylistPaneState();
}

class PlaylistPaneState extends State<PlaylistPane> {
  final _items = ItemScrollController();
  late final TextEditingController _search;
  bool _initialShown = false;

  App get app => widget.app;

  @override
  void initState() {
    super.initState();
    _search = TextEditingController(text: app.library.search);
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  int _playingRow(List<LibraryRow> rows) {
    final p = app.player.current?.path;
    if (p == null) return -1;
    return rows.indexWhere((r) => r is TrackRow && r.track.path == p);
  }

  /// Scrolls to the playing track (nothing if it is filtered out).
  void revealPlaying() {
    final i = _playingRow(app.library.rows);
    if (i < 0 || !_items.isAttached) return;
    _items.scrollTo(index: i, alignment: 0.3, duration: const Duration(milliseconds: 300));
  }

  void _clearSearch() {
    _search.clear();
    app.library.search = '';
    setState(() {});
    WidgetsBinding.instance.addPostFrameCallback((_) => revealPlaying());
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([app.library, app.settings]),
      builder: (context, _) => Column(children: [
        _searchBar(context),
        _statusBar(context),
        Expanded(child: _list(context)),
      ]),
    );
  }

  Widget _searchBar(BuildContext context) {
    final lib = app.library;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 4, 4),
      child: Row(children: [
        Expanded(
          child: TextField(
            controller: _search,
            decoration: InputDecoration(
              hintText: 'Пошук: назва, артист, альбом',
              isDense: true,
              prefixIcon: const Icon(Icons.search, size: 20),
              suffixIcon: _search.text.isEmpty
                  ? null
                  : IconButton(
                      icon: const Icon(Icons.clear, size: 20),
                      tooltip: 'Очистити',
                      onPressed: _clearSearch),
              border: const OutlineInputBorder(),
            ),
            onChanged: (v) {
              lib.search = v;
              setState(() {});
            },
          ),
        ),
        IconButton(
          icon: const Icon(Icons.my_location),
          tooltip: 'До поточної доріжки',
          onPressed: revealPlaying,
        ),
        _sortMenu(),
      ]),
    );
  }

  Widget _sortMenu() {
    final lib = app.library;
    final s = app.settings;
    return PopupMenuButton<String>(
      icon: const Icon(Icons.sort),
      tooltip: 'Сортування і групи',
      onSelected: (v) {
        switch (v) {
          case 'asc':
            lib.setSort(lib.sortKey, asc: true);
          case 'desc':
            lib.setSort(lib.sortKey, asc: false);
          case 'groups':
            s.showGroups = !s.showGroups;
          case 'file':
            lib.setSort(null);
          default:
            lib.setSort(v.substring(2), asc: lib.sortAsc);
        }
      },
      itemBuilder: (_) => [
        CheckedPopupMenuItem(value: 'file', checked: lib.sortKey == null, child: const Text('Порядок файлів')),
        for (final (key, name) in sortNames)
          CheckedPopupMenuItem(value: 's:$key', checked: lib.sortKey == key, child: Text(name)),
        const PopupMenuDivider(),
        CheckedPopupMenuItem(value: 'asc', checked: lib.sortAsc, child: const Text('Зростання')),
        CheckedPopupMenuItem(value: 'desc', checked: !lib.sortAsc, child: const Text('Спадання')),
        const PopupMenuDivider(),
        CheckedPopupMenuItem(value: 'groups', checked: s.showGroups, child: const Text('Групи за папками')),
      ],
    );
  }

  Widget _statusBar(BuildContext context) {
    final lib = app.library;
    final cs = Theme.of(context).colorScheme;
    final failed = !lib.scanning &&
        (lib.status.startsWith('Помилка') || lib.status.startsWith('Сервер не повернув'));
    final ff = lib.folderFilter;
    return Column(children: [
      if (lib.scanning) const LinearProgressIndicator(minHeight: 2),
      if (lib.scanning || failed)
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
          child: Align(
            alignment: Alignment.centerLeft,
            child: Text(lib.status,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 12, color: failed ? cs.error : cs.onSurfaceVariant)),
          ),
        ),
      if (ff != null)
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: Align(
            alignment: Alignment.centerLeft,
            child: InputChip(
              visualDensity: VisualDensity.compact,
              avatar: const Icon(Icons.folder_outlined, size: 18),
              label: ConstrainedBox(
                constraints: BoxConstraints(maxWidth: MediaQuery.sizeOf(context).width - 120),
                child: Text(_folderLabel(ff), maxLines: 1, overflow: TextOverflow.ellipsis),
              ),
              onDeleted: () => lib.folderFilter = null,
              deleteButtonTooltipMessage: 'Прибрати фільтр папки',
              onPressed: () {},
            ),
          ),
        ),
    ]);
  }

  String _folderLabel(String dir) {
    final r = app.library.root;
    final rel = r.isNotEmpty && dir.startsWith('$r/') ? dir.substring(r.length + 1) : dir;
    return rel.split('/').join('  ›  ');
  }

  Widget _list(BuildContext context) {
    final lib = app.library;
    final rows = lib.rows;
    if (rows.isEmpty) {
      final text = lib.scanning
          ? 'Сканування…'
          : lib.all.isEmpty
              ? 'Бібліотека порожня. Потягніть вниз, щоб сканувати.'
              : 'Нічого не знайдено';
      return RefreshIndicator(
        onRefresh: lib.rescan,
        child: ListView(children: [
          Padding(padding: const EdgeInsets.all(32), child: Center(child: Text(text, textAlign: TextAlign.center))),
        ]),
      );
    }
    final start = _initialShown ? 0 : _playingRow(rows).clamp(0, rows.length - 1);
    _initialShown = true;
    return RefreshIndicator(
      onRefresh: lib.rescan,
      child: ListenableBuilder(
        listenable: app.player,
        builder: (context, _) {
          final cur = app.player.current?.path;
          final queued = <String, List<int>>{};
          final q = app.player.queue;
          for (var i = 0; i < q.length; i++) {
            queued.putIfAbsent(q[i].path, () => []).add(i + 1);
          }
          final compact = app.settings.compact;
          return ScrollablePositionedList.builder(
            itemScrollController: _items,
            initialScrollIndex: start,
            initialAlignment: start > 0 ? 0.3 : 0,
            itemCount: rows.length,
            itemBuilder: (context, i) {
              final r = rows[i];
              switch (r) {
                case HeaderRow():
                  return _Header(app: app, row: r, next: i + 1 < rows.length ? rows[i + 1] : null);
                case TrackRow():
                  return _TrackTile(
                    app: app,
                    track: r.track,
                    playing: r.track.path == cur,
                    queued: queued[r.track.path] ?? const [],
                    compact: compact,
                  );
              }
            },
          );
        },
      ),
    );
  }
}

class _Header extends StatelessWidget {
  final App app;
  final HeaderRow row;
  final LibraryRow? next;
  const _Header({required this.app, required this.row, required this.next});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final first = next is TrackRow ? (next as TrackRow).track : null;
    final canInfo = first != null && app.fm.isEnabled && first.artist.isNotEmpty && first.album.isNotEmpty;
    return Container(
      color: cs.surfaceContainerHigh,
      padding: const EdgeInsets.only(left: 12),
      constraints: const BoxConstraints(minHeight: 36),
      child: Row(children: [
        Expanded(
          child: Text(row.title,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: cs.onSurfaceVariant)),
        ),
        if (canInfo)
          IconButton(
            visualDensity: VisualDensity.compact,
            icon: const Icon(Icons.info_outline, size: 20),
            tooltip: 'Альбом — інформація',
            onPressed: () => openInfoPage(context, app.fm.albumPage(first.artist, first.album)),
          )
        else
          const SizedBox(height: 36),
      ]),
    );
  }
}

class _TrackTile extends StatelessWidget {
  final App app;
  final Track track;
  final bool playing;
  final List<int> queued;
  final bool compact;
  const _TrackTile({
    required this.app,
    required this.track,
    required this.playing,
    required this.queued,
    required this.compact,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final t = track;
    final accent = playing ? cs.primary : null;
    final dur = t.duration > 0 ? formatDuration(Duration(seconds: t.duration)) : '';
    final sub = [t.artist, t.album].where((s) => s.isNotEmpty).join(' · ');
    final titleStyle = TextStyle(fontWeight: playing ? FontWeight.w700 : FontWeight.w500, color: accent);
    final small = TextStyle(fontSize: 12, color: playing ? cs.primary : cs.onSurfaceVariant);

    final text = compact
        ? Text.rich(
            TextSpan(children: [
              TextSpan(text: t.displayTitle, style: titleStyle),
              if (t.artist.isNotEmpty) TextSpan(text: '  ${t.artist}', style: small),
            ]),
            maxLines: 1,
            overflow: TextOverflow.ellipsis)
        : Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(t.displayTitle, maxLines: 1, overflow: TextOverflow.ellipsis, style: titleStyle),
            if (sub.isNotEmpty) Text(sub, maxLines: 1, overflow: TextOverflow.ellipsis, style: small),
          ]);

    return Material(
      color: playing ? cs.primaryContainer.withValues(alpha: 0.35) : Colors.transparent,
      child: InkWell(
        onTap: () => app.player.playTrack(t),
        onLongPress: () => showTrackMenu(context, app, t),
        child: Padding(
          padding: EdgeInsets.only(left: 12, top: compact ? 0 : 4, bottom: compact ? 0 : 4),
          child: Row(children: [
            Expanded(child: text),
            if (queued.isNotEmpty)
              Container(
                margin: const EdgeInsets.only(left: 6),
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                decoration: BoxDecoration(color: cs.tertiaryContainer, borderRadius: BorderRadius.circular(8)),
                child: Text(queued.join(','),
                    style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: cs.onTertiaryContainer)),
              ),
            const SizedBox(width: 6),
            Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.end, children: [
              Text(dur, style: small),
              if (!compact && t.playcount > 0)
                Row(mainAxisSize: MainAxisSize.min, children: [
                  Icon(Icons.play_arrow, size: small.fontSize! + 2, color: small.color),
                  Text('${t.playcount}', style: small),
                ]),
            ]),
            InkResponse(
              onTap: () => app.player.toggleLove(t),
              radius: 20,
              child: Padding(
                padding: const EdgeInsets.all(8),
                child: Icon(t.loved ? Icons.favorite : Icons.favorite_border,
                    size: 20, color: t.loved ? Colors.redAccent : cs.onSurfaceVariant),
              ),
            ),
            InkResponse(
              onTap: () => showTrackMenu(context, app, t),
              radius: 20,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(2, 8, 8, 8),
                child: Icon(Icons.more_vert, size: 20, color: cs.onSurfaceVariant),
              ),
            ),
          ]),
        ),
      ),
    );
  }
}
