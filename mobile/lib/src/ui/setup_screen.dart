import 'package:flutter/material.dart';

import 'connection_screen.dart';
import '../core/diagnostics.dart';
import 'setup_flow.dart';

/// First-run screen, shown while SSH is not configured: scan the QR that the
/// desktop app shows ("Підключити телефон"). Once the config is saved the
/// app gate in main.dart switches to the library by itself.
class SetupScreen extends StatefulWidget {
  const SetupScreen({super.key});

  @override
  State<SetupScreen> createState() => _SetupScreenState();
}

class _SetupScreenState extends State<SetupScreen> {
  bool _busy = false;

  Future<void> _scan() async {
    setState(() => _busy = true);
    try {
      final ok = await scanAndApplySetupQr(context);
      Diag.instance.log('first-run QR scan: ${ok ? 'saved' : 'cancelled'}');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: Padding(
            padding: const EdgeInsets.all(32),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.qr_code_scanner,
                    size: 72, color: theme.colorScheme.primary),
                const SizedBox(height: 16),
                Text('FooFlo', style: theme.textTheme.headlineMedium),
                const SizedBox(height: 16),
                Text(
                  'На Маку: FooFlo Desktop → меню FooFlo Desktop → '
                  '«Підключити телефон», і наведи камеру на код',
                  textAlign: TextAlign.center,
                  style: theme.textTheme.bodyLarge,
                ),
                const SizedBox(height: 32),
                FilledButton.icon(
                  onPressed: _busy ? null : _scan,
                  icon: const Icon(Icons.qr_code_scanner),
                  label: const Text('Сканувати QR-код'),
                ),
                const SizedBox(height: 8),
                TextButton(
                  onPressed: _busy
                      ? null
                      : () => Navigator.push(
                          context,
                          MaterialPageRoute(
                              builder: (_) => const ConnectionScreen())),
                  child: const Text('Ввести вручну'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
