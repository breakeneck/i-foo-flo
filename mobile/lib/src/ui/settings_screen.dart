import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app.dart';
import '../core/settings.dart';
import '../ha/ha_client.dart';
import '../transport/ssh_session.dart';
import '../update/update_prompt.dart';
import '../update/updater.dart';
import 'connection_screen.dart';
import 'setup_flow.dart';

/// Settings: library, look, Home Assistant, statistics, lyrics, connection.
class SettingsScreen extends StatefulWidget {
  final App app;

  /// Scroll to the Home Assistant section (opened from the output sheet).
  final bool focusHa;
  const SettingsScreen({super.key, required this.app, this.focusHa = false});

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  final _haKey = GlobalKey();
  late final _haUrl = TextEditingController(text: app.settings.haUrl);
  late final _haToken = TextEditingController(text: app.settings.haToken);
  late final _fmServer = TextEditingController(text: app.settings.fmServer);
  late final _fmToken = TextEditingController(text: app.settings.fmToken);
  late final _genius = TextEditingController(text: app.settings.geniusToken);
  final _focus = {for (final k in syncKeys) k: FocusNode()};
  late final _fields = {
    'ha_url': _haUrl,
    'ha_token': _haToken,
    'fm_server': _fmServer,
    'fm_token': _fmToken,
    'genius_token': _genius,
  };

  /// What each field held when it was last filled from the settings: a field
  /// whose text still equals this was not edited by the user.
  late final _base = {for (final e in _fields.entries) e.key: e.value.text};
  StreamSubscription<Set<String>>? _syncSub;
  String? _haResult;
  bool _haOk = false;
  bool _haBusy = false;
  String? _fmResult;
  bool _fmOk = false;
  bool _fmBusy = false;

  /// Set by "Від’єднати": the fields hold the old values and must not be saved back.
  bool _discard = false;

  App get app => widget.app;

  @override
  void initState() {
    super.initState();
    _syncSub = app.settings.syncedKeys.listen(_refresh);
    app.sync?.onOpened();
    if (widget.focusHa) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final c = _haKey.currentContext;
        if (c != null) Scrollable.ensureVisible(c, duration: const Duration(milliseconds: 250));
      });
    }
  }

  @override
  void dispose() {
    _syncSub?.cancel();
    _saveHa();
    _saveFm();
    _saveGenius();
    for (final f in _focus.values) {
      f.dispose();
    }
    for (final c in [_haUrl, _haToken, _fmServer, _fmToken, _genius]) {
      c.dispose();
    }
    super.dispose();
  }

  // ---- saving ----

  /// Values changed by a sync: fill the fields the user is not editing.
  void _refresh(Set<String> keys) {
    if (!mounted) return;
    for (final k in keys) {
      final f = _fields[k]!;
      if (_focus[k]!.hasFocus && f.text != _base[k]) continue; // being typed
      _fill(k);
    }
  }

  void _fill(String k) {
    final v = k == 'fm_server' ? app.settings.fmServer : app.settings.syncValue(k);
    _fields[k]!.text = v;
    _base[k] = v;
  }

  /// The user's edit of field [k], or null when the field was not edited. A
  /// field that was not edited is refreshed instead (a sync may have changed
  /// the value while the field had focus), so it never writes old text back.
  String? _edited(String k) {
    final t = _fields[k]!.text.trim();
    if (t == _base[k]!.trim()) {
      final cur = k == 'fm_server' ? app.settings.fmServer : app.settings.syncValue(k);
      if (cur != t) _fill(k);
      return null;
    }
    _base[k] = _fields[k]!.text;
    return t;
  }

  void _saveHa() {
    if (_discard) return;
    final s = app.settings;
    final url = _edited('ha_url'), token = _edited('ha_token');
    if (url != null) s.haUrl = url;
    if (token != null) s.setHaToken(token);
  }

  void _saveFm() {
    if (_discard) return;
    final s = app.settings;
    final server = _edited('fm_server'), token = _edited('fm_token');
    if (server != null && server.isNotEmpty) s.fmServer = server;
    if (token != null) s.setFmToken(token);
  }

  void _saveGenius() {
    if (_discard) return;
    final t = _edited('genius_token');
    if (t != null) app.settings.setGeniusToken(t);
  }

  Future<void> _checkHa() async {
    _saveHa();
    setState(() {
      _haBusy = true;
      _haResult = null;
    });
    try {
      final n = await app.ha.check(_haUrl.text.trim(), _haToken.text.trim());
      _haOk = true;
      _haResult = n == 0
          ? 'Підключено, але медіаплеєрів немає'
          : 'Підключено. Знайдено колонок: $n';
    } on HaException catch (e) {
      _haOk = false;
      _haResult = e.message;
    } catch (e) {
      _haOk = false;
      _haResult = 'Не вдалося перевірити: $e';
    }
    if (mounted) setState(() => _haBusy = false);
  }

  Future<void> _checkFm() async {
    _saveFm();
    setState(() {
      _fmBusy = true;
      _fmResult = null;
    });
    final r = await app.fm.check();
    _fmOk = r == null;
    _fmResult = r == null ? 'Підключено' : 'Помилка: $r';
    if (mounted) setState(() => _fmBusy = false);
  }

  Future<void> _editRoot() async {
    final ctrl = TextEditingController(text: app.library.root);
    final r = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Корінь музики'),
        content: TextField(controller: ctrl, autocorrect: false),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: const Text('Скасувати')),
          TextButton(
              onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
              child: const Text('Зберегти й сканувати')),
        ],
      ),
    );
    ctrl.dispose();
    if (r == null || r.isEmpty) return;
    final ssh = app.ssh;
    await ssh.configure(ssh.config.copyWith(root: r));
    app.library.rescan();
  }

  Future<void> _scanQr() async {
    final ok = await scanAndApplySetupQr(context, settings: app.settings);
    if (!ok || !mounted) return;
    _fill('fm_server');
    _fill('fm_token');
    app.library.rescan();
    setState(() {});
  }

  Future<void> _disconnect() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Від’єднати пристрій?'),
        content: const Text(
            'З телефона буде видалено ключ, бібліотеку, чергу й усі токени '
            '(Home Assistant, статистика, Genius).\n'
            'Щоб слухати знову, відскануйте QR-код з Мака.'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Скасувати')),
          TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Від’єднати')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    final a = app;
    _discard = true;
    Navigator.of(context).pop();
    await a.disconnect();
  }

  static Future<String> _installedVersion() async {
    final name = await Updater.installedVersionName();
    final code = await Updater.installedVersionCode();
    return 'Версія $name ($code)';
  }

  // ---- build ----

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Налаштування')),
      body: ListenableBuilder(
        listenable: Listenable.merge([app.settings, app.library, app.fm]),
        builder: (context, _) => ListView(
          padding: EdgeInsets.only(bottom: MediaQuery.paddingOf(context).bottom + 16),
          children: [
            _header('Бібліотека'),
            ListTile(
              leading: app.library.scanning
                  ? const SizedBox(
                      width: 24,
                      height: 24,
                      child: CircularProgressIndicator(strokeWidth: 2.5))
                  : const Icon(Icons.refresh),
              title: const Text('Сканувати бібліотеку'),
              subtitle: Text(app.library.status),
              onTap: app.library.scanning ? null : () => app.library.rescan(),
            ),
            ListTile(
              leading: const Icon(Icons.folder_outlined),
              title: const Text('Корінь музики на сервері'),
              subtitle: Text(app.library.root, overflow: TextOverflow.ellipsis),
              onTap: _editRoot,
            ),
            _header('Вигляд'),
            RadioGroup<ThemeMode>(
              groupValue: app.settings.themeMode,
              onChanged: (v) {
                if (v != null) app.settings.themeMode = v;
              },
              child: Column(children: [
                for (final m in const [
                  (ThemeMode.system, 'Як у системі'),
                  (ThemeMode.light, 'Світла'),
                  (ThemeMode.dark, 'Темна'),
                ])
                  RadioListTile<ThemeMode>(
                      dense: true, title: Text(m.$2), value: m.$1),
              ]),
            ),
            SwitchListTile(
              title: const Text('Компактний список'),
              subtitle: const Text('трек і виконавець в один рядок'),
              value: app.settings.compact,
              onChanged: (v) => app.settings.compact = v,
            ),
            SwitchListTile(
              title: const Text('Заголовки груп'),
              subtitle: const Text('назва папки над її треками'),
              value: app.settings.showGroups,
              onChanged: (v) => app.settings.showGroups = v,
            ),
            _header('Home Assistant', key: _haKey),
            _haSection(context),
            _header('Статистика'),
            _fmSection(context),
            _header('Тексти пісень'),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: _SecretField(
                controller: _genius,
                focusNode: _focus['genius_token'],
                label: 'Токен Genius (необов’язково)',
                onCommit: _saveGenius,
              ),
            ),
            _header('Підключення'),
            ValueListenableBuilder<SshState>(
              valueListenable: app.ssh.state,
              builder: (context, s, _) => ListTile(
                leading: const Icon(Icons.vpn_key_outlined),
                title: const Text('SSH-підключення'),
                subtitle: Text(switch (s.phase) {
                  SshPhase.online => 'з’єднано',
                  SshPhase.connecting => 'з’єднуюсь…',
                  SshPhase.reconnecting => s.error ?? 'немає з’єднання',
                }),
                onTap: () => Navigator.push(
                    context,
                    MaterialPageRoute<void>(
                        builder: (_) => ConnectionScreen(settings: app.settings))),
              ),
            ),
            ListTile(
              leading: const Icon(Icons.qr_code_scanner),
              title: const Text('Сканувати QR знову'),
              subtitle: const Text('нові налаштування з Мака'),
              onTap: _scanQr,
            ),
            if (Updater.supported)
              ListTile(
                leading: const Icon(Icons.system_update),
                title: const Text('Перевірити оновлення'),
                subtitle: FutureBuilder<String>(
                  future: _installedVersion(),
                  builder: (_, snap) => Text(snap.data ?? '…'),
                ),
                onTap: () => checkForUpdate(context, manual: true),
              ),
            ListTile(
              leading: const Icon(Icons.link_off),
              title: const Text('Від’єднати пристрій'),
              subtitle: const Text('знадобиться новий QR-код'),
              onTap: _disconnect,
            ),
          ],
        ),
      ),
    );
  }

  Widget _header(String text, {Key? key}) => Padding(
        key: key,
        padding: const EdgeInsets.fromLTRB(16, 20, 16, 4),
        child: Text(text,
            style: Theme.of(context)
                .textTheme
                .titleSmall
                ?.copyWith(color: Theme.of(context).colorScheme.primary)),
      );

  Widget _result(String? text, bool ok) {
    if (text == null) return const SizedBox.shrink();
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Icon(ok ? Icons.check_circle_outline : Icons.error_outline,
            size: 18, color: ok ? Colors.green : cs.error),
        const SizedBox(width: 8),
        Expanded(child: Text(text, style: TextStyle(color: ok ? null : cs.error))),
      ]),
    );
  }

  Widget _haSection(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Text('Через Home Assistant можна грати на будь-якій його колонці, '
            'наприклад Google Home Mini.'),
        const SizedBox(height: 4),
        const Text('Адреса й токени (Home Assistant, статистика, Genius) спільні для Мака й телефона.',
            style: TextStyle(fontSize: 12)),
        const SizedBox(height: 12),
        TextField(
          controller: _haUrl,
          focusNode: _focus['ha_url'],
          keyboardType: TextInputType.url,
          autocorrect: false,
          decoration: const InputDecoration(
            labelText: 'Адреса Home Assistant',
            hintText: 'http://homeassistant.local:8123',
            border: OutlineInputBorder(),
          ),
          onSubmitted: (_) => _saveHa(),
        ),
        const SizedBox(height: 12),
        _SecretField(
          controller: _haToken,
          focusNode: _focus['ha_token'],
          label: 'Довготривалий токен',
          onCommit: _saveHa,
        ),
        const SizedBox(height: 8),
        Row(children: [
          FilledButton.tonal(
            onPressed: _haBusy ? null : _checkHa,
            child: _haBusy
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2))
                : const Text('Перевірити'),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: ValueListenableBuilder<HaStatus>(
              valueListenable: app.ha.status,
              builder: (_, s, _) => Text(
                switch (s.phase) {
                  HaPhase.off => 'вимкнено',
                  HaPhase.connecting => 'з’єднуюсь…',
                  HaPhase.online => 'з’єднано',
                  HaPhase.authFailed => 'токен не прийнято',
                  HaPhase.unreachable => 'недоступний',
                },
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
          ),
        ]),
        _result(_haResult, _haOk),
        ExpansionTile(
          tilePadding: EdgeInsets.zero,
          title: const Text('Як створити токен'),
          childrenPadding: const EdgeInsets.only(bottom: 8),
          expandedCrossAxisAlignment: CrossAxisAlignment.start,
          children: const [
            Text('1. Відкрийте Home Assistant у браузері.\n'
                '2. Унизу зліва натисніть на своє ім’я (профіль).\n'
                '3. Вкладка «Безпека».\n'
                '4. Внизу «Довготривалі токени доступу» → «Створити токен».\n'
                '5. Дайте назву, наприклад FooFlo, скопіюйте токен (його покажуть один раз) '
                'і вставте сюди.\n\n'
                'Безпечніше створити для FooFlo окремого користувача Home Assistant без прав '
                'адміністратора й токен зробити від його імені.'),
          ],
        ),
      ]),
    );
  }

  Widget _fmSection(BuildContext context) {
    final fm = app.fm;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Статистика прослуховувань'),
          subtitle: const Text('скроблінг, лайки, лічильники'),
          value: app.settings.fmEnabled,
          onChanged: (v) => app.settings.fmEnabled = v,
        ),
        TextField(
          controller: _fmServer,
          focusNode: _focus['fm_server'],
          keyboardType: TextInputType.url,
          autocorrect: false,
          decoration: const InputDecoration(
              labelText: 'Сервер', border: OutlineInputBorder()),
          onSubmitted: (_) => _saveFm(),
        ),
        const SizedBox(height: 12),
        _SecretField(
            controller: _fmToken,
            focusNode: _focus['fm_token'],
            label: 'Токен',
            onCommit: _saveFm),
        const SizedBox(height: 8),
        Row(children: [
          FilledButton.tonal(
            onPressed: _fmBusy ? null : _checkFm,
            child: _fmBusy
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2))
                : const Text('Перевірити'),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              fm.pendingCount == 0
                  ? 'Нічого не чекає відправки'
                  : 'Чекає відправки: ${fm.pendingCount}',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ),
        ]),
        _result(_fmResult, _fmOk),
      ]),
    );
  }
}

/// Obscured field with a show button and a paste button. [onCommit] runs on
/// submit and when the field loses focus.
class _SecretField extends StatefulWidget {
  final TextEditingController controller;
  final String label;
  final VoidCallback onCommit;
  final FocusNode? focusNode;
  const _SecretField(
      {required this.controller,
      required this.label,
      required this.onCommit,
      this.focusNode});

  @override
  State<_SecretField> createState() => _SecretFieldState();
}

class _SecretFieldState extends State<_SecretField> {
  bool _hidden = true;

  Future<void> _paste() async {
    final d = await Clipboard.getData(Clipboard.kTextPlain);
    final t = d?.text?.trim();
    if (t == null || t.isEmpty) return;
    widget.controller.text = t;
    widget.onCommit();
  }

  @override
  Widget build(BuildContext context) => Focus(
        onFocusChange: (f) {
          if (!f) widget.onCommit();
        },
        child: TextField(
          controller: widget.controller,
          focusNode: widget.focusNode,
          obscureText: _hidden,
          autocorrect: false,
          enableSuggestions: false,
          onSubmitted: (_) => widget.onCommit(),
          decoration: InputDecoration(
            labelText: widget.label,
            border: const OutlineInputBorder(),
            suffixIcon: Row(mainAxisSize: MainAxisSize.min, children: [
              IconButton(
                icon: Icon(_hidden ? Icons.visibility : Icons.visibility_off),
                tooltip: _hidden ? 'Показати' : 'Сховати',
                onPressed: () => setState(() => _hidden = !_hidden),
              ),
              IconButton(
                icon: const Icon(Icons.content_paste),
                tooltip: 'Вставити',
                onPressed: _paste,
              ),
            ]),
          ),
        ),
      );
}
