import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

import '../data/models.dart';
import 'models.dart';
import 'online_book_service.dart';
import 'online_repo.dart';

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

  /// Run book search via native Rhino + OkHttp + Jsoup/XPath/JsonPath engine.
  static Future<List<SearchBook>?> search(
    BookSource source,
    String key, {
    int page = 1,
  }) async {
    final raw = await _invokeJson('search', {
      'sourceJson': jsonEncode(source.toJson()),
      'key': key,
      'page': page,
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
  }) async {
    final raw = await _invokeJson('explore', {
      'sourceJson': jsonEncode(source.toJson()),
      'exploreUrl': exploreUrl,
      'page': page,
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
    String bookUrl,
  ) async {
    final raw = await _invokeJson('getBookInfo', {
      'sourceJson': jsonEncode(source.toJson()),
      'bookUrl': bookUrl,
    });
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

    return OnlineBookInfo(
      name: nonEmpty(decoded['name']),
      author: nonEmpty(decoded['author']),
      intro: nonEmpty(decoded['intro']),
      coverUrl: nonEmpty(decoded['coverUrl']),
      kind: nonEmpty(decoded['kind']),
      lastChapter: nonEmpty(decoded['lastChapter']),
      updateTime: nonEmpty(decoded['updateTime']),
      chapters: chapters,
    );
  }

  /// Fetch chapter content (with multi-page `nextContentUrl` merging and `replaceRegex`).
  static Future<String?> getContent(
    BookSource source,
    String chapterUrl, {
    String nextChapterUrl = '',
  }) async {
    final raw = await _invokeJson('getContent', {
      'sourceJson': jsonEncode(source.toJson()),
      'chapterUrl': chapterUrl,
      'nextChapterUrl': nextChapterUrl,
    });
    if (raw == null || raw.isEmpty) return null;
    final decoded = jsonDecode(raw) as Map<String, dynamic>;
    return decoded['content']?.toString();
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
