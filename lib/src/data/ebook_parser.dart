import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html_parser;
import 'package:xml/xml.dart';

import 'txt_parser.dart';

/// 解析多格式电子书（MOBI / AZW3 / FB2 / MD / HTML）的异常，携带中文用户提示。
class EbookException implements Exception {
  EbookException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// 解析后的电子书章节。
class EbookChapter {
  const EbookChapter({required this.title, required this.text});

  final String title;
  final String text;
}

/// 多格式电子书解析结果。
class EbookParseResult {
  const EbookParseResult({
    this.title = '',
    this.author = '',
    this.intro = '',
    required this.chapters,
    this.coverBytes,
    this.coverExtension,
  });

  final String title;
  final String author;
  final String intro;
  final List<EbookChapter> chapters;
  final Uint8List? coverBytes;
  final String? coverExtension;
}

/// 纯 Dart 多格式电子书解析器（支持 MOBI / AZW / AZW3 / FB2 / Markdown / HTML）。
class EbookParser {
  EbookParser._();

  /// 按扩展名分发解析字节流。
  static EbookParseResult parseBytes(
    Uint8List bytes, {
    required String extension,
  }) {
    final ext = extension.toLowerCase();
    return switch (ext) {
      'md' || 'markdown' => _parseMarkdown(bytes),
      'html' || 'htm' => _parseHtml(bytes),
      'fb2' => _parseFb2(bytes),
      'mobi' || 'azw' || 'azw3' => _parseMobi(bytes),
      _ => throw EbookException('不支持的格式 .$ext'),
    };
  }

  // ---------- Markdown ----------

  static EbookParseResult _parseMarkdown(Uint8List bytes) {
    final decoded = TxtParser.decodeBytes(bytes).text;
    final clean = decoded.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
    final headingRe = RegExp(r'^(#{1,3})\s+(.+?)\s*#*\s*$');

    final lines = clean.split('\n');
    String docTitle = '';
    final chapters = <EbookChapter>[];
    String currentTitle = '开始';
    final buf = StringBuffer();

    void flushChapter() {
      final body = buf.toString().trim();
      buf.clear();
      if (body.isNotEmpty) {
        chapters.add(EbookChapter(title: currentTitle, text: body));
      }
    }

    for (final rawLine in lines) {
      final line = rawLine.trimRight();
      final m = headingRe.firstMatch(line);
      if (m != null) {
        final heading = _stripMarkdownInline(m.group(2)!).trim();
        if (docTitle.isEmpty && m.group(1) == '#') {
          docTitle = heading;
        }
        if (heading.isNotEmpty) {
          flushChapter();
          currentTitle = heading;
          continue;
        }
      }
      final plain = _stripMarkdownInline(line);
      if (plain.isNotEmpty) {
        buf.writeln(plain);
      }
    }
    flushChapter();

    if (chapters.length >= 2) {
      return EbookParseResult(title: docTitle, chapters: chapters);
    }
    final joined = chapters.map((c) => c.text).join('\n');
    return EbookParseResult(
      title: docTitle,
      chapters: _splitPlainTextToChapters(joined.isEmpty ? clean : joined),
    );
  }

  static String _stripMarkdownInline(String line) {
    return line
        .replaceAll(RegExp(r'!\[[^\]]*\]\([^)]*\)'), '')
        .replaceAllMapped(RegExp(r'\[([^\]]+)\]\([^)]*\)'), (m) => m.group(1)!)
        .replaceAll(RegExp(r'[*_`~]+'), '')
        .replaceFirst(RegExp(r'^>\s*'), '')
        .trim();
  }

  // ---------- HTML ----------

  static EbookParseResult _parseHtml(Uint8List bytes) {
    final raw = TxtParser.decodeBytes(bytes).text;
    final titleMatch = RegExp(
      r'<title[^>]*>(.*?)</title>',
      caseSensitive: false,
      dotAll: true,
    ).firstMatch(raw);
    final title = titleMatch == null
        ? ''
        : _decodeHtmlEntities(
            titleMatch.group(1)!.replaceAll(RegExp(r'<[^>]+>'), ''),
          ).trim();
    final plain = _htmlToText(raw);
    return EbookParseResult(
      title: title,
      chapters: _splitPlainTextToChapters(plain),
    );
  }

  // ---------- FictionBook2 (.fb2) ----------

  static EbookParseResult _parseFb2(Uint8List bytes) {
    final xmlText = TxtParser.decodeBytes(bytes).text;
    final XmlDocument doc;
    try {
      doc = XmlDocument.parse(xmlText);
    } on XmlException catch (e) {
      throw EbookException('FB2 文件 XML 结构损坏：${e.message}');
    }

    String title = '';
    String author = '';
    String intro = '';
    String? coverId;

    final titleInfo = doc.findAllElements('title-info').firstOrNull;
    if (titleInfo != null) {
      title =
          titleInfo.findElements('book-title').firstOrNull?.innerText.trim() ??
          '';
      final authorEl = titleInfo.findElements('author').firstOrNull;
      if (authorEl != null) {
        final parts = [
          authorEl.findElements('first-name').firstOrNull?.innerText.trim() ??
              '',
          authorEl.findElements('middle-name').firstOrNull?.innerText.trim() ??
              '',
          authorEl.findElements('last-name').firstOrNull?.innerText.trim() ??
              '',
        ].where((p) => p.isNotEmpty).toList();
        author = parts.join(' ');
        if (author.isEmpty) {
          author =
              authorEl.findElements('nickname').firstOrNull?.innerText.trim() ??
              '';
        }
      }
      final anno = titleInfo.findElements('annotation').firstOrNull;
      if (anno != null) {
        intro = _fb2TextOf(anno);
      }
      final coverImg = titleInfo
          .findElements('coverpage')
          .firstOrNull
          ?.findAllElements('image')
          .firstOrNull;
      if (coverImg != null) {
        for (final attr in coverImg.attributes) {
          if (attr.name.local == 'href' && attr.value.startsWith('#')) {
            coverId = attr.value.substring(1);
            break;
          }
        }
      }
    }

    Uint8List? coverBytes;
    String? coverExt;
    if (coverId != null && coverId.isNotEmpty) {
      for (final bin in doc.findAllElements('binary')) {
        if (bin.getAttribute('id') == coverId) {
          try {
            final cleanB64 = bin.innerText.replaceAll(RegExp(r'\s+'), '');
            coverBytes = base64Decode(cleanB64);
            final ct = (bin.getAttribute('content-type') ?? '').toLowerCase();
            coverExt = ct.contains('png') ? 'png' : 'jpg';
          } catch (_) {}
          break;
        }
      }
    }

    final chapters = <EbookChapter>[];
    final body = doc.findAllElements('body').firstOrNull;
    if (body != null) {
      for (final section in body.findElements('section')) {
        _collectFb2Sections(section, chapters);
      }
    }
    if (chapters.isEmpty) {
      final fallback = body == null ? '' : _fb2TextOf(body);
      chapters.addAll(_splitPlainTextToChapters(fallback));
    }

    return EbookParseResult(
      title: title,
      author: author,
      intro: intro,
      chapters: chapters,
      coverBytes: coverBytes,
      coverExtension: coverExt,
    );
  }

  static void _collectFb2Sections(XmlElement section, List<EbookChapter> out) {
    final titleEl = section.findElements('title').firstOrNull;
    final heading = titleEl == null
        ? '第 ${out.length + 1} 节'
        : titleEl
              .findAllElements('p')
              .map((e) => e.innerText.trim())
              .where((s) => s.isNotEmpty)
              .join(' ');

    final subSections = section.findElements('section').toList();
    if (subSections.isEmpty) {
      final buf = StringBuffer();
      for (final child in section.children) {
        if (child is XmlElement && child.name.local != 'title') {
          final text = _fb2TextOf(child);
          if (text.isNotEmpty) buf.writeln(text);
        }
      }
      final body = buf.toString().trim();
      if (body.isNotEmpty) {
        out.add(
          EbookChapter(title: heading.isEmpty ? '章节' : heading, text: body),
        );
      }
      return;
    }

    // 带子节时，先把本节前导段落收一章，再递归子节
    final leadBuf = StringBuffer();
    for (final child in section.children) {
      if (child is XmlElement &&
          child.name.local != 'title' &&
          child.name.local != 'section') {
        final text = _fb2TextOf(child);
        if (text.isNotEmpty) leadBuf.writeln(text);
      }
    }
    final lead = leadBuf.toString().trim();
    if (lead.isNotEmpty) {
      out.add(EbookChapter(title: heading.isEmpty ? '序' : heading, text: lead));
    }
    for (final sub in subSections) {
      _collectFb2Sections(sub, out);
    }
  }

  static String _fb2TextOf(XmlElement el) {
    if (el.name.local == 'p' ||
        el.name.local == 'v' ||
        el.name.local == 'subtitle') {
      return el.innerText.replaceAll(RegExp(r'\s+'), ' ').trim();
    }
    final lines = <String>[];
    for (final p in el.findAllElements('p')) {
      final t = p.innerText.replaceAll(RegExp(r'\s+'), ' ').trim();
      if (t.isNotEmpty) lines.add(t);
    }
    if (lines.isNotEmpty) return lines.join('\n');
    return el.innerText.replaceAll(RegExp(r'\s+'), ' ').trim();
  }

  // ---------- MOBI / AZW / AZW3 (PalmDB + PalmDOC) ----------

  static EbookParseResult _parseMobi(Uint8List bytes) {
    if (bytes.length < 86) {
      throw EbookException('MOBI/AZW 文件过小或格式无效');
    }
    final view = ByteData.sublistView(bytes);
    final numRecords = view.getUint16(76, Endian.big);
    if (numRecords < 2 || 78 + numRecords * 8 > bytes.length) {
      throw EbookException('MOBI/AZW 记录表损坏');
    }

    final offsets = List<int>.generate(
      numRecords,
      (i) => view.getUint32(78 + i * 8, Endian.big),
      growable: false,
    );

    Uint8List recordSlice(int index) {
      final start = offsets[index];
      final end = index + 1 < numRecords ? offsets[index + 1] : bytes.length;
      if (start < 0 || end < start || end > bytes.length) {
        return Uint8List(0);
      }
      return bytes.sublist(start, end);
    }

    final rec0 = recordSlice(0);
    if (rec0.length < 16) {
      throw EbookException('MOBI/AZW 文件头不完整');
    }
    final h = ByteData.sublistView(rec0);
    final compression = h.getUint16(0, Endian.big);
    final textRecordCount = h.getUint16(8, Endian.big);
    final encryption = h.getUint16(12, Endian.big);
    if (encryption != 0) {
      throw EbookException('该电子书受 DRM 加密保护，无法直接导入');
    }
    if (compression == 17480) {
      throw EbookException(
        '暂不支持 HUFF/CDIC 高压缩 MOBI/AZW3，请用 Calibre 转为 EPUB 后导入',
      );
    }
    if (compression != 1 && compression != 2) {
      throw EbookException('不支持的 MOBI 压缩方式（code=$compression）');
    }

    var textEncoding = 0;
    var extraFlags = 0;
    String title = '';
    String author = '';
    String intro = '';

    if (rec0.length >= 32 &&
        String.fromCharCodes(rec0.sublist(16, 20)) == 'MOBI') {
      final mobiHeaderLen = h.getUint32(20, Endian.big);
      textEncoding = h.getUint32(28, Endian.big);
      if (rec0.length >= 92) {
        final fullNameOff = h.getUint32(84, Endian.big);
        final fullNameLen = h.getUint32(88, Endian.big);
        if (fullNameOff > 0 && fullNameOff + fullNameLen <= rec0.length) {
          title = _decodeMobiString(
            rec0.sublist(fullNameOff, fullNameOff + fullNameLen),
            textEncoding,
          ).trim();
        }
      }
      if (mobiHeaderLen >= 228 && rec0.length >= 244) {
        extraFlags = h.getUint16(242, Endian.big);
      }
      final exthFlags = rec0.length >= 132 ? h.getUint32(128, Endian.big) : 0;
      if ((exthFlags & 0x40) != 0) {
        final exthOff = 16 + mobiHeaderLen;
        if (exthOff + 12 <= rec0.length &&
            String.fromCharCodes(rec0.sublist(exthOff, exthOff + 4)) ==
                'EXTH') {
          final count = ByteData.sublistView(
            rec0,
            exthOff + 8,
            exthOff + 12,
          ).getUint32(0, Endian.big);
          var pos = exthOff + 12;
          for (var i = 0; i < count && pos + 8 <= rec0.length; i++) {
            final recType = h.getUint32(pos, Endian.big);
            final recLen = h.getUint32(pos + 4, Endian.big);
            if (recLen < 8 || pos + recLen > rec0.length) break;
            final payload = rec0.sublist(pos + 8, pos + recLen);
            if (recType == 100 && author.isEmpty) {
              author = _decodeMobiString(payload, textEncoding).trim();
            } else if (recType == 103 && intro.isEmpty) {
              intro = _htmlToText(_decodeMobiString(payload, textEncoding));
            } else if (recType == 503) {
              final updated = _decodeMobiString(payload, textEncoding).trim();
              if (updated.isNotEmpty) title = updated;
            }
            pos += recLen;
          }
        }
      }
    }

    final maxTextRec = math.min(textRecordCount, numRecords - 1);
    final rawOut = BytesBuilder(copy: false);
    for (var i = 1; i <= maxTextRec; i++) {
      var slice = recordSlice(i);
      if (slice.isEmpty) continue;
      if (extraFlags != 0) {
        slice = _stripMobiTrailingData(slice, extraFlags);
      }
      if (compression == 1) {
        rawOut.add(slice);
      } else {
        rawOut.add(_decompressPalmDocLz77(slice));
      }
    }

    final textBytes = rawOut.toBytes();
    final decoded = _decodeMobiString(textBytes, textEncoding);
    final plain = _htmlToText(decoded);
    return EbookParseResult(
      title: title,
      author: author,
      intro: intro,
      chapters: _splitPlainTextToChapters(plain),
    );
  }

  static String _decodeMobiString(Uint8List bytes, int encodingCode) {
    if (encodingCode == 65001) {
      return utf8.decode(bytes, allowMalformed: true);
    }
    if (encodingCode == 1252) {
      // Windows-1252 先试 UTF-8（部分无 BOM 源实际存的是 UTF-8），否则 Latin1
      try {
        return utf8.decode(bytes);
      } catch (_) {
        return latin1.decode(bytes, allowInvalid: true);
      }
    }
    return TxtParser.decodeBytes(bytes).text;
  }

  static Uint8List _stripMobiTrailingData(Uint8List data, int flags) {
    var end = data.length;
    // Bit 1..n：每个置位 bit 表示尾部有一个变长长度条目
    var flagBits = flags >> 1;
    while (flagBits != 0 && end > 0) {
      if ((flagBits & 1) != 0) {
        final size = _readTrailingSize(data, end);
        if (size <= 0 || size > end) break;
        end -= size;
      }
      flagBits >>= 1;
    }
    // Bit 0：multibyte overlap flag
    if ((flags & 1) != 0 && end > 0) {
      final overlap = (data[end - 1] & 0x03) + 1;
      if (overlap < end) end -= overlap;
    }
    return end == data.length ? data : data.sublist(0, end);
  }

  static int _readTrailingSize(Uint8List data, int end) {
    var size = 0;
    var shift = 0;
    for (var pos = end - 1; pos >= 0 && shift < 28; pos--) {
      final v = data[pos];
      size |= (v & 0x7F) << shift;
      shift += 7;
      if ((v & 0x80) != 0) return size;
    }
    return 0;
  }

  static Uint8List _decompressPalmDocLz77(Uint8List src) {
    final out = <int>[];
    var i = 0;
    while (i < src.length) {
      final b = src[i++];
      if (b == 0) {
        out.add(0);
      } else if (b >= 1 && b <= 8) {
        final count = math.min(b, src.length - i);
        for (var j = 0; j < count; j++) {
          out.add(src[i++]);
        }
      } else if (b <= 0x7F) {
        out.add(b);
      } else if (b >= 0xC0) {
        out.add(0x20);
        out.add(b ^ 0x80);
      } else {
        // 0x80..0xBF: 2 字节回溯复制
        if (i >= src.length) break;
        final next = src[i++];
        final pair = (b << 8) | next;
        final dist = (pair & 0x3FFF) >> 3;
        final len = (pair & 0x07) + 3;
        if (dist <= 0 || dist > out.length) continue;
        for (var k = 0; k < len; k++) {
          out.add(out[out.length - dist]);
        }
      }
    }
    return Uint8List.fromList(out);
  }

  // ---------- HTML & 纯文本工具 ----------

  static const Set<String> _htmlBlockTags = {
    'p',
    'div',
    'h1',
    'h2',
    'h3',
    'h4',
    'h5',
    'h6',
    'li',
    'ul',
    'ol',
    'tr',
    'table',
    'blockquote',
    'section',
    'article',
    'header',
    'footer',
    'pre',
    'dt',
    'dd',
    'figure',
    'figcaption',
    'hr',
    'mbp:pagebreak',
  };

  static String _htmlToText(String html) {
    final normalized = html.replaceAll(
      RegExp(r'<mbp:pagebreak\s*/?>', caseSensitive: false),
      '<br>',
    );
    final doc = html_parser.parse(normalized);
    final lines = <String>[];
    final buf = StringBuffer();

    void flush() {
      final line = buf
          .toString()
          .replaceAll('\u00A0', ' ')
          .replaceAll(RegExp(r'[ \t\r\n]+'), ' ')
          .trim();
      buf.clear();
      if (line.isNotEmpty) lines.add(line);
    }

    void walk(dom.Node node) {
      if (node is dom.Text) {
        buf.write(node.text);
        return;
      }
      if (node is dom.Element) {
        final name = node.localName?.toLowerCase() ?? '';
        if (name == 'head' || name == 'script' || name == 'style') return;
        if (name == 'br' || name == 'hr') {
          flush();
          return;
        }
        final isBlock = _htmlBlockTags.contains(name);
        if (isBlock) flush();
        for (final child in node.nodes) {
          walk(child);
        }
        if (isBlock) flush();
        return;
      }
      for (final child in node.nodes) {
        walk(child);
      }
    }

    walk(doc);
    flush();
    return lines.join('\n');
  }

  static String _decodeHtmlEntities(String input) {
    var s = input
        .replaceAll('&nbsp;', ' ')
        .replaceAll('&amp;', '&')
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&quot;', '"')
        .replaceAll('&apos;', "'")
        .replaceAll('&#39;', "'")
        .replaceAll('&ldquo;', '“')
        .replaceAll('&rdquo;', '”')
        .replaceAll('&lsquo;', '‘')
        .replaceAll('&rsquo;', '’')
        .replaceAll('&hellip;', '…')
        .replaceAll('&mdash;', '—');
    s = s.replaceAllMapped(RegExp(r'&#(\d+);'), (m) {
      final code = int.tryParse(m.group(1)!);
      return code == null ? m.group(0)! : String.fromCharCode(code);
    });
    s = s.replaceAllMapped(RegExp(r'&#x([0-9a-fA-F]+);'), (m) {
      final code = int.tryParse(m.group(1)!, radix: 16);
      return code == null ? m.group(0)! : String.fromCharCode(code);
    });
    return s;
  }

  static List<EbookChapter> _splitPlainTextToChapters(String plain) {
    final parsed = TxtParser.parseText(plain);
    final out = <EbookChapter>[];
    for (final c in parsed.chapters) {
      final slice = parsed.text
          .substring(
            c.start.clamp(0, parsed.text.length),
            c.end.clamp(0, parsed.text.length),
          )
          .trim();
      if (slice.isEmpty) continue;
      out.add(EbookChapter(title: c.title, text: slice));
    }
    if (out.isEmpty) {
      out.add(EbookChapter(title: '正文', text: parsed.text.trim()));
    }
    return out;
  }
}
