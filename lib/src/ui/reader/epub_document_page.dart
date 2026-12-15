import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../../data/epub_document.dart';
import '../../data/models.dart';
import '../../data/book_store.dart';
import '../../data/prefs.dart';
import '../../features/reader/reader_chrome.dart';
import 'reader_page.dart';

/// Builds the local loopback HTTP URI for an EPUB archive [href], splitting
/// any `#fragment` anchor out of the path so it is not percent-encoded as `%23`.
Uri buildEpubLocalUri({
  required int port,
  required String token,
  required String href,
}) {
  final hashIdx = href.indexOf('#');
  final rawPath = (hashIdx >= 0 ? href.substring(0, hashIdx) : href)
      .split('?')
      .first
      .replaceAll('\\', '/');
  final rawFragment = hashIdx >= 0 ? href.substring(hashIdx + 1) : '';
  final segments = <String>[
    token,
    ...rawPath.split('/').where((s) => s.isNotEmpty).map((seg) {
      try {
        return Uri.decodeComponent(seg);
      } catch (_) {
        return seg;
      }
    }),
  ];
  String? fragment;
  if (rawFragment.isNotEmpty) {
    try {
      fragment = Uri.decodeComponent(rawFragment);
    } catch (_) {
      fragment = rawFragment;
    }
  }
  return Uri(
    scheme: 'http',
    host: '127.0.0.1',
    port: port,
    pathSegments: segments,
    fragment: fragment,
  );
}

String _decodeFragment(String raw) {
  if (raw.isEmpty) return '';
  try {
    return Uri.decodeComponent(raw);
  } catch (_) {
    return raw;
  }
}

/// Optional original layout, with script execution disabled and no external resources.
class EpubDocumentPage extends StatefulWidget {
  const EpubDocumentPage({
    super.key,
    required this.book,
    required this.store,
    required this.prefs,
    required this.chapter,
  });
  final Book book;
  final BookStore store;
  final AppPrefs prefs;
  final int chapter;
  @override
  State<EpubDocumentPage> createState() => _EpubDocumentPageState();
}

class _EpubDocumentPageState extends State<EpubDocumentPage> {
  WebViewController? _controller;
  HttpServer? _server;
  Map<String, Uint8List> _resources = {};
  late int _chapter = widget.chapter;
  late final String _token = List.generate(
    24,
    (_) => Random.secure().nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
  String? _error;
  bool _noteOpen = false;
  bool _forceThemeColors = true;
  String? _pendingChapterPath;
  String? _pendingChapterFragment;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Uri _url(String path) =>
      buildEpubLocalUri(port: _server!.port, token: _token, href: path);

  Uint8List? _lookupResource(String path) {
    final clean = path.split('#').first;
    final direct = _resources[clean];
    if (direct != null) return direct;
    final decoded = Uri.decodeFull(clean);
    final decodedHit = _resources[decoded];
    if (decodedHit != null) return decodedHit;
    final lower = decoded.toLowerCase();
    for (final entry in _resources.entries) {
      if (entry.key.toLowerCase() == lower) return entry.value;
    }
    return null;
  }

  String _normalizeHrefPath(String href) =>
      _decodeFragment(href.split('#').first.split('?').first)
          .replaceAll('\\', '/');

  String _hrefFragment(String href) {
    final hashIdx = href.indexOf('#');
    if (hashIdx < 0) return '';
    return _decodeFragment(href.substring(hashIdx + 1));
  }

  bool _isChapterAnchor(String path, String decodedFragment) {
    if (decodedFragment.isEmpty) return false;
    final lowerPath = _normalizeHrefPath(path).toLowerCase();
    for (final c in widget.book.chapters) {
      final href = c.href;
      if (href == null || href.isEmpty) continue;
      if (_normalizeHrefPath(href).toLowerCase() == lowerPath &&
          _hrefFragment(href) == decodedFragment) {
        return true;
      }
    }
    return false;
  }

  int _findChapterIndex(String path, String decodedFragment) {
    final lowerPath = _normalizeHrefPath(path).toLowerCase();
    if (decodedFragment.isNotEmpty) {
      final exact = widget.book.chapters.indexWhere((c) {
        final href = c.href;
        if (href == null || href.isEmpty) return false;
        return _normalizeHrefPath(href).toLowerCase() == lowerPath &&
            _hrefFragment(href) == decodedFragment;
      });
      if (exact >= 0) return exact;
    }
    return widget.book.chapters.indexWhere((c) {
      final href = c.href;
      if (href == null || href.isEmpty) return false;
      return _normalizeHrefPath(href).toLowerCase() == lowerPath;
    });
  }

  Future<void> _load() async {
    try {
      await widget.store.ensureChaptersLoaded(widget.book.id);
      _resources = await compute(
        unpackEpubDocument,
        await File(widget.book.path).readAsBytes(),
      );
      if (!mounted) return;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      if (!mounted) {
        await server.close(force: true);
        return;
      }
      _server = server;
      server.listen((request) async {
        final segments = request.uri.pathSegments;
        final path = segments.skip(1).join('/');
        final bytes = segments.isNotEmpty && segments.first == _token
            ? _lookupResource(path)
            : null;
        request.response.headers.set(
          'Content-Security-Policy',
          "default-src 'none'; img-src 'self' data:; style-src 'self' 'unsafe-inline'; font-src 'self'; script-src 'none'; frame-src 'none'",
        );
        request.response.headers.set('Cache-Control', 'no-store');
        if (bytes == null) {
          request.response.statusCode = 404;
        } else if (RegExp(
          r'\.(xhtml|html|htm)$',
          caseSensitive: false,
        ).hasMatch(path)) {
          request.response.headers.contentType = ContentType.html;
          final bg = widget.prefs.readerBg;
          request.response.write(
            prepareEpubHtml(
              epubResourceText(bytes),
              fontSize: widget.prefs.fontSize,
              background:
                  '#${bg.color.toARGB32().toRadixString(16).substring(2)}',
              foreground:
                  '#${bg.textColor.toARGB32().toRadixString(16).substring(2)}',
              forceThemeColors: _forceThemeColors,
            ),
          );
        } else {
          final ext = path.split('.').last.toLowerCase();
          request.response.headers.set(
            'Content-Type',
            {
                  'css': 'text/css',
                  'svg': 'image/svg+xml',
                  'png': 'image/png',
                  'jpg': 'image/jpeg',
                  'jpeg': 'image/jpeg',
                  'gif': 'image/gif',
                  'webp': 'image/webp',
                  'ttf': 'font/ttf',
                  'otf': 'font/otf',
                  'woff': 'font/woff',
                  'woff2': 'font/woff2',
                }[ext] ??
                'application/octet-stream',
          );
          request.response.add(bytes);
        }
        await request.response.close();
      });
      final controller = WebViewController()
        ..setJavaScriptMode(JavaScriptMode.disabled);
      await controller.setNavigationDelegate(
        NavigationDelegate(
          onNavigationRequest: (request) async {
            final uri = Uri.tryParse(request.url);
            if (uri == null ||
                uri.host != '127.0.0.1' ||
                uri.port != server.port ||
                uri.pathSegments.firstOrNull != _token) {
              if (mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(content: Text('已阻止书内外部链接，原书排版仅访问本地内容')),
                );
              }
              return NavigationDecision.prevent;
            }
            final path = uri.pathSegments.skip(1).join('/');
            final frag = _decodeFragment(uri.fragment);
            if (frag.isNotEmpty) {
              final isTargetChapter =
                  (path == _pendingChapterPath &&
                      frag == _pendingChapterFragment) ||
                  _isChapterAnchor(path, frag);
              if (!isTargetChapter) {
                await _showNote(uri);
                return NavigationDecision.prevent;
              }
            }
            final index = _findChapterIndex(path, frag);
            if (index >= 0 && mounted) {
              setState(() => _chapter = index);
              _saveProgress();
            }
            return NavigationDecision.navigate;
          },
          onUrlChange: (change) {
            final uri = Uri.tryParse(change.url ?? '');
            if (uri == null || uri.fragment.isEmpty) return;
            final path = uri.pathSegments.skip(1).join('/');
            final frag = _decodeFragment(uri.fragment);
            if (path == _pendingChapterPath &&
                frag == _pendingChapterFragment) {
              _pendingChapterPath = null;
              _pendingChapterFragment = null;
              return;
            }
            if (!_isChapterAnchor(path, frag)) {
              unawaited(_showNote(uri));
            }
          },
        ),
      );
      if (!mounted) return;
      setState(() => _controller = controller);
      await _open(_chapter);
    } catch (error) {
      assert(() {
        debugPrint('EPUB original layout: $error');
        return true;
      }());
      if (mounted) setState(() => _error = '原书排版加载失败，可返回使用文字排版阅读');
    }
  }

  void _saveProgress() {
    widget.store.updateProgress(widget.book.id, chapter: _chapter, offset: 0);
  }

  Future<void> _open(int index) async {
    if (index < 0 || index >= widget.book.chapterCount || _controller == null) {
      return;
    }
    final href = widget.book.chapters[index].href;
    if (href == null || href.isEmpty) return;
    setState(() => _chapter = index);
    _saveProgress();
    final target = _url(href);
    _pendingChapterPath = target.pathSegments.skip(1).join('/');
    _pendingChapterFragment = _decodeFragment(target.fragment);
    await _controller!.loadRequest(target);
  }

  Future<void> _showNote(Uri uri) async {
    if (_noteOpen || !mounted) return;
    final path = uri.pathSegments.skip(1).join('/');
    final data = _lookupResource(path);
    final decodedFrag = _decodeFragment(uri.fragment);
    final text = data == null
        ? null
        : (epubNote(epubResourceText(data), decodedFrag) ??
              epubNote(epubResourceText(data), uri.fragment));
    if (text == null) return;
    _noteOpen = true;
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (ctx) => SafeArea(
        top: false,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(ctx).height * .65,
          ),
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(20, 4, 20, 20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    Icon(
                      Icons.sticky_note_2_outlined,
                      size: 18,
                      color: Theme.of(ctx).colorScheme.primary,
                    ),
                    const SizedBox(width: 8),
                    const Expanded(
                      child: Text(
                        '注释',
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ),
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      icon: const Icon(Icons.close_rounded, size: 18),
                      onPressed: () => Navigator.pop(ctx),
                    ),
                  ],
                ),
                const Divider(height: 12),
                SelectableText(
                  text,
                  style: const TextStyle(fontSize: 15, height: 1.7),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    _noteOpen = false;
  }

  @override
  void dispose() {
    unawaited(_server?.close(force: true));
    unawaited(widget.store.flush().catchError((Object _) {}));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final bg = widget.prefs.readerBg;
    final palette = ReaderChromePalette.from(bg, Theme.of(context).colorScheme);
    return Scaffold(
      backgroundColor: bg.color,
      appBar: AppBar(
        backgroundColor: palette.surface,
        foregroundColor: palette.foreground,
        surfaceTintColor: Colors.transparent,
        title: const Text('EPUB 原书排版'),
        actions: [
          AnimatedBuilder(
            animation: widget.prefs,
            builder: (context, _) {
              final isDefault = widget.prefs.preferEpubOriginal;
              return IconButton(
                tooltip: isDefault ? '已设为 EPUB 默认（点击取消）' : '设为 EPUB 默认阅读模式',
                icon: Icon(
                  isDefault
                      ? Icons.bookmark_added_rounded
                      : Icons.bookmark_add_outlined,
                ),
                onPressed: () {
                  final next = !isDefault;
                  widget.prefs.setPreferEpubOriginal(next);
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: Text(
                        next ? '已将「原书排版」设为 EPUB 默认阅读模式' : '已取消 EPUB 默认原书排版',
                      ),
                    ),
                  );
                },
              );
            },
          ),
          IconButton(
            tooltip: '切回文字分页',
            icon: const Icon(Icons.menu_book_rounded),
            onPressed: () {
              Navigator.of(context).pushReplacement(
                MaterialPageRoute(
                  builder: (_) => ReaderPage(
                    store: widget.store,
                    prefs: widget.prefs,
                    bookId: widget.book.id,
                    chapterIndex: _chapter,
                    forceReflow: true,
                  ),
                ),
              );
            },
          ),
          IconButton(
            tooltip: _forceThemeColors ? '切换原书配色' : '统一主题文字色',
            icon: Icon(
              _forceThemeColors
                  ? Icons.format_color_text_rounded
                  : Icons.palette_outlined,
            ),
            onPressed: () {
              setState(() => _forceThemeColors = !_forceThemeColors);
              _open(_chapter);
            },
          ),
          IconButton(
            tooltip: '目录',
            icon: const Icon(Icons.list),
            onPressed: () async {
              final selected = await showModalBottomSheet<int>(
                context: context,
                showDragHandle: true,
                builder: (ctx) => ListView.builder(
                  itemCount: widget.book.chapters.length,
                  itemBuilder: (_, i) => ListTile(
                    title: Text(widget.book.chapters[i].title),
                    selected: i == _chapter,
                    onTap: () => Navigator.pop(ctx, i),
                  ),
                ),
              );
              if (selected != null && mounted) _open(selected);
            },
          ),
        ],
      ),
      body: _error != null
          ? Center(child: Text(_error!))
          : _controller == null
          ? const Center(child: CircularProgressIndicator())
          : WebViewWidget(controller: _controller!),
      bottomNavigationBar: DecoratedBox(
        decoration: BoxDecoration(
          color: palette.surface,
          border: Border(top: BorderSide(color: palette.border, width: 0.75)),
        ),
        child: SafeArea(
          child: Row(
            children: [
              TextButton(
                onPressed: _chapter > 0 ? () => _open(_chapter - 1) : null,
                child: const Text('上一章'),
              ),
              Expanded(
                child: Text(
                  _chapter >= 0 && _chapter < widget.book.chapters.length
                      ? '${_chapter + 1}/${widget.book.chapterCount} · ${widget.book.chapters[_chapter].title}'
                      : '${_chapter + 1}/${widget.book.chapterCount} · 加载目录中…',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: TextStyle(color: palette.secondary, fontSize: 12.5),
                ),
              ),
              TextButton(
                onPressed: _chapter + 1 < widget.book.chapterCount
                    ? () => _open(_chapter + 1)
                    : null,
                child: const Text('下一章'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
