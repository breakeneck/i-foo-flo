import 'dart:async';

import 'package:flutter/material.dart';

import '../app.dart';
import '../core/settings.dart';
import '../core/text.dart';
import '../playback/audio_output.dart';
import '../playback/player_controller.dart';
import 'output_sheet.dart';
import 'queue_sheet.dart';

const _btn = 44.0;

/// Rebuilds [builder] only when [select] returns another value, so a
/// controller that notifies every second does not rebuild the whole bar.
class Selected<T> extends StatefulWidget {
  final Listenable listenable;
  final T Function() select;
  final Widget Function(BuildContext, T) builder;
  const Selected({
    super.key,
    required this.listenable,
    required this.select,
    required this.builder,
  });

  @override
  State<Selected<T>> createState() => _SelectedState<T>();
}

class _SelectedState<T> extends State<Selected<T>> {
  late T _value = widget.select();

  @override
  void initState() {
    super.initState();
    widget.listenable.addListener(_changed);
  }

  @override
  void didUpdateWidget(Selected<T> old) {
    super.didUpdateWidget(old);
    if (old.listenable != widget.listenable) {
      old.listenable.removeListener(_changed);
      widget.listenable.addListener(_changed);
    }
    _value = widget.select();
  }

  @override
  void dispose() {
    widget.listenable.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    final v = widget.select();
    if (v != _value) setState(() => _value = v);
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, _value);
}

/// Always visible controls: track, seek, transport, modes, queue, output.
class PlayerBar extends StatelessWidget {
  final App app;

  /// Tap on the title: show the playlist and the playing track in it.
  final VoidCallback onShowPlaying;

  /// Tap on the picture: the artist page.
  final VoidCallback onShowArtist;

  const PlayerBar({
    super.key,
    required this.app,
    required this.onShowPlaying,
    required this.onShowArtist,
  });

  @override
  Widget build(BuildContext context) {
    final p = app.player;
    final size = MediaQuery.sizeOf(context);
    final oneRow = size.width >= 720 && size.width > size.height;
    // wide enough to keep the speaker's volume in the single row
    final inlineVolume = oneRow && size.width >= 760;
    return Material(
      color: Theme.of(context).colorScheme.surfaceContainer,
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 2),
          child: LayoutBuilder(builder: (context, c) {
            // 7 buttons of 44 px (the play button is 52) need 316 px
            final narrow = c.maxWidth < 316;
            return Column(mainAxisSize: MainAxisSize.min, children: [
              if (oneRow)
                _OneRow(
                    app: app,
                    inlineVolume: inlineVolume,
                    onShowPlaying: onShowPlaying,
                    onShowArtist: onShowArtist)
              else ...[
                _InfoRow(app: app, onShowPlaying: onShowPlaying, onShowArtist: onShowArtist),
                SeekRow(player: p),
                if (narrow) ...[
                  _TransportRow(app: app, modes: false),
                  _ModesRow(app: app),
                ] else
                  _TransportRow(app: app, modes: true),
              ],
              Selected<bool>(
                listenable: p,
                select: () => p.output.isRemote,
                builder: (_, remote) => remote && !inlineVolume
                    ? VolumeRow(player: p)
                    : const SizedBox.shrink(),
              ),
            ]);
          }),
        ),
      ),
    );
  }
}

class _IconBtn extends StatelessWidget {
  final IconData icon;
  final IconData? selectedIcon;
  final bool selected;
  final String tooltip;
  final VoidCallback? onPressed;
  final double iconSize;
  final Color? selectedColor;
  const _IconBtn({
    required this.icon,
    required this.tooltip,
    required this.onPressed,
    this.selectedIcon,
    this.selected = false,
    this.iconSize = 24,
    this.selectedColor,
  });

  @override
  Widget build(BuildContext context) => IconButton(
        icon: Icon(selected ? (selectedIcon ?? icon) : icon,
            color: selected ? selectedColor : null),
        isSelected: selected,
        iconSize: iconSize,
        tooltip: tooltip,
        onPressed: onPressed,
        padding: EdgeInsets.zero,
        style: IconButton.styleFrom(
          fixedSize: const Size(_btn, _btn),
          minimumSize: const Size(_btn, _btn),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        ),
      );
}

// ---- track info ----

class _InfoRow extends StatelessWidget {
  final App app;
  final VoidCallback onShowPlaying, onShowArtist;
  const _InfoRow(
      {required this.app, required this.onShowPlaying, required this.onShowArtist});

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4),
        child: Row(children: [
          _Art(app: app, onTap: onShowArtist),
          Expanded(child: _TitleBlock(app: app, onTap: onShowPlaying)),
          _HeartButton(app: app),
          _OutputButton(app: app),
        ]),
      );
}

class _Art extends StatelessWidget {
  final App app;
  final VoidCallback onTap;
  const _Art({required this.app, required this.onTap});

  Widget _note(ColorScheme cs) =>
      Icon(Icons.music_note, color: cs.onSecondaryContainer);

  /// Artist photo from the FM server; the note when there is none or it fails.
  /// Tests and the demo have FM off, so they never reach the network.
  Widget _photo(ColorScheme cs) {
    final url = app.fm.artistImage(app.player.current?.artist ?? '');
    if (url == null) return _note(cs);
    return Image.network(url.toString(),
        key: ValueKey(url),
        fit: BoxFit.cover,
        cacheWidth: 120,
        errorBuilder: (_, _, _) => Center(child: _note(cs)),
        loadingBuilder: (_, child, p) => p == null ? child : Center(child: _note(cs)));
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Selected<(bool, String)>(
      listenable: app.player,
      select: () => (app.player.current != null, app.player.current?.artist ?? ''),
      builder: (_, v) => Semantics(
        button: true,
        label: 'Сторінка виконавця',
        child: InkResponse(
          onTap: v.$1 ? onTap : null,
          radius: 28,
          child: SizedBox(
            width: _btn + 4,
            height: _btn,
            child: Center(
              child: Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(
                  color: cs.secondaryContainer,
                  borderRadius: BorderRadius.circular(8),
                ),
                clipBehavior: Clip.antiAlias,
                child: _photo(cs),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _TitleBlock extends StatelessWidget {
  final App app;
  final VoidCallback onTap;
  const _TitleBlock({required this.app, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final p = app.player;
    final theme = Theme.of(context);
    return Selected<(String, String, String?, String?)>(
      listenable: p,
      select: () {
        final t = p.current;
        return (t?.displayTitle ?? '', t?.artist ?? '', p.error, p.notice);
      },
      builder: (_, v) {
        final (title, artist, error, notice) = v;
        final hasTrack = title.isNotEmpty;
        return InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(8),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: _btn),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Text(hasTrack ? title : 'Нічого не грає',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleSmall),
                  if (error != null)
                    Text(error,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall
                            ?.copyWith(color: theme.colorScheme.error))
                  else if (notice != null)
                    Text(notice,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall
                            ?.copyWith(color: theme.colorScheme.tertiary))
                  else if (artist.isNotEmpty)
                    Text(artist,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _HeartButton extends StatelessWidget {
  final App app;
  const _HeartButton({required this.app});

  @override
  Widget build(BuildContext context) => Selected<(bool, bool)>(
        listenable: app.player,
        select: () {
          final t = app.player.current;
          return (t != null, t?.loved ?? false);
        },
        builder: (context, v) => _IconBtn(
          icon: Icons.favorite_border,
          selectedIcon: Icons.favorite,
          selectedColor: Colors.redAccent,
          selected: v.$2,
          tooltip: v.$2 ? 'Прибрати з улюблених' : 'В улюблені',
          onPressed: v.$1
              ? () async {
                  final messenger = ScaffoldMessenger.of(context);
                  final ok = await app.player.toggleLove();
                  if (!ok) {
                    messenger.showSnackBar(const SnackBar(
                        content: Text('Статистика вимкнена або не налаштована')));
                  }
                }
              : null,
        ),
      );
}

class _OutputButton extends StatelessWidget {
  final App app;

  /// Only the icon while casting (the name stays in the tooltip): scarce width.
  final bool iconOnly;
  const _OutputButton({required this.app, this.iconOnly = false});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Selected<(bool, String)>(
      listenable: app.player,
      select: () => (app.player.output.isRemote, app.player.output.name),
      builder: (context, v) {
        final (remote, name) = v;
        void open() => showOutputSheet(context, app);
        if (!remote) {
          return _IconBtn(
              icon: Icons.phone_android, tooltip: 'Де грати', onPressed: open);
        }
        if (iconOnly) {
          return IconButton(
            icon: Icon(Icons.speaker, color: cs.primary),
            tooltip: 'Де грати: $name',
            onPressed: open,
            padding: EdgeInsets.zero,
            style: IconButton.styleFrom(
              fixedSize: const Size(_btn, _btn),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
          );
        }
        return Tooltip(
          message: 'Де грати: $name',
          child: InkWell(
            onTap: open,
            borderRadius: BorderRadius.circular(22),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: _btn, minWidth: _btn, maxWidth: 104),
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                const SizedBox(width: 6),
                Icon(Icons.speaker, color: cs.primary),
                const SizedBox(width: 4),
                Flexible(
                  child: Text(name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context)
                          .textTheme
                          .labelMedium
                          ?.copyWith(color: cs.primary)),
                ),
                const SizedBox(width: 6),
              ]),
            ),
          ),
        );
      },
    );
  }
}

// ---- seek ----

/// Slider with elapsed and total time. The position comes from the output
/// state with a 4 Hz timer that runs only while playing and visible; only
/// this row rebuilds on a tick. Dragging moves the label, the seek happens
/// on release.
class SeekRow extends StatefulWidget {
  final PlayerController player;
  final double labelWidth;
  const SeekRow({super.key, required this.player, this.labelWidth = 44});

  @override
  State<SeekRow> createState() => _SeekRowState();
}

class _SeekRowState extends State<SeekRow> with WidgetsBindingObserver {
  late final _pos = ValueNotifier<Duration>(widget.player.position);
  double? _drag; // seconds while the thumb is held
  Timer? _timer;
  bool _foreground = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.player.addListener(_sync);
    _sync();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.player.removeListener(_sync);
    _timer?.cancel();
    _pos.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState s) {
    _foreground = s == AppLifecycleState.resumed;
    _sync();
  }

  void _sync() {
    final p = widget.player;
    _pos.value = p.position;
    final run = _foreground &&
        p.state.value.phase == OutputPhase.playing;
    if (run && _timer == null) {
      _timer = Timer.periodic(const Duration(milliseconds: 250), (_) {
        _pos.value = widget.player.position;
      });
    } else if (!run && _timer != null) {
      _timer!.cancel();
      _timer = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.player;
    final theme = Theme.of(context);
    final small = theme.textTheme.labelSmall;
    return Selected<Duration?>(
      listenable: p,
      select: () => p.duration,
      builder: (context, total) {
        final max = (total?.inMilliseconds ?? 0) / 1000.0;
        return Row(children: [
          SizedBox(
            width: widget.labelWidth,
            child: ValueListenableBuilder<Duration>(
              valueListenable: _pos,
              builder: (_, d, _) => Text(
                formatDuration(_drag != null
                    ? Duration(milliseconds: (_drag! * 1000).round())
                    : d),
                textAlign: TextAlign.end,
                style: small,
              ),
            ),
          ),
          Expanded(
            child: SizedBox(
              height: _btn,
              child: SliderTheme(
                data: SliderTheme.of(context).copyWith(
                  trackHeight: 3,
                  thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7),
                  overlayShape: const RoundSliderOverlayShape(overlayRadius: 18),
                ),
                child: ValueListenableBuilder<Duration>(
                  valueListenable: _pos,
                  builder: (_, d, _) {
                    final v = (_drag ?? d.inMilliseconds / 1000.0).clamp(0.0, max > 0 ? max : 1.0);
                    return Slider(
                      value: v,
                      max: max > 0 ? max : 1.0,
                      onChangeStart: max > 0 ? (x) => setState(() => _drag = x) : null,
                      onChanged: max > 0 ? (x) => setState(() => _drag = x) : null,
                      onChangeEnd: max > 0
                          ? (x) async {
                              await p.seek(Duration(milliseconds: (x * 1000).round()));
                              if (mounted) setState(() => _drag = null);
                            }
                          : null,
                    );
                  },
                ),
              ),
            ),
          ),
          SizedBox(
            width: widget.labelWidth,
            child: Text(total == null ? '' : formatDuration(total), style: small),
          ),
        ]);
      },
    );
  }
}

// ---- volume of the speaker ----

class VolumeRow extends StatefulWidget {
  final PlayerController player;

  /// Short form for the single-row bar: no percent label.
  final bool compact;
  const VolumeRow({super.key, required this.player, this.compact = false});

  @override
  State<VolumeRow> createState() => _VolumeRowState();
}

class _VolumeRowState extends State<VolumeRow> {
  double? _drag;

  @override
  Widget build(BuildContext context) {
    final p = widget.player;
    return Selected<double?>(
      listenable: p,
      select: () => p.volume,
      builder: (context, vol) {
        final v = (_drag ?? vol ?? 0.0).clamp(0.0, 1.0);
        return Row(children: [
          SizedBox(
            width: widget.compact ? 28 : 44,
            child: Icon(
                size: widget.compact ? 20 : null,
                v == 0 ? Icons.volume_off : Icons.volume_up,
                semanticLabel: 'Гучність колонки'),
          ),
          Expanded(
            child: SizedBox(
              height: 40,
              child: Slider(
                value: v,
                onChanged: vol == null
                    ? null
                    : (x) {
                        setState(() => _drag = x);
                        p.setVolume(x);
                      },
                onChangeEnd: (x) {
                  p.setVolume(x);
                  setState(() => _drag = null);
                },
              ),
            ),
          ),
          if (!widget.compact)
            SizedBox(
                width: 44,
                child: Text('${(v * 100).round()}%',
                    style: Theme.of(context).textTheme.labelSmall)),
        ]);
      },
    );
  }
}

// ---- transport and modes ----

class _TransportRow extends StatelessWidget {
  final App app;

  /// Also shuffle, the stop modes and the queue around the main buttons.
  final bool modes;
  const _TransportRow({required this.app, required this.modes});

  @override
  Widget build(BuildContext context) => Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          if (modes) _ShuffleButton(app: app),
          _IconBtn(
              icon: Icons.skip_previous,
              iconSize: 30,
              tooltip: 'Попередній',
              onPressed: app.player.previous),
          _PlayButton(app: app),
          _IconBtn(
              icon: Icons.skip_next,
              iconSize: 30,
              tooltip: 'Наступний',
              onPressed: app.player.next),
          if (modes) ...[
            _StopOnceButton(app: app),
            _StopAlwaysButton(app: app),
            _QueueButton(app: app),
          ],
        ],
      );
}

class _ModesRow extends StatelessWidget {
  final App app;
  const _ModesRow({required this.app});

  @override
  Widget build(BuildContext context) => Row(
        mainAxisAlignment: MainAxisAlignment.spaceAround,
        children: [
          _ShuffleButton(app: app),
          _StopOnceButton(app: app),
          _StopAlwaysButton(app: app),
          _QueueButton(app: app),
        ],
      );
}

class _OneRow extends StatelessWidget {
  final App app;
  final bool inlineVolume;
  final VoidCallback onShowPlaying, onShowArtist;
  const _OneRow({
    required this.app,
    required this.inlineVolume,
    required this.onShowPlaying,
    required this.onShowArtist,
  });

  @override
  Widget build(BuildContext context) => Row(children: [
        _Art(app: app, onTap: onShowArtist),
        Expanded(flex: 2, child: _TitleBlock(app: app, onTap: onShowPlaying)),
        _ShuffleButton(app: app),
        _IconBtn(
            icon: Icons.skip_previous,
            iconSize: 28,
            tooltip: 'Попередній',
            onPressed: app.player.previous),
        _PlayButton(app: app),
        _IconBtn(
            icon: Icons.skip_next,
            iconSize: 28,
            tooltip: 'Наступний',
            onPressed: app.player.next),
        _StopOnceButton(app: app),
        _StopAlwaysButton(app: app),
        Expanded(
            flex: 4,
            child: SeekRow(player: app.player, labelWidth: inlineVolume ? 38 : 44)),
        if (inlineVolume)
          Selected<bool>(
            listenable: app.player,
            select: () => app.player.output.isRemote,
            builder: (_, remote) => remote
                ? SizedBox(width: 112, child: VolumeRow(player: app.player, compact: true))
                : const SizedBox.shrink(),
          ),
        _HeartButton(app: app),
        _OutputButton(app: app, iconOnly: inlineVolume),
        _QueueButton(app: app),
      ]);
}

class _PlayButton extends StatelessWidget {
  final App app;
  const _PlayButton({required this.app});

  @override
  Widget build(BuildContext context) {
    final p = app.player;
    final cs = Theme.of(context).colorScheme;
    return Selected<(OutputPhase, bool)>(
      listenable: p,
      select: () => (p.state.value.phase, p.isPlaying),
      builder: (context, v) {
        final loading = v.$1 == OutputPhase.loading;
        return IconButton.filled(
          tooltip: v.$2 ? 'Пауза' : 'Грати',
          onPressed: p.toggle,
          style: IconButton.styleFrom(
            fixedSize: const Size(52, 52),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
          icon: loading
              ? SizedBox(
                  width: 24,
                  height: 24,
                  child: CircularProgressIndicator(
                      strokeWidth: 2.5, color: cs.onPrimary))
              : Icon(v.$2 ? Icons.pause : Icons.play_arrow, size: 30),
        );
      },
    );
  }
}

class _ShuffleButton extends StatelessWidget {
  final App app;
  const _ShuffleButton({required this.app});

  @override
  Widget build(BuildContext context) => Selected<bool>(
        listenable: app.player,
        select: () => app.player.shuffle,
        builder: (_, on) => _IconBtn(
          icon: Icons.shuffle,
          selected: on,
          tooltip: 'Перемішати',
          onPressed: () => app.player.shuffle = !on,
        ),
      );
}

class _StopOnceButton extends StatelessWidget {
  final App app;
  const _StopOnceButton({required this.app});

  @override
  Widget build(BuildContext context) => Selected<StopAfter>(
        listenable: app.player,
        select: () => app.player.stopAfter,
        builder: (_, s) => _IconBtn(
          icon: Icons.stop_circle_outlined,
          selectedIcon: Icons.stop_circle,
          selected: s == StopAfter.once,
          tooltip: 'Зупинитись після цього треку',
          onPressed: () => app.player.stopAfter =
              s == StopAfter.once ? StopAfter.off : StopAfter.once,
        ),
      );
}

class _StopAlwaysButton extends StatelessWidget {
  final App app;
  const _StopAlwaysButton({required this.app});

  @override
  Widget build(BuildContext context) => Selected<StopAfter>(
        listenable: app.player,
        select: () => app.player.stopAfter,
        builder: (_, s) => _IconBtn(
          icon: Icons.push_pin_outlined,
          selectedIcon: Icons.push_pin,
          selected: s == StopAfter.always,
          tooltip: 'Зупинятись після кожного треку',
          onPressed: () => app.player.stopAfter =
              s == StopAfter.always ? StopAfter.off : StopAfter.always,
        ),
      );
}

class _QueueButton extends StatelessWidget {
  final App app;
  const _QueueButton({required this.app});

  @override
  Widget build(BuildContext context) => Selected<int>(
        listenable: app.player,
        select: () => app.player.queue.length,
        builder: (context, n) => Tooltip(
          message: 'Черга',
          child: InkResponse(
            onTap: () => showQueueSheet(context, app),
            radius: 24,
            child: SizedBox(
              width: _btn,
              height: _btn,
              child: Center(
                child: Badge(
                  isLabelVisible: n > 0,
                  label: Text('$n'),
                  child: const Icon(Icons.queue_music),
                ),
              ),
            ),
          ),
        ),
      );
}
