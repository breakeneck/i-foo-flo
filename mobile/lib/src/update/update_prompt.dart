import 'dart:io';

import 'package:flutter/material.dart';

import 'updater.dart';

/// Checks for a newer side-loaded build and offers to install it.
/// With [manual] false (app start) it stays silent when up to date or offline.
Future<void> checkForUpdate(BuildContext context, {bool manual = false}) async {
  if (!Updater.supported) return;
  final messenger = ScaffoldMessenger.of(context);
  final updater = Updater();
  UpdateInfo? info;
  try {
    info = await updater.check();
  } catch (e) {
    if (manual) {
      messenger.showSnackBar(SnackBar(content: Text('Не вдалося перевірити оновлення: $e')));
    }
    return;
  }
  if (info == null) {
    if (manual) {
      messenger.showSnackBar(const SnackBar(content: Text('Встановлена остання версія')));
    }
    return;
  }
  if (!context.mounted) return;
  await showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _UpdateDialog(updater: updater, info: info!),
  );
}

String formatSize(int bytes) => '${(bytes / (1024 * 1024)).toStringAsFixed(1)} МБ';

class _UpdateDialog extends StatefulWidget {
  const _UpdateDialog({required this.updater, required this.info});

  final Updater updater;
  final UpdateInfo info;

  @override
  State<_UpdateDialog> createState() => _UpdateDialogState();
}

class _UpdateDialogState extends State<_UpdateDialog> with WidgetsBindingObserver {
  bool _busy = false;
  double? _progress;
  String? _message;
  File? _apk; // downloaded and verified, waiting for the install permission
  bool _awaitingPermission = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  /// The user came back from the system settings page: continue.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && _awaitingPermission && !_busy) {
      _awaitingPermission = false;
      _run();
    }
  }

  Future<void> _run() async {
    setState(() {
      _busy = true;
      _progress = null;
      _message = null;
    });
    try {
      final apk = _apk ??= await widget.updater.download(widget.info,
          onProgress: (p) => mounted ? setState(() => _progress = p) : null);
      final result = await widget.updater.install(apk);
      if (!mounted) return;
      if (result == InstallResult.needsPermission) {
        _awaitingPermission = true;
        setState(() {
          _busy = false;
          _message = 'Дозвольте FooFlo встановлювати застосунки в налаштуваннях, '
              'що відкрилися, і поверніться назад — оновлення продовжиться.';
        });
      } else {
        Navigator.of(context).pop();
      }
    } catch (e) {
      _apk = null;
      if (!mounted) return;
      setState(() {
        _busy = false;
        _message = 'Помилка оновлення: $e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final info = widget.info;
    return AlertDialog(
      title: const Text('Доступне оновлення'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Версія ${info.versionName} (${info.versionCode}), ${formatSize(info.size)}'),
          if (info.notes.isNotEmpty) ...[
            const SizedBox(height: 12),
            Flexible(child: SingleChildScrollView(child: Text(info.notes))),
          ],
          if (_busy) ...[
            const SizedBox(height: 16),
            const Text('Завантаження…'),
            const SizedBox(height: 8),
            LinearProgressIndicator(value: _progress),
          ],
          if (_message != null) ...[
            const SizedBox(height: 12),
            Text(_message!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
          ],
        ],
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.of(context).pop(),
          child: const Text('Пізніше'),
        ),
        FilledButton(
          onPressed: _busy ? null : _run,
          child: const Text('Оновити'),
        ),
      ],
    );
  }
}
