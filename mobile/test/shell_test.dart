import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:foofloo/src/app.dart';
import 'package:foofloo/src/core/settings.dart';
import 'package:foofloo/src/transport/ssh_session.dart';
import 'package:foofloo/src/ui/folders_pane.dart';
import 'package:foofloo/src/ui/home_shell.dart';
import 'package:foofloo/src/ui/lyrics_pane.dart';
import 'package:foofloo/src/ui/player_bar.dart';
import 'package:foofloo/src/ui/playlist_pane.dart';
import 'package:foofloo/src/ui/settings_screen.dart';
import 'package:foofloo/main.dart' show CreateFailed;

import '../tool/demo_fakes.dart';

Future<App> pumpShell(WidgetTester tester,
    {Size size = const Size(360, 800), double textScale = 1.0}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  tester.platformDispatcher.textScaleFactorTestValue = textScale;
  addTearDown(() {
    tester.view.reset();
    tester.platformDispatcher.clearTextScaleFactorTestValue();
  });
  final app = (await tester.runAsync(buildDemoApp))!;
  final ssh = SshSession()..state.value = const SshState(SshPhase.online);
  await tester.pumpWidget(MaterialApp(
    theme: ThemeData(useMaterial3: true, brightness: Brightness.dark),
    home: HomeShell(app: app, ssh: ssh),
  ));
  await tester.pump();
  return app;
}

/// Unmounts the UI, then stops the timers of the controller.
Future<void> finish(WidgetTester tester, App app) async {
  await tester.pumpWidget(const SizedBox());
  app.lyrics.dispose();
  app.player.dispose();
}

double left(WidgetTester tester, Finder f) => tester.getTopLeft(f).dx;

void main() {
  testWidgets('opens on the playlist, side pages are out of sight', (tester) async {
    final app = await pumpShell(tester);
    expect(find.byType(PlaylistPane), findsOneWidget);
    expect(left(tester, find.byType(PlaylistPane)), 0);
    expect(find.byType(FoldersPane).evaluate().isEmpty ||
        left(tester, find.byType(FoldersPane)) < 0, isTrue);
    expect(app.lyrics.active, isFalse);
    await finish(tester, app);
  });

  testWidgets('swipe and switcher reach both sides and come back', (tester) async {
    final app = await pumpShell(tester);

    await tester.fling(find.byType(PageView), const Offset(200, 0), 1000);
    await tester.pumpAndSettle();
    expect(left(tester, find.byType(FoldersPane)), 0);

    await tester.fling(find.byType(PageView), const Offset(-200, 0), 1000);
    await tester.pumpAndSettle();
    expect(left(tester, find.byType(PlaylistPane)), 0);

    await tester.fling(find.byType(PageView), const Offset(-200, 0), 1000);
    await tester.pumpAndSettle();
    expect(left(tester, find.byType(LyricsPane)), 0);
    expect(app.lyrics.active, isTrue);

    await tester.tap(find.byTooltip('Плейліст'));
    await tester.pumpAndSettle();
    expect(left(tester, find.byType(PlaylistPane)), 0);
    expect(app.lyrics.active, isFalse);

    await tester.tap(find.byTooltip('Папки'));
    await tester.pumpAndSettle();
    expect(left(tester, find.byType(FoldersPane)), 0);
    await tester.tap(find.byTooltip('Текст'));
    await tester.pumpAndSettle();
    expect(left(tester, find.byType(LyricsPane)), 0);
    await finish(tester, app);
  });

  testWidgets('system back returns to the playlist', (tester) async {
    final app = await pumpShell(tester);
    for (final tip in ['Папки', 'Текст']) {
      await tester.tap(find.byTooltip(tip));
      await tester.pumpAndSettle();
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(left(tester, find.byType(PlaylistPane)), 0, reason: tip);
    }
    await finish(tester, app);
  });

  testWidgets('player bar is on every page', (tester) async {
    final app = await pumpShell(tester);
    for (final tip in ['Папки', 'Плейліст', 'Текст']) {
      await tester.tap(find.byTooltip(tip));
      await tester.pumpAndSettle();
      expect(find.byType(PlayerBar), findsOneWidget, reason: tip);
      expect(find.byTooltip('Грати'), findsOneWidget, reason: tip);
      expect(find.byTooltip('Наступний'), findsOneWidget, reason: tip);
    }
    await finish(tester, app);
  });

  testWidgets('choosing a speaker moves playback and shows its volume', (tester) async {
    final app = await pumpShell(tester);
    await app.player.playTrack(app.library.visible.first);
    await tester.pump();
    expect(app.player.output.id, 'phone');
    expect(find.byIcon(Icons.volume_up), findsNothing);

    await tester.tap(find.byTooltip('Де грати'));
    await tester.pumpAndSettle();
    expect(find.text('Де грати'), findsOneWidget);
    expect(find.text('Спальня'), findsOneWidget);
    expect(find.text('Кухня · Google Home Mini'), findsOneWidget);

    await tester.tap(find.text('Спальня'));
    await tester.pumpAndSettle();
    expect(app.player.output.id, 'media_player.spalnia');
    expect(app.settings.outputId, 'media_player.spalnia');
    expect(find.byIcon(Icons.volume_up), findsOneWidget);
    expect(find.text('35%'), findsOneWidget);

    // the slider follows a change made on the speaker itself
    await app.player.output.setVolume(0.8);
    await tester.pump();
    expect(find.text('80%'), findsOneWidget);
    await finish(tester, app);
  });

  testWidgets('queue sheet lists, plays and clears', (tester) async {
    final app = await pumpShell(tester);
    final t = app.library.visible;
    app.player.enqueue(t[3]);
    app.player.enqueue(t[4]);
    await tester.pump();
    expect(find.text('2'), findsWidgets); // badge
    await tester.tap(find.byTooltip('Черга'));
    await tester.pumpAndSettle();
    expect(find.text('Черга · 2'), findsOneWidget);
    await tester.tap(find.text('Очистити'));
    await tester.pumpAndSettle();
    expect(app.player.queue, isEmpty);
    await finish(tester, app);
  });

  testWidgets('rotating keeps the page', (tester) async {
    final app = await pumpShell(tester);
    await tester.tap(find.byTooltip('Текст'));
    await tester.pumpAndSettle();
    tester.view.physicalSize = const Size(800, 360);
    await tester.pumpAndSettle();
    expect(find.byType(PlaylistPane), findsOneWidget);
    expect(find.byType(LyricsPane), findsOneWidget);
    expect(app.lyrics.active, isTrue);
    tester.view.physicalSize = const Size(360, 800);
    await tester.pumpAndSettle();
    expect(left(tester, find.byType(LyricsPane)), 0);
    await finish(tester, app);
  });

  testWidgets('the same track queued twice has two distinct entries', (tester) async {
    final app = await pumpShell(tester);
    final t = app.library.visible[2];
    app.player.enqueue(t);
    app.player.enqueue(t);
    await tester.tap(find.byTooltip('Черга'));
    await tester.pumpAndSettle();
    expect(find.text('Черга · 2'), findsOneWidget);
    final entries = find.descendant(
        of: find.byType(ReorderableListView), matching: find.text(t.displayTitle));
    expect(entries, findsNWidgets(2));
    await tester.drag(entries.first, const Offset(-500, 0));
    await tester.pumpAndSettle();
    expect(app.player.queue.length, 1);
    await tester.tapAt(const Offset(2, 2));
    await tester.pumpAndSettle();
    await finish(tester, app);
  });

  testWidgets('disconnect clears the tokens and the old fields are not saved back',
      (tester) async {
    final app = await pumpShell(tester);
    await app.settings.setHaToken('ha-secret');
    await app.settings.setFmToken('fm-secret');
    await app.settings.setGeniusToken('genius-secret');
    app.settings.haUrl = 'http://ha.local:8123';
    await app.player.playTrack(app.library.visible.first);
    await tester.pumpWidget(MaterialApp(
      home: Builder(
        builder: (context) => TextButton(
          onPressed: () => Navigator.of(context).push(MaterialPageRoute<void>(
              builder: (_) => SettingsScreen(app: app))),
          child: const Text('open'),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.text('Від’єднати пристрій'), 300,
        scrollable: find.byType(Scrollable).first);
    await tester.tap(find.text('Від’єднати пристрій'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, 'Від’єднати'));
    await tester.pumpAndSettle();
    expect(find.byType(SettingsScreen), findsNothing);
    expect(app.settings.haToken, '');
    expect(app.settings.fmToken, '');
    expect(app.settings.geniusToken, '');
    expect(app.settings.haUrl, '');
    app.dispose();
    expect(app.settings.lastTrackPath, isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a failed start says why and offers a retry', (tester) async {
    var tries = 0;
    await tester.pumpWidget(MaterialApp(
        home: CreateFailed(reason: 'boom', onRetry: () => tries++)));
    expect(find.text('boom'), findsOneWidget);
    await tester.tap(find.text('Спробувати ще раз'));
    expect(tries, 1);
  });

  group('no overflow', () {
    const sizes = [Size(320, 568), Size(360, 800), Size(800, 360), Size(1200, 800)];
    for (final size in sizes) {
      for (final scale in [1.0, 1.3]) {
        testWidgets('${size.width.toInt()}x${size.height.toInt()} scale $scale',
            (tester) async {
          final app = await pumpShell(tester, size: size, textScale: scale);
          // the longest names, an error line, and a speaker with volume
          final long = app.library.visible
              .firstWhere((t) => t.title.startsWith('A Song With'));
          await app.player.playTrack(long);
          await tester.pump();
          expect(tester.takeException()?.toString(), isNull);
          // a track without lyrics: the pane shows its message instead
          await app.player.playTrack(
              app.library.visible.firstWhere((t) => t.title == 'Коротка'));
          await tester.pump();
          await tester.tap(find.byTooltip('Текст').evaluate().isEmpty
              ? find.byType(PlayerBar)
              : find.byTooltip('Текст'));
          await tester.pumpAndSettle();
          expect(tester.takeException()?.toString(), isNull);
          await app.player.playTrack(long);
          await tester.pump();

          for (final tip in ['Папки', 'Плейліст', 'Текст']) {
            final f = find.byTooltip(tip);
            if (f.evaluate().isNotEmpty) {
              await tester.tap(f);
              await tester.pumpAndSettle();
            }
            expect(tester.takeException()?.toString(), isNull, reason: tip);
          }

          await app.player.selectOutput('media_player.kitchen');
          await tester.pump();
          expect(tester.takeException()?.toString(), isNull);
          app.player.enqueue(long);
          app.player.stopAfter = StopAfter.once;
          app.player.shuffle = true;
          await tester.pumpAndSettle();
          expect(tester.takeException()?.toString(), isNull);

          await tester.tap(find.byTooltip('Черга'));
          await tester.pumpAndSettle();
          expect(tester.takeException()?.toString(), isNull);
          await tester.tapAt(const Offset(2, 2));
          await tester.pumpAndSettle();

          await tester.tap(find
              .byWidgetPredicate((w) =>
                  w is Tooltip && (w.message ?? '').startsWith('Де грати'))
              .first);
          await tester.pumpAndSettle();
          expect(tester.takeException()?.toString(), isNull);
          await finish(tester, app);
        });
      }
    }
  });
}
