import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../../source/http_client.dart';
import '../../source/legado_native_engine.dart';
import '../../source/models.dart';

/// Parsed item from a Legado `loginUi` JSON array.
class LoginUiItem {
  const LoginUiItem({required this.name, required this.type, this.action});

  final String name;
  final String type;
  final String? action;
}

/// Parses Legado `loginUi` JSON array (`[{name, type, action}, ...]`).
List<LoginUiItem> parseLoginUiItems(String? raw) {
  final text = raw?.trim() ?? '';
  if (text.isEmpty || !text.startsWith('[')) return const [];
  try {
    final decoded = jsonDecode(text);
    if (decoded is! List) return const [];
    final out = <LoginUiItem>[];
    for (final entry in decoded) {
      if (entry is! Map) continue;
      final name = entry['name']?.toString().trim() ?? '';
      if (name.isEmpty) continue;
      final type = (entry['type']?.toString().trim().toLowerCase() ?? 'text');
      final action = entry['action']?.toString().trim();
      out.add(
        LoginUiItem(
          name: name,
          type: type.isEmpty ? 'text' : type,
          action: (action == null || action.isEmpty) ? null : action,
        ),
      );
    }
    return out;
  } catch (_) {
    return const [];
  }
}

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
  late final List<LoginUiItem> _loginUiItems;
  final Map<String, TextEditingController> _formControllers = {};
  bool _showFormTab = false;
  bool _runningAction = false;
  bool _loading = true;
  int _progress = 0;

  SourceHttpClient get _client => widget.httpClient ?? SourceHttpClient();

  @override
  void initState() {
    super.initState();
    _loginUiItems = parseLoginUiItems(widget.source.loginUi);
    for (final item in _loginUiItems) {
      if (item.type == 'text' || item.type == 'password') {
        _formControllers[item.name] = TextEditingController();
      }
    }
    final rawLogin = widget.source.loginUrl?.trim() ?? '';
    final looksLikeScript =
        rawLogin.isEmpty ||
        rawLogin.startsWith('@js:') ||
        rawLogin.startsWith('<js>') ||
        RegExp(r'[\r\n{};]|function\s|java\.').hasMatch(rawLogin);
    _showFormTab = _loginUiItems.isNotEmpty && looksLikeScript;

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

  @override
  void dispose() {
    for (final ctrl in _formControllers.values) {
      ctrl.dispose();
    }
    super.dispose();
  }

  String _mergeCookies(String a, String b) {
    final map = <String, String>{};
    for (final raw in [a, b]) {
      for (final part in raw.split(';')) {
        final eq = part.indexOf('=');
        if (eq <= 0) continue;
        final k = part.substring(0, eq).trim();
        final v = part.substring(eq + 1).trim();
        if (k.isNotEmpty) map[k] = v;
      }
    }
    return map.entries.map((e) => '${e.key}=${e.value}').join('; ');
  }

  Future<void> _syncCookies({bool silent = false}) async {
    try {
      final raw = await _controller.runJavaScriptReturningResult(
        'document.cookie',
      );
      final jsCookie = _unwrapJsString(raw).trim();
      final targets = <String>{
        if (_currentUrl.trim().isNotEmpty) _currentUrl.trim(),
        widget.source.bookSourceUrl.trim(),
      };
      var totalCount = 0;
      for (final target in targets) {
        String? nativeCookie;
        if (LegadoNativeEngine.isAvailable) {
          nativeCookie = await LegadoNativeEngine.pullNativeWebViewCookie(
            target,
          );
        }
        final merged = _mergeCookies(nativeCookie ?? '', jsCookie);
        if (merged.isEmpty) continue;
        await _client.saveCookieHeader(target, merged);
        _client.setCookie(target, merged);
        if (LegadoNativeEngine.isAvailable) {
          await LegadoNativeEngine.syncCookieToNative(target, merged);
        }
        final c = merged.split(';').where((e) => e.trim().contains('=')).length;
        if (c > totalCount) totalCount = c;
      }
      if (totalCount == 0) {
        if (!silent && mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('未读取到 Cookie（如为接口登录源，请切到「账号表单」或使用「手动填入 Cookie」）'),
            ),
          );
        }
        return;
      }
      if (!silent && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('已同步 $totalCount 条 Cookie 至书源与原生引擎')),
        );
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
    if (LegadoNativeEngine.isAvailable) {
      if (saved.isEmpty) {
        await LegadoNativeEngine.removeNativeCookie(
          widget.source.bookSourceUrl,
        );
      } else {
        await LegadoNativeEngine.syncCookieToNative(
          widget.source.bookSourceUrl,
          saved,
        );
      }
    }
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(saved.isEmpty ? '已清空该书源 Cookie' : '已保存手动 Cookie')),
    );
  }

  Future<void> _clearCookies() async {
    await WebViewCookieManager().clearCookies();
    await _client.clearCookies(widget.source.bookSourceUrl);
    if (LegadoNativeEngine.isAvailable) {
      await LegadoNativeEngine.removeNativeCookie(widget.source.bookSourceUrl);
    }
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('已清空此书源的登录 Cookie')));
  }

  Future<void> _runLoginUiAction(LoginUiItem item) async {
    final action = item.action ?? '';
    if (action.isEmpty) return;
    if (!LegadoNativeEngine.isAvailable) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('当前平台不支持运行原生 Rhino 登录脚本')));
      return;
    }
    setState(() => _runningAction = true);
    try {
      final info = <String, String>{
        for (final entry in _formControllers.entries)
          entry.key: entry.value.text.trim(),
      };
      final res = await LegadoNativeEngine.runLoginAction(
        widget.source,
        actionJs: action,
        loginInfo: info,
      );
      final cookie = res?['cookie']?.toString().trim() ?? '';
      if (cookie.isNotEmpty) {
        await _client.saveCookieHeader(widget.source.bookSourceUrl, cookie);
        _client.setCookie(widget.source.bookSourceUrl, cookie);
      }
      final logs = (res?['logs'] as List?)?.join('\n') ?? '';
      final ok = res?['ok'] == true;
      final detail = res?['result']?.toString().trim() ?? '';
      if (!mounted) return;
      final msg = ok
          ? (detail.isNotEmpty
                ? '执行成功：$detail'
                : (logs.isNotEmpty ? logs : '已执行「${item.name}」'))
          : (logs.isNotEmpty ? '执行失败：$logs' : '执行失败');
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('执行失败：$e')));
      }
    } finally {
      if (mounted) setState(() => _runningAction = false);
    }
  }

  Widget _buildLoginUiForm(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        for (final item in _loginUiItems) ...[
          if (item.type == 'text' || item.type == 'password')
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: TextField(
                controller: _formControllers[item.name],
                obscureText: item.type == 'password',
                decoration: InputDecoration(
                  labelText: item.name,
                  border: const OutlineInputBorder(),
                ),
              ),
            )
          else if (item.type == 'button')
            Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: FilledButton.tonal(
                onPressed: _runningAction
                    ? null
                    : () => unawaited(_runLoginUiAction(item)),
                child: Text(item.name),
              ),
            )
          else
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text(
                item.name,
                style: TextStyle(fontSize: 13, color: scheme.onSurfaceVariant),
              ),
            ),
        ],
      ],
    );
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
        bottom: _loginUiItems.isNotEmpty
            ? PreferredSize(
                preferredSize: const Size.fromHeight(44),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                  child: SegmentedButton<bool>(
                    segments: const [
                      ButtonSegment(value: true, label: Text('账号表单')),
                      ButtonSegment(value: false, label: Text('网页登录')),
                    ],
                    selected: {_showFormTab},
                    onSelectionChanged: (s) =>
                        setState(() => _showFormTab = s.first),
                  ),
                ),
              )
            : (_loading
                  ? PreferredSize(
                      preferredSize: const Size.fromHeight(2),
                      child: LinearProgressIndicator(
                        value: _progress > 0 && _progress < 100
                            ? _progress / 100
                            : null,
                        minHeight: 2,
                      ),
                    )
                  : null),
      ),
      body: _showFormTab
          ? _buildLoginUiForm(context)
          : WebViewWidget(controller: _controller),
    );
  }
}
