import 'dart:async';

import 'package:flutter/material.dart';
import 'package:just_audio_background/just_audio_background.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'src/diagnostics.dart';
import 'src/library_screen.dart';
import 'src/setup_screen.dart';
import 'src/transport/ssh_session.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  try {
    await JustAudioBackground.init(
      androidNotificationChannelId: 'ua.lutsk.foofloo.channel.audio',
      androidNotificationChannelName: 'FooFlo',
      androidNotificationOngoing: true,
    );
  } catch (e) {
    // background init must never block startup
    debugPrint('JustAudioBackground init failed: $e');
  }
  Diag.runGuarded(() {
    Diag.instance.log('main() started');
    runApp(const FooFloApp());
  });
}

class FooFloApp extends StatefulWidget {
  const FooFloApp({super.key});

  @override
  State<FooFloApp> createState() => _FooFloAppState();
}

class _FooFloAppState extends State<FooFloApp> {
  late final Future<void> _init;
  bool _ready = false;
  Timer? _watchdog;
  ThemeMode _themeMode = ThemeMode.dark;

  @override
  void initState() {
    super.initState();
    Diag.instance.log('app init');
    Diag.instance.deviceNameFuture();
    // loads the saved SSH config (secure storage can stall: never wait long)
    _init = SshSession.instance
        .start()
        .timeout(const Duration(seconds: 8))
        .catchError((Object e) {
      Diag.instance.log('SSH start failed: $e');
    });
    SharedPreferences.getInstance().then((p) {
      final t = p.getString('theme');
      final mode = ThemeMode.values.firstWhere(
          (m) => m.name == t, orElse: () => ThemeMode.dark);
      setState(() => _themeMode = mode);
    });
    // if nothing became ready in 8s, ship whatever we have to the collector
    _watchdog = Timer(const Duration(seconds: 8), () {
      if (!_ready) Diag.instance.flush(reason: 'startup stalled 8s');
    });
  }

  @override
  void dispose() {
    _watchdog?.cancel();
    super.dispose();
  }

  ThemeData _theme(Brightness b) => ThemeData(
        brightness: b,
        colorSchemeSeed: const Color(0xFF7C4DFF),
        useMaterial3: true,
      );

  @override
  Widget build(BuildContext context) {
    Diag.instance.log('build()');
    return MaterialApp(
      title: 'FooFlo',
      theme: _theme(Brightness.light),
      darkTheme: _theme(Brightness.dark),
      themeMode: _themeMode,
      home: FutureBuilder<void>(
        future: _init,
        builder: (context, snap) {
          if (snap.connectionState != ConnectionState.done) {
            Diag.instance.log('builder: waiting (${snap.connectionState})');
            return const Scaffold(
                body: Center(child: CircularProgressIndicator()));
          }
          _ready = true;
          // SSH not configured -> first-run QR screen; configured -> library
          return ValueListenableBuilder<bool>(
            valueListenable: SshSession.instance.configured,
            builder: (context, configured, _) {
              if (!configured) {
                Diag.instance.log('builder: setup screen');
                return const SetupScreen();
              }
              Diag.instance.log('builder: library screen');
              Diag.instance.flush(reason: 'library reached');
              return LibraryScreen(
                themeMode: _themeMode,
                onThemeChanged: (m) => setState(() => _themeMode = m),
              );
            },
          );
        },
      ),
    );
  }
}

extension on Diag {
  void deviceNameFuture() {
    deviceName().then((name) {
      device = name;
      log('device=$name');
    });
  }
}