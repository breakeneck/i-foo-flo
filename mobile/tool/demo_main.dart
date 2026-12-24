// Runs the real UI on fake data: no network, no server.
//
//   flutter run -t tool/demo_main.dart \
//     --dart-define=PAGE=folders|playlist|lyrics \
//     --dart-define=OUTPUT=phone|speaker \
//     --dart-define=SHEET=output|queue|settings
import 'package:flutter/material.dart';
import 'package:foofloo/main.dart' show fooFloTheme;
import 'package:foofloo/src/app.dart';
import 'package:foofloo/src/core/track.dart';
import 'package:foofloo/src/transport/ssh_session.dart';
import 'package:foofloo/src/ui/home_shell.dart';
import 'package:foofloo/src/ui/output_sheet.dart';
import 'package:foofloo/src/ui/queue_sheet.dart';
import 'package:foofloo/src/ui/settings_screen.dart';

import 'demo_fakes.dart';

const _page = String.fromEnvironment('PAGE', defaultValue: 'playlist');
const _output = String.fromEnvironment('OUTPUT', defaultValue: 'phone');
const _sheet = String.fromEnvironment('SHEET');

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final tracks = demoTracks();
  final Track now = tracks.first;
  final app = await buildDemoApp(prefs: {
    'last_track': now.path,
    'last_position_ms': 42000,
    'queue_paths': [tracks[7].path, tracks[12].path, tracks[20].path],
    if (_output == 'speaker') 'output_id': 'media_player.spalnia',
  });
  await app.player.restore(wait: Duration.zero);
  await app.player.playTrack(now, start: const Duration(seconds: 42));
  final ssh = SshSession()..state.value = const SshState(SshPhase.online);
  runApp(_Demo(app: app, ssh: ssh));
}

class _Demo extends StatefulWidget {
  final App app;
  final SshSession ssh;
  const _Demo({required this.app, required this.ssh});

  @override
  State<_Demo> createState() => _DemoState();
}

class _DemoState extends State<_Demo> {
  final _nav = GlobalKey<NavigatorState>();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final ctx = _nav.currentState?.overlay?.context;
      if (ctx == null) return;
      switch (_sheet) {
        case 'output':
          showOutputSheet(ctx, widget.app);
        case 'queue':
          showQueueSheet(ctx, widget.app);
        case 'settings':
          Navigator.of(ctx).push(MaterialPageRoute<void>(
              builder: (_) => SettingsScreen(app: widget.app)));
      }
    });
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
        navigatorKey: _nav,
        title: 'FooFlo demo',
        theme: fooFloTheme(Brightness.light),
        darkTheme: fooFloTheme(Brightness.dark),
        themeMode: ThemeMode.dark,
        home: HomeShell(
          app: widget.app,
          ssh: widget.ssh,
          initialPage: switch (_page) { 'folders' => 0, 'lyrics' => 2, _ => 1 },
        ),
      );
}
