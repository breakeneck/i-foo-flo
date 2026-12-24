import 'package:flutter/material.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import '../core/diagnostics.dart';
import '../core/settings.dart';
import '../transport/setup_qr.dart';
import '../transport/ssh_session.dart';

/// Saves a scanned setup QR: FM settings, then the SSH config (host, port,
/// user, library root, key). Connecting starts at once.
/// With [settings] (the app is running) the FM server and token are updated
/// in memory too; before the first start they are only stored.
Future<void> saveFmFromQr(SetupConfig cfg, AppSettings? settings) async {
  if (settings == null) {
    await PrefsSshStore().saveFm(cfg.fmServer, cfg.fmToken);
    return;
  }
  // From the QR: time stamp 0, not "changed by the user now".
  if (cfg.fmServer != null) await settings.applyLocal('fm_server', cfg.fmServer!);
  if (cfg.fmToken != null) await settings.applyLocal('fm_token', cfg.fmToken!);
}

Future<void> applySetupConfig(SetupConfig cfg,
    {SshSession? session, AppSettings? settings}) async {
  final s = session ?? SshSession.instance;
  await saveFmFromQr(cfg, settings);
  await s.configure(s.config.copyWith(
    host: cfg.host,
    port: cfg.port,
    user: cfg.user,
    root: cfg.root,
    privateKey: cfg.key,
  ));
  Diag.instance.log('setup QR applied: host set, root=${cfg.root}');
}

/// Opens the camera, reads the setup QR and applies it. Returns true when
/// the config was saved; shows a snackbar on failure.
Future<bool> scanAndApplySetupQr(BuildContext context,
    {AppSettings? settings}) async {
  final cfg = await Navigator.push<SetupConfig>(
      context, MaterialPageRoute(builder: (_) => const QrScanPage()));
  if (cfg == null) return false;
  try {
    await applySetupConfig(cfg, settings: settings);
    return true;
  } catch (e) {
    Diag.instance.log('setup QR save failed: $e');
    if (context.mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('Не вдалося зберегти: $e')));
    }
    return false;
  }
}

/// Camera page that pops with the parsed [SetupConfig] of the first valid QR.
class QrScanPage extends StatefulWidget {
  const QrScanPage({super.key});

  @override
  State<QrScanPage> createState() => QrScanPageState();
}

class QrScanPageState extends State<QrScanPage> {
  final _controller = MobileScannerController(formats: [BarcodeFormat.qrCode]);
  bool _done = false;
  String? _hint;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _onDetect(BarcodeCapture capture) {
    if (_done) return;
    for (final b in capture.barcodes) {
      final raw = b.rawValue;
      if (raw == null) continue;
      final cfg = parseSetupQr(raw);
      if (cfg != null) {
        _done = true;
        Navigator.pop(context, cfg);
        return;
      }
      if (_hint == null) {
        setState(() => _hint = 'Це не QR налаштувань FooFlo');
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Сканувати QR')),
      body: Stack(children: [
        MobileScanner(
          controller: _controller,
          onDetect: _onDetect,
          errorBuilder: (context, error) => Center(
              child: Padding(
            padding: const EdgeInsets.all(24),
            child: Text('Камера недоступна: ${error.errorCode.name}. '
                'Дозвольте доступ до камери в налаштуваннях Android.'),
          )),
        ),
        if (_hint != null)
          Positioned(
              left: 16,
              right: 16,
              bottom: 24,
              child: Text(_hint!,
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                      color: Colors.white, backgroundColor: Colors.black54))),
      ]),
    );
  }
}
