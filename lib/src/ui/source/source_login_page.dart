import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../../source/http_client.dart';
import '../../source/models.dart';

/// Resolves the initial login page URL for [source].
///
/// Extracts explicit browser login targets from Legado JS `loginUrl` scripts
/// (e.g. `java.startBrowserAwait("https://...", ...)`) or falls back to
/// [BookSource.bookSourceUrl] when [BookSource.loginUrl] is empty, invalid, or
/// a script without an explicit URL.
String resolveSourceLoginUrl(BookSource source) {
  final rawLogin = source.loginUrl?.trim() ?? '';
  final base = source.bookSourceUrl.trim();
  if (rawLogin.isEmpty) {
    return base;
  }
  final looksLikeScript =
      rawLogin.startsWith('@js:') ||
      rawLogin.startsWith('<js>') ||
      rawLogin.startsWith('//') ||
      rawLogin.startsWith('/*') ||
      RegExp(r'[\r\n{};]|function\s|java\.').hasMatch(rawLogin);
  if (looksLikeScript) {
    final browserMatch = RegExp(
      r'''startBrowser(?:Await)?\(\s*['"](https?://[^'"]+)['"]''',
    ).firstMatch(rawLogin);
    if (browserMatch != null) {
      return browserMatch.group(1)!;
    }
    return base;
  }
  if (RegExp(r'\s').hasMatch(rawLogin)) {
    return base;
  }
  final parsed = Uri.tryParse(rawLogin);
  if (parsed != null && parsed.hasScheme && parsed.host.isNotEmpty) {
    return parsed.toString();
  }
  final baseUri = Uri.tryParse(base);
  if (baseUri != null) {
    return baseUri.resolve(rawLogin).toString();
  }
  return rawLogin;
}

/// 书源内置登录页：通过内嵌浏览器完成登录并将 Cookie 同步到 [SourceHttpClient]。
class SourceLoginPage extends StatefulWidget {
  const SourceLoginPage({super.key, required this.source, this.httpClient});

  final BookSource source;
  final SourceHttpClient? httpClient;

  @override
  State<SourceLoginPage> createState() => _SourceLoginPageState();
}

class _SourceLoginPageState extends State<SourceLoginPage> {
  late final WebViewController _controller;
  late String _currentUrl;
  bool _loading = true;
  int _progress = 0;

  SourceHttpClient get _client => widget.httpClient ?? SourceHttpClient();

  @override
  void initState() {
    super.initState();
    _currentUrl = resolveSourceLoginUrl(widget.source);
    final initialUri = Uri.tryParse(_currentUrl) ?? Uri.parse('about:blank');

    _controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setNavigationDelegate(
        NavigationDelegate(
          onPageStarted: (url) {
            if (!mounted) return;
            setState(() {
              _currentUrl = url;
              _loading = true;
            });
          },
          onProgress: (p) {
            if (!mounted) return;
            setState(() => _progress = p);
          },
          onPageFinished: (url) {
            if (!mounted) return;
            setState(() {
              _currentUrl = url;
              _loading = false;
            });
            unawaited(_syncCookies(silent: true));
          },
        ),
      )
      ..loadRequest(initialUri);
  }

  static String _unwrapJsString(Object? raw) {
    if (raw == null) return '';
    final text = raw.toString().trim();
    if (text.isEmpty || text == 'null' || text == 'undefined') return '';
    if (text.startsWith('"') && text.endsWith('"')) {
      try {
        final decoded = jsonDecode(text);
        if (decoded is String) return decoded;
      } catch (_) {}
    }
    return text;
  }

  Future<void> _syncCookies({bool silent = false}) async {
    try {
      final raw = await _controller.runJavaScriptReturningResult(
        'document.cookie',
      );
      final cookie = _unwrapJsString(raw).trim();
      if (cookie.isEmpty) {
        if (!silent && mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text(
                '未读取到 JS 可见 Cookie（若为 HttpOnly 登录态，请使用「手动 Cookie」填入）',
              ),
            ),
          );
        }
        return;
      }
      final targets = <String>{
        if (_currentUrl.trim().isNotEmpty) _currentUrl.trim(),
        widget.source.bookSourceUrl.trim(),
      };
      for (final target in targets) {
        await _client.saveCookieHeader(target, cookie);
        _client.setCookie(target, cookie);
      }
      if (!silent && mounted) {
        final count = cookie
            .split(';')
            .where((e) => e.trim().contains('='))
            .length;
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('已同步 $count 条 Cookie 至书源请求池')));
      }
    } catch (e) {
      if (!silent && mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('Cookie 同步失败：$e')));
      }
    }
  }

  Future<void> _editManualCookie() async {
    final existing = await _client.loadCookieHeader(
      widget.source.bookSourceUrl,
    );
    if (!mounted) return;
    final ctrl = TextEditingController(text: existing);
    final saved = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('手动填入 Cookie'),
        content: TextField(
          controller: ctrl,
          maxLines: 4,
          decoration: const InputDecoration(
            hintText: 'k1=v1; k2=v2（可从浏览器开发者工具复制）',
            border: OutlineInputBorder(),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    ctrl.dispose();
    if (saved == null) return;
    await _client.saveCookieHeader(widget.source.bookSourceUrl, saved);
    _client.setCookie(widget.source.bookSourceUrl, saved);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(saved.isEmpty ? '已清空该书源 Cookie' : '已保存手动 Cookie')),
    );
  }

  Future<void> _clearCookies() async {
    await WebViewCookieManager().clearCookies();
    await _client.clearCookies(widget.source.bookSourceUrl);
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('已清空此书源的登录 Cookie')));
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '登录 · ${widget.source.bookSourceName}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
            ),
            Text(
              _currentUrl,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant),
            ),
          ],
        ),
        actions: [
          IconButton(
            tooltip: '后退',
            icon: const Icon(Icons.arrow_back_ios_new_rounded, size: 18),
            onPressed: () async {
              if (await _controller.canGoBack()) {
                await _controller.goBack();
              }
            },
          ),
          IconButton(
            tooltip: '刷新',
            icon: const Icon(Icons.refresh_rounded),
            onPressed: () => _controller.reload(),
          ),
          PopupMenuButton<String>(
            onSelected: (v) {
              if (v == 'manual') {
                unawaited(_editManualCookie());
              } else if (v == 'clear') {
                unawaited(_clearCookies());
              }
            },
            itemBuilder: (_) => const [
              PopupMenuItem(value: 'manual', child: Text('手动填入 Cookie')),
              PopupMenuItem(value: 'clear', child: Text('清空登录 Cookie')),
            ],
          ),
          TextButton(
            onPressed: () => unawaited(_syncCookies()),
            child: const Text('同步 Cookie'),
          ),
        ],
        bottom: _loading
            ? PreferredSize(
                preferredSize: const Size.fromHeight(2),
                child: LinearProgressIndicator(
                  value: _progress > 0 && _progress < 100
                      ? _progress / 100
                      : null,
                  minHeight: 2,
                ),
              )
            : null,
      ),
      body: WebViewWidget(controller: _controller),
    );
  }
}
