import 'legacy_shelf.dart' show parseLegacyShelf;

// 「阅读」(legado) 备份导入：解析备份 → 秒速以空壳书加入书架。
//
// 不在导入阶段逐本联网搜索书源（书源成百上千时会导致整批导入卡死数十分钟）。
// 仅保存书目元数据与阅读进度；用户点开任意空壳书时会自动触发换源搜索并续读原进度。
//
// 这个文件刻意不依赖 BuildContext：解析、匹配、导入都是可单测的纯逻辑，
// 页面只负责收集路径、展示进度和结果。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../source/online_repo.dart' show normalizeSearchText;
import '../source/source_store.dart';
import 'book_store.dart';
import 'models.dart';

/// legado 备份里的一本书：只保留导入真正用得上的字段。
class LegadoBook {
  const LegadoBook({
    required this.name,
    this.author = '',
    this.bookUrl = '',
    this.origin = '',
    this.originName = '',
    this.durChapterIndex = 0,
    this.durChapterTitle = '',
    this.intro = '',
    this.coverUrl = '',
    this.latestChapterTitle = '',
    this.durChapterPos = 0,
    this.durChapterTime = 0,
    this.bookType = 0,
    this.tocUrl = '',
  });

  final String name;
  final String author;

  /// 备份里记录的正文地址 / 来源地址。
  ///
  /// 不直接复用（见文件头注释），留着是为了排查「这本书到底来自哪个源」。
  final String bookUrl;
  final String origin;

  /// 备份里记录的来源名，用户对「我在哪个源看的」更有印象。
  final String originName;

  /// 读到第几章（0 起）。目录可能比备份时短，入架前要夹到范围内。
  final int durChapterIndex;
  final String durChapterTitle;
  final String intro;
  final String coverUrl;
  final String latestChapterTitle;
  final int durChapterPos;
  final int durChapterTime;
  final int bookType;
  final String tocUrl;

  @override
  String toString() => 'LegadoBook($name / $author)';
}

/// 读取备份文件的结果：成功时 [books] 非空，失败时 [error] 是给用户看的中文原因。
class LegadoBackupRead {
  const LegadoBackupRead({this.books = const [], this.error});

  final List<LegadoBook> books;
  final String? error;

  bool get ok => error == null;
}

/// 一次导入的统计结果。
class LegadoImportResult {
  const LegadoImportResult({
    this.imported = 0,
    this.skipped = 0,
    this.failed = 0,
    this.failures = const [],
  });

  /// 成功入架的本数。
  final int imported;

  /// 书架里已经有的本数（按归一化书名 / 正文地址判重）。
  final int skipped;

  final int failed;

  /// 每本失败的原因，形如「《书名》：书源里没搜到对得上的书」。
  final List<String> failures;
}

/// legado 备份导入器。
///
/// 单次导入是无状态的一次性任务，所以不需要持有任何字段。
class LegadoImporter {
  const LegadoImporter();

  /// 备份文件读取上限。
  ///
  /// 超过这个体积基本不可能是书目 json（更可能是整库备份或别的文件），
  /// 而且一次性读进内存会直接把低端机顶掉，所以先看大小再读。
  static const int maxBackupBytes = 20 * 1024 * 1024;

  /// 候选书的合格线：书名完全一致是 100，包含是 60。
  ///
  /// 低于这条线宁可不导——同名不同书（各种「同人」「番外」）塞进书架，
  /// 用户读起来更难受。
  static const int matchThreshold = 60;

  /// 解析 legado 备份 json，返回书目清单。
  ///
  /// 备份是别的 App 导出的，字段类型、BOM、空数组都不可信，所以全程宽松处理：
  /// 读不出来就返回空列表，让页面给出「确认是不是备份文件」的提示。
  static List<LegadoBook> parseBackup(String jsonText) {
    // BOM 是「文件能打开、json 解析却报错」的经典坑（经 PC 中转过的备份常带）。
    var text = jsonText.trim();
    while (text.startsWith('\uFEFF')) {
      text = text.substring(1).trimLeft();
    }
    if (text.isEmpty) return const [];

    Object? decoded;
    try {
      decoded = jsonDecode(text);
    } on FormatException {
      return const [];
    }
    // 顶层必须是对象；数组 / 字符串 / 数字都不是我们认识的备份格式。
    final rawBooks = decoded is List
        ? decoded
        : decoded is Map
        ? decoded['books']
        : null;
    if (rawBooks is! List) return const [];

    final books = <LegadoBook>[];
    for (final raw in rawBooks) {
      if (raw is! Map) continue; // 混杂了脏数据项就跳过，别连累其它书
      final name = _textOf(raw['name']);
      // 没名字的书既没法匹配也没法显示，跳过。
      if (name.isEmpty) continue;
      books.add(
        LegadoBook(
          name: name,
          author: _textOf(raw['author']),
          bookUrl: _textOf(raw['bookUrl']),
          origin: _textOf(raw['origin']),
          originName: _textOf(raw['originName']),
          durChapterIndex: _intOf(raw['durChapterIndex']),
          durChapterTitle: _textOf(raw['durChapterTitle']),
          intro: _textOf(raw['intro']),
          coverUrl: _textOf(raw['coverUrl']),
          latestChapterTitle: _textOf(raw['latestChapterTitle']),
          durChapterPos: _intOf(raw['durChapterPos']),
          durChapterTime: _intOf(raw['durChapterTime']),
          bookType: _intOf(raw['type']),
          tocUrl: _textOf(raw['tocUrl']),
        ),
      );
    }
    return books;
  }

  /// 给一个搜索候选打分，用来从一堆同名 / 相似结果里挑最像的那本。
  ///
  /// 分数只用来**排序 + 过阈值**，不代表真实相似度：
  /// 书名归一化后相等 100，互相包含 60，作者一致再加 30。
  static int matchScore(
    LegadoBook target, {
    required String name,
    required String author,
  }) {
    final targetName = normalizeSearchText(target.name);
    final otherName = normalizeSearchText(name);
    var score = 0;
    if (targetName.isNotEmpty && otherName.isNotEmpty) {
      if (targetName == otherName) {
        score = 100;
      } else if (otherName.contains(targetName) ||
          targetName.contains(otherName)) {
        // 源站爱给书名加「（完结）」「最新章节」之类的尾巴，也算同一个。
        score = 60;
      }
    }
    final targetAuthor = normalizeSearchText(target.author);
    final otherAuthor = normalizeSearchText(author);
    // 空作者不算「相等」，否则两本都没填作者的书会被误加成。
    // 书名完全没对上时这 30 分也过不了阈值，所以放心直接加。
    if (targetAuthor.isNotEmpty &&
        otherAuthor.isNotEmpty &&
        targetAuthor == otherAuthor) {
      score += 30;
    }
    return score;
  }

  /// 从用户输入的路径读备份文件，并把常见失败翻译成中文提示。
  ///
  /// 页面拿到 [LegadoBackupRead.error] 直接展示即可，不用自己判断文件系统状态。
  static Future<LegadoBackupRead> readBackupFile(String path) async {
    var raw = path.trim();
    if (raw.isEmpty) {
      return const LegadoBackupRead(error: '先填一下备份文件的路径吧～');
    }
    // 从文件管理器「复制路径」常常带 file:// 前缀或引号，先洗掉再打开。
    if (raw.startsWith('file://')) raw = raw.substring(7);
    raw = raw.replaceAll('"', '').replaceAll("'", '').trim();
    final file = File(raw);
    try {
      if (!await file.exists()) {
        return LegadoBackupRead(error: '没找到 $raw，看看路径是不是写错了～');
      }
      final length = await file.length();
      if (length > maxBackupBytes) {
        final mb = (length / 1024 / 1024).toStringAsFixed(1);
        return LegadoBackupRead(
          error: '这个文件有 $mb MB，太大了，应该不是 legado 的备份 json 吧？',
        );
      }
      final bytes = await file.readAsBytes();
      String text;
      try {
        text = raw.toLowerCase().endsWith(".zip")
            ? jsonEncode({"books": parseLegacyShelf(bytes)})
            : utf8.decode(bytes);
      } on FormatException {
        return const LegadoBackupRead(error: '备份不是 UTF-8 编码，暂时读不了');
      }
      final books = parseBackup(text);
      if (books.isEmpty) {
        return const LegadoBackupRead(
          error: '这个文件里没读到书的记录，确认是 legado 导出的备份 json 吗？',
        );
      }
      return LegadoBackupRead(books: books);
    } on FileSystemException catch (e) {
      // 常见于没给「所有文件访问」权限，或路径指向了别的 App 的私有目录。
      final reason = (e.message).trim();
      return LegadoBackupRead(error: '读文件失败：$reason');
    }
  }

  /// 秒速把这批书作为空壳书写入书架（零联网请求）。
  ///
  /// 按归一化书名与书页地址去重；保留作者、简介、来源名与阅读进度，
  /// 用户点开书籍时再自动触发换源搜索并绑定目录。
  Future<LegadoImportResult> importBooks({
    required List<LegadoBook> books,
    required BookStore shelf,
    SourceStore? sources,
    void Function(int done, int total, String title)? onProgress,
  }) async {
    final total = books.length;
    if (total == 0) return const LegadoImportResult();

    final knownNames = <String>{
      for (final book in shelf.books) normalizeSearchText(book.title),
    };
    final knownPaths = <String>{
      for (final book in shelf.books)
        if (book.format == BookFormat.online) book.path,
    };

    var imported = 0;
    var skipped = 0;
    var doneCount = 0;
    final toAdd = <Book>[];

    for (final target in books) {
      final key = normalizeSearchText(target.name);
      final rawUrl = target.bookUrl.trim();
      final path = rawUrl.isNotEmpty
          ? rawUrl
          : 'shell://${Uri.encodeComponent(target.name)}/${Uri.encodeComponent(target.author)}';
      if (knownNames.contains(key) || knownPaths.contains(path)) {
        skipped++;
      } else {
        final chapterHint = target.durChapterTitle.isNotEmpty
            ? target.durChapterTitle
            : target.latestChapterTitle;
        toAdd.add(
          Book(
            id: Book.newId(),
            title: target.name,
            author: target.author,
            format: BookFormat.online,
            path: path,
            sourceUrl: null,
            originName: target.originName,
            tocUrl: target.tocUrl,
            chapters: const [],
            storedChapterCount: 0,
            chapterIndex: target.durChapterIndex < 0
                ? 0
                : target.durChapterIndex,
            charOffset: target.durChapterPos < 0 ? 0 : target.durChapterPos,
            lastReadAt: target.durChapterTime > 0 ? target.durChapterTime : 0,
            intro: target.intro,
            latestChapterTitle: chapterHint,
            bookType: target.bookType,
            mangaMode: target.bookType == 2,
            coverPath: null,
            generatedCover: true,
          ),
        );
        knownNames.add(key);
        knownPaths.add(path);
        imported++;
      }
      doneCount++;
      onProgress?.call(doneCount, total, target.name);
    }

    if (toAdd.isNotEmpty) {
      await shelf.addOnlineBatch(toAdd);
    }

    return LegadoImportResult(
      imported: imported,
      skipped: skipped,
      failed: 0,
      failures: const [],
    );
  }
}

/// 宽松取字符串：备份里字段类型经常不对（数字、null、对象都有），不能直接 as。
String _textOf(Object? value) {
  if (value is String) return value.trim();
  if (value is num || value is bool) return value.toString();
  return '';
}

/// 宽松取整数：字符串数字（"12"）、浮点（12.0）都认，认不出给 0。
int _intOf(Object? value) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  if (value is String) {
    final text = value.trim();
    return int.tryParse(text) ?? double.tryParse(text)?.toInt() ?? 0;
  }
  return 0;
}
