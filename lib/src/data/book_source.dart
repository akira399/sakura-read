import 'dart:io';

import 'package:flutter/foundation.dart';

import '../source/online_book_service.dart';
import '../source/source_store.dart';
import 'book_store.dart';
import 'epub_parser.dart';
import 'models.dart';
import 'txt_parser.dart';

/// 章节内容读取接口。
abstract class BookContent {
  Future<String> chapterText(int index);

  Future<void> dispose() async {}
}

/// TXT：整文件解码后在内存中按字符偏移切片。
class TxtBookContent implements BookContent {
  TxtBookContent(this.book);

  final Book book;
  String? _text;
  Future<String>? _loading;

  Future<String> _ensureText() {
    final cached = _text;
    if (cached != null) return Future.value(cached);
    return _loading ??= () async {
      final bytes = await File(book.path).readAsBytes();
      final text = await compute(_decodeTxtIsolate, bytes);
      _text = text;
      return text;
    }();
  }

  @override
  Future<String> chapterText(int index) async {
    if (index < 0 || index >= book.chapters.length) return '';
    final text = await _ensureText();
    final ch = book.chapters[index];
    final start = (ch.start ?? 0).clamp(0, text.length);
    final end = (ch.end ?? text.length).clamp(start, text.length);
    return text.substring(start, end);
  }

  @override
  Future<void> dispose() async {
    _text = null;
  }
}

/// EPUB：读取导入时缓存的章节文本；缓存丢失或插图缺失时从源文件按章重新提取。
class EpubBookContent implements BookContent {
  EpubBookContent(this.book, this.store);

  final Book book;
  final BookStore store;
  final Map<int, String> _memo = {};
  final Set<int> _refreshedChapters = <int>{};
  static final RegExp _imgMarkerRe = RegExp('\u0001IMG:([^\u0001]+)\u0001');

  File _cacheFile(int index) => File(
    '${store.chapterCacheDir(book.id).path}/'
    'ch_${index.toString().padLeft(4, '0')}.txt',
  );

  bool _needsImageRefresh(String text, String imgDir, int index) {
    if (!_refreshedChapters.contains(index) && text.contains('［插图］')) {
      return true;
    }
    for (final m in _imgMarkerRe.allMatches(text)) {
      final name = m.group(1);
      if (name != null &&
          name.isNotEmpty &&
          !File('$imgDir/$name').existsSync()) {
        return true;
      }
    }
    return false;
  }

  @override
  Future<String> chapterText(int index) async {
    if (index < 0 || index >= book.chapters.length) return '';
    final memo = _memo[index];
    if (memo != null) return memo;

    final loaded = await _load(index);
    _memo[index] = loaded;
    if (_memo.length > 3) {
      _memo.remove(_memo.keys.first);
    }
    return loaded;
  }

  Future<String> _load(int index) async {
    final file = _cacheFile(index);
    final cacheDir = store.chapterCacheDir(book.id).path;
    final imgDir = '$cacheDir/img';
    try {
      if (await file.exists()) {
        final cached = await file.readAsString();
        if (cached.isNotEmpty && !_needsImageRefresh(cached, imgDir, index)) {
          return cached;
        }
      }
    } catch (_) {}

    if (book.format == BookFormat.ebook) {
      return '';
    }

    _refreshedChapters.add(index);
    final href = book.chapters[index].href ?? '';
    final fresh = await compute(_extractEpubChapterIsolate, {
      'path': book.path,
      'href': href,
      'cacheDir': cacheDir,
    });
    if (fresh.isNotEmpty) {
      try {
        await file.parent.create(recursive: true);
        await file.writeAsString(fresh, flush: false);
      } catch (_) {}
    }
    return fresh;
  }

  @override
  Future<void> dispose() async {
    _memo.clear();
  }
}

/// 在线书籍：隐藏 WebView 渲染正文 + 磁盘缓存。
///
/// 章节链接、正文解析依赖书源规则（[BookSource]）：
/// 通过 [Book.sourceUrl]（书源地址）在 [SourceStore.shared] 中查找。
class OnlineBookContent implements BookContent {
  OnlineBookContent(this.book, this.store, {this.requireCacheWrite = false});

  final bool requireCacheWrite;

  final Book book;
  final BookStore store;
  final OnlineBookService _service = OnlineBookService();
  final Map<int, String> _memo = {};

  /// 缓存文件名带 v2 前缀：旧版本曾把「站点导航整页文本」当作正文缓存下来，
  /// 换名后老缓存自然失效，重新抓取即可得到干净正文。
  File _cacheFile(int index) => File(
    '${store.chapterCacheDir(book.id).path}/'
    'ch_v2_${index.toString().padLeft(4, '0')}.txt',
  );

  @override
  Future<String> chapterText(int index) async {
    if (index < 0 || index >= book.chapters.length) return '';
    final memo = _memo[index];
    if (memo != null) return memo;
    final loaded = await _load(index);
    _memo[index] = loaded;
    if (_memo.length > 3) {
      _memo.remove(_memo.keys.first);
    }
    return loaded;
  }

  Future<String> _load(int index) async {
    final file = _cacheFile(index);
    try {
      if (await file.exists()) {
        final cached = await file.readAsString();
        if (cached.isNotEmpty) return cached;
      }
    } catch (_) {}

    final sourceUrl = book.sourceUrl;
    final source = sourceUrl == null
        ? null
        : SourceStore.shared?.byUrl(sourceUrl);
    if (source == null) {
      throw StateError('书源缺失（${sourceUrl ?? '未知'}），可能已被删除');
    }
    final chapter = book.chapters[index];
    final href = (chapter.href ?? '').trim();
    if (href.isEmpty) {
      throw StateError('章节缺少链接（第 ${index + 1} 章）');
    }
    final nextHref = index + 1 < book.chapters.length
        ? (book.chapters[index + 1].href ?? '').trim()
        : '';
    final text = await _service.fetchChapterText(
      source,
      href,
      nextChapterUrl: nextHref,
      book: {
        'name': book.title,
        'author': book.author,
        'bookUrl': book.path,
        'origin': source.bookSourceUrl,
        'originName': source.bookSourceName,
      },
      chapter: {'title': chapter.title, 'url': href, 'index': index},
    );
    if (text.trim().isEmpty) {
      throw StateError('正文为空（站点可能拦截或改版）');
    }
    try {
      await file.parent.create(recursive: true);
      await file.writeAsString(text, flush: requireCacheWrite);
    } catch (_) {
      if (requireCacheWrite) rethrow;
    }
    return text;
  }

  @override
  Future<void> dispose() async {
    _memo.clear();
    _service.dispose();
  }
}

class _PdfBookContent extends BookContent {
  @override
  Future<String> chapterText(int index) async => '';
}

/// 按书籍格式创建内容读取器。
BookContent createBookContent(
  Book book,
  BookStore store, {
  bool requireCacheWrite = false,
}) {
  switch (book.format) {
    case BookFormat.txt:
      return TxtBookContent(book);
    case BookFormat.epub:
    case BookFormat.ebook:
      return EpubBookContent(book, store);
    case BookFormat.pdf:
      return _PdfBookContent();
    case BookFormat.online:
      return OnlineBookContent(
        book,
        store,
        requireCacheWrite: requireCacheWrite,
      );
  }
}

// ---------- isolate 入口 ----------

String _decodeTxtIsolate(Uint8List bytes) {
  final text = TxtParser.decodeBytes(bytes).text;
  // 章节偏移是按 CRLF 归一化后的文本计算的（见 TxtParser.parseText），
  // 这里必须同样归一化，否则 Windows 换行文本（\r\n）会让章节切片
  // 逐章向前偏移，出现“标题是第 N 章、正文却是第 N-5 章”的问题。
  return text.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
}

String _extractEpubChapterIsolate(Map<String, dynamic> args) {
  final path = args['path'] as String;
  final href = args['href'] as String;
  final chapter = EpubParser.extractChapterFromFile(path, href);
  if (chapter == null) return '';
  if (chapter.images.isNotEmpty) {
    final dir = Directory('${args['cacheDir']}/img')
      ..createSync(recursive: true);
    for (final image in chapter.images) {
      File('${dir.path}/${image.name}').writeAsBytesSync(image.bytes);
    }
  }
  return chapter.text;
}
