import 'dart:async';

import 'package:flutter/material.dart';
import 'package:just_audio/just_audio.dart';
import 'package:just_audio_background/just_audio_background.dart';
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'scanner.dart';
import 'transport/sftp_audio_source.dart';

import 'connection_screen.dart' show sshStateColor;
import 'diagnostics.dart';
import 'library_db.dart';
import 'settings_screen.dart';
import 'update/update_prompt.dart';
import 'transport/ssh_session.dart';

/// Desktop-like layout: folder tree in a slide-in drawer, main list shows ALL
/// tracks under the selected dir recursively, grouped by folder (like FooQt's
/// dir header rows). Header shows the selected folder.
class LibraryScreen extends StatefulWidget {
  final ThemeMode themeMode;
  final ValueChanged<ThemeMode> onThemeChanged;
  final bool compact;
  const LibraryScreen(
      {super.key,
      required this.themeMode,
      required this.onThemeChanged,
      this.compact = false});

  @override
  State<LibraryScreen> createState() => _LibraryScreenState();
}

class _LibraryScreenState extends State<LibraryScreen> {
  final _db = LibraryDb();
  final _player = AudioPlayer();
  final _scaffoldKey = GlobalKey<ScaffoldState>();
  String _root = SshSession.instance.config.root;
  String _dir = SshSession.instance.config.root;
  List<Map> _tracks = [];
  String _scanState = 'idle';
  bool _scanning = false;
  bool _searchVisible = false;
  bool _compact = false;
  String _query = '';
  final _searchCtrl = TextEditingController();
  final _listCtrl = ItemScrollController();
  String? _playingPath; // track that is playing: highlighted, the list returns to it
  int _treeRev = 0; // bump to refresh the drawer tree after a rescan
  StreamSubscription<bool>? _playingSub;
  Timer? _keepAliveOff;

  @override
  void initState() {
    super.initState();
    _boot();
    _watchPlayback();
    // silent update check at app start; never blocks, errors are ignored
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(checkForUpdate(context));
    });
  }

  @override
  void dispose() {
    _playingSub?.cancel();
    _keepAliveOff?.cancel();
    SshSession.instance.keepAliveInBackground = false;
    _player.dispose();
    _searchCtrl.dispose();
    super.dispose();
  }

  /// Keeps the SSH monitor alive in the background while audio plays; lets
  /// it go when stopped, or paused for a long time.
  void _watchPlayback() {
    _playingSub = _player.playingStream.listen((playing) {
      _keepAliveOff?.cancel();
      if (playing) {
        SshSession.instance.keepAliveInBackground = true;
      } else {
        _keepAliveOff = Timer(const Duration(minutes: 5), () {
          SshSession.instance.keepAliveInBackground = false;
        });
      }
    });
    // errors after start (stream died, decoder refused the file) arrive here
    _player.playbackEventStream.listen((_) {}, onError: (Object e) {
      Diag.instance.log('playback error: $e');
      Diag.instance.flush(reason: 'playback error');
      _showPlayError(e);
    });
    _player.processingStateStream.listen((s) {
      if (s == ProcessingState.idle) {
        SshSession.instance.keepAliveInBackground = false;
      }
    });
  }

  Future<void> _boot() async {
    Diag.instance.log('library boot: opening db');
    await _db.open();
    final prefs = await SharedPreferences.getInstance();
    _compact = prefs.getBool('compact') ?? false;
    _root = SshSession.instance.config.root;
    _dir = _root;
    // snapshot first: show what the DB has, scan in the background
    Diag.instance.log('db opened (${await _db.trackCount()} tracks), rescanning');
    await _navigate(_dir);
    if (mounted) setState(() => _treeRev++);
    await _rescan();
  }

  Future<void> _rescan() async {
    if (_scanning) return;
    final root = SshSession.instance.config.root;
    if (root != _root) {
      _root = root;
      _dir = root;
    }
    setState(() {
      _scanning = true;
      _scanState = 'сканування…';
    });
    try {
      Diag.instance.log('scan root=$_root');
      final tracks = await scanLibrary(
        root: _root,
        onProgress: (n) {
          if (mounted) setState(() => _scanState = 'сканування… $n треків');
        },
      );
      if (await _db.replaceAll(tracks)) {
        if (mounted) setState(() => _scanState = '${tracks.length} треків');
      } else {
        Diag.instance.log('scan empty, keeping snapshot');
        if (mounted) {
          setState(() => _scanState = 'скан нічого не знайшов, бібліотеку не змінено');
        }
      }
      await _navigate(_dir);
    } catch (e) {
      Diag.instance.log('scan failed: $e');
      if (mounted) setState(() => _scanState = 'скан не вдався: $e');
      Diag.instance.flush(reason: 'scan error');
    } finally {
      if (mounted) {
        setState(() {
          _scanning = false;
          _treeRev++;
        });
      }
    }
  }

  /// [reveal] scrolls the list to the playing track afterwards (used when
  /// the search filter is cleared, so the list does not land somewhere random).
  Future<void> _navigate(String dir, {bool reveal = false}) async {
    var tracks = await _db.tracksUnder(dir);
    if (_query.isNotEmpty) {
      final q = _query.toLowerCase();
      tracks = tracks
          .where((t) =>
              (t['title'] ?? '').toString().toLowerCase().contains(q) ||
              (t['artist'] ?? '').toString().toLowerCase().contains(q))
          .toList();
    }
    if (!mounted) return;
    setState(() {
      _dir = dir;
      _tracks = tracks;
    });
    if (reveal) _revealPlaying();
    if (_scaffoldKey.currentState?.isDrawerOpen == true) {
      Navigator.pop(context);
    }
  }

  /// List row (headers included) of the playing track, or null if it is not
  /// in the current list.
  int? _playingRow() {
    final p = _playingPath;
    if (p == null) return null;
    final t = _tracks.indexWhere((x) => x['path'] == p);
    if (t < 0) return null;
    var headers = 0;
    String cur = '';
    for (var i = 0; i <= t; i++) {
      final d = _shortDir(_tracks[i]['path'] as String);
      if (d != cur) {
        cur = d;
        headers++;
      }
    }
    return t + headers;
  }

  void _revealPlaying() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_listCtrl.isAttached) return;
      final row = _playingRow();
      if (row == null) return;
      // a third of the way down, so some context above stays visible
      _listCtrl.jumpTo(index: row, alignment: 0.3);
    });
  }

  void _setQuery(String v) {
    final had = _query.isNotEmpty;
    _query = v.trim();
    _navigate(_dir, reveal: had && _query.isEmpty);
    setState(() {}); // clear button visibility
  }

  void _showPlayError(Object e) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
          duration: const Duration(seconds: 12),
          content: Text('Не вдалося відтворити: $e')));
  }

  Future<void> _play(Map track) async {
    final path = track['path'] as String;
    setState(() => _playingPath = path);
    final title = track['title'] ?? path.split('/').last;
    final dur = (track['duration'] as num?)?.toInt() ?? 0;
    Diag.instance.log('play: $path');
    try {
      await _player.setAudioSource(SftpAudioSource(
        path,
        tag: MediaItem(
          id: path,
          title: title.toString(),
          artist: (track['artist'] ?? '').toString(),
          album: (track['album'] ?? '').toString(),
          duration: dur > 0 ? Duration(seconds: dur) : null,
        ),
      ));
      // play() completes only when playback ends: do not wait for it
      unawaited(_player.play());
      Diag.instance.log('play: started ok');
      // if nothing is audible after a while, ship the log for diagnosis
      Timer(const Duration(seconds: 12), () {
        if (_playingPath == path &&
            _player.processingState != ProcessingState.ready &&
            _player.processingState != ProcessingState.completed) {
          Diag.instance.flush(
              reason: 'play stalled (${_player.processingState.name})');
        }
      });
    } catch (e) {
      Diag.instance.log('play FAILED: $e');
      Diag.instance.flush(reason: 'play error');
      _showPlayError(e);
    }
  }

  /// Group label relative to root, like desktop get_short_dir_name.
  String _shortDir(String path) {
    final idx = path.lastIndexOf('/');
    final dir = idx <= 0 ? '/' : path.substring(0, idx);
    if (dir == _root) return _root.split('/').last;
    if (dir.startsWith('$_root/')) return dir.substring(_root.length + 1);
    return dir.split('/').last;
  }

  void _openSettings() {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (ctx) => SettingsScreen(
          root: _root,
          scanState: _scanState,
          themeMode: widget.themeMode,
          onThemeChanged: widget.onThemeChanged,
          compact: _compact,
          onCompactChanged: (v) {
            setState(() => _compact = v);
            SharedPreferences.getInstance()
                .then((p) => p.setBool('compact', v));
          },
          onRescan: () {
            Navigator.pop(context);
            _rescan();
          },
          onRootChanged: (r) async {
            Navigator.pop(context);
            final ssh = SshSession.instance;
            await ssh.configure(ssh.config.copyWith(root: r));
            _rescan();
          },
          onLogout: _disconnect,
        ),
      ),
    );
  }

  /// "Від'єднати": forget the SSH config and the cached library; the app gate
  /// in main.dart then shows the first-run screen.
  Future<void> _disconnect() async {
    Diag.instance.log('disconnect');
    await _player.stop();
    await _db.clear();
    await SshSession.instance.configure(const SshConfig());
  }

  void _toggleSearch() {
    setState(() => _searchVisible = !_searchVisible);
    if (!_searchVisible) {
      _searchCtrl.clear();
      _setQuery('');
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      key: _scaffoldKey,
      drawer: _FolderTree(
        db: _db,
        root: _root,
        selected: _dir,
        rev: _treeRev,
        onSelect: _navigate,
      ),
      appBar: AppBar(
        title: Text(_dir == _root ? _root.split('/').last : _shortDir('$_dir/x'),
            overflow: TextOverflow.ellipsis),
        actions: [
          ValueListenableBuilder<bool>(
            valueListenable: SshSession.instance.configured,
            builder: (context, on, _) => !on
                ? const SizedBox.shrink()
                : ValueListenableBuilder<SshState>(
                    valueListenable: SshSession.instance.state,
                    builder: (context, s, _) => IconButton(
                      tooltip: s.error == null ? 'SSH' : 'SSH: ${s.error}',
                      icon: Icon(Icons.circle,
                          size: 14, color: sshStateColor(s)),
                      onPressed: SshSession.instance.checkNow,
                    ),
                  ),
          ),
          IconButton(
              icon: Icon(_searchVisible ? Icons.search_off : Icons.search),
              onPressed: _toggleSearch),
          IconButton(
              icon: const Icon(Icons.settings_outlined),
              onPressed: _openSettings),
        ],
      ),
      body: Column(
        children: [
          if (_searchVisible)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 6, 12, 0),
              child: TextField(
                controller: _searchCtrl,
                autofocus: true,
                onChanged: _setQuery,
                decoration: InputDecoration(
                    hintText: 'Пошук у папці…',
                    isDense: true,
                    suffixIcon: _query.isEmpty
                        ? null
                        : IconButton(
                            icon: const Icon(Icons.close),
                            tooltip: 'Очистити',
                            onPressed: () {
                              _searchCtrl.clear();
                              _setQuery('');
                            },
                          )),
              ),
            ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(_scanState,
                  style: Theme.of(context).textTheme.bodySmall),
            ),
          ),
          Expanded(
            child: ScrollablePositionedList.builder(
              itemScrollController: _listCtrl,
              itemCount: _tracks.length + _headerCount(),
              itemBuilder: (context, i) {
                final headers = _headerIndices();
                int t = i;
                for (final h in headers) {
                  if (t == h) {
                    return _dirHeader(
                        _shortDir(_tracks[t]['path'] as String));
                  }
                  if (t > h) t--;
                }
                final track = _tracks[t];
                final title = track['title'] ??
                    track['path'].toString().split('/').last;
                final artist = (track['artist'] ?? '').toString();
                final album = (track['album'] ?? '').toString();
                return ListTile(
                  dense: true,
                  selected: track['path'] == _playingPath,
                  visualDensity: _compact
                      ? VisualDensity.compact
                      : null,
                  contentPadding: EdgeInsets.symmetric(
                      horizontal: _compact ? 8 : 16),
                  minLeadingWidth: _compact ? 12 : 24,
                  leading: Icon(Icons.music_note_outlined,
                      size: _compact ? 16 : 20),
                  title: Text(
                    // desktop column order: artist first, then title
                    _compact
                        ? (artist.isNotEmpty ? '$artist — $title' : '$title')
                        : (artist.isNotEmpty ? artist : '$title'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                        fontSize: _compact ? 13 : null),
                  ),
                  subtitle: _compact
                      ? null
                      : Text([title, album]
                          .where((x) => x != null && '$x'.isNotEmpty)
                          .join(' · '),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis),
                  trailing: Text(_fmtDur(track['duration']),
                      style: TextStyle(
                          fontSize: _compact ? 12 : null)),
                  onTap: () => _play(track),
                );
              },
            ),
          ),
          _NowPlayingBar(player: _player),
        ],
      ),
    );
  }

  /// Indices (in shifted coords) where a new folder group starts.
  List<int> _headerIndices() {
    final out = <int>[];
    String cur = '';
    int pos = 0;
    for (final t in _tracks) {
      final d = _shortDir(t['path'] as String);
      if (d != cur) {
        cur = d;
        out.add(pos);
      }
      pos++;
    }
    return out;
  }

  int _headerCount() => _headerIndices().length;

  Widget _dirHeader(String dir) => Padding(
        padding: EdgeInsets.fromLTRB(16, _compact ? 6 : 10, 16, 2),
        child: Text(dir,
            style: TextStyle(
                fontWeight: FontWeight.bold,
                fontSize: _compact ? 12 : null)),
      );

  String _fmtDur(dynamic d) {
    if (d == null) return '';
    final s = (d as num).toInt();
    return '${s ~/ 60}:${(s % 60).toString().padLeft(2, '0')}';
  }
}

/// Slide-in folder tree: tap folder name = select it (main list shows all
/// tracks under it); tap the arrow = expand/collapse subtree. Folders without
/// tracks in their subtree are hidden, like the desktop client.
class _FolderTree extends StatefulWidget {
  final LibraryDb db;
  final String root;
  final String selected;
  final int rev;
  final ValueChanged<String> onSelect;
  const _FolderTree(
      {required this.db,
      required this.root,
      required this.selected,
      required this.rev,
      required this.onSelect});

  @override
  State<_FolderTree> createState() => _FolderTreeState();
}

class _FolderTreeState extends State<_FolderTree> {
  late Future<List<String>> _rootsFuture = _loadVisible(widget.root);

  @override
  void didUpdateWidget(covariant _FolderTree old) {
    super.didUpdateWidget(old);
    if (widget.rev != old.rev) {
      _rootsFuture = _loadVisible(widget.root);
    }
  }

  Future<List<String>> _loadVisible(String dir) async {
    // dirs come from track paths, so every one has tracks below it
    return widget.db.subDirs(dir);
  }

  Widget _node(String path) => _TreeNode(
        key: PageStorageKey(path),
        db: widget.db,
        path: path,
        selected: widget.selected,
        onSelect: widget.onSelect,
        loadVisible: _loadVisible,
      );

  @override
  Widget build(BuildContext context) {
    return Drawer(
      child: SafeArea(
        child: Column(
          children: [
            ListTile(
              leading: const Icon(Icons.home_outlined),
              title: Text(widget.root.split('/').last,
                  style: const TextStyle(fontWeight: FontWeight.bold)),
              selected: widget.selected == widget.root,
              selectedTileColor: Colors.white12,
              onTap: () => widget.onSelect(widget.root),
            ),
            const Divider(height: 1),
            Expanded(
              child: FutureBuilder<List<String>>(
                future: _rootsFuture,
                builder: (context, snap) {
                  if (!snap.hasData) {
                    return const Center(
                        child: CircularProgressIndicator());
                  }
                  return ListView(
                      children: snap.data!.map(_node).toList());
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _TreeNode extends StatefulWidget {
  final LibraryDb db;
  final String path;
  final String selected;
  final ValueChanged<String> onSelect;
  final Future<List<String>> Function(String) loadVisible;
  const _TreeNode(
      {super.key,
      required this.db,
      required this.path,
      required this.selected,
      required this.onSelect,
      required this.loadVisible});

  @override
  State<_TreeNode> createState() => _TreeNodeState();
}

class _TreeNodeState extends State<_TreeNode> {
  bool _expanded = false;
  List<String>? _kids;

  Future<void> _toggle() async {
    if (!_expanded && _kids == null) {
      _kids = await widget.loadVisible(widget.path);
    }
    if (!mounted) return;
    setState(() => _expanded = !_expanded);
  }

  @override
  Widget build(BuildContext context) {
    final name = widget.path.split('/').last;
    return Column(
      children: [
        ListTile(
          dense: true,
          leading: const Icon(Icons.folder_outlined, size: 20),
          title: Text(name, overflow: TextOverflow.ellipsis),
          selected: widget.selected == widget.path,
          selectedTileColor: Colors.white12,
          onTap: () => widget.onSelect(widget.path),
          trailing: IconButton(
            icon: Icon(_expanded
                ? Icons.expand_less
                : Icons.expand_more, size: 22),
            onPressed: _toggle,
          ),
        ),
        if (_expanded && _kids != null)
          for (final k in _kids!)
            Padding(
              padding: const EdgeInsets.only(left: 16),
              child: _TreeNode(
                key: PageStorageKey(k),
                db: widget.db,
                path: k,
                selected: widget.selected,
                onSelect: widget.onSelect,
                loadVisible: widget.loadVisible,
              ),
            ),
      ],
    );
  }
}

class _NowPlayingBar extends StatelessWidget {
  final AudioPlayer player;
  const _NowPlayingBar({required this.player});

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<PlayerState>(
      stream: player.playerStateStream,
      builder: (context, snap) {
        final state = snap.data;
        if (state == null) return const SizedBox.shrink();
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          child: Row(children: [
            IconButton(
              icon: Icon(state.playing ? Icons.pause : Icons.play_arrow),
              onPressed: () => state.playing ? player.pause() : player.play(),
            ),
            IconButton(
                icon: const Icon(Icons.skip_next),
                onPressed: player.seekToNext),
            Expanded(
              child: StreamBuilder<Duration>(
                stream: player.positionStream,
                builder: (ctx, pos) {
                  final dur = player.duration;
                  return LinearProgressIndicator(
                    value: dur != null && dur.inMilliseconds > 0
                        ? pos.data!.inMilliseconds / dur.inMilliseconds
                        : null,
                  );
                },
              ),
            ),
            IconButton(icon: const Icon(Icons.stop), onPressed: player.stop),
          ]),
        );
      },
    );
  }
}