import 'dart:convert';
import 'dart:typed_data';

import 'package:fast_gbk/fast_gbk.dart';

import '../features/reader/txt_toc_rule.dart';

/// TXT 解析结果。
class TxtParseResult {
  TxtParseResult({
    required this.text,
    required this.encoding,
    required this.chapters,
  });

  final String text;
  final String encoding;

  /// 章节引用（含 start / end 字符偏移）。
  final List<ChapterRefLike> chapters;
}

/// 轻量章节结构（解析阶段使用，导入时转换为模型层 ChapterRef）。
class ChapterRefLike {
  ChapterRefLike({required this.title, required this.start, required this.end});

  final String title;
  final int start;
  final int end;
}

/// TXT 小说解析：编码探测（UTF-8 / UTF-16 / GBK）+ 章节切分。
class TxtParser {
  TxtParser._();

  /// 单章最大标题长度（超过视为正文行，不当作章节标题）。
  static const int maxTitleLength = 50;

  /// 判定标题时允许的最大行长（比 [maxTitleLength] 更严）。
  ///
  /// 用户反馈「目录识别过于松垮」：正文里以「第 N 章」开头的整句也会被当成
  /// 章节标题，目录里就会多出大量假条目。真正的标题很少超过 32 个字。
  static const int _maxHeadingLineLength = 32;

  /// 标题里不应出现的句读符号（出现即认为是正文句子，不是标题）。
  static const String _sentencePunct =
      '。，、；：！？…—""'
      '《》（）()[]{}<>';

  static List<RegExp>? _standardPatterns;

  static List<RegExp> get _standardChapterPatterns => _standardPatterns ??= [
    // 第1章 / 第一百二十三回 / 第 2 节 …（可带标题）
    RegExp(r'^[ \t　]*第[0-9零一二三四五六七八九十百千万两〇]{1,12}[章回节卷篇集话部][^\n]{0,40}$'),
    // 序章 / 楔子 / 尾声 / 番外 等
    RegExp(
      r'^[ \t　]*(?:序章|序言|序|楔子|引子|前言|开篇|后记|尾声|终章|尾章|番外[0-9一二三四五六七八九十]*|外传[0-9一二三四五六七八九十]*|附录[0-9一二三四五六七八九十]*)[^\n]{0,40}$',
    ),
    // Chapter 1 / CHAPTER 12
    RegExp(
      r'^[ \t　]*(?:Chapter|CHAPTER|chapter|Chap\.?|CHAP\.?)\s*[0-9IVXLCivxlc]{1,8}[^\n]{0,40}$',
    ),
  ];

  /// 【第一章 标题】：仅在全书不存在标准章节标题时作为兜底，
  /// 避免网文/轻小说里的系统属性面板（如【年龄：18】【力量：A】）被误拆成章节。
  static final RegExp _bracketChapterPattern = RegExp(
    r'^[ \t　]*【[^】\n]{1,40}】[ \t　]*$',
  );

  /// 从文件字节解析（支持强制指定编码、自定义正则与 [TxtTocRule] 列表）。
  static TxtParseResult parseBytes(
    Uint8List bytes, {
    String? forceCharset,
    String? customRegex,
    List<TxtTocRule>? rules,
  }) {
    final decoded = decodeBytes(bytes, forceCharset: forceCharset);
    return parseText(
      decoded.text,
      encoding: decoded.encoding,
      customRegex: customRegex,
      rules: rules,
    );
  }

  /// 从已解码文本解析（text 为内容，encoding 仅作记录）。
  static TxtParseResult parseText(
    String text, {
    String encoding = 'utf-8',
    String? customRegex,
    List<TxtTocRule>? rules,
  }) {
    final clean = text.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
    final chapters = splitChapters(
      clean,
      customRegex: customRegex,
      rules: rules,
    );
    return TxtParseResult(text: clean, encoding: encoding, chapters: chapters);
  }

  /// 章节切分：优先使用 [customRegex]，其次尝试启用的 [rules]，最后回落内置模式。
  static List<ChapterRefLike> splitChapters(
    String text, {
    String? customRegex,
    List<TxtTocRule>? rules,
  }) {
    final custom = customRegex?.trim() ?? '';
    if (custom.isNotEmpty) {
      final matched = _splitWithPattern(text, custom);
      if (matched.length >= 2) return matched;
    }
    if (rules != null && rules.isNotEmpty) {
      for (final r in rules) {
        if (!r.enable || r.rule.trim().isEmpty) continue;
        final matched = _splitWithPattern(text, r.rule);
        if (matched.length >= 2) return matched;
      }
    }
    final markers = <_Marker>[];
    final bracketMarkers = <_Marker>[];

    final numbered = <(int, _Marker)>[];
    var lineStart = 0;
    while (lineStart <= text.length) {
      var lineEnd = text.indexOf('\n', lineStart);
      if (lineEnd == -1) lineEnd = text.length;
      final line = text.substring(lineStart, lineEnd);
      final trimmed = line.trim();

      if (trimmed.isNotEmpty &&
          trimmed.length <= _maxHeadingLineLength &&
          // 带首行缩进的通常是正文（注意：trim 会把行首缩进吃掉，
          // 所以必须用未 trim 的原始行判断，之前这里有 bug → 目录过松）
          !_hasBodyIndent(line)) {
        if (_looksLikeStandardTitle(trimmed)) {
          markers.add(
            _Marker(title: _normalizeTitle(trimmed), start: lineStart),
          );
        } else if (_looksLikeBracketTitle(trimmed)) {
          bracketMarkers.add(
            _Marker(title: _normalizeTitle(trimmed), start: lineStart),
          );
        }
      }

      final numeric = RegExp(r'^(\d{1,6})[、．.，,][ \t　]*(\S.{0,46})$')
          .firstMatch(trimmed);
      if (numeric != null && !trimmed.endsWith('。') && trimmed.length <= 50) {
        numbered.add((
          int.parse(numeric.group(1)!),
          _Marker(title: trimmed, start: lineStart),
        ));
      }
      if (lineEnd >= text.length) break;
      lineStart = lineEnd + 1;
    }

    if (markers.length < 2 && bracketMarkers.length >= 2) {
      markers
        ..clear()
        ..addAll(bracketMarkers);
    }

    if (markers.length < 2 && numbered.length >= 2) {
      final sequential = numbered
          .asMap()
          .entries
          .skip(1)
          .where((e) => e.value.$1 == numbered[e.key - 1].$1 + 1)
          .length;
      if (sequential >= (numbered.length - 1) * .8) {
        markers
          ..clear()
          ..addAll(numbered.map((e) => e.$2));
      }
    }
    if (markers.length < 2) {
      // 兜底：部分排版把「　　第一章」也加了段首缩进；仅当未缩进扫描没找到目录时放宽此限制
      final indentedStandard = <_Marker>[];
      final indentedBracket = <_Marker>[];
      var pos = 0;
      while (pos <= text.length) {
        var end = text.indexOf('\n', pos);
        if (end == -1) end = text.length;
        final trimmed = text.substring(pos, end).trim();
        if (trimmed.isNotEmpty && trimmed.length <= _maxHeadingLineLength) {
          if (_looksLikeStandardTitle(trimmed)) {
            indentedStandard.add(
              _Marker(title: _normalizeTitle(trimmed), start: pos),
            );
          } else if (_looksLikeBracketTitle(trimmed)) {
            indentedBracket.add(
              _Marker(title: _normalizeTitle(trimmed), start: pos),
            );
          }
        }
        if (end >= text.length) break;
        pos = end + 1;
      }
      if (indentedStandard.length >= 2) {
        markers
          ..clear()
          ..addAll(indentedStandard);
      } else if (indentedBracket.length >= 2) {
        markers
          ..clear()
          ..addAll(indentedBracket);
      }
    }
    if (markers.length < 2) {
      // 没识别出章节：整篇一章
      return [ChapterRefLike(title: '全文', start: 0, end: text.length)];
    }

    // 标题前的序言内容
    final first = markers.first;
    final refs = <ChapterRefLike>[];
    if (first.start > 400) {
      refs.add(ChapterRefLike(title: '开始', start: 0, end: first.start));
    }

    for (var i = 0; i < markers.length; i++) {
      final m = markers[i];
      final end = i + 1 < markers.length ? markers[i + 1].start : text.length;
      refs.add(ChapterRefLike(title: m.title, start: m.start, end: end));
    }
    return refs;
  }

  static bool _looksLikeStandardTitle(String line) {
    for (final re in _standardChapterPatterns) {
      if (!re.hasMatch(line)) continue;
      return _passesTitleGuard(line);
    }
    return false;
  }

  static bool _looksLikeBracketTitle(String line) {
    if (!_bracketChapterPattern.hasMatch(line)) return false;
    return _passesTitleGuard(line);
  }

  static bool _passesTitleGuard(String line) {
    // 排除误匹配：标题里不含句读 / 不以句号收尾（正文被当成标题）。
    // 用户反馈「目录识别过于松垮」：以句号收尾的整句一律不是标题，
    // 不管多短（「第三章正文，故事继续往下走。」就是正文）。
    if (line.endsWith('。') || line.endsWith('.')) return false;
    if (_sentencePunctCount(line) > 2) return false;
    if (line.endsWith('！') || line.endsWith('？')) {
      // 短标题偶尔带问号（「第一章 谁在那里？」），长句基本是正文
      return line.length <= 16;
    }
    return true;
  }

  /// 行首是否带「正文缩进」（2 个全角空格 / 4 个半角空格起步）。
  ///
  /// 必须用未 trim 的原始行判断：正文首行缩进在 `trim()` 后就看不出来了，
  /// 这正是旧实现「目录过于松垮」的原因。
  static bool _hasBodyIndent(String line) {
    var fullWidth = 0;
    var halfWidth = 0;
    for (var i = 0; i < line.length && i < 8; i++) {
      final c = line.codeUnitAt(i);
      if (c == 0x3000) {
        fullWidth++;
      } else if (c == 0x20 || c == 0x09) {
        halfWidth++;
      } else {
        break;
      }
    }
    return fullWidth >= 2 || halfWidth >= 4;
  }

  static int _sentencePunctCount(String line) {
    var n = 0;
    for (var i = 0; i < line.length; i++) {
      if (_sentencePunct.contains(line[i])) n++;
    }
    return n;
  }

  static String _normalizeTitle(String line) {
    var t = line.replaceAll(RegExp(r'[ \t　]+'), ' ').trim();
    if (t.length > maxTitleLength) t = t.substring(0, maxTitleLength);
    return t;
  }

  // ---------- 编码探测 ----------

  static List<ChapterRefLike> _splitWithPattern(String text, String pattern) {
    RegExp re;
    try {
      re = RegExp(pattern, multiLine: true);
    } catch (_) {
      return const [];
    }
    final markers = <_Marker>[];
    for (final m in re.allMatches(text)) {
      final rawTitle = (m.group(0) ?? '').trim();
      if (rawTitle.isEmpty || rawTitle.length > 60) continue;
      markers.add(_Marker(title: _normalizeTitle(rawTitle), start: m.start));
    }
    if (markers.length < 2) return const [];
    final refs = <ChapterRefLike>[];
    if (markers.first.start > 400) {
      refs.add(ChapterRefLike(title: '开始', start: 0, end: markers.first.start));
    }
    for (var i = 0; i < markers.length; i++) {
      final cur = markers[i];
      final end = i + 1 < markers.length ? markers[i + 1].start : text.length;
      refs.add(ChapterRefLike(title: cur.title, start: cur.start, end: end));
    }
    return refs;
  }

  /// 探测并解码字节：若传入 [forceCharset]（如 `utf-8`/`gbk`/`utf-16le`/`utf-16be`）优先强制解码；
  /// 否则自动按 BOM → UTF-8 → UTF-16 → GBK → UTF-8(容错) 顺序探测。
  static ({String text, String encoding}) decodeBytes(
    Uint8List bytes, {
    String? forceCharset,
  }) {
    final forced = (forceCharset ?? '').trim().toLowerCase();
    if (forced.isNotEmpty && forced != 'auto') {
      if (forced == 'utf-8' || forced == 'utf8') {
        return (
          text: utf8.decode(bytes, allowMalformed: true),
          encoding: 'utf-8',
        );
      }
      if (forced == 'gbk' || forced == 'gb2312' || forced == 'gb18030') {
        return (text: gbk.decode(bytes, allowMalformed: true), encoding: 'gbk');
      }
      if (forced == 'utf-16le') {
        return (
          text: _decodeUtf16(bytes, littleEndian: true),
          encoding: 'utf-16le',
        );
      }
      if (forced == 'utf-16be') {
        return (
          text: _decodeUtf16(bytes, littleEndian: false),
          encoding: 'utf-16be',
        );
      }
    }
    // BOM
    if (bytes.length >= 3 &&
        bytes[0] == 0xEF &&
        bytes[1] == 0xBB &&
        bytes[2] == 0xBF) {
      return (
        text: utf8.decode(bytes.sublist(3), allowMalformed: true),
        encoding: 'utf-8',
      );
    }
    if (bytes.length >= 2 && bytes[0] == 0xFF && bytes[1] == 0xFE) {
      return (
        text: _decodeUtf16(bytes.sublist(2), littleEndian: true),
        encoding: 'utf-16le',
      );
    }
    if (bytes.length >= 2 && bytes[0] == 0xFE && bytes[1] == 0xFF) {
      return (
        text: _decodeUtf16(bytes.sublist(2), littleEndian: false),
        encoding: 'utf-16be',
      );
    }

    // 严格 UTF-8
    try {
      return (text: utf8.decode(bytes), encoding: 'utf-8');
    } catch (_) {
      // 继续探测
    }

    // UTF-16 无 BOM（大量 \x00 交替）
    if (_looksLikeUtf16(bytes)) {
      final le = _decodeUtf16(bytes, littleEndian: true);
      final be = _decodeUtf16(bytes, littleEndian: false);
      final leBad = _badRatio(le);
      final beBad = _badRatio(be);
      if (leBad <= beBad) return (text: le, encoding: 'utf-16le');
      return (text: be, encoding: 'utf-16be');
    }

    // GBK 与 UTF-8 容错坏字符对比：哪怕个别字节异常也优先选中坏字符更少的编码
    String? gbkText;
    try {
      gbkText = gbk.decode(bytes, allowMalformed: true);
    } catch (_) {
      gbkText = null;
    }
    final utf8Text = utf8.decode(bytes, allowMalformed: true);
    if (gbkText != null) {
      final gbkBad = _replacementCount(gbkText);
      final utf8Bad = _replacementCount(utf8Text);
      if (gbkBad == 0 || gbkBad < utf8Bad) {
        return (text: gbkText, encoding: 'gbk');
      }
    }

    return (text: utf8Text, encoding: 'utf-8');
  }

  static int _replacementCount(String text) {
    final limit = text.length > 65536 ? 65536 : text.length;
    var count = 0;
    for (var i = 0; i < limit; i++) {
      if (text.codeUnitAt(i) == 0xFFFD) count++;
    }
    return count;
  }

  static bool _looksLikeUtf16(Uint8List bytes) {
    if (bytes.length < 16) return false;
    final sample = bytes.length > 512 ? 512 : bytes.length;
    var zeros = 0;
    for (var i = 0; i < sample; i++) {
      if (bytes[i] == 0) zeros++;
    }
    return zeros > sample * 0.25;
  }

  static String _decodeUtf16(Uint8List bytes, {required bool littleEndian}) {
    final codeUnits = <int>[];
    for (var i = 0; i + 1 < bytes.length; i += 2) {
      codeUnits.add(
        littleEndian
            ? bytes[i] | (bytes[i + 1] << 8)
            : (bytes[i] << 8) | bytes[i + 1],
      );
    }
    return String.fromCharCodes(codeUnits);
  }

  static double _badRatio(String text) {
    if (text.isEmpty) return 1;
    var bad = 0;
    final len = text.length > 500 ? 500 : text.length;
    for (var i = 0; i < len; i++) {
      final c = text.codeUnitAt(i);
      // 控制字符（除常见空白）视为坏字符
      if (c < 0x20 && c != 0x0A && c != 0x0D && c != 0x09) bad++;
    }
    return bad / len;
  }
}

class _Marker {
  _Marker({required this.title, required this.start});

  final String title;
  final int start;
}
