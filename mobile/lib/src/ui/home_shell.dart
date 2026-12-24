import 'package:flutter/material.dart';

import '../app.dart';
import '../fm/fm_client.dart';
import '../transport/ssh_session.dart';
import 'folders_pane.dart';
import 'info_page.dart';
import 'lyrics_pane.dart';
import 'player_bar.dart';
import 'playlist_pane.dart';
import 'settings_screen.dart';

enum _Mode { pager, landscape, wide }

const _folders = 0, _playlist = 1, _lyrics = 2;

/// The three panes (folders, playlist, lyrics) and the player bar.
///
/// Portrait: pages side by side, opens on the playlist; folders and lyrics
/// are out of sight until swiped or tapped in. Landscape phone: playlist and
/// lyrics next to each other, folders slide over from the left. Width >= 1000:
/// all three, like the desktop. The player bar never moves.
class HomeShell extends StatefulWidget {
  final App app;

  /// Tests pass their own session.
  final SshSession? ssh;

  /// 0 folders, 1 playlist, 2 lyrics (demo screenshots).
  final int initialPage;
  const HomeShell(
      {super.key, required this.app, this.ssh, this.initialPage = 1});

  @override
  State<HomeShell> createState() => _HomeShellState();
}

class _HomeShellState extends State<HomeShell> {
  // Panes keep their state when the layout changes (rotation).
  final _foldersKey = GlobalKey();
  final _playlistKey = GlobalKey<PlaylistPaneState>();
  final _lyricsKey = GlobalKey();
  final _pagerKey = GlobalKey<_PagerState>();

  late int _page = widget.initialPage;
  bool _overlay = false;
  bool? _lyricsVisible;

  App get app => widget.app;
  SshSession get ssh => widget.ssh ?? SshSession.instance;

  @override
  void dispose() {
    app.lyrics.active = false;
    super.dispose();
  }

  // ---- navigation ----

  void _goTo(int page) {
    final pager = _pagerKey.currentState;
    if (pager != null) {
      pager.animateTo(page);
    } else {
      setState(() {
        _page = page;
        _overlay = false;
      });
    }
  }

  void _showPlaying() {
    _goTo(_playlist);
    if (_overlay) setState(() => _overlay = false);
    WidgetsBinding.instance
        .addPostFrameCallback((_) => _playlistKey.currentState?.revealPlaying());
  }

  void _showArtist() {
    final t = app.player.current;
    if (t == null || t.artist.isEmpty) return;
    openInfoPage(context, app.fm.artistPage(t.artist));
  }

  void _openSettings() => Navigator.of(context).push(
      MaterialPageRoute<void>(builder: (_) => SettingsScreen(app: app)));

  void _folderChosen() {
    if (_overlay) setState(() => _overlay = false);
    _goTo(_playlist);
  }

  void _setLyricsVisible(bool v) {
    if (_lyricsVisible == v) return;
    _lyricsVisible = v;
    // set outside build: the controller notifies and may start loading
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _lyricsVisible == v) app.lyrics.active = v;
    });
  }

  // ---- panes ----

  Widget get _foldersPane => FoldersPane(
      key: _foldersKey, app: app, onFolderChosen: _folderChosen);
  Widget get _playlistPane => PlaylistPane(key: _playlistKey, app: app);
  Widget get _lyricsPane => LyricsPane(key: _lyricsKey, app: app);

  _Mode _mode(BoxConstraints c) {
    if (c.maxWidth >= 1000) return _Mode.wide;
    if (c.maxWidth > c.maxHeight && c.maxWidth >= 560) return _Mode.landscape;
    return _Mode.pager;
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (context, c) {
      final mode = _mode(c);
      _setLyricsVisible(mode != _Mode.pager || _page == _lyrics);
      final atCentre = switch (mode) {
        _Mode.pager => _page == _playlist,
        _Mode.landscape => !_overlay,
        _Mode.wide => true,
      };
      return PopScope(
        canPop: atCentre,
        onPopInvokedWithResult: (didPop, _) {
          if (didPop) return;
          if (mode == _Mode.pager) {
            _goTo(_playlist);
          } else {
            setState(() => _overlay = false);
          }
        },
        child: Scaffold(
          resizeToAvoidBottomInset: false,
          body: SafeArea(
            bottom: false,
            child: Column(children: [
              Expanded(
                child: mode == _Mode.landscape
                    // height is scarce on a landscape phone: the strip becomes a rail
                    ? Row(children: [
                        _SideRail(
                          overlayOpen: _overlay,
                          app: app,
                          ssh: ssh,
                          onToggleFolders: () =>
                              setState(() => _overlay = !_overlay),
                          onSettings: _openSettings,
                        ),
                        Expanded(child: _body(mode)),
                      ])
                    : Column(children: [
                        _TopBar(
                          mode: mode,
                          page: _page,
                          app: app,
                          ssh: ssh,
                          onPage: _goTo,
                          onSettings: _openSettings,
                        ),
                        Expanded(child: _body(mode)),
                      ]),
              ),
              PlayerBar(
                  app: app, onShowPlaying: _showPlaying, onShowArtist: _showArtist),
            ]),
          ),
        ),
      );
    });
  }

  Widget _body(_Mode mode) {
    switch (mode) {
      case _Mode.wide:
        return Row(children: [
          SizedBox(width: 280, child: _foldersPane),
          const VerticalDivider(width: 1),
          Expanded(flex: 3, child: _playlistPane),
          const VerticalDivider(width: 1),
          Expanded(flex: 2, child: _lyricsPane),
        ]);
      case _Mode.landscape:
        return LayoutBuilder(builder: (context, c) {
          final w = (c.maxWidth * 0.45).clamp(240.0, 340.0);
          return Stack(children: [
            Row(children: [
              Expanded(child: _playlistPane),
              const VerticalDivider(width: 1),
              Expanded(child: _lyricsPane),
            ]),
            // swipe in from the left edge
            Positioned(
              left: 0,
              top: 0,
              bottom: 0,
              width: 16,
              child: GestureDetector(
                behavior: HitTestBehavior.translucent,
                onHorizontalDragEnd: (d) {
                  if ((d.primaryVelocity ?? 0) > 100) {
                    setState(() => _overlay = true);
                  }
                },
              ),
            ),
            if (_overlay)
              Positioned.fill(
                child: GestureDetector(
                  onTap: () => setState(() => _overlay = false),
                  child: ColoredBox(color: Colors.black38),
                ),
              ),
            AnimatedPositioned(
              duration: const Duration(milliseconds: 220),
              curve: Curves.easeOutCubic,
              left: _overlay ? 0 : -w - 8,
              top: 0,
              bottom: 0,
              width: w,
              child: GestureDetector(
                onHorizontalDragEnd: (d) {
                  if ((d.primaryVelocity ?? 0) < -100) {
                    setState(() => _overlay = false);
                  }
                },
                child: ExcludeFocus(
                  excluding: !_overlay,
                  child: Material(
                    elevation: 8,
                    color: Theme.of(context).colorScheme.surface,
                    child: _foldersPane,
                  ),
                ),
              ),
            ),
          ]);
        });
      case _Mode.pager:
        return _Pager(
          key: _pagerKey,
          initialPage: _page,
          onPage: (p) => setState(() => _page = p),
          children: [_foldersPane, _playlistPane, _lyricsPane],
        );
    }
  }
}

/// PageView whose pages keep their state. The controller is created here so
/// that a new layout (rotation) starts on the page the user was on.
class _Pager extends StatefulWidget {
  final int initialPage;
  final ValueChanged<int> onPage;
  final List<Widget> children;
  const _Pager({
    super.key,
    required this.initialPage,
    required this.onPage,
    required this.children,
  });

  @override
  State<_Pager> createState() => _PagerState();
}

class _PagerState extends State<_Pager> {
  late final PageController _ctl =
      PageController(initialPage: widget.initialPage);

  void animateTo(int page) {
    if (!_ctl.hasClients) return;
    _ctl.animateToPage(page,
        duration: const Duration(milliseconds: 260), curve: Curves.easeOutCubic);
  }

  @override
  void dispose() {
    _ctl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => PageView(
        controller: _ctl,
        onPageChanged: widget.onPage,
        children: [for (final c in widget.children) _Keep(child: c)],
      );
}

class _Keep extends StatefulWidget {
  final Widget child;
  const _Keep({required this.child});

  @override
  State<_Keep> createState() => _KeepState();
}

class _KeepState extends State<_Keep> with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return widget.child;
  }
}

// ---- top strip ----

class _TopBar extends StatelessWidget {
  final _Mode mode;
  final int page;
  final App app;
  final SshSession ssh;
  final ValueChanged<int> onPage;
  final VoidCallback onSettings;
  const _TopBar({
    required this.mode,
    required this.page,
    required this.app,
    required this.ssh,
    required this.onPage,
    required this.onSettings,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    Widget tab(int i, IconData icon, IconData on, String tip) => IconButton(
          isSelected: page == i,
          icon: Icon(icon),
          selectedIcon: Icon(on, color: cs.primary),
          tooltip: tip,
          onPressed: () => onPage(i),
          style: IconButton.styleFrom(
              fixedSize: const Size(56, 44),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap),
        );
    return SizedBox(
      height: 44,
      child: Row(children: [
        _SshDot(ssh: ssh),
        if (mode == _Mode.pager)
          Expanded(
            child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
              tab(_folders, Icons.folder_outlined, Icons.folder, 'Папки'),
              tab(_playlist, Icons.queue_music_outlined, Icons.queue_music, 'Плейліст'),
              tab(_lyrics, Icons.lyrics_outlined, Icons.lyrics, 'Текст'),
            ]),
          )
        else
          Expanded(
            child: Text('FooFlo', style: Theme.of(context).textTheme.titleMedium),
          ),
        _FmProblem(app: app, onTap: onSettings),
        _SettingsButton(onSettings: onSettings),
      ]),
    );
  }
}

class _SettingsButton extends StatelessWidget {
  final VoidCallback onSettings;
  const _SettingsButton({required this.onSettings});

  @override
  Widget build(BuildContext context) => IconButton(
        icon: const Icon(Icons.settings_outlined),
        tooltip: 'Налаштування',
        onPressed: onSettings,
        style: IconButton.styleFrom(
            fixedSize: const Size(48, 44),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap),
      );
}

/// Landscape phone: the strip as a narrow column on the left.
class _SideRail extends StatelessWidget {
  final bool overlayOpen;
  final App app;
  final SshSession ssh;
  final VoidCallback onToggleFolders, onSettings;
  const _SideRail({
    required this.overlayOpen,
    required this.app,
    required this.ssh,
    required this.onToggleFolders,
    required this.onSettings,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return SizedBox(
      width: 48,
      child: Column(children: [
        _SshDot(ssh: ssh),
        IconButton(
          icon: const Icon(Icons.folder_outlined),
          selectedIcon: Icon(Icons.folder, color: cs.primary),
          isSelected: overlayOpen,
          tooltip: 'Папки',
          onPressed: onToggleFolders,
          style: IconButton.styleFrom(
              fixedSize: const Size(48, 44),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap),
        ),
        const Spacer(),
        _FmProblem(app: app, onTap: onSettings),
        _SettingsButton(onSettings: onSettings),
      ]),
    );
  }
}

/// Connection to the music server. Tap = check now; long press / hover shows
/// the reason.
class _SshDot extends StatelessWidget {
  final SshSession ssh;
  const _SshDot({required this.ssh});

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<SshState>(
        valueListenable: ssh.state,
        builder: (context, s, _) {
          final (color, text) = switch (s.phase) {
            SshPhase.online => (Colors.green, 'Сервер: з’єднано'),
            SshPhase.connecting => (Colors.amber, 'Сервер: з’єднуюсь…'),
            SshPhase.reconnecting => (Colors.deepOrange, 'Сервер: немає з’єднання'),
          };
          final tip = s.error == null || s.phase == SshPhase.online
              ? text
              : '$text\n${s.error}';
          return Tooltip(
            message: tip,
            child: InkResponse(
              onTap: ssh.checkNow,
              radius: 22,
              child: SizedBox(
                width: 48,
                height: 44,
                child: Center(
                  child: Container(
                    width: 12,
                    height: 12,
                    decoration: BoxDecoration(color: color, shape: BoxShape.circle),
                  ),
                ),
              ),
            ),
          );
        },
      );
}

/// Statistics server trouble, shown only when there is one.
class _FmProblem extends StatelessWidget {
  final App app;
  final VoidCallback onTap;
  const _FmProblem({required this.app, required this.onTap});

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: app.fm,
        builder: (context, _) {
          final fm = app.fm;
          if (!fm.isEnabled ||
              (fm.status != FmStatus.unreachable && fm.status != FmStatus.authFailed)) {
            return const SizedBox.shrink();
          }
          final auth = fm.status == FmStatus.authFailed;
          final n = fm.pendingCount;
          final tip = auth
              ? 'Статистика: токен не прийнято'
              : 'Статистика: сервер недоступний'
                  '${n > 0 ? ', у черзі $n' : ''}';
          return IconButton(
            icon: Icon(auth ? Icons.key_off_outlined : Icons.cloud_off_outlined,
                color: Theme.of(context).colorScheme.error),
            tooltip: tip,
            onPressed: onTap,
            style: IconButton.styleFrom(
                fixedSize: const Size(48, 44),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap),
          );
        },
      );
}
