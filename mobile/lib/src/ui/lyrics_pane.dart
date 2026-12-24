import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';

import '../app.dart';
import '../lyrics/lrc.dart';
import '../playback/audio_output.dart';

const _followPause = Duration(seconds: 5);
const _followAlignment = 0.4;
const _createdInDesktop = 'Цього ще немає. Створіть у FooFlo Desktop, і воно з\u2019явиться тут.';

/// Lyrics of the playing track, with the AI notes beside or below them.
class LyricsPane extends StatefulWidget {
  final App app;
  const LyricsPane({super.key, required this.app});

  @override
  State<LyricsPane> createState() => _LyricsPaneState();
}

class _LyricsPaneState extends State<LyricsPane> {
  /// Index of the line being sung; only widgets that need it listen.
  final _active = ValueNotifier<int>(-1);
  Timer? _timer;
  double? _dragSplit;
  bool _editing = false;
  late final TextEditingController _edit;

  App get app => widget.app;

  @override
  void initState() {
    super.initState();
    _edit = TextEditingController();
    app.lyrics.addListener(_onLyrics);
    app.player.addListener(_onPlayer);
    _src = app.player.state..addListener(_onState);
    // the controller notifies while it loads; not allowed during build
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _onState();
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    app.lyrics.removeListener(_onLyrics);
    app.player.removeListener(_onPlayer);
    _src?.removeListener(_onState);
    _active.dispose();
    _edit.dispose();
    super.dispose();
  }

  void _onLyrics() => _update();

  /// The player swaps its output (phone, speaker); follow whichever is active.
  ValueListenable<OutputState>? _src;
  void _onPlayer() {
    if (identical(_src, app.player.state)) return;
    _src?.removeListener(_onState);
    _src = app.player.state..addListener(_onState);
    _onState();
  }

  /// The timer runs only while the track plays.
  void _onState() {
    final playing = app.player.state.value.phase == OutputPhase.playing;
    if (playing && _timer == null) {
      _timer = Timer.periodic(const Duration(milliseconds: 200), (_) => _update());
    } else if (!playing) {
      _timer?.cancel();
      _timer = null;
    }
    _update();
  }

  void _update() {
    final i = app.lyrics.activeLine(app.player.state.value.positionNow());
    if (i != _active.value) _active.value = i;
  }

  void _startEdit() {
    _edit.text = app.lyrics.header;
    setState(() => _editing = true);
  }

  void _submit(String v) {
    setState(() => _editing = false);
    final (a, t) = _splitHeader(v, app.lyrics.track?.artist ?? '');
    if (t.isNotEmpty) app.lyrics.searchFor(a, t);
  }

  void _retry() {
    final l = app.lyrics;
    final tr = l.track;
    final def = tr == null ? '' : (tr.artist.isEmpty ? tr.displayTitle : '${tr.artist} — ${tr.displayTitle}');
    if (l.header == def) {
      l.retry();
    } else {
      final (a, t) = _splitHeader(l.header, tr?.artist ?? '');
      l.searchFor(a, t);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([app.lyrics, app.settings]),
      builder: (context, _) => Column(children: [
        _header(context),
        Expanded(child: LayoutBuilder(builder: _body)),
      ]),
    );
  }

  Widget _header(BuildContext context) {
    final l = app.lyrics;
    if (_editing) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
        child: TextField(
          controller: _edit,
          autofocus: true,
          textInputAction: TextInputAction.search,
          decoration: InputDecoration(
            isDense: true,
            helperText: 'Виконавець — Назва',
            border: const OutlineInputBorder(),
            suffixIcon: IconButton(
                icon: const Icon(Icons.close, size: 20),
                tooltip: 'Скасувати',
                onPressed: () => setState(() => _editing = false)),
          ),
          onSubmitted: _submit,
        ),
      );
    }
    return InkWell(
      onTap: l.track == null ? null : _startEdit,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 6),
        child: Row(children: [
          Expanded(
            child: Text(l.header.isEmpty ? 'Нічого не грає' : l.header,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600)),
          ),
          if (l.track != null) const Icon(Icons.edit_outlined, size: 18),
        ]),
      ),
    );
  }

  Widget _body(BuildContext context, BoxConstraints c) {
    final mode = app.settings.aiMode;
    final open = mode.isNotEmpty;
    final lyrics = _lyricsView(context);
    final bar = _AiBar(mode: mode, onChanged: (m) => app.settings.aiMode = m);
    final panel = open ? _AiPanel(app: app, mode: mode, active: _active) : null;

    if (c.maxWidth > c.maxHeight) {
      return Row(children: [
        Expanded(child: Column(children: [Expanded(child: lyrics), bar])),
        if (panel != null) ...[
          const VerticalDivider(width: 1),
          Expanded(child: panel),
        ],
      ]);
    }
    if (panel == null) return Column(children: [Expanded(child: lyrics), bar]);
    const barH = 44.0;
    final room = (c.maxHeight - barH).clamp(1.0, double.infinity);
    final split = (_dragSplit ?? app.settings.aiSplit).clamp(0.2, 0.85);
    return Column(children: [
      SizedBox(height: room * split, child: lyrics),
      GestureDetector(
        behavior: HitTestBehavior.opaque,
        onVerticalDragUpdate: (d) =>
            setState(() => _dragSplit = ((_dragSplit ?? split) + d.delta.dy / room).clamp(0.2, 0.85)),
        onVerticalDragEnd: (_) {
          final v = _dragSplit;
          if (v != null) app.settings.aiSplit = v;
          _dragSplit = null;
        },
        child: bar,
      ),
      Expanded(child: panel),
    ]);
  }

  Widget _lyricsView(BuildContext context) {
    final l = app.lyrics;
    final cs = Theme.of(context).colorScheme;
    Widget message(String text, {bool retry = false}) => Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Text(text, textAlign: TextAlign.center, style: TextStyle(color: cs.onSurfaceVariant, fontSize: 16)),
              if (retry)
                Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: FilledButton.tonal(onPressed: _retry, child: const Text('Спробувати знову')),
                ),
            ]),
          ),
        );

    if (l.track == null) return message('Нічого не грає');
    if (l.loading) return const Center(child: CircularProgressIndicator());
    if (l.error != null) return message('Не вдалося завантажити текст: ${l.error}', retry: true);
    final r = l.lyrics;
    if (r == null || (r.synced.isEmpty && (r.plain ?? '').trim().isEmpty)) {
      return message('Текст не знайдено', retry: true);
    }
    if (r.synced.isEmpty) {
      return SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
        child: SelectableText(r.plain!, style: const TextStyle(fontSize: 19, height: 1.5)),
      );
    }
    return _FollowList(
      key: ValueKey(identityHashCode(r)),
      active: _active,
      followCount: r.synced.length,
      itemCount: r.synced.length,
      itemBuilder: (context, i, activeIdx) => _SyncedLine(
        line: r.synced[i],
        isActive: i == activeIdx,
        glossary: l.notes.words.isNotEmpty,
        lookup: l.wordTranslation,
        onSeek: () {
          app.player.seek(Duration(milliseconds: (r.synced[i].time * 1000).round()));
          _active.value = i;
        },
      ),
      bottomPad: true,
    );
  }
}

/// "Artist — Title" (or "Artist - Title"); without a separator the whole text
/// is the title and [fallbackArtist] stays.
(String, String) _splitHeader(String s, String fallbackArtist) {
  for (final sep in [' — ', ' - ']) {
    final i = s.indexOf(sep);
    if (i > 0) return (s.substring(0, i).trim(), s.substring(i + sep.length).trim());
  }
  return (fallbackArtist, s.trim());
}

/// A list that keeps the active item at one place on screen, unless the user
/// scrolled by hand during the last 5 s.
class _FollowList extends StatefulWidget {
  final ValueNotifier<int> active;

  /// Items below this index are extras (notes), never followed to.
  final int followCount;
  final int itemCount;
  final Widget Function(BuildContext, int, int active) itemBuilder;
  final bool bottomPad;
  const _FollowList({
    super.key,
    required this.active,
    required this.followCount,
    required this.itemCount,
    required this.itemBuilder,
    this.bottomPad = false,
  });

  @override
  State<_FollowList> createState() => _FollowListState();
}

class _FollowListState extends State<_FollowList> {
  final _ctl = ItemScrollController();
  DateTime _pausedUntil = DateTime.fromMillisecondsSinceEpoch(0);
  int _last = -1;

  @override
  void initState() {
    super.initState();
    _last = widget.active.value;
    widget.active.addListener(_follow);
  }

  @override
  void dispose() {
    widget.active.removeListener(_follow);
    super.dispose();
  }

  void _follow() {
    final i = widget.active.value;
    if (i == _last) return;
    _last = i;
    if (i < 0 || i >= widget.followCount || !_ctl.isAttached) return;
    if (DateTime.now().isBefore(_pausedUntil)) return;
    _ctl.scrollTo(index: i, alignment: _followAlignment, duration: const Duration(milliseconds: 350), curve: Curves.easeOut);
  }

  @override
  Widget build(BuildContext context) {
    final start = widget.active.value.clamp(0, widget.itemCount - 1).toInt();
    return NotificationListener<ScrollStartNotification>(
      onNotification: (n) {
        if (n.dragDetails != null) _pausedUntil = DateTime.now().add(_followPause);
        return false;
      },
      child: ValueListenableBuilder<int>(
        valueListenable: widget.active,
        builder: (context, a, _) => ScrollablePositionedList.builder(
          itemScrollController: _ctl,
          initialScrollIndex: start,
          initialAlignment: start > 0 ? _followAlignment : 0,
          itemCount: widget.itemCount,
          padding: EdgeInsets.only(bottom: widget.bottomPad ? 48 : 16),
          itemBuilder: (context, i) => widget.itemBuilder(context, i, a),
        ),
      ),
    );
  }
}

class _SyncedLine extends StatefulWidget {
  final LyricLine line;
  final bool isActive;
  final bool glossary;
  final String? Function(String) lookup;
  final VoidCallback onSeek;
  const _SyncedLine({
    required this.line,
    required this.isActive,
    required this.glossary,
    required this.lookup,
    required this.onSeek,
  });

  @override
  State<_SyncedLine> createState() => _SyncedLineState();
}

final _wordRe = RegExp(r"[\p{L}\p{N}][\p{L}\p{N}'’\-]*", unicode: true);

class _SyncedLineState extends State<_SyncedLine> {
  final _recognizers = <TapGestureRecognizer>[];

  @override
  void dispose() {
    for (final r in _recognizers) {
      r.dispose();
    }
    super.dispose();
  }

  void _showWord(String word) {
    final tr = widget.lookup(word);
    if (tr == null) return;
    showDialog<void>(
      context: context,
      builder: (_) => AlertDialog(
        title: Text(word),
        content: Text(tr, style: const TextStyle(fontSize: 18)),
        actions: [TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Закрити'))],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final on = widget.isActive;
    final style = TextStyle(
      fontSize: 22,
      height: 1.35,
      fontWeight: on ? FontWeight.w700 : FontWeight.w400,
      color: on ? cs.primary : cs.onSurface.withValues(alpha: 0.5),
    );
    for (final r in _recognizers) {
      r.dispose();
    }
    _recognizers.clear();
    final text = widget.line.text;
    Widget child;
    if (!widget.glossary) {
      child = Text(text, textAlign: TextAlign.center, style: style);
    } else {
      final spans = <InlineSpan>[];
      var at = 0;
      for (final m in _wordRe.allMatches(text)) {
        if (m.start > at) spans.add(TextSpan(text: text.substring(at, m.start)));
        final w = m[0]!;
        final rec = TapGestureRecognizer()..onTap = () => _showWord(w);
        _recognizers.add(rec);
        spans.add(TextSpan(text: w, recognizer: rec));
        at = m.end;
      }
      if (at < text.length) spans.add(TextSpan(text: text.substring(at)));
      child = Text.rich(TextSpan(children: spans), textAlign: TextAlign.center, style: style);
    }
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onLongPress: widget.onSeek,
      child: Padding(padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 7), child: child),
    );
  }
}

/// The three toggles; pressing the chosen one closes the panel.
class _AiBar extends StatelessWidget {
  final String mode;
  final ValueChanged<String> onChanged;
  const _AiBar({required this.mode, required this.onChanged});

  static const _modes = [
    ('interpretation', 'Тлумачення', Icons.lightbulb_outline),
    ('translation', 'Переклад', Icons.translate),
    ('chat', 'Питання', Icons.chat_bubble_outline),
  ];

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return LayoutBuilder(builder: (context, c) {
      // one font size; icons with tooltips when the words do not fit
      final icons = c.maxWidth < 330;
      return Container(
        height: 44,
        color: cs.surfaceContainer,
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
        child: Row(children: [
          for (final (id, name, icon) in _modes)
            Expanded(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 3),
                child: Tooltip(
                  message: name,
                  child: Material(
                    color: mode == id ? cs.primaryContainer : Colors.transparent,
                    borderRadius: BorderRadius.circular(16),
                    child: InkWell(
                      borderRadius: BorderRadius.circular(16),
                      onTap: () => onChanged(mode == id ? '' : id),
                      child: Center(
                        child: icons
                            ? Icon(icon,
                                size: 20,
                                color: mode == id ? cs.onPrimaryContainer : cs.onSurfaceVariant)
                            : Text(name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                    fontSize: 14,
                                    fontWeight: mode == id ? FontWeight.w600 : FontWeight.normal,
                                    color: mode == id ? cs.onPrimaryContainer : cs.onSurfaceVariant)),
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ]),
      );
    });
  }
}

class _AiPanel extends StatelessWidget {
  final App app;
  final String mode;
  final ValueNotifier<int> active;
  const _AiPanel({required this.app, required this.mode, required this.active});

  @override
  Widget build(BuildContext context) {
    final l = app.lyrics;
    final n = l.notes;
    Widget missing() => Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: l.notesLoading
                ? const CircularProgressIndicator()
                : Text(l.notesError ?? _createdInDesktop,
                    textAlign: TextAlign.center,
                    style: TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant)),
          ),
        );
    Widget md(String s) => SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
          child: SelectableText.rich(lightMarkdown(s, const TextStyle(fontSize: 17, height: 1.5))),
        );

    switch (mode) {
      case 'interpretation':
        return n.interpretation.trim().isEmpty ? missing() : md(n.interpretation);
      case 'chat':
        return n.chat.trim().isEmpty ? missing() : md(n.chat);
      default:
        final lines = n.translationLines;
        if (lines.isEmpty) return missing();
        final hasNotes = n.translationNotes.isNotEmpty;
        final cs = Theme.of(context).colorScheme;
        return _FollowList(
          key: ValueKey(identityHashCode(n)),
          active: active,
          followCount: lines.length,
          itemCount: lines.length + (hasNotes ? 1 : 0),
          itemBuilder: (context, i, a) {
            if (i >= lines.length) {
              return Padding(
                padding: const EdgeInsets.fromLTRB(16, 20, 16, 8),
                child: SelectableText.rich(lightMarkdown(n.translationNotes,
                    TextStyle(fontSize: 16, height: 1.5, color: cs.onSurfaceVariant))),
              );
            }
            final on = i == a;
            return Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 7),
              child: Text(lines[i],
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 20,
                    height: 1.35,
                    fontWeight: on ? FontWeight.w600 : FontWeight.w400,
                    color: on ? cs.primary : cs.onSurface.withValues(alpha: 0.5),
                  )),
            );
          },
        );
    }
  }
}

/// `**bold**` and `*italic*` only; markers that are not paired stay as text.
TextSpan lightMarkdown(String s, TextStyle base) {
  final re = RegExp(r'\*\*(.+?)\*\*|\*(.+?)\*', dotAll: true);
  final spans = <InlineSpan>[];
  var at = 0;
  for (final m in re.allMatches(s)) {
    if (m.start > at) spans.add(TextSpan(text: s.substring(at, m.start)));
    spans.add(m[1] != null
        ? TextSpan(text: m[1], style: const TextStyle(fontWeight: FontWeight.w700))
        : TextSpan(text: m[2], style: const TextStyle(fontStyle: FontStyle.italic)));
    at = m.end;
  }
  if (at < s.length) spans.add(TextSpan(text: s.substring(at)));
  return TextSpan(style: base, children: spans);
}
