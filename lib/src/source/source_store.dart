// 书源仓库：导入 / 导出 / 持久化（JSON 文件）/ 启用状态管理。
//
// 持久化位置：App files 目录下的 book_sources.json
// 结构：{"version": 1, "sources": [ {...书源JSON...} ]}
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:fast_gbk/fast_gbk.dart';

import '../data/persistence.dart';

import 'package:flutter/foundation.dart';

import '../platform/native_bridge.dart';
import 'models.dart';

/// 导入结果统计。
class SourceImportReport {
  const SourceImportReport({
    this.added = 0,
    this.updated = 0,
    this.invalid = 0,
    this.error,
  });

  final int added;
  final int updated;
  final int invalid;
  final String? error;

  bool get hasAny => added + updated > 0;

  String get summary {
    if (error != null) return error!;
    final parts = <String>[
      if (added > 0) '新增 $added 个',
      if (updated > 0) '更新 $updated 个',
      if (invalid > 0) '跳过 $invalid 个无效条目',
    ];
    return parts.isEmpty ? '没有可导入的书源' : parts.join('，');
  }
}

/// 书源订阅记录（支持一键刷新更新）。
class SourceSubscription {
  const SourceSubscription({
    required this.url,
    required this.name,
    this.lastCount = 0,
    this.lastUpdated,
  });

  final String url;
  final String name;
  final int lastCount;
  final DateTime? lastUpdated;

  factory SourceSubscription.fromJson(Map<String, dynamic> json) =>
      SourceSubscription(
        url: json['url']?.toString().trim() ?? '',
        name: json['name']?.toString().trim() ?? '',
        lastCount: (json['lastCount'] as num?)?.toInt() ?? 0,
        lastUpdated: json['lastUpdated'] is String
            ? DateTime.tryParse(json['lastUpdated'] as String)
            : null,
      );

  Map<String, dynamic> toJson() => {
    'url': url,
    'name': name,
    'lastCount': lastCount,
    if (lastUpdated != null) 'lastUpdated': lastUpdated!.toIso8601String(),
  };
}

/// 书源解析预览结果（供导入预览勾选弹窗使用）。
class SourceParsePreview {
  const SourceParsePreview({
    required this.items,
    this.invalidCount = 0,
    this.error,
  });

  final List<BookSource> items;
  final int invalidCount;
  final String? error;

  bool get ok => error == null && items.isNotEmpty;
}

/// 去除非严格 JSON 中的单行注释 (`//`)、块注释 (`/* */`) 与尾随逗号。
String _sanitizeLenientJson(String input) {
  final sb = StringBuffer();
  final len = input.length;
  var inString = false;
  var escaped = false;
  var i = 0;
  while (i < len) {
    final c = input[i];
    if (inString) {
      sb.write(c);
      if (escaped) {
        escaped = false;
      } else if (c == '\\') {
        escaped = true;
      } else if (c == '"') {
        inString = false;
      }
      i++;
      continue;
    }
    if (c == '"') {
      inString = true;
      sb.write(c);
      i++;
      continue;
    }
    if (c == '/' && i + 1 < len) {
      final next = input[i + 1];
      if (next == '/') {
        i += 2;
        while (i < len && input[i] != '\n') {
          i++;
        }
        continue;
      }
      if (next == '*') {
        i += 2;
        while (i + 1 < len && !(input[i] == '*' && input[i + 1] == '/')) {
          i++;
        }
        i = i + 2 <= len ? i + 2 : len;
        continue;
      }
    }
    sb.write(c);
    i++;
  }
  final withoutComments = sb.toString();
  // Remove trailing commas before `]` or `}` outside strings.
  final out = StringBuffer();
  inString = false;
  escaped = false;
  for (var j = 0; j < withoutComments.length; j++) {
    final c = withoutComments[j];
    if (inString) {
      out.write(c);
      if (escaped) {
        escaped = false;
      } else if (c == '\\') {
        escaped = true;
      } else if (c == '"') {
        inString = false;
      }
      continue;
    }
    if (c == '"') {
      inString = true;
      out.write(c);
      continue;
    }
    if (c == ',') {
      var k = j + 1;
      while (k < withoutComments.length &&
          ' \t\r\n'.contains(withoutComments[k])) {
        k++;
      }
      if (k < withoutComments.length &&
          (withoutComments[k] == ']' || withoutComments[k] == '}')) {
        continue;
      }
    }
    out.write(c);
  }
  return out.toString();
}

dynamic _decodeLenientJson(String raw) {
  final cleaned = raw.trim().replaceFirst('\uFEFF', '');
  try {
    return jsonDecode(cleaned);
  } on FormatException {
    return jsonDecode(_sanitizeLenientJson(cleaned));
  }
}

String _decodeTextBytes(List<int> bytes) {
  try {
    return utf8.decode(bytes);
  } on FormatException {
    return gbk.decode(bytes, allowMalformed: true);
  }
}

/// 解码书源文件字节（自动识别 UTF-8 / GBK / ZIP 书源压缩包）。
String decodeSourceBytes(Uint8List bytes) {
  if (bytes.length >= 4 &&
      bytes[0] == 0x50 &&
      bytes[1] == 0x4B &&
      bytes[2] == 0x03 &&
      bytes[3] == 0x04) {
    final archive = ZipDecoder().decodeBytes(bytes);
    final collected = <Map<String, dynamic>>[];
    for (final file in archive.files) {
      if (!file.isFile) continue;
      final name = file.name;
      if (name.startsWith('__MACOSX/') || name.contains('/__MACOSX/')) continue;
      final base = name.split(RegExp(r'[/\\]')).last;
      if (base.isEmpty || base.startsWith('.')) continue;
      final dot = base.lastIndexOf('.');
      final ext = dot < 0 ? '' : base.substring(dot + 1).toLowerCase();
      if (ext.isNotEmpty && ext != 'json' && ext != 'txt') continue;
      try {
        final contentBytes = file.content as List<int>;
        final text = _decodeTextBytes(contentBytes);
        final decoded = _decodeLenientJson(text);
        for (final item in _unwrapSourceList(decoded)) {
          if (item is Map) {
            final url = (item['bookSourceUrl'] ?? item['sourceUrl'] ?? '')
                .toString()
                .trim();
            if (url.isNotEmpty) {
              collected.add(Map<String, dynamic>.from(item));
            }
          }
        }
      } catch (_) {
        // 跳过压缩包内非书源或损坏条目
      }
    }
    if (collected.isEmpty) {
      throw const FormatException('压缩包中未找到有效书源 JSON');
    }
    return jsonEncode(collected);
  }
  return _decodeTextBytes(bytes);
}

/// 解包常见书源仓库包装结构（`{"sources":[...]}` / `{"bookSources":[...]}` / `{"data":[...]}`）。
List<dynamic> _unwrapSourceList(dynamic decoded) {
  if (decoded is List) return decoded;
  if (decoded is Map &&
      !decoded.containsKey('bookSourceUrl') &&
      !decoded.containsKey('sourceUrl')) {
    for (final key in const ['sources', 'bookSources', 'data']) {
      final inner = decoded[key];
      if (inner is List) return inner;
    }
  }
  return [decoded];
}

/// Isolate 内执行的 JSON 解析与去重（防止 1000+ 大书源包卡住 UI 线程）。
Map<String, dynamic> _parseSourcesPayload(String rawText) {
  final trimmed = rawText.trim().replaceFirst('\uFEFF', '');
  if (trimmed.isEmpty) {
    return {'error': '内容为空', 'items': const <Map<String, dynamic>>[]};
  }
  dynamic decoded;
  try {
    decoded = _decodeLenientJson(trimmed);
  } catch (_) {
    return {
      'error': '不是合法的 JSON（书源应为 JSON 数组或对象）',
      'items': const <Map<String, dynamic>>[],
    };
  }
  final rawList = _unwrapSourceList(decoded);
  final seen = <String>{};
  final items = <Map<String, dynamic>>[];
  var invalid = 0;
  for (final item in rawList) {
    try {
      final src = BookSource.fromJson(item);
      if (src.bookSourceUrl.isEmpty || src.bookSourceName.isEmpty) {
        invalid++;
        continue;
      }
      if (!seen.add(src.bookSourceUrl)) continue;
      items.add(src.toJson());
    } catch (_) {
      invalid++;
    }
  }
  if (items.isEmpty) {
    return {
      'error': '没有解析到有效书源（需要 bookSourceUrl 与 bookSourceName）',
      'items': const <Map<String, dynamic>>[],
      'invalid': invalid,
    };
  }
  return {'items': items, 'invalid': invalid};
}

String _encodeSourcesPayload(Map<String, dynamic> payload) =>
    jsonEncode(payload);

/// 书源仓库（可监听，UI 依赖它刷新）。
class SourceStore extends ChangeNotifier with ReliablePersistence {
  SourceStore({this._dirsOverride, List<BookSource>? initial}) {
    if (initial != null) _sources.addAll(initial);
  }

  /// 进程内共享实例（在线书籍内容读取器按 bookSourceUrl 查找书源时使用）。
  static SourceStore? shared;

  final AppDirs? _dirsOverride;
  final List<BookSource> _sources = [];
  final Set<String> _pinnedUrls = <String>{};
  final List<SourceSubscription> _subscriptions = [];
  AppDirs? _dirs;
  File? _file;
  Timer? _saveTimer;

  List<BookSource> get sources => List.unmodifiable(_sources);

  List<SourceSubscription> get subscriptions =>
      List.unmodifiable(_subscriptions);

  Set<String> get pinnedUrls => Set.unmodifiable(_pinnedUrls);

  bool isPinned(String url) => _pinnedUrls.contains(url);

  void togglePinned(String url) {
    final clean = url.trim();
    if (clean.isEmpty) return;
    if (!_pinnedUrls.add(clean)) {
      _pinnedUrls.remove(clean);
    }
    _saveSoon();
    notifyListeners();
  }

  void saveSubscription(SourceSubscription sub) {
    final cleanUrl = sub.url.trim();
    if (cleanUrl.isEmpty) return;
    final idx = _subscriptions.indexWhere((s) => s.url == cleanUrl);
    if (idx >= 0) {
      _subscriptions[idx] = sub;
    } else {
      _subscriptions.insert(0, sub);
    }
    _saveSoon();
    notifyListeners();
  }

  void removeSubscription(String url) {
    final before = _subscriptions.length;
    _subscriptions.removeWhere((s) => s.url == url);
    if (_subscriptions.length != before) {
      _saveSoon();
      notifyListeners();
    }
  }

  /// 拆分单个书源的 `bookSourceGroup` 字符串（兼容 `,` `，` `/` `;`）。
  static List<String> splitGroups(String? raw) {
    final t = (raw ?? '').trim();
    if (t.isEmpty) return const [];
    return t
        .split(RegExp(r'[,，/;；]+'))
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
  }

  /// 按数量降序返回全部去重书源分组。
  List<String> get distinctGroups {
    final counts = <String, int>{};
    for (final s in _sources) {
      for (final g in splitGroups(s.bookSourceGroup)) {
        counts[g] = (counts[g] ?? 0) + 1;
      }
    }
    final keys = counts.keys.toList();
    keys.sort((a, b) {
      final c = counts[b]!.compareTo(counts[a]!);
      return c != 0 ? c : a.compareTo(b);
    });
    return keys;
  }

  /// 判断文本头部是否像书源 JSON（用于识别 `.txt` 或无后缀书源文件）。
  static bool looksLikeBookSourceText(String head) {
    final trimmed = head.trimLeft().replaceFirst('\uFEFF', '');
    if (trimmed.isEmpty) return false;
    final first = trimmed[0];
    if (first != '[' && first != '{') return false;
    return trimmed.contains('bookSourceUrl') ||
        trimmed.contains('bookSourceName') ||
        trimmed.contains('sourceUrl');
  }

  /// 读取书源文件文本（兼容 UTF-8 / GBK / ZIP；大文件放 Isolate 解码）。
  static Future<String> readSourceFileText(String path) async {
    final bytes = await File(path).readAsBytes();
    if (bytes.length > 100 * 1024) {
      return compute(decodeSourceBytes, bytes);
    }
    return decodeSourceBytes(bytes);
  }

  /// 异步解析大 JSON 文本供导入预览（1000+ 书源不卡主线程）。
  static Future<SourceParsePreview> parseTextAsync(String text) async {
    final result = await compute(_parseSourcesPayload, text);
    final err = result['error'] as String?;
    final invalid = (result['invalid'] as num?)?.toInt() ?? 0;
    if (err != null) {
      return SourceParsePreview(
        items: const [],
        invalidCount: invalid,
        error: err,
      );
    }
    final rawItems = result['items'] as List;
    final items = [
      for (final m in rawItems)
        if (m is Map) BookSource.fromJson(m),
    ];
    return SourceParsePreview(items: items, invalidCount: invalid);
  }

  int get enabledCount => _sources.where((s) => s.enabled).length;

  bool get isEmpty => _sources.isEmpty;

  BookSource? byUrl(String url) {
    for (final s in _sources) {
      if (s.bookSourceUrl == url) return s;
    }
    return null;
  }

  List<BookSource> get enabled =>
      _sources.where((s) => s.enabled).toList(growable: false);

  // ---------- 加载 / 保存 ----------

  Future<void> load() async {
    _dirs = _dirsOverride ?? await NativeBridge.appDirs();
    _file = File('${_dirs!.files}/book_sources.json');
    try {
      if (await _file!.exists()) {
        final len = await _file!.length();
        final dynamic data;
        if (len > 100 * 1024) {
          final raw = await _file!.readAsString();
          data = await compute(jsonDecode, raw);
        } else {
          data = await readJson(_file!);
        }
        if (data is Map && data['sources'] is List) {
          for (final item in data['sources'] as List) {
            try {
              final s = BookSource.fromJson(item);
              if (s.bookSourceUrl.isNotEmpty) _sources.add(s);
            } catch (_) {
              // 跳过坏条目
            }
          }
        }
        if (data is Map && data['pinnedUrls'] is List) {
          _pinnedUrls
            ..clear()
            ..addAll(
              (data['pinnedUrls'] as List)
                  .map((e) => e.toString().trim())
                  .where((e) => e.isNotEmpty),
            );
        }
        if (data is Map && data['subscriptions'] is List) {
          _subscriptions.clear();
          for (final item in data['subscriptions'] as List) {
            if (item is Map) {
              try {
                final sub = SourceSubscription.fromJson(
                  Map<String, dynamic>.from(item),
                );
                if (sub.url.isNotEmpty) _subscriptions.add(sub);
              } catch (_) {}
            }
          }
        }
      }
    } catch (_) {
      // 读取失败时以空列表启动
    }
    notifyListeners();
  }

  // ---------- 变更 ----------

  /// 批量导入；同一 bookSourceUrl 视为更新（可选保留原启用状态与分组）。
  ({int added, int updated}) addAll(
    List<BookSource> items, {
    bool keepExistingEnabled = true,
    bool keepExistingGroup = false,
  }) {
    var added = 0;
    var updated = 0;
    final indexByUrl = <String, int>{
      for (var i = 0; i < _sources.length; i++) _sources[i].bookSourceUrl: i,
    };
    for (final s in items) {
      final i = indexByUrl[s.bookSourceUrl];
      if (i != null) {
        final existing = _sources[i];
        var next = keepExistingEnabled && s.enabled != existing.enabled
            ? s.copyWith(enabled: existing.enabled)
            : s;
        if (keepExistingGroup &&
            (existing.bookSourceGroup?.trim().isNotEmpty == true) &&
            next.bookSourceGroup != existing.bookSourceGroup) {
          next = BookSource.fromJson({
            ...next.toJson(),
            'bookSourceGroup': existing.bookSourceGroup,
          });
        }
        _sources[i] = next;
        updated++;
      } else {
        indexByUrl[s.bookSourceUrl] = _sources.length;
        _sources.add(s);
        added++;
      }
    }
    if (added + updated > 0) {
      _saveSoon();
      notifyListeners();
    }
    return (added: added, updated: updated);
  }

  void remove(String url) {
    final before = _sources.length;
    _sources.removeWhere((s) => s.bookSourceUrl == url);
    if (_sources.length != before) {
      _saveSoon();
      notifyListeners();
    }
  }

  void setEnabled(String url, bool value) {
    final i = _sources.indexWhere((s) => s.bookSourceUrl == url);
    if (i < 0 || _sources[i].enabled == value) return;
    _sources[i] = _sources[i].copyWith(enabled: value);
    _saveSoon();
    notifyListeners();
  }

  /// 批量设置启用状态（书源管理「批量管理」用）。
  ///
  /// 返回实际变更的数量（已处于目标状态的条目不计入）。
  int setEnabledAll(Iterable<String> urls, bool value) {
    final targets = urls.toSet();
    if (targets.isEmpty) return 0;
    var changed = 0;
    for (var i = 0; i < _sources.length; i++) {
      final s = _sources[i];
      if (!targets.contains(s.bookSourceUrl) || s.enabled == value) continue;
      _sources[i] = s.copyWith(enabled: value);
      changed++;
    }
    if (changed > 0) {
      _saveSoon();
      notifyListeners();
    }
    return changed;
  }

  /// 批量开关发现页启用状态（不影响搜书可用性）。返回实际变更的数量。
  int setExploreEnabledAll(Iterable<String> urls, bool value) {
    final targets = urls.toSet();
    if (targets.isEmpty) return 0;
    var changed = 0;
    for (var i = 0; i < _sources.length; i++) {
      final s = _sources[i];
      if (!targets.contains(s.bookSourceUrl) || s.enabledExplore == value) {
        continue;
      }
      _sources[i] = s.copyWith(enabledExplore: value);
      changed++;
    }
    if (changed > 0) {
      _saveSoon();
      notifyListeners();
    }
    return changed;
  }

  /// 批量删除（书源管理「批量管理」用）。返回实际删除的数量。
  int removeMany(Iterable<String> urls) {
    final targets = urls.toSet();
    if (targets.isEmpty) return 0;
    final before = _sources.length;
    _sources.removeWhere((s) => targets.contains(s.bookSourceUrl));
    final removed = before - _sources.length;
    if (removed > 0) {
      _saveSoon();
      notifyListeners();
    }
    return removed;
  }

  // ---------- 导入 / 导出 ----------

  /// 从 JSON 文本导入（支持数组或单个对象；容忍 BOM 与首尾空白）。
  SourceImportReport importFromText(String text) {
    final trimmed = text.trim().replaceFirst('\uFEFF', '');
    if (trimmed.isEmpty) {
      return const SourceImportReport(error: '内容为空');
    }
    dynamic decoded;
    try {
      decoded = _decodeLenientJson(trimmed);
    } catch (_) {
      return const SourceImportReport(error: '不是合法的 JSON（书源应为 JSON 数组或对象）');
    }
    final rawList = _unwrapSourceList(decoded);
    final items = BookSource.listFromJson(rawList);
    if (items.isEmpty) {
      return const SourceImportReport(
        error: '没有解析到有效书源（需要 bookSourceUrl 与 bookSourceName）',
      );
    }
    final total = rawList.length;
    final r = addAll(items);
    return SourceImportReport(
      added: r.added,
      updated: r.updated,
      invalid: total - items.length,
    );
  }

  /// 从文件导入（兼容 UTF-8 / GBK / ZIP 书源包）。
  Future<SourceImportReport> importFromFile(String path) async {
    try {
      final text = await readSourceFileText(path);
      return importFromText(text);
    } catch (e) {
      return SourceImportReport(error: '读取文件失败：$e');
    }
  }

  /// 导出为 JSON 文本（数组格式，与阅读 3.0 互通）。
  String exportJson() {
    final list = _sources.map((s) => s.toJson()).toList();
    return const JsonEncoder.withIndent('  ').convert(list);
  }

  /// 立即落盘（测试与退出前调用；平时是防抖保存）。
  Future<void> flush() {
    _saveTimer?.cancel();
    return _save();
  }

  /// 自 v2.6.0 起不再内置任何书源（规避版权与法律风险）。
  ///
  /// 保留空实现以兼容既有启动调用签名，返回 0 且零写盘、零通知。
  Future<int> ensureBuiltinSources() async => 0;

  @override
  void dispose() {
    _saveTimer?.cancel();
    unawaited(flush().catchError((Object _) {}));
    super.dispose();
  }

  // ---------- 持久化 ----------

  void _saveSoon() {
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(milliseconds: 400), () {
      unawaited(_save().catchError((Object _) {}));
    });
  }

  Future<void> _save() async {
    final file = _file;
    if (file == null) return;
    final payload = {
      'version': 1,
      'sources': _sources.map((s) => s.toJson()).toList(),
      'pinnedUrls': _pinnedUrls.toList(),
      'subscriptions': _subscriptions.map((s) => s.toJson()).toList(),
    };
    final encoded = _sources.length > 150
        ? await compute(_encodeSourcesPayload, payload)
        : jsonEncode(payload);
    return writeJson(file, encoded);
  }
}
