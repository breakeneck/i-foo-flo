import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:webview_flutter/webview_flutter.dart';

/// Opens an FM server page (artist, album, track) full screen. Null = the FM
/// server is not set up.
Future<void> openInfoPage(BuildContext context, Uri? uri) async {
  if (uri == null) {
    ScaffoldMessenger.maybeOf(context)
        ?.showSnackBar(const SnackBar(content: Text('Сторінка недоступна: сервер статистики не налаштований')));
    return;
  }
  await Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => _InfoPage(uri)));
}

class _InfoPage extends StatefulWidget {
  final Uri uri;
  const _InfoPage(this.uri);

  @override
  State<_InfoPage> createState() => _InfoPageState();
}

class _InfoPageState extends State<_InfoPage> {
  late final WebViewController _web;
  int _progress = 0;

  @override
  void initState() {
    super.initState();
    _web = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setNavigationDelegate(NavigationDelegate(
        onProgress: (p) {
          if (mounted) setState(() => _progress = p);
        },
        onNavigationRequest: (r) {
          final u = Uri.tryParse(r.url);
          if (u == null || u.host == widget.uri.host || !u.scheme.startsWith('http')) {
            return NavigationDecision.navigate;
          }
          // other sites go to the browser, the page stays where it is
          launchUrl(u, mode: LaunchMode.externalApplication);
          return NavigationDecision.prevent;
        },
      ))
      ..loadRequest(widget.uri);
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop) return;
        final nav = Navigator.of(context);
        if (await _web.canGoBack()) {
          await _web.goBack();
        } else {
          nav.pop();
        }
      },
      child: Scaffold(
        appBar: AppBar(
          leading: IconButton(
            icon: const Icon(Icons.close),
            tooltip: 'Закрити',
            onPressed: () => Navigator.of(context).pop(),
          ),
          title: const Text('Інформація'),
          bottom: _progress < 100
              ? PreferredSize(
                  preferredSize: const Size.fromHeight(2),
                  child: LinearProgressIndicator(value: _progress / 100, minHeight: 2))
              : null,
        ),
        body: WebViewWidget(controller: _web),
      ),
    );
  }
}
