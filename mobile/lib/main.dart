import 'dart:async';

import 'package:flutter/material.dart';

import 'src/app.dart';
import 'src/core/diagnostics.dart';
import 'src/transport/ssh_session.dart';
import 'src/ui/home_shell.dart';
import 'src/ui/setup_screen.dart';
import 'src/update/update_prompt.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  Diag.runGuarded(() {
    Diag.instance.log('main() started');
    runApp(const FooFloApp());
  });
}

ThemeData fooFloTheme(Brightness b) => ThemeData(
      brightness: b,
      colorSchemeSeed: const Color(0xFF7C4DFF),
      useMaterial3: true,
    );

class FooFloApp extends StatefulWidget {
  const FooFloApp({super.key});

  @override
  State<FooFloApp> createState() => _FooFloAppState();
}

class _FooFloAppState extends State<FooFloApp> {
  App? _app;
  Future<App>? _creating;
  bool _sshReady = false;
  String? _failure;
  ThemeMode _themeMode = ThemeMode.dark;

  @override
  void initState() {
    super.initState();
    Diag.instance.log('app init');
    unawaited(Diag.instance.loadDeviceName());
    // Loads the saved SSH config. Secure storage can stall: never wait long.
    SshSession.instance
        .start()
        .timeout(const Duration(seconds: 8))
        .catchError((Object e) {
      Diag.instance.log('SSH start failed: $e');
    }).whenComplete(() {
      if (!mounted) return;
      SshSession.instance.configured.addListener(_onConfigured);
      setState(() => _sshReady = true);
      _onConfigured();
    });
  }

  @override
  void dispose() {
    SshSession.instance.configured.removeListener(_onConfigured);
    _app?.settings.removeListener(_onSettings);
    _app?.dispose();
    super.dispose();
  }

  void _onConfigured() {
    if (SshSession.instance.configured.value) {
      _creating ??= App.create().then((a) {
        if (!mounted || !SshSession.instance.configured.value) {
          a.dispose();
          return a;
        }
        a.settings.addListener(_onSettings);
        setState(() {
          _app = a;
          _themeMode = a.settings.themeMode;
        });
        Diag.instance.flush(reason: 'app reached');
        return a;
      }).catchError((Object e) {
        Diag.instance.log('app create failed: $e');
        _creating = null;
        if (mounted) setState(() => _failure = '$e');
        return Future<App>.error(e);
      });
      // the error is shown on screen; nobody else awaits this future
      _creating!.ignore();
    } else {
      final a = _app;
      if (a != null) {
        a.settings.removeListener(_onSettings);
        a.dispose();
      }
      _creating = null;
      setState(() => _app = null);
    }
  }

  void _retry() {
    setState(() => _failure = null);
    _onConfigured();
  }

  void _onSettings() {
    final m = _app?.settings.themeMode;
    if (m != null && m != _themeMode) setState(() => _themeMode = m);
  }

  @override
  Widget build(BuildContext context) {
    final app = _app;
    return MaterialApp(
      title: 'FooFlo',
      theme: fooFloTheme(Brightness.light),
      darkTheme: fooFloTheme(Brightness.dark),
      themeMode: _themeMode,
      home: !_sshReady
          ? const _Loading()
          : ValueListenableBuilder<bool>(
              valueListenable: SshSession.instance.configured,
              builder: (_, _, _) => _gate(app, _failure),
            ),
    );
  }

  Widget _gate(App? app, String? failure) {
    if (!SshSession.instance.configured.value) return const SetupScreen();
    if (app == null && failure != null) {
      return CreateFailed(reason: failure, onRetry: _retry);
    }
    if (app == null) return const _Loading();
    return _Started(app: app);
  }
}

/// App.create() threw: say why, and let the user try again.
class CreateFailed extends StatelessWidget {
  final String reason;
  final VoidCallback onRetry;
  const CreateFailed({super.key, required this.reason, required this.onRetry});

  @override
  Widget build(BuildContext context) => Scaffold(
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(32),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Icon(Icons.error_outline,
                  size: 48, color: Theme.of(context).colorScheme.error),
              const SizedBox(height: 16),
              const Text('Не вдалося запустити FooFlo'),
              const SizedBox(height: 8),
              Text(reason, textAlign: TextAlign.center),
              const SizedBox(height: 24),
              FilledButton(
                  onPressed: onRetry, child: const Text('Спробувати ще раз')),
            ]),
          ),
        ),
      );
}

class _Loading extends StatelessWidget {
  const _Loading();

  @override
  Widget build(BuildContext context) =>
      const Scaffold(body: Center(child: CircularProgressIndicator()));
}

/// Home shell plus the silent update check at the first frame.
class _Started extends StatefulWidget {
  final App app;
  const _Started({required this.app});

  @override
  State<_Started> createState() => _StartedState();
}

class _StartedState extends State<_Started> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(checkForUpdate(context));
    });
  }

  @override
  Widget build(BuildContext context) => HomeShell(app: widget.app);
}

extension on Diag {
  Future<void> loadDeviceName() async {
    device = await deviceName();
    log('device=$device');
  }
}
