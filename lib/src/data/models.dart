import 'dart:math';

import 'file_scan.dart';

/// 书籍格式。
enum BookFormat { txt, epub, online, ebook, pdf }

/// 章节引用（TXT 用字符偏移；EPUB 用 zip 条目路径）。
class ChapterRef {
  ChapterRef({
    required this.title,
    this.start,
    this.end,
    this.href,
    this.charCount = 0,
  });

  String title;

  /// TXT：章节起始字符偏移。
  final int? start;

  /// TXT：章节结束字符偏移（不含）。
  final int? end;

  /// EPUB：zip 内条目路径。
  final String? href;

  /// 章节字数（导入时计算）。
  int charCount;

  int get span => (end ?? start ?? 0) - (start ?? 0);

  factory ChapterRef.fromJson(Map<String, dynamic> json) => ChapterRef(
    title: json['title'] as String? ?? '',
    start: (json['start'] as num?)?.toInt(),
    end: (json['end'] as num?)?.toInt(),
    href: json['href'] as String?,
    charCount: (json['charCount'] as num?)?.toInt() ?? 0,
  );

  Map<String, dynamic> toJson() => {
    'title': title,
    'start': start,
    'end': end,
    'href': href,
    'charCount': charCount,
  };
}

/// 书架里的书籍。
class Book {
  Book({
    required this.id,
    required this.title,
    this.author = '',
    required this.format,
    required this.path,
    this.sourceUrl,
    this.coverPath,
    this.generatedCover = true,
    this.intro = '',
    List<ChapterRef>? chapters,
    this.storedChapterCount = 0,
    this.totalChars = 0,
    this.chapterIndex = 0,
    this.charOffset = 0,
    int? addedAt,
    int? lastReadAt,
    this.finished = false,
    this.group = '',
    this.pinned = false,
    this.originName = '',
    this.tocUrl = '',
    this.latestChapterTitle = '',
    this.unreadCount = 0,
    this.bookType = 0,
    this.tocRegex = '',
    this.charset = '',
    this.useReplace = true,
    this.delSameTitle = false,
    this.reSegment = false,
    this.reverseContent = false,
    this.mangaMode = false,
  }) : chapters = chapters == null ? [] : List<ChapterRef>.from(chapters),
       addedAt = addedAt ?? DateTime.now().millisecondsSinceEpoch,
       lastReadAt = lastReadAt ?? 0;

  final String id;
  String title;
  String author;
  final BookFormat format;

  /// 书籍源文件绝对路径（在线书籍时为书页地址；换源时可更新）。
  String path;

  /// 在线书籍：来源书源地址（bookSourceUrl；换源时可更新）。
  String? sourceUrl;

  /// 封面图片路径（EPUB 提取后缓存的文件）。
  String? coverPath;

  /// 无封面文件时使用程序生成的渐变封面。
  bool generatedCover;

  String intro;

  final List<ChapterRef> chapters;

  /// SQLite 懒加载时记住已存章节数，未水合完整目录前也能正确显示书架进度与章节数。
  int storedChapterCount;

  /// 全书总字数（按章节 charCount 汇总）。
  int totalChars;

  /// 阅读进度：章节序号。
  int chapterIndex;

  /// 阅读进度：章节内字符偏移（与排版设置无关）。
  int charOffset;

  int addedAt;
  int lastReadAt;
  bool finished;

  /// 书架分组名（'' = 未分组）。
  ///
  /// 用户反馈：「书架里的书籍可以分组吗自定义分组」——按用户自定义的
  /// 分组名归类，分组只是书签性质，不移动文件。
  String group;

  /// 是否置顶在书架最前。
  bool pinned;

  /// 来源书源名称（Legado `originName`）。
  String originName;

  /// 独立目录地址（Legado `tocUrl`）。
  String tocUrl;

  /// 最新章节名（用于书架更新提示）。
  String latestChapterTitle;

  /// 未读更新章数（书架角标）。
  int unreadCount;

  /// 书籍类型：0=文本，1=有声，2=漫画/图片。
  int bookType;

  /// 单书 TXT 目录正则规则（为空则走自动识别/默认规则）。
  String tocRegex;

  /// 单书手动字符编码（为空则自动探测）。
  String charset;

  /// 单书是否启用净化替换规则。
  bool useReplace;

  /// 是否移除正文首行重复章节标题。
  bool delSameTitle;

  /// 是否对正文进行智能重分段。
  bool reSegment;

  /// 是否反转正文显示顺序（阅读 3.0 兼容）。
  bool reverseContent;

  /// 是否强制使用漫画浏览模式。
  bool mangaMode;

  static final Random _rnd = Random();

  static String newId() =>
      '${DateTime.now().microsecondsSinceEpoch.toRadixString(36)}'
      '${_rnd.nextInt(1 << 30).toRadixString(36)}';

  int get chapterCount =>
      chapters.isNotEmpty ? chapters.length : storedChapterCount;

  int get safeChapterIndex {
    final total = chapterCount;
    if (total == 0) return 0;
    return chapterIndex.clamp(0, total - 1).toInt();
  }

  ChapterRef? get chapter =>
      chapters.isEmpty ? null : chapters[safeChapterIndex];

  /// 阅读进度 0~1。
  double get progress {
    if (finished) return 1;
    final total = chapterCount;
    if (total == 0) return 0;
    if (chapters.isEmpty) {
      return (safeChapterIndex / total).clamp(0.0, 1.0).toDouble();
    }
    final ch = chapters[safeChapterIndex];
    final local = ch.charCount > 0 ? charOffset / ch.charCount : 0.0;
    return ((safeChapterIndex + local.clamp(0.0, 1.0)) / total)
        .clamp(0.0, 1.0)
        .toDouble();
  }

  /// 按全书章节进度 `0~1` 解析目标章节与章内字符偏移（兼容在线书 `totalChars == 0`）。
  ({int chapterIndex, int charOffset})? resolveProgressTarget(double progress) {
    final count = chapterCount;
    if (count <= 0) return null;
    final clamped = progress.clamp(0.0, 1.0);
    if (clamped >= 1.0) {
      final lastIdx = count - 1;
      final lastChars = lastIdx < chapters.length
          ? chapters[lastIdx].charCount
          : 0;
      return (chapterIndex: lastIdx, charOffset: lastChars > 0 ? lastChars : 0);
    }
    final exact = clamped * count;
    final idx = exact.floor().clamp(0, count - 1);
    final localFrac = (exact - idx).clamp(0.0, 1.0);
    final chars = idx < chapters.length ? chapters[idx].charCount : 0;
    final offset = chars > 0 ? (localFrac * chars).round().clamp(0, chars) : 0;
    return (chapterIndex: idx, charOffset: offset);
  }

  /// 已读字数（估算）。
  int get readChars {
    var n = 0;
    for (var i = 0; i < safeChapterIndex && i < chapters.length; i++) {
      n += chapters[i].charCount;
    }
    return n + charOffset;
  }

  /// 是否为尚未绑定书源与目录的在线空壳书（如从阅读备份极速导入的书目）。
  bool get isOnlineShell =>
      format == BookFormat.online &&
      (path.startsWith('shell://') ||
          (chapters.isEmpty && storedChapterCount <= 0));

  String get formatLabel => switch (format) {
    BookFormat.txt => 'TXT',
    BookFormat.epub => 'EPUB',
    BookFormat.online =>
      isOnlineShell
          ? '待换源'
          : bookType == 1
          ? '有声'
          : (bookType == 2 || mangaMode)
          ? '漫画'
          : '在线',
    BookFormat.pdf => 'PDF',
    BookFormat.ebook => () {
      final ext = pathExtension(path).toUpperCase();
      return ext.isEmpty ? 'EBOOK' : ext;
    }(),
  };

  String get progressLabel => '${(progress * 100).round()}%';

  factory Book.fromJson(Map<String, dynamic> json) {
    final chapters = <ChapterRef>[];
    final raw = json['chapters'];
    if (raw is List) {
      for (final item in raw) {
        if (item is Map) {
          chapters.add(ChapterRef.fromJson(Map<String, dynamic>.from(item)));
        }
      }
    }
    return Book(
      id: json['id'] as String? ?? newId(),
      title: json['title'] as String? ?? '未命名',
      author: json['author'] as String? ?? '',
      format: switch (json['format'] as String?) {
        'epub' => BookFormat.epub,
        'online' => BookFormat.online,
        'ebook' => BookFormat.ebook,
        'pdf' => BookFormat.pdf,
        _ => BookFormat.txt,
      },
      path: json['path'] as String? ?? '',
      sourceUrl: json['sourceUrl'] as String?,
      coverPath: json['coverPath'] as String?,
      generatedCover: json['generatedCover'] as bool? ?? true,
      intro: json['intro'] as String? ?? '',
      chapters: chapters,
      totalChars: (json['totalChars'] as num?)?.toInt() ?? 0,
      chapterIndex: (json['chapterIndex'] as num?)?.toInt() ?? 0,
      charOffset: (json['charOffset'] as num?)?.toInt() ?? 0,
      addedAt: (json['addedAt'] as num?)?.toInt(),
      lastReadAt: (json['lastReadAt'] as num?)?.toInt(),
      finished: json['finished'] as bool? ?? false,
      group: json['group'] as String? ?? '',
      pinned: json['pinned'] as bool? ?? false,
      originName: json['originName'] as String? ?? '',
      tocUrl: json['tocUrl'] as String? ?? '',
      latestChapterTitle: json['latestChapterTitle'] as String? ?? '',
      unreadCount: (json['unreadCount'] as num?)?.toInt() ?? 0,
      bookType: (json['bookType'] as num?)?.toInt() ?? 0,
      tocRegex: json['tocRegex'] as String? ?? '',
      charset: json['charset'] as String? ?? '',
      useReplace: json['useReplace'] as bool? ?? true,
      delSameTitle: json['delSameTitle'] as bool? ?? false,
      reSegment: json['reSegment'] as bool? ?? false,
      reverseContent: json['reverseContent'] as bool? ?? false,
      mangaMode: json['mangaMode'] as bool? ?? false,
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'title': title,
    'author': author,
    'format': format.name,
    'path': path,
    'sourceUrl': sourceUrl,
    'coverPath': coverPath,
    'generatedCover': generatedCover,
    'intro': intro,
    'chapters': chapters.map((c) => c.toJson()).toList(),
    'totalChars': totalChars,
    'chapterIndex': chapterIndex,
    'charOffset': charOffset,
    'addedAt': addedAt,
    'lastReadAt': lastReadAt,
    'finished': finished,
    'group': group,
    'pinned': pinned,
    'originName': originName,
    'tocUrl': tocUrl,
    'latestChapterTitle': latestChapterTitle,
    'unreadCount': unreadCount,
    'bookType': bookType,
    'tocRegex': tocRegex,
    'charset': charset,
    'useReplace': useReplace,
    'delSameTitle': delSameTitle,
    'reSegment': reSegment,
    'reverseContent': reverseContent,
    'mangaMode': mangaMode,
  };
}
