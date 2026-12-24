import 'package:flutter/material.dart';

import '../app.dart';

const _rowHeight = 44.0;

class _Node {
  final String dir;
  final int depth;
  final bool hasChildren;
  const _Node(this.dir, this.depth, this.hasChildren);
}

/// Folder tree: choosing a folder filters the playlist.
class FoldersPane extends StatefulWidget {
  final App app;
  final VoidCallback onFolderChosen;
  const FoldersPane({super.key, required this.app, required this.onFolderChosen});

  @override
  State<FoldersPane> createState() => _FoldersPaneState();
}

class _FoldersPaneState extends State<FoldersPane> {
  final _scroll = ScrollController();
  final _filter = TextEditingController();

  App get app => widget.app;

  @override
  void dispose() {
    _scroll.dispose();
    _filter.dispose();
    app.library.folderSearch = '';
    super.dispose();
  }

  /// Visible nodes as a flat list, so the rows can be built lazily.
  List<_Node> _flatten() {
    final lib = app.library;
    final searching = lib.folderSearch.isNotEmpty;
    final open = app.settings.expandedFolders;
    final out = <_Node>[];
    void walk(String parent, int depth) {
      for (final d in lib.folders(parent)) {
        final kids = lib.folders(d).isNotEmpty;
        out.add(_Node(d, depth, kids));
        if (kids && (searching || open.contains(d))) walk(d, depth + 1);
      }
    }

    walk(lib.root, 0);
    return out;
  }

  void _toggle(String dir) {
    final s = {...app.settings.expandedFolders};
    if (!s.remove(dir)) s.add(dir);
    app.settings.expandedFolders = s;
  }

  void _choose(String? dir) {
    app.library.folderFilter = dir;
    widget.onFolderChosen();
  }

  void _rescan(String dir) {
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(content: Text('Сканую папку ${_name(dir)}…'), duration: const Duration(seconds: 2)));
    app.library.rescan(dir);
  }

  String _name(String dir) => dir.substring(dir.lastIndexOf('/') + 1);

  void _reveal() {
    final cur = app.player.current;
    if (cur == null) return;
    final root = app.library.root;
    final open = {...app.settings.expandedFolders};
    var d = cur.dirPath;
    while (d.length > root.length && d.startsWith('$root/')) {
      d = d.substring(0, d.lastIndexOf('/'));
      if (d != root) open.add(d);
    }
    _filter.clear();
    app.library.folderSearch = '';
    app.settings.expandedFolders = open;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final i = _flatten().indexWhere((n) => n.dir == cur.dirPath);
      if (i < 0 || !_scroll.hasClients) return;
      final target = ((i + 1) * _rowHeight - 120).clamp(0.0, _scroll.position.maxScrollExtent);
      _scroll.animateTo(target, duration: const Duration(milliseconds: 300), curve: Curves.easeOut);
    });
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return ListenableBuilder(
      listenable: Listenable.merge([app.library, app.settings]),
      builder: (context, _) {
        final nodes = _flatten();
        final open = app.settings.expandedFolders;
        final selected = app.library.folderFilter;
        final searching = app.library.folderSearch.isNotEmpty;
        return Column(children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 4, 4),
            child: Row(children: [
              Expanded(
                child: TextField(
                  controller: _filter,
                  decoration: InputDecoration(
                    hintText: 'Фільтр папок',
                    isDense: true,
                    prefixIcon: const Icon(Icons.search, size: 20),
                    suffixIcon: _filter.text.isEmpty
                        ? null
                        : IconButton(
                            icon: const Icon(Icons.clear, size: 20),
                            tooltip: 'Очистити',
                            onPressed: () {
                              _filter.clear();
                              app.library.folderSearch = '';
                            }),
                    border: const OutlineInputBorder(),
                  ),
                  onChanged: (v) {
                    app.library.folderSearch = v;
                    setState(() {});
                  },
                ),
              ),
              IconButton(
                icon: const Icon(Icons.my_location),
                tooltip: 'Показати папку поточної доріжки',
                onPressed: _reveal,
              ),
            ]),
          ),
          ListTile(
            dense: true,
            selected: selected == null,
            leading: const Icon(Icons.library_music_outlined),
            title: const Text('Уся бібліотека'),
            onTap: () => _choose(null),
          ),
          const Divider(height: 1),
          Expanded(
            child: ListView.builder(
              controller: _scroll,
              itemExtent: _rowHeight,
              itemCount: nodes.length,
              itemBuilder: (context, i) {
                final n = nodes[i];
                final isOpen = searching || open.contains(n.dir);
                final sel = n.dir == selected;
                return Material(
                  color: sel ? cs.secondaryContainer : Colors.transparent,
                  child: InkWell(
                    onTap: () => _choose(n.dir),
                    onLongPress: () => _rescan(n.dir),
                    child: Row(children: [
                      SizedBox(width: 8.0 + n.depth * 16),
                      SizedBox(
                        width: 36,
                        child: n.hasChildren
                            ? IconButton(
                                padding: EdgeInsets.zero,
                                icon: Icon(isOpen ? Icons.expand_more : Icons.chevron_right),
                                tooltip: isOpen ? 'Згорнути' : 'Розгорнути',
                                onPressed: searching ? null : () => _toggle(n.dir),
                              )
                            : null,
                      ),
                      Expanded(
                        child: Text(_name(n.dir),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                                fontWeight: sel ? FontWeight.w600 : FontWeight.normal,
                                color: sel ? cs.onSecondaryContainer : null)),
                      ),
                      const SizedBox(width: 8),
                    ]),
                  ),
                );
              },
            ),
          ),
        ]);
      },
    );
  }
}
