import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

import '../data/models.dart';
import 'models.dart';
import 'online_book_service.dart';
import 'online_repo.dart';

/// Resolved audiobook stream URL and playback headers.
class ResolvedAudioTrack {
  const ResolvedAudioTrack({required this.url, this.headers = const {}});

  final String url;
  final Map<String, String> headers;
}

/// Native Android Legado 3.0 engine bridge (`sakuraread/legado_engine`).
///
/// Backed by authentic Mozilla Rhino + Jsoup + JsoupXpath + Jayway JsonPath + OkHttp3 + Hutool-Crypto
/// on Android for 100% Legado book source, dict rule, and RSS rule compatibility.
/// Automatically reports `isAvailable == false` on desktop/tests so Dart fallbacks run seamlessly.
class LegadoNativeEngine {
  LegadoNativeEngine._();

  static const MethodChannel _channel = MethodChannel(
    'sakuraread/legado_engine',
  );

  static bool get isAvailable =>
      Platform.isAndroid && Platform.environment['FLUTTER_TEST'] != 'true';

  static Future<String?> _invokeJson(
    String method,
    Map<String, dynamic> args,
  ) async {
    if (!isAvailable) return null;
    final res = await _channel.invokeMethod<String>(method, args);
    return res;
  }

  /// Ping native engine health check.
  static Future<bool> ping() async {
    if (!isAvailable) return false;
    try {
      final res = await _channel.invokeMethod<String>('ping');
      return res == 'ok';
    } catch (_) {
      return false;
    }
  }

  /// Cancel all in-flight native HTTP calls tagged with [cancelGroup].
  static Future<void> cancelGroup(String cancelGroup) async {
    if (!isAvailable || cancelGroup.isEmpty) return;
    try {
      await _channel.invokeMethod<bool>('cancelGroup', {
        'cancelGroup': cancelGroup,
      });
    } catch (_) {}
  }

  /// Run book search via native Rhino + OkHttp + Jsoup/XPath/JsonPath engine.
  static Future<List<SearchBook>?> search(
    BookSource source,
    String key, {
    int page = 1,
    int timeoutMs = 12000,
    String cancelGroup = '',
  }) async {
    final raw = await _invokeJson('search', {
      'sourceJson': jsonEncode(source.toJson()),
      'key': key,
      'page': page,
      'timeoutMs': timeoutMs,
      if (cancelGroup.isNotEmpty) 'cancelGroup': cancelGroup,
    });
    if (raw == null || raw.isEmpty) return null;
    final decoded = jsonDecode(raw) as Map<String, dynamic>;
    final list = decoded['books'] as List? ?? const [];
    return list
        .whereType<Map>()
        .map((m) => SearchBook.fromJson(Map<String, dynamic>.from(m)))
        .toList();
  }

  /// Evaluate `exploreUrl` (supports `@js:` / `<js>...</js>`, JSON array, and `title::url` lines).
  static Future<List<ExploreCategory>?> evalExploreCategories(
    BookSource source,
  ) async {
    final raw = await _invokeJson('evalExploreUrl', {
      'sourceJson': jsonEncode(source.toJson()),
    });
    if (raw == null || raw.isEmpty) return null;
    final list = jsonDecode(raw) as List? ?? const [];
    return [
      for (final item in list)
        if (item is Map &&
            (item['title']?.toString().trim().isNotEmpty ?? false) &&
            (item['url']?.toString().trim().isNotEmpty ?? false))
          ExploreCategory(
            title: item['title'].toString().trim(),
            url: item['url'].toString().trim(),
          ),
    ];
  }

  /// Fetch explore category books via native engine.
  static Future<List<SearchBook>?> explore(
    BookSource source,
    String exploreUrl, {
    int page = 1,
    int timeoutMs = 12000,
    String cancelGroup = '',
  }) async {
    final raw = await _invokeJson('explore', {
      'sourceJson': jsonEncode(source.toJson()),
      'exploreUrl': exploreUrl,
      'page': page,
      'timeoutMs': timeoutMs,
      if (cancelGroup.isNotEmpty) 'cancelGroup': cancelGroup,
    });
    if (raw == null || raw.isEmpty) return null;
    final decoded = jsonDecode(raw) as Map<String, dynamic>;
    final list = decoded['books'] as List? ?? const [];
    return list
        .whereType<Map>()
        .map((m) => SearchBook.fromJson(Map<String, dynamic>.from(m)))
        .toList();
  }

  /// Fetch book metadata and complete chapter list via native engine.
  static Future<OnlineBookInfo?> getBookInfo(
    BookSource source,
    String bookUrl, {
    SearchBook? seed,
    int timeoutMs = 20000,
    int maxTocPages = 30,
    String cancelGroup = '',
  }) async {
    final args = <String, dynamic>{
      'sourceJson': jsonEncode(source.toJson()),
      'bookUrl': bookUrl,
      'timeoutMs': timeoutMs,
      'maxTocPages': maxTocPages,
      if (cancelGroup.isNotEmpty) 'cancelGroup': cancelGroup,
    };
    if (seed != null) {
      args['bookJson'] = jsonEncode(seed.toJson());
    }
    final raw = await _invokeJson('getBookInfo', args);
    if (raw == null || raw.isEmpty) return null;
    final decoded = jsonDecode(raw) as Map<String, dynamic>;
    final rawChapters = decoded['chapters'] as List? ?? const [];
    final chapters = [
      for (final c in rawChapters)
        if (c is Map)
          ChapterRef(
            title: c['title']?.toString() ?? '',
            href: c['href']?.toString(),
          ),
    ];
    String? nonEmpty(dynamic v) {
      final s = v?.toString().trim();
      return (s == null || s.isEmpty) ? null : s;
    }

    final statusRaw = decoded['statusCode'];
    final statusCode = statusRaw is num ? statusRaw.toInt() : null;

    return OnlineBookInfo(
      name: nonEmpty(decoded['name']),
      author: nonEmpty(decoded['author']),
      intro: nonEmpty(decoded['intro']),
      coverUrl: nonEmpty(decoded['coverUrl']),
      kind: nonEmpty(decoded['kind']),
      lastChapter: nonEmpty(decoded['lastChapter']),
      updateTime: nonEmpty(decoded['updateTime']),
      tocUrl: nonEmpty(decoded['tocUrl']),
      chapters: chapters,
      statusCode: statusCode,
    );
  }

  /// Fetch chapter content (with multi-page `nextContentUrl` merging and `replaceRegex`).
  static Future<String?> getContent(
    BookSource source,
    String chapterUrl, {
    String nextChapterUrl = '',
    Map<String, dynamic>? book,
    Map<String, dynamic>? chapter,
  }) async {
    final args = <String, dynamic>{
      'sourceJson': jsonEncode(source.toJson()),
      'chapterUrl': chapterUrl,
      'nextChapterUrl': nextChapterUrl,
    };
    if (book != null) args['bookJson'] = jsonEncode(book);
    if (chapter != null) args['chapterJson'] = jsonEncode(chapter);
    final raw = await _invokeJson('getContent', args);
    if (raw == null || raw.isEmpty) return null;
    final decoded = jsonDecode(raw) as Map<String, dynamic>;
    return decoded['content']?.toString();
  }

  /// Resolve an audiobook stream URL + headers via the native Legado engine.
  static Future<ResolvedAudioTrack?> getAudioTrack(
    BookSource source,
    String chapterUrl, {
    Map<String, dynamic>? book,
    Map<String, dynamic>? chapter,
  }) async {
    final args = <String, dynamic>{
      'sourceJson': jsonEncode(source.toJson()),
      'chapterUrl': chapterUrl,
    };
    if (book != null) args['bookJson'] = jsonEncode(book);
    if (chapter != null) args['chapterJson'] = jsonEncode(chapter);
    final raw = await _invokeJson('getAudioTrack', args);
    if (raw == null || raw.isEmpty) return null;
    final decoded = jsonDecode(raw) as Map<String, dynamic>;
    final url = (decoded['audioUrl'] ?? decoded['content'] ?? '')
        .toString()
        .trim();
    if (url.isEmpty) return null;
    final headers = <String, String>{};
    final rawHeaders = decoded['headers'];
    if (rawHeaders is Map) {
      for (final e in rawHeaders.entries) {
        final k = e.key.toString().trim();
        final v = e.value?.toString() ?? '';
        if (k.isNotEmpty && v.isNotEmpty) headers[k] = v;
      }
    }
    return ResolvedAudioTrack(url: url, headers: headers);
  }

  /// Fetch raw image bytes via the native OkHttp client (with cookies, Referer,
  /// custom source headers, per-image options JSON, and trust-all SSL).
  static Future<Uint8List?> fetchImageBytes(
    BookSource source,
    String imageUrl, {
    String refererUrl = '',
  }) async {
    if (!isAvailable || imageUrl.trim().isEmpty) return null;
    try {
      final bytes = await _channel.invokeMethod<Uint8List>('fetchImageBytes', {
        'sourceJson': jsonEncode(source.toJson()),
        'imageUrl': imageUrl,
        'refererUrl': refererUrl,
      });
      if (bytes == null || bytes.isEmpty) return null;
      return bytes;
    } catch (_) {
      return null;
    }
  }

  /// Sync Cookie header from Dart/WebView into the native LegadoHttpClient store.
  static Future<void> syncCookieToNative(String url, String cookie) async {
    if (!isAvailable || url.trim().isEmpty) return;
    try {
      await _channel.invokeMethod<bool>('setCookie', {
        'url': url,
        'cookie': cookie,
      });
    } catch (_) {}
  }

  /// Pull cookies (including HttpOnly) from Android WebView CookieManager into native store.
  static Future<String?> pullNativeWebViewCookie(String url) async {
    if (!isAvailable || url.trim().isEmpty) return null;
    try {
      return await _channel.invokeMethod<String>('getCookie', {'url': url});
    } catch (_) {
      return null;
    }
  }

  /// Remove cookies for [url] from the native LegadoHttpClient store.
  static Future<void> removeNativeCookie(String url) async {
    if (!isAvailable || url.trim().isEmpty) return;
    try {
      await _channel.invokeMethod<bool>('removeCookie', {'url': url});
    } catch (_) {}
  }

  /// Execute a `loginUi` button action inside the native Rhino runtime.
  static Future<Map<String, dynamic>?> runLoginAction(
    BookSource source, {
    required String actionJs,
    Map<String, String>? loginInfo,
  }) async {
    final raw = await _invokeJson('runLoginAction', {
      'sourceJson': jsonEncode(source.toJson()),
      'actionJs': actionJs,
      if (loginInfo != null) 'loginInfoJson': jsonEncode(loginInfo),
    });
    if (raw == null || raw.isEmpty) return null;
    final decoded = jsonDecode(raw);
    return decoded is Map ? Map<String, dynamic>.from(decoded) : null;
  }

  /// Fetch chapter reviews using `ruleReview`.
  static Future<List<Map<String, String>>> getReview(
    BookSource source,
    String reviewUrl,
  ) async {
    final raw = await _invokeJson('getReview', {
      'sourceJson': jsonEncode(source.toJson()),
      'reviewUrl': reviewUrl,
    });
    if (raw == null || raw.isEmpty) return const [];
    final list = jsonDecode(raw) as List? ?? const [];
    return [
      for (final item in list)
        if (item is Map)
          {
            'author': item['author']?.toString() ?? '书友',
            'content': item['content']?.toString() ?? '',
            'time': item['time']?.toString() ?? '',
          },
    ];
  }

  /// Evaluate a Legado `dictRules.json` dictionary rule via native Rhino engine.
  static Future<String?> evalDictRule(
    Map<String, dynamic> ruleJson,
    String word,
  ) async {
    final raw = await _invokeJson('evalDictRule', {
      'ruleJson': jsonEncode(ruleJson),
      'word': word,
    });
    if (raw == null || raw.isEmpty) return null;
    final decoded = jsonDecode(raw) as Map<String, dynamic>;
    return decoded['html']?.toString();
  }

  /// Fetch RSS articles via native Legado rule engine.
  static Future<List<Map<String, dynamic>>?> fetchRssArticles(
    Map<String, dynamic> rssSourceJson, {
    String sortUrl = '',
    int page = 1,
  }) async {
    final raw = await _invokeJson('fetchRssArticles', {
      'rssSourceJson': jsonEncode(rssSourceJson),
      'sortUrl': sortUrl,
      'page': page,
    });
    if (raw == null || raw.isEmpty) return null;
    final list = jsonDecode(raw) as List? ?? const [];
    return list
        .whereType<Map>()
        .map((m) => Map<String, dynamic>.from(m))
        .toList();
  }

  /// Fetch RSS article body via native engine.
  static Future<String?> fetchRssContent(
    Map<String, dynamic> rssSourceJson,
    String articleUrl,
  ) async {
    return _invokeJson('fetchRssContent', {
      'rssSourceJson': jsonEncode(rssSourceJson),
      'articleUrl': articleUrl,
    });
  }

  static int _toastSuppressDepth = 0;

  static bool get toastsSuppressed => _toastSuppressDepth > 0;

  /// Suppress native Legado script `java.toast()` / `java.longToast()` popups
  /// while executing batch operations (e.g. bookshelf import or source health check).
  /// Safe for nested/concurrent calls via reference counting.
  static Future<T> runWithToastsSuppressed<T>(
    Future<T> Function() action,
  ) async {
    _toastSuppressDepth++;
    if (_toastSuppressDepth == 1 && isAvailable) {
      try {
        await _channel.invokeMethod<bool>('setToastsSuppressed', {
          'suppressed': true,
        });
      } catch (_) {}
    }
    try {
      return await action();
    } finally {
      _toastSuppressDepth = _toastSuppressDepth > 0
          ? _toastSuppressDepth - 1
          : 0;
      if (_toastSuppressDepth == 0 && isAvailable) {
        try {
          await _channel.invokeMethod<bool>('setToastsSuppressed', {
            'suppressed': false,
          });
        } catch (_) {}
      }
    }
  }

  /// Run full step-by-step source diagnostic via native engine.
  static Future<List<Map<String, dynamic>>?> debugSource(
    BookSource source,
    String key,
  ) async {
    final raw = await _invokeJson('debugSource', {
      'sourceJson': jsonEncode(source.toJson()),
      'key': key,
    });
    if (raw == null || raw.isEmpty) return null;
    final list = jsonDecode(raw) as List? ?? const [];
    return list
        .whereType<Map>()
        .map((m) => Map<String, dynamic>.from(m))
        .toList();
  }
}
