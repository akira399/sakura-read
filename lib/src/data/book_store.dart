import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'persistence.dart';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../core/database/legacy_migrator.dart';
import '../core/database/sakura_database.dart';
import '../features/reader/txt_toc_rule.dart';
import '../features/reader/txt_toc_rule_store.dart';
import '../platform/native_bridge.dart';
import '../platform/pdf_engine.dart';
import '../source/legado_native_engine.dart';
import '../source/online_book_service.dart';
import '../source/source_store.dart';
import 'ebook_parser.dart';
import 'epub_parser.dart';
import 'file_scan.dart';
import 'models.dart';
import 'stats_store.dart';
import 'txt_parser.dart';

/// 导入结果。
class ImportResult {
  ImportResult.ok(Book this.book) : error = null;

  ImportResult.fail(this.error) : book = null;

  final Book? book;
  final String? error;

  bool get success => book != null;
}

/// 书架数据：SQLite 持久化（无数据库实例时回落 JSON）+ 导入 + 阅读进度。
class BookStore extends ChangeNotifier with ReliablePersistence {
  BookStore({AppDirs? dirsOverride, this.database})
    : _dirsOverride = dirsOverride,
      _dirs = dirsOverride;

  /// 进程内共享实例（供备份恢复等独立模块热更新活书架）。
  static BookStore? shared;

  final AppDirs? _dirsOverride;
  SakuraDatabase? database;
  final List<Book> _books = [];
  AppDirs? _dirs;
  File? _file;
  Timer? _saveTimer;
  Future<void> _dbQueue = Future.value();
  bool _isLoading = false;

  bool get isLoading => _isLoading;

  void attachDatabase(SakuraDatabase db) {
    database = db;
  }

  /// 在后台异步水合完成前标记处于加载中，避免首帧闪出空书架插画。
  void markLoadingPending() {
    _isLoading = true;
  }

  List<Book> get books => List.unmodifiable(_books);

  Directory get coverDir =>
      Directory('${_dirs?.files ?? Directory.systemTemp.path}/covers');

  Directory get chapterCacheRoot =>
      Directory('${_dirs?.cache ?? Directory.systemTemp.path}/books');

  Directory chapterCacheDir(String bookId) =>
      Directory('${chapterCacheRoot.path}/$bookId');

  Future<void> load() async {
    if (_dirsOverride == null) shared = this;
    _isLoading = true;
    try {
      _dirs = _dirsOverride ?? await NativeBridge.appDirs();
      _file = File('${_dirs!.files}/library.json');
      final db = database;
      if (db != null) {
        await LegacyMigrator.migrateIfNeeded(db: db, filesDir: _dirs!.files);
        _books
          ..clear()
          ..addAll(await db.loadBookSummaries());
        return;
      }
      try {
        if (await _file!.exists()) {
          final data = await readJson(_file!);
          if (data is Map && data['books'] is List) {
            for (final item in data['books'] as List) {
              if (item is Map) {
                try {
                  _books.add(Book.fromJson(Map<String, dynamic>.from(item)));
                } catch (_) {
                  // 跳过坏数据
                }
              }
            }
          }
        }
      } catch (_) {
        // 读取失败时以空书架启动
      }
    } finally {
      _isLoading = false;
      notifyListeners();
    }
  }

  Book? byId(String id) {
    for (final b in _books) {
      if (b.id == id) return b;
    }
    return null;
  }

  /// 持久化单本书籍的最新属性与章节（供阅读页切换选项、目录重切、更新检查等调用）。
  Future<void> saveBook(Book book, {bool replaceChapters = true}) async {
    final idx = _books.indexWhere((b) => b.id == book.id);
    if (idx >= 0) {
      _books[idx] = book;
    } else {
      _books.add(book);
    }
    notifyListeners();
    final db = database;
    if (db != null) {
      _dbQueue = _dbQueue
          .then((_) => db.upsertBook(book, replaceChapters: replaceChapters))
          .catchError((Object _) {});
      await _dbQueue;
    } else {
      _saveSoon();
    }
  }

  static int _updateCheckSeq = 0;

  /// 并发检查全部在线书籍的新章节更新（限时快速返回，避免书架下拉刷新长时间转圈）。
  Future<int> checkAllOnlineUpdates(
    SourceStore sources, {
    Duration perBookTimeout = const Duration(seconds: 8),
    Duration overallTimeout = const Duration(seconds: 12),
    OnlineBookService Function()? serviceFactory,
  }) async {
    final summary = await checkAllOnlineUpdatesDetailed(
      sources,
      perBookTimeout: perBookTimeout,
      overallTimeout: overallTimeout,
      serviceFactory: serviceFactory,
    );
    return summary.updated;
  }

  /// 带统计明细的书架在线书更新检查：单本超时 8s、整轮总上限 12s，超时立即取消残留请求。
  Future<({int updated, int checked, int failed, bool timedOut})>
  checkAllOnlineUpdatesDetailed(
    SourceStore sources, {
    Duration perBookTimeout = const Duration(seconds: 8),
    Duration overallTimeout = const Duration(seconds: 12),
    OnlineBookService Function()? serviceFactory,
  }) async {
    final onlineBooks = _books
        .where(
          (b) =>
              b.format == BookFormat.online &&
              (b.sourceUrl?.isNotEmpty ?? false),
        )
        .toList();
    if (onlineBooks.isEmpty) {
      return (updated: 0, checked: 0, failed: 0, timedOut: false);
    }
    final svc = serviceFactory?.call() ?? OnlineBookService();
    final cancelGroup = 'shelf_refresh_${++_updateCheckSeq}';
    var updatedBooks = 0;
    var checkedBooks = 0;
    var failedBooks = 0;
    var cancelled = false;
    var nextIdx = 0;

    Future<void> worker() async {
      while (!cancelled) {
        final i = nextIdx++;
        if (i >= onlineBooks.length) return;
        final book = onlineBooks[i];
        final src = sources.byUrl(book.sourceUrl!);
        if (src == null) continue;
        try {
          final info = await svc
              .fetchInfo(
                src,
                book.path,
                timeout: perBookTimeout,
                maxTocPages: 6,
                cancelGroup: cancelGroup,
              )
              .timeout(perBookTimeout);
          if (cancelled) return;
          checkedBooks++;
          if (info.chapters.length > book.chapterCount) {
            final added = info.chapters.length - book.chapterCount;
            book.chapters
              ..clear()
              ..addAll(info.chapters);
            book.storedChapterCount = info.chapters.length;
            book.unreadCount += added;
            book.latestChapterTitle = info.chapters.last.title;
            await saveBook(book);
            updatedBooks++;
          }
        } catch (_) {
          if (!cancelled) failedBooks++;
        }
      }
    }

    var timedOut = false;
    try {
      final n = onlineBooks.length < 6 ? onlineBooks.length : 6;
      await Future.wait(List.generate(n, (_) => worker())).timeout(
        overallTimeout,
        onTimeout: () {
          timedOut = true;
          cancelled = true;
          unawaited(LegadoNativeEngine.cancelGroup(cancelGroup));
          return const <void>[];
        },
      );
    } finally {
      cancelled = true;
      unawaited(LegadoNativeEngine.cancelGroup(cancelGroup));
      svc.dispose();
    }
    return (
      updated: updatedBooks,
      checked: checkedBooks,
      failed: failedBooks,
      timedOut: timedOut,
    );
  }

  final Map<String, Future<void>> _chapterLoads = {};

  /// 按需从 SQLite 懒加载一本书的完整章节目录（700+ 本书启动后打开书时再读目录）。
  Future<Book?> ensureChaptersLoaded(String id) async {
    final b = byId(id);
    if (b == null) return null;
    if (b.chapters.isNotEmpty || b.storedChapterCount <= 0) return b;
    final db = database;
    if (db == null) return b;

    final inflight = _chapterLoads[id];
    if (inflight != null) {
      await inflight;
      return byId(id);
    }

    final future = () async {
      final chapters = await db.loadChaptersForBook(id);
      if (b.chapters.isEmpty && chapters.isNotEmpty) {
        b.chapters.addAll(chapters);
        b.storedChapterCount = chapters.length;
        notifyListeners();
      }
    }();
    _chapterLoads[id] = future;
    try {
      await future;
    } finally {
      _chapterLoads.remove(id);
    }
    return b;
  }

  bool containsPath(String path) => _books.any((b) => b.path == path);

  /// 在线书籍：按书页地址查找。
  Book? onlineByPath(String path) {
    for (final b in _books) {
      if (b.format == BookFormat.online && b.path == path) return b;
    }
    return null;
  }

  /// 加入一本在线书籍（同一书页地址已存在时直接返回已有条目）。
  Book addOnline(Book book) {
    final existing = onlineByPath(book.path);
    if (existing != null) return existing;
    _books.add(book);
    _persistUpsert(book);
    notifyListeners();
    return book;
  }

  /// 批量加入在线书籍（单事务落盘 + 单次通知），适合备份极速导入。
  Future<int> addOnlineBatch(List<Book> books) async {
    if (books.isEmpty) return 0;
    final seenPaths = <String>{
      for (final b in _books)
        if (b.format == BookFormat.online) b.path,
    };
    final added = <Book>[];
    for (final book in books) {
      if (book.format == BookFormat.online && !seenPaths.add(book.path)) {
        continue;
      }
      _books.add(book);
      added.add(book);
    }
    if (added.isEmpty) return 0;
    final db = database;
    if (db != null) {
      _dbQueue = _dbQueue
          .then((_) => db.upsertBooksBatch(added, replaceChapters: false))
          .catchError((Object _) {});
      await _dbQueue;
    } else {
      _saveSoon();
    }
    notifyListeners();
    return added.length;
  }

  /// 在线书籍：切换书源（更新书页地址 / 源地址 / 目录，并清空该书的章节缓存）。
  ///
  /// 保留阅读进度（空壳书优先按原章节标题匹配新目录索引，否则夹取到新目录范围，
  /// 章内偏移归零）；[preserveMeta] 为 true 时保留原有非空书名 / 作者 / 简介。
  Future<void> switchOnlineSource(
    String id, {
    required String path,
    required String sourceUrl,
    required List<ChapterRef> chapters,
    String? title,
    String? author,
    String? intro,
    bool preserveMeta = false,
    int? bookType,
    String? originName,
    String? tocUrl,
  }) async {
    final b = byId(id);
    if (b == null || b.format != BookFormat.online) return;
    final prevChapterTitle =
        b.chapters.isNotEmpty &&
            b.chapterIndex >= 0 &&
            b.chapterIndex < b.chapters.length
        ? b.chapters[b.chapterIndex].title.trim()
        : b.latestChapterTitle.trim();
    b.path = path;
    b.sourceUrl = sourceUrl;
    b.tocUrl = (tocUrl ?? '').trim();
    if (originName != null && originName.trim().isNotEmpty) {
      b.originName = originName.trim();
    }
    if (bookType != null) {
      b.bookType = bookType;
      b.mangaMode = bookType == 2;
    }
    b.chapters
      ..clear()
      ..addAll(chapters);
    b.storedChapterCount = chapters.length;
    b.latestChapterTitle = chapters.isNotEmpty ? chapters.last.title : '';
    final t = (title ?? '').trim();
    if (t.isNotEmpty && (!preserveMeta || b.title.trim().isEmpty)) {
      b.title = t;
    }
    final a = (author ?? '').trim();
    if (a.isNotEmpty && (!preserveMeta || b.author.trim().isEmpty)) {
      b.author = a;
    }
    final i = (intro ?? '').trim();
    if (i.isNotEmpty && (!preserveMeta || b.intro.trim().isEmpty)) {
      b.intro = i;
    }
    if (chapters.isEmpty) {
      b.chapterIndex = 0;
    } else if (prevChapterTitle.isNotEmpty) {
      final matched = _matchChapterIndexByHint(
        chapters,
        prevChapterTitle,
        b.chapterIndex,
      );
      b.chapterIndex =
          matched ?? b.chapterIndex.clamp(0, chapters.length - 1).toInt();
    } else {
      b.chapterIndex = b.chapterIndex.clamp(0, chapters.length - 1).toInt();
    }
    b.charOffset = 0;
    b.lastReadAt = DateTime.now().millisecondsSinceEpoch;
    try {
      final dir = chapterCacheDir(id);
      if (await dir.exists()) await dir.delete(recursive: true);
    } catch (_) {}
    _persistUpsert(b);
    if (database != null) {
      await _dbQueue;
    }
    notifyListeners();
  }

  static int? _matchChapterIndexByHint(
    List<ChapterRef> chapters,
    String hint,
    int fallbackIndex,
  ) {
    final normHint = _normalizeChapterTitle(hint);
    if (normHint.isEmpty) return null;
    int? bestExact;
    var bestExactDist = 1 << 30;
    int? bestSub;
    var bestSubDist = 1 << 30;
    for (var i = 0; i < chapters.length; i++) {
      final normTitle = _normalizeChapterTitle(chapters[i].title);
      if (normTitle.isEmpty) continue;
      final dist = (i - fallbackIndex).abs();
      if (normTitle == normHint) {
        if (dist < bestExactDist) {
          bestExactDist = dist;
          bestExact = i;
        }
      } else if (normHint.length >= 4 &&
          (normTitle.contains(normHint) || normHint.contains(normTitle))) {
        if (dist < bestSubDist) {
          bestSubDist = dist;
          bestSub = i;
        }
      }
    }
    return bestExact ?? bestSub;
  }

  static String _normalizeChapterTitle(String raw) => raw
      .toLowerCase()
      .replaceAll(RegExp(r'[\s\u3000·:：,，.。!！?？、—\-_\(\)（）\[\]【】]'), '');

  /// 从书架移除一本书。
  ///
  /// [deleteLocalFile] 为 true 时顺带删除这本书的本地文件（用户反馈：
  /// 想把书移走时直接连着本地文件一起删掉）。只删书架里登记的那个文件，
  /// 同一路径被另一本书引用时保留，避免误删别人还在用的书。
  Future<void> removeById(String id, {bool deleteLocalFile = false}) async {
    final book = byId(id);
    if (book == null) return;
    final before = _books.length;
    _books.removeWhere((b) => b.id == id);
    if (_books.length == before) return;
    // 移除书时联动清理其书签
    BookmarkStore.shared?.removeForBook(id);
    _persistDelete(id);
    notifyListeners();
    if (!deleteLocalFile) return;
    final path = book.path;
    if (path.isEmpty) return;
    // 还有别的书在用同一个文件 → 不删
    final shared = _books.any((b) => b.path == path);
    if (shared) return;
    try {
      final file = File(path);
      if (await file.exists()) await file.delete();
    } catch (_) {
      // 删除失败（权限 / 文件已被外部删掉）不影响「移除」本身
    }
  }

  void rename(String id, String title) {
    final b = byId(id);
    if (b == null) return;
    final trimmed = title.trim();
    if (trimmed.isEmpty || trimmed == b.title) return;
    b.title = trimmed;
    _persistMeta(id: id, title: trimmed);
    notifyListeners();
  }

  /// 手动更新书籍资料（书名 / 作者 / 简介）。
  void updateBookInfo(
    String id, {
    String? title,
    String? author,
    String? intro,
  }) {
    final b = byId(id);
    if (b == null) return;
    var changed = false;
    final t = title?.trim();
    if (t != null && t.isNotEmpty && t != b.title) {
      b.title = t;
      changed = true;
    }
    if (author != null && author.trim() != b.author) {
      b.author = author.trim();
      changed = true;
    }
    if (intro != null && intro.trim() != b.intro) {
      b.intro = intro.trim();
      changed = true;
    }
    if (!changed) return;
    _persistUpsert(b);
    notifyListeners();
  }

  /// 将已缓存的在线书籍合并导出为本地 `.txt` 文件；若无已缓存章节返回 null。
  Future<String?> exportCachedOnlineBookToTxt(Book book) async {
    if (book.format != BookFormat.online) return null;
    await ensureChaptersLoaded(book.id);
    final dir = chapterCacheDir(book.id);
    if (!await dir.exists()) return null;

    final buf = StringBuffer()..writeln(book.title);
    if (book.author.trim().isNotEmpty) {
      buf.writeln('作者：${book.author.trim()}');
    }
    buf.writeln();

    var exportedCount = 0;
    for (var i = 0; i < book.chapters.length; i++) {
      final f = File('${dir.path}/ch_v2_${i.toString().padLeft(4, '0')}.txt');
      if (!await f.exists()) continue;
      final body = (await f.readAsString()).trim();
      if (body.isEmpty) continue;
      final chTitle = book.chapters[i].title.trim();
      if (chTitle.isNotEmpty) {
        buf.writeln(chTitle);
        buf.writeln();
      }
      buf.writeln(body);
      buf.writeln();
      exportedCount++;
    }
    if (exportedCount == 0) return null;

    final safeName = book.title.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_').trim();
    final fileName = '${safeName.isEmpty ? 'sakuraread_export' : safeName}.txt';
    final root = await NativeBridge.storageRoot();
    final primaryDir = Directory('$root/Download/SakuraRead');
    try {
      await primaryDir.create(recursive: true);
      final outFile = File('${primaryDir.path}/$fileName');
      await outFile.writeAsString(buf.toString(), flush: true);
      return outFile.path;
    } catch (_) {
      final fallbackDir = Directory('${chapterCacheRoot.parent.path}/exports');
      await fallbackDir.create(recursive: true);
      final outFile = File('${fallbackDir.path}/$fileName');
      await outFile.writeAsString(buf.toString(), flush: true);
      return outFile.path;
    }
  }

  /// 设置书籍分组（'' = 未分组）。
  ///
  /// 用户反馈：「书架里的书籍可以分组吗自定义分组」——分组只是书架上的
  /// 归类标签，不动文件、不影响阅读进度。
  void setGroup(String id, String group) {
    final b = byId(id);
    if (b == null) return;
    final trimmed = group.trim();
    if (b.group == trimmed) return;
    b.group = trimmed;
    _persistMeta(id: id, group: trimmed);
    notifyListeners();
  }

  /// 置顶或取消置顶书籍。
  void setPinned(String id, bool pinned) {
    final b = byId(id);
    if (b == null || b.pinned == pinned) return;
    b.pinned = pinned;
    _persistMeta(id: id, pinned: pinned);
    notifyListeners();
  }

  /// 更新书籍封面并立即持久化到 SQLite / JSON，避免退出进程后还原。
  Future<void> updateCover(
    String id, {
    required String? coverPath,
    required bool generatedCover,
  }) {
    final b = byId(id);
    if (b == null) return Future.value();
    b
      ..coverPath = coverPath
      ..generatedCover = generatedCover;
    if (database != null) {
      _enqueueDbOp(
        (db) => db.updateBookCover(
          id: id,
          coverPath: coverPath,
          generatedCover: generatedCover,
        ),
      );
    } else {
      _saveSoon();
    }
    notifyListeners();
    return flush();
  }

  /// 下载在线封面并校验证书魔数，返回本地保存路径（非有效图片返回 null）。
  Future<String?> downloadOnlineCover(
    String url,
    String bookId, {
    String? refererUrl,
  }) async {
    final trimmed = url.trim();
    final uri = Uri.tryParse(trimmed);
    if (uri == null || !uri.hasScheme) return null;
    try {
      final headers = <String, String>{
        'User-Agent':
            'Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 '
            'Chrome/122.0 Mobile Safari/537.36',
      };
      final refOrigin = _originOf(refererUrl) ?? _originOf(trimmed);
      if (refOrigin != null) {
        headers['Referer'] = '$refOrigin/';
      }
      final resp = await http
          .get(uri, headers: headers)
          .timeout(const Duration(seconds: 15));
      if (resp.statusCode != 200 || resp.bodyBytes.length < 300) return null;
      final ext = _detectImageExt(resp.bodyBytes);
      if (ext == null) return null;
      await coverDir.create(recursive: true);
      final file = File('${coverDir.path}/$bookId.$ext');
      await file.writeAsBytes(resp.bodyBytes, flush: true);
      return file.path;
    } catch (_) {
      return null;
    }
  }

  static String? _originOf(String? rawUrl) {
    if (rawUrl == null || rawUrl.trim().isEmpty) return null;
    final uri = Uri.tryParse(rawUrl.trim());
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) return null;
    return uri.hasPort
        ? '${uri.scheme}://${uri.host}:${uri.port}'
        : '${uri.scheme}://${uri.host}';
  }

  static String? _detectImageExt(Uint8List bytes) {
    if (bytes.length >= 8 &&
        bytes[0] == 0x89 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x4E &&
        bytes[3] == 0x47) {
      return 'png';
    }
    if (bytes.length >= 3 &&
        bytes[0] == 0xFF &&
        bytes[1] == 0xD8 &&
        bytes[2] == 0xFF) {
      return 'jpg';
    }
    if (bytes.length >= 6 &&
        bytes[0] == 0x47 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46 &&
        bytes[3] == 0x38) {
      return 'gif';
    }
    if (bytes.length >= 12 &&
        bytes[0] == 0x52 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46 &&
        bytes[3] == 0x46 &&
        bytes[8] == 0x57 &&
        bytes[9] == 0x45 &&
        bytes[10] == 0x42 &&
        bytes[11] == 0x50) {
      return 'webp';
    }
    return null;
  }

  void touch(String id) {
    final b = byId(id);
    if (b == null) return;
    b.lastReadAt = DateTime.now().millisecondsSinceEpoch;
    _persistMeta(id: id, lastReadAt: b.lastReadAt);
  }

  void updateProgress(String id, {int? chapter, int? offset, bool? finished}) {
    final b = byId(id);
    if (b == null) return;
    if (chapter != null) b.chapterIndex = chapter;
    if (offset != null) b.charOffset = offset;
    if (finished != null) b.finished = finished;
    b.lastReadAt = DateTime.now().millisecondsSinceEpoch;
    _persistProgress(b);
    notifyListeners();
  }

  void markUnread(String id) {
    final b = byId(id);
    if (b == null) return;
    b.chapterIndex = 0;
    b.charOffset = 0;
    b.finished = false;
    _persistProgress(b);
    notifyListeners();
  }

  void markFinished(String id) {
    final b = byId(id);
    if (b == null) return;
    b.finished = true;
    _persistProgress(b);
    notifyListeners();
  }

  // ---------- 导入 ----------

  Future<ImportResult> importFile(
    String path, {
    void Function(String message)? onProgress,
  }) async {
    if (containsPath(path)) return ImportResult.fail('已经在书架里了');
    final file = File(path);
    try {
      if (!await file.exists()) {
        return ImportResult.fail('找不到文件，可能已被移动或删除');
      }
      final len = await file.length();
      if (len <= 0) {
        return ImportResult.fail('文件内容为空（0 字节），无法导入');
      }
    } on FileSystemException catch (e) {
      return ImportResult.fail('无法读取文件（可能是存储权限不足或文件损坏）：${e.message}');
    }
    final ext = pathExtension(path);
    try {
      if (ext == 'txt') {
        return ImportResult.ok(await _importTxt(path, onProgress));
      }
      if (ext == 'epub') {
        return ImportResult.ok(await _importEpub(path, onProgress));
      }
      if (ext == 'pdf') {
        return ImportResult.ok(await _importPdf(path, onProgress));
      }
      if (kNovelExtensions.contains(ext)) {
        return ImportResult.ok(await _importOtherEbook(path, ext, onProgress));
      }
      return ImportResult.fail(
        '不支持的格式 .$ext（支持 txt / epub / pdf / mobi / azw3 / fb2 / md / html）',
      );
    } on EpubException catch (e) {
      return ImportResult.fail(e.message);
    } on EbookException catch (e) {
      return ImportResult.fail(e.message);
    } on FileSystemException catch (e) {
      return ImportResult.fail('读取失败（请检查存储权限或磁盘空间）：${e.message}');
    } on FormatException catch (e) {
      return ImportResult.fail('文件编码或结构异常：${e.message}');
    } catch (e) {
      return ImportResult.fail('导入失败：$e');
    }
  }

  void _add(Book book) {
    _books.add(book);
    _persistUpsert(book);
    notifyListeners();
  }

  Future<Book> _importTxt(
    String path,
    void Function(String)? onProgress,
  ) async {
    onProgress?.call('读取 TXT…');
    final bytes = await File(path).readAsBytes();
    onProgress?.call('解析编码与章节…');
    await TxtTocRuleStore.shared.load();
    final enabledRuleMaps = TxtTocRuleStore.shared.enabledRules
        .map((r) => r.toJson())
        .toList(growable: false);
    final map = await compute(_parseTxtIsolate, {
      'bytes': bytes,
      'rules': enabledRuleMaps,
    });
    final rawChapters = map['chapters'] as List;
    final chapters = <ChapterRef>[];
    for (final item in rawChapters) {
      final m = item as Map;
      final start = (m['start'] as num).toInt();
      final end = (m['end'] as num).toInt();
      chapters.add(
        ChapterRef(
          title: m['title'] as String,
          start: start,
          end: end,
          charCount: end - start,
        ),
      );
    }
    final book = Book(
      id: Book.newId(),
      title: pathBaseName(path),
      author: (map['author'] as String?) ?? '',
      format: BookFormat.txt,
      path: path,
      intro: (map['intro'] as String?) ?? '',
      chapters: chapters,
      totalChars: chapters.fold(0, (sum, c) => sum + c.charCount),
    );
    _add(book);
    return book;
  }

  Future<Book> _importEpub(
    String path,
    void Function(String)? onProgress,
  ) async {
    onProgress?.call('读取 EPUB…');
    final bytes = await File(path).readAsBytes();
    final id = Book.newId();
    final cacheDir = chapterCacheDir(id);
    onProgress?.call('解析 EPUB 结构…');
    final map = await compute(_parseEpubIsolate, {
      'bytes': bytes,
      'cacheDir': cacheDir.path,
    });
    final meta = (map['meta'] as Map?) ?? const {};
    final rawChapters = map['chapters'] as List;
    final chapters = <ChapterRef>[];
    var total = 0;
    for (final item in rawChapters) {
      final m = item as Map;
      final count = (m['charCount'] as num).toInt();
      total += count;
      chapters.add(
        ChapterRef(
          title: m['title'] as String,
          href: m['href'] as String,
          charCount: count,
        ),
      );
    }

    String? coverPath;
    var generatedCover = true;
    final coverBytes = map['cover'] as Uint8List?;
    if (coverBytes != null && coverBytes.length > 100) {
      final ext = (map['coverExt'] as String?) ?? 'png';
      final dir = coverDir;
      await dir.create(recursive: true);
      final f = File('${dir.path}/$id.$ext');
      await f.writeAsBytes(coverBytes, flush: false);
      coverPath = f.path;
      generatedCover = false;
    }

    final title = ((meta['title'] as String?) ?? '').trim();
    final book = Book(
      id: id,
      title: title.isNotEmpty ? title : pathBaseName(path),
      author: ((meta['author'] as String?) ?? '').trim(),
      format: BookFormat.epub,
      path: path,
      coverPath: coverPath,
      generatedCover: generatedCover,
      intro: ((meta['intro'] as String?) ?? '').trim(),
      chapters: chapters,
      totalChars: total,
    );
    _add(book);
    return book;
  }

  Future<Book> _importOtherEbook(
    String path,
    String ext,
    void Function(String)? onProgress,
  ) async {
    onProgress?.call('读取 ${ext.toUpperCase()}…');
    final bytes = await File(path).readAsBytes();
    final id = Book.newId();
    final cacheDir = chapterCacheDir(id);
    onProgress?.call('解析 ${ext.toUpperCase()} 结构…');
    final map = await compute(_parseEbookIsolate, {
      'bytes': bytes,
      'ext': ext,
      'cacheDir': cacheDir.path,
    });
    final meta = (map['meta'] as Map?) ?? const {};
    final rawChapters = map['chapters'] as List;
    final chapters = <ChapterRef>[];
    var total = 0;
    for (final item in rawChapters) {
      final m = item as Map;
      final count = (m['charCount'] as num).toInt();
      total += count;
      chapters.add(
        ChapterRef(
          title: m['title'] as String,
          href: m['href'] as String,
          charCount: count,
        ),
      );
    }

    String? coverPath;
    var generatedCover = true;
    final coverBytes = map['cover'] as Uint8List?;
    if (coverBytes != null && coverBytes.length > 100) {
      final cExt = (map['coverExt'] as String?) ?? 'jpg';
      await coverDir.create(recursive: true);
      final f = File('${coverDir.path}/$id.$cExt');
      await f.writeAsBytes(coverBytes, flush: false);
      coverPath = f.path;
      generatedCover = false;
    }

    final title = ((meta['title'] as String?) ?? '').trim();
    final book = Book(
      id: id,
      title: title.isNotEmpty ? title : pathBaseName(path),
      author: ((meta['author'] as String?) ?? '').trim(),
      format: BookFormat.ebook,
      path: path,
      coverPath: coverPath,
      generatedCover: generatedCover,
      intro: ((meta['intro'] as String?) ?? '').trim(),
      chapters: chapters,
      totalChars: total,
    );
    _add(book);
    return book;
  }

  Future<Book> _importPdf(
    String path,
    void Function(String)? onProgress,
  ) async {
    onProgress?.call('解析 PDF 页数与封面…');
    final id = Book.newId();
    final coverPath = '${coverDir.path}/$id.jpg';
    final inspect = await PdfEngine.inspect(path, coverOutPath: coverPath);
    if (inspect == null || inspect.pageCount <= 0) {
      throw const FormatException('无法解析该 PDF 文件（可能已损坏、受密码保护或当前平台不支持）');
    }
    final chapters = List<ChapterRef>.generate(
      inspect.pageCount,
      (i) => ChapterRef(title: '第 ${i + 1} 页', start: i, end: i + 1),
      growable: false,
    );
    final hasCover = inspect.coverSaved && await File(coverPath).exists();
    final book = Book(
      id: id,
      title: pathBaseName(path),
      format: BookFormat.pdf,
      path: path,
      coverPath: hasCover ? coverPath : null,
      generatedCover: !hasCover,
      chapters: chapters,
      storedChapterCount: inspect.pageCount,
    );
    _add(book);
    return book;
  }

  Future<int> cacheSizeBytes() async {
    var total = 0;
    try {
      if (await chapterCacheRoot.exists()) {
        await for (final e in chapterCacheRoot.list(
          recursive: true,
          followLinks: false,
        )) {
          if (e is File) {
            try {
              total += await e.length();
            } catch (_) {}
          }
        }
      }
    } catch (_) {}
    return total;
  }

  Future<void> clearCache() async {
    try {
      if (await chapterCacheRoot.exists()) {
        await chapterCacheRoot.delete(recursive: true);
      }
    } catch (_) {}
  }

  static final RegExp _chapterCacheFilePattern = RegExp(r'^ch_v2_(\d+)\.txt$');

  /// 单章离线缓存文件路径（与 [OnlineBookContent] 保持一致）。
  File chapterCacheFile(String bookId, int chapterIndex) => File(
    '${chapterCacheDir(bookId).path}/'
    'ch_v2_${chapterIndex.toString().padLeft(4, '0')}.txt',
  );

  /// 某本书已缓存的非空章节序号集合（供「缓存管理」精准展示每章状态）。
  Future<Set<int>> cachedChapterIndices(String bookId) async {
    final indices = <int>{};
    try {
      final dir = chapterCacheDir(bookId);
      if (!await dir.exists()) return indices;
      await for (final e in dir.list(followLinks: false)) {
        if (e is! File) continue;
        final name = e.uri.pathSegments.last;
        final m = _chapterCacheFilePattern.firstMatch(name);
        if (m == null) continue;
        final idx = int.tryParse(m.group(1)!);
        if (idx == null) continue;
        try {
          if (await e.length() > 0) indices.add(idx);
        } catch (_) {}
      }
    } catch (_) {}
    return indices;
  }

  /// 删除某本书某一章的离线缓存文件。
  Future<bool> deleteCachedChapter(String bookId, int chapterIndex) async {
    try {
      final file = chapterCacheFile(bookId, chapterIndex);
      if (await file.exists()) {
        await file.delete();
        return true;
      }
    } catch (_) {}
    return false;
  }

  /// 某本书已缓存的章节数（在线书离线缓存用）。
  ///
  /// 统计 `ch_v2_*.txt` 且内容非空的文件——只有真正抓到正文才会写文件，
  /// 所以这个数字就是「断网也能读的章节数」。
  Future<int> cachedChapterCount(String bookId) async =>
      (await cachedChapterIndices(bookId)).length;

  /// 某本书的缓存占用（字节）。
  Future<int> bookCacheBytes(String bookId) async {
    var total = 0;
    try {
      final dir = chapterCacheDir(bookId);
      if (await dir.exists()) {
        await for (final e in dir.list(recursive: true, followLinks: false)) {
          if (e is File) {
            try {
              total += await e.length();
            } catch (_) {}
          }
        }
      }
    } catch (_) {}
    return total;
  }

  /// 清除某本书的章节缓存（该书改源 / 想重新抓取时用）。
  Future<void> clearBookCache(String bookId) async {
    try {
      final dir = chapterCacheDir(bookId);
      if (await dir.exists()) await dir.delete(recursive: true);
    } catch (_) {}
  }

  // ---------- 持久化 ----------

  void _enqueueDbOp(Future<void> Function(SakuraDatabase db) op) {
    final db = database;
    if (db == null) return;
    _dbQueue = _dbQueue.then((_) => op(db)).catchError((Object _) {});
  }

  void _persistUpsert(Book book) {
    if (database != null) {
      _enqueueDbOp((db) => db.upsertBook(book));
    } else {
      _saveSoon();
    }
  }

  void _persistProgress(Book book) {
    if (database != null) {
      _enqueueDbOp(
        (db) => db.updateBookProgress(
          id: book.id,
          chapterIndex: book.chapterIndex,
          charOffset: book.charOffset,
          lastReadAt: book.lastReadAt,
          finished: book.finished,
        ),
      );
    } else {
      _saveSoon();
    }
  }

  void _persistMeta({
    required String id,
    String? title,
    String? group,
    bool? pinned,
    int? lastReadAt,
  }) {
    if (database != null) {
      _enqueueDbOp(
        (db) => db.updateBookMeta(
          id: id,
          title: title,
          group: group,
          pinned: pinned,
          lastReadAt: lastReadAt,
        ),
      );
    } else {
      _saveSoon();
    }
  }

  void _persistDelete(String id) {
    if (database != null) {
      _enqueueDbOp((db) => db.deleteBook(id));
    } else {
      _saveSoon();
    }
  }

  void _saveSoon() {
    if (database != null) return;
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(milliseconds: 400), () {
      unawaited(_save().catchError((Object _) {}));
    });
  }

  Future<void> flush() {
    if (database != null) {
      return _dbQueue;
    }
    _saveTimer?.cancel();
    return _save();
  }

  Future<void> _save() {
    final file = _file;
    if (file == null) return Future.value();
    return writeJson(
      file,
      jsonEncode({
        'version': 1,
        'books': _books.map((b) => b.toJson()).toList(),
      }),
    );
  }

  @override
  void dispose() {
    _saveTimer?.cancel();
    unawaited(flush().catchError((Object _) {}));
    super.dispose();
  }
}

// ---------- isolate 入口（避免大文件解析卡 UI） ----------

Map<String, dynamic> _parseTxtIsolate(Map<String, dynamic> args) {
  final bytes = args['bytes'] as Uint8List;
  final rawRules = args['rules'] as List?;
  final rules = rawRules == null
      ? null
      : [
          for (final item in rawRules)
            if (item is Map)
              TxtTocRule.fromJson(Map<String, dynamic>.from(item)),
        ];
  final r = TxtParser.parseBytes(bytes, rules: rules);
  return {
    'chapters': r.chapters
        .map((c) => {'title': c.title, 'start': c.start, 'end': c.end})
        .toList(),
    'author': guessAuthor(r.text),
    'intro': guessIntro(r.text),
  };
}

Map<String, dynamic> _parseEpubIsolate(Map<String, dynamic> args) {
  final bytes = args['bytes'] as Uint8List;
  final cacheDirPath = args['cacheDir'] as String;
  final r = EpubParser.parse(bytes);
  Directory(cacheDirPath).createSync(recursive: true);
  // 插图目录（用户反馈「书里的插图不能加载」）
  final imgDir = Directory('$cacheDirPath/img');
  var imgTotal = 0;
  final chapters = <Map<String, dynamic>>[];
  for (var i = 0; i < r.chapters.length; i++) {
    final c = r.chapters[i];
    // 先把本章插图落盘（正文里的占位标记按文件名查找）
    for (final img in c.images) {
      try {
        imgDir.createSync(recursive: true);
        File('${imgDir.path}/${img.name}').writeAsBytesSync(img.bytes);
        imgTotal++;
      } catch (_) {
        // 单张图失败不影响正文
      }
    }
    final name = 'ch_${i.toString().padLeft(4, '0')}.txt';
    File('$cacheDirPath/$name').writeAsStringSync(c.text);
    chapters.add({'href': c.href, 'title': c.title, 'charCount': c.charCount});
  }
  return {
    'meta': {
      'title': r.meta.title,
      'author': r.meta.author,
      'intro': r.meta.intro,
    },
    'chapters': chapters,
    'cover': r.coverBytes,
    'coverExt': r.coverExtension,
    'imageCount': imgTotal,
  };
}

Map<String, dynamic> _parseEbookIsolate(Map<String, dynamic> args) {
  final bytes = args['bytes'] as Uint8List;
  final ext = args['ext'] as String;
  final cacheDirPath = args['cacheDir'] as String;
  final r = EbookParser.parseBytes(bytes, extension: ext);
  Directory(cacheDirPath).createSync(recursive: true);
  final chapters = <Map<String, dynamic>>[];
  for (var i = 0; i < r.chapters.length; i++) {
    final c = r.chapters[i];
    final name = 'ch_${i.toString().padLeft(4, '0')}.txt';
    File('$cacheDirPath/$name').writeAsStringSync(c.text);
    chapters.add({'href': name, 'title': c.title, 'charCount': c.text.length});
  }
  return {
    'meta': {'title': r.title, 'author': r.author, 'intro': r.intro},
    'chapters': chapters,
    'cover': r.coverBytes,
    'coverExt': r.coverExtension,
  };
}

/// 从开头文本猜测作者（"作者：xxx"）。
String guessAuthor(String text) {
  final head = text.length > 1500 ? text.substring(0, 1500) : text;
  final match = RegExp(r'作\s*者[：:\s]\s*([^\n\r]{1,30})').firstMatch(head);
  final author = match?.group(1)?.trim() ?? '';
  return author.length > 20 ? '' : author;
}

/// 从开头文本猜测简介。
String guessIntro(String text) {
  final lines = text.split('\n');
  final picked = <String>[];
  for (final line in lines.take(12)) {
    final t = line.trim();
    if (t.isEmpty) continue;
    if (RegExp(r'^作\s*者|^简\s*介|^第.{1,12}[章回节]').hasMatch(t)) continue;
    picked.add(t);
    if (picked.length >= 2) break;
  }
  var intro = picked.join(' ');
  if (intro.length > 120) intro = '${intro.substring(0, 120)}…';
  return intro;
}
