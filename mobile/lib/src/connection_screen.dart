import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import 'diagnostics.dart';
import 'transport/setup_qr.dart';
import 'transport/ssh_keys.dart';
import 'transport/ssh_session.dart';

/// "Підключення": SSH setup. Scan the setup QR from the desktop app, or fill
/// the fields by hand and add the shown public key to `authorized_keys`.
class ConnectionScreen extends StatefulWidget {
  const ConnectionScreen({super.key});

  @override
  State<ConnectionScreen> createState() => _ConnectionScreenState();
}

class _ConnectionScreenState extends State<ConnectionScreen> {
  final _session = SshSession.instance;
  final _host = TextEditingController();
  final _port = TextEditingController(text: '$defaultSshPort');
  final _user = TextEditingController(text: defaultSshUser);
  final _root = TextEditingController(text: defaultSshRoot);
  String _key = '';
  String? _publicLine;
  bool _busy = false;
  String? _result;
  bool _resultOk = false;

  @override
  void initState() {
    super.initState();
    _fill(_session.config);
  }

  @override
  void dispose() {
    _host.dispose();
    _port.dispose();
    _user.dispose();
    _root.dispose();
    super.dispose();
  }

  void _fill(SshConfig c) {
    _host.text = c.host;
    _port.text = '${c.port}';
    _user.text = c.user;
    _root.text = c.root;
    _key = c.privateKey;
    _publicLine = _key.isEmpty ? null : publicLineFromPem(_key);
  }

  SshConfig _current() => _session.config.copyWith(
        host: _host.text.trim(),
        port: int.tryParse(_port.text.trim()) ?? defaultSshPort,
        user: _user.text.trim().isEmpty ? defaultSshUser : _user.text.trim(),
        root: _root.text.trim().isEmpty ? defaultSshRoot : _root.text.trim(),
        privateKey: _key,
      );

  Future<void> _scan() async {
    final cfg = await Navigator.push<SetupConfig>(
        context, MaterialPageRoute(builder: (_) => const _QrScanPage()));
    if (cfg == null || !mounted) return;
    setState(() {
      _host.text = cfg.host;
      _port.text = '${cfg.port}';
      _user.text = cfg.user;
      _root.text = cfg.root;
      _key = cfg.key;
      _publicLine = publicLineFromPem(cfg.key);
      _result = null;
    });
    try {
      await PrefsSshStore().saveFm(cfg.fmServer, cfg.fmToken);
      await _session.configure(_current());
      if (mounted) {
        setState(() {
          _result = 'QR прочитано, налаштування збережено. Натисніть «Перевірити».';
          _resultOk = true;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _result = 'Не вдалося зберегти: $e';
          _resultOk = false;
        });
      }
    }
  }

  Future<void> _generate() async {
    if (_key.isNotEmpty) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Згенерувати новий ключ?'),
          content: const Text(
              'Поточний ключ буде замінено. Новий публічний ключ треба знову '
              'додати в authorized_keys на сервері.'),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('Скасувати')),
            TextButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('Замінити')),
          ],
        ),
      );
      if (ok != true) return;
    }
    final dev = (await deviceName()).trim().replaceAll(RegExp(r'\s+'), '-');
    final k = generateEd25519Key('foofloo@$dev');
    setState(() {
      _key = k.privatePem;
      _publicLine = k.publicLine;
    });
    await _session.configure(_current()); // persist at once, never lose a key
  }

  Future<void> _copy() async {
    final t = _publicLine;
    if (t == null) return;
    await Clipboard.setData(ClipboardData(text: t));
    if (mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('Скопійовано')));
    }
  }

  Future<void> _verify() async {
    final cfg = _current();
    if (cfg.host.isEmpty) {
      setState(() {
        _result = 'Вкажіть хост';
        _resultOk = false;
      });
      return;
    }
    if (cfg.privateKey.isEmpty) {
      setState(() {
        _result = 'Спершу згенеруйте ключ або скануйте QR';
        _resultOk = false;
      });
      return;
    }
    setState(() {
      _busy = true;
      _result = null;
    });
    try {
      final firstUse = _session.config.pinnedFingerprint == null;
      await _session.configure(cfg);
      await _session.exec('true', timeout: const Duration(seconds: 15));
      final fp = _session.config.pinnedFingerprint;
      setState(() {
        _resultOk = true;
        _result = firstUse && fp != null
            ? 'Підключено. Перше з\'єднання: відбиток сервера збережено.\n$fp'
            : 'Підключено, `true` виконано.';
      });
    } catch (e) {
      setState(() {
        _resultOk = false;
        _result = describeSshError(e);
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _forgetHostKey() async {
    await _session.forgetHostKey();
    if (mounted) setState(() => _result = 'Ключ сервера забуто');
  }

  String _stateText(SshState s) {
    switch (s.phase) {
      case SshPhase.connecting:
        return 'підключення…';
      case SshPhase.online:
        return 'онлайн';
      case SshPhase.reconnecting:
        return 'перепідключення (спроба ${s.attempt})';
    }
  }

  @override
  Widget build(BuildContext context) {
    final pinned = _session.config.pinnedFingerprint;
    return Scaffold(
      appBar: AppBar(title: const Text('Підключення')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          FilledButton.icon(
            onPressed: _busy ? null : _scan,
            icon: const Icon(Icons.qr_code_scanner),
            label: const Text('Сканувати QR'),
          ),
          const SizedBox(height: 16),
          TextField(
            controller: _host,
            autocorrect: false,
            keyboardType: TextInputType.url,
            decoration: const InputDecoration(
                labelText: 'Хост', border: OutlineInputBorder()),
          ),
          const SizedBox(height: 8),
          Row(children: [
            SizedBox(
              width: 110,
              child: TextField(
                controller: _port,
                keyboardType: TextInputType.number,
                inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                decoration: const InputDecoration(
                    labelText: 'Порт', border: OutlineInputBorder()),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: TextField(
                controller: _user,
                autocorrect: false,
                decoration: const InputDecoration(
                    labelText: 'Користувач', border: OutlineInputBorder()),
              ),
            ),
          ]),
          const SizedBox(height: 8),
          TextField(
            controller: _root,
            autocorrect: false,
            decoration: const InputDecoration(
                labelText: 'Корінь бібліотеки', border: OutlineInputBorder()),
          ),
          const SizedBox(height: 16),
          Text('Публічний ключ', style: Theme.of(context).textTheme.titleSmall),
          const SizedBox(height: 4),
          if (_publicLine != null)
            Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Expanded(child: SelectableText(_publicLine!)),
              IconButton(
                  tooltip: 'Копіювати',
                  icon: const Icon(Icons.copy),
                  onPressed: _copy),
            ])
          else
            const Text('Ключа ще немає: згенеруйте або скануйте QR.'),
          if (_publicLine != null)
            const Padding(
              padding: EdgeInsets.only(top: 4),
              child: Text(
                  'Додайте цей рядок у ~/.ssh/authorized_keys на сервері.',
                  style: TextStyle(fontSize: 12)),
            ),
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
                onPressed: _busy ? null : _generate,
                icon: const Icon(Icons.vpn_key_outlined),
                label: Text(_key.isEmpty
                    ? 'Згенерувати ключ'
                    : 'Згенерувати новий ключ')),
          ),
          const SizedBox(height: 8),
          FilledButton.tonal(
            onPressed: _busy ? null : _verify,
            child: _busy
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2))
                : const Text('Перевірити'),
          ),
          if (_result != null)
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child: Text(_result!,
                  style: TextStyle(
                      color: _resultOk ? Colors.green : Colors.redAccent)),
            ),
          const Divider(height: 32),
          ValueListenableBuilder<SshState>(
            valueListenable: _session.state,
            builder: (context, s, _) => ListTile(
              contentPadding: EdgeInsets.zero,
              leading: Icon(Icons.circle, size: 14, color: sshStateColor(s)),
              title: Text('Стан: ${_stateText(s)}'),
              subtitle: s.error == null ? null : Text(s.error!),
            ),
          ),
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.fingerprint),
            title: const Text('Ключ сервера'),
            subtitle: Text(pinned ?? 'ще не збережено (запам\'ятається при першому підключенні)'),
            trailing: pinned == null
                ? null
                : TextButton(
                    onPressed: _forgetHostKey,
                    child: const Text('Забути ключ сервера')),
          ),
        ],
      ),
    );
  }
}

/// Status dot colour shared by the screen and the library header.
Color sshStateColor(SshState s) {
  switch (s.phase) {
    case SshPhase.online:
      return Colors.green;
    case SshPhase.connecting:
      return Colors.amber;
    case SshPhase.reconnecting:
      return Colors.redAccent;
  }
}

class _QrScanPage extends StatefulWidget {
  const _QrScanPage();

  @override
  State<_QrScanPage> createState() => _QrScanPageState();
}

class _QrScanPageState extends State<_QrScanPage> {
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
