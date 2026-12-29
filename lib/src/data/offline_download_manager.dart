import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';

import 'book_source.dart';
import 'book_store.dart';
import 'models.dart';
import 'offline_downloader.dart';

/// 单章缓存状态（供「缓存管理」逐章展示）。
enum ChapterCacheStatus {
  notCached,
  waiting,
  downloading,
  paused,
  cached,
  failed,
}

/// 单本书的实时缓存与下载任务状态。
class BookCacheState {
  BookCacheState({
    required this.bookId,
    required this.totalChapters,
    Set<int>? cachedIndices,
    Set<int>? downloadingIndices,
    Set<int>? waitingIndices,
    Set<int>? pausedIndices,
    Set<int>? failedIndices,
    this.bytes = 0,
    this.running = false,
    this.paused = false,
  }) : cachedIndices = cachedIndices ?? <int>{},
       downloadingIndices = downloadingIndices ?? <int>{},
       waitingIndices = waitingIndices ?? <int>{},
       pausedIndices = pausedIndices ?? <int>{},
       failedIndices = failedIndices ?? <int>{};

  final String bookId;
  int totalChapters;
  final Set<int> cachedIndices;
  final Set<int> downloadingIndices;
  final Set<int> waitingIndices;
  final Set<int> pausedIndices;
  final Set<int> failedIndices;
  int bytes;
  bool running;
  bool paused;
  int currentChapter = 0;

  int get cachedCount => cachedIndices.length;
  int get downloadingCount => downloadingIndices.length;
  int get waitingCount => waitingIndices.length;
  int get pausedCount => pausedIndices.length;
  int get failedCount => failedIndices.length;

  double get cachedFraction =>
      totalChapters <= 0 ? 0 : (cachedCount / totalChapters).clamp(0.0, 1.0);

  ChapterCacheStatus statusOf(int index) {
    if (downloadingIndices.contains(index)) {
      return ChapterCacheStatus.downloading;
    }
    if (waitingIndices.contains(index)) return ChapterCacheStatus.waiting;
    if (pausedIndices.contains(index)) return ChapterCacheStatus.paused;
    if (failedIndices.contains(index)) return ChapterCacheStatus.failed;
    if (cachedIndices.contains(index)) return ChapterCacheStatus.cached;
    return ChapterCacheStatus.notCached;
  }

  /// 转为旧 UI 复用的 [OfflineDownloadProgress] 快照（供阅读器顶栏与详情页进度条使用）。
  OfflineDownloadProgress? toOfflineProgress() {
    if (!running) return null;
    final total = totalChapters > 0
        ? totalChapters
        : (cachedCount + downloadingCount + waitingCount + failedCount);
    return OfflineDownloadProgress(
      done: cachedCount,
      total: total,
      failed: failedCount,
      currentChapter: currentChapter,
      finished: false,
      cancelled: false,
    );
  }
}

class _ActiveJob {
  _ActiveJob({required this.queue});

  final Queue<int> queue;
  bool cancelRequested = false;
  bool pauseRequested = false;
}

/// 全局离线缓存管理器（跨阅读器 / 书籍详情 / 缓存管理页共享实时状态）。
class OfflineDownloadManager extends ChangeNotifier {
  OfflineDownloadManager({
    this.concurrency = 4,
    BookContent Function(Book, BookStore)? contentFactory,
  }) : _contentFactory =
           contentFactory ??
           ((book, store) =>
               createBookContent(book, store, requireCacheWrite: true));

  /// 应用全局单例。
  static final OfflineDownloadManager instance = OfflineDownloadManager();

  final int concurrency;
  final BookContent Function(Book, BookStore) _contentFactory;

  final Map<String, BookCacheState> _states = <String, BookCacheState>{};
  final Map<String, _ActiveJob> _jobs = <String, _ActiveJob>{};
  bool _scanning = false;

  bool get scanning => _scanning;

  BookCacheState stateFor(Book book) {
    final existing = _states[book.id];
    if (existing != null) {
      if (book.chapterCount > 0 &&
          existing.totalChapters != book.chapterCount) {
        existing.totalChapters = book.chapterCount;
      }
      return existing;
    }
    final created = BookCacheState(
      bookId: book.id,
      totalChapters: book.chapterCount,
    );
    _states[book.id] = created;
    return created;
  }

  BookCacheState? peekState(String bookId) => _states[bookId];

  bool isBookRunning(String bookId) => _states[bookId]?.running ?? false;

  int get totalDownloading =>
      _states.values.fold<int>(0, (s, e) => s + e.downloadingCount);
  int get totalWaiting =>
      _states.values.fold<int>(0, (s, e) => s + e.waitingCount);
  int get totalPaused =>
      _states.values.fold<int>(0, (s, e) => s + e.pausedCount);
  int get totalFailed =>
      _states.values.fold<int>(0, (s, e) => s + e.failedCount);
  int get totalCached =>
      _states.values.fold<int>(0, (s, e) => s + e.cachedCount);
  int get totalBytes => _states.values.fold<int>(0, (s, e) => s + e.bytes);

  /// 扫描磁盘上的真实缓存章节集合与体积，与内存中的实时下载状态合并。
  Future<void> refreshFromDisk(BookStore store, {String? onlyBookId}) async {
    _scanning = true;
    notifyListeners();
    try {
      final targets = store.books.where(
        (b) =>
            b.format == BookFormat.online &&
            (onlyBookId == null || b.id == onlyBookId),
      );
      final aliveIds = store.books.map((b) => b.id).toSet();
      if (onlyBookId == null) {
        _states.removeWhere((id, st) => !aliveIds.contains(id) && !st.running);
      }
      for (final book in targets) {
        final st = stateFor(book);
        final indices = await store.cachedChapterIndices(book.id);
        final bytes = await store.bookCacheBytes(book.id);
        st.totalChapters = book.chapterCount;
        st.cachedIndices
          ..clear()
          ..addAll(indices);
        // 已落盘的章节不再视作失败或暂停
        st.failedIndices.removeAll(indices);
        st.pausedIndices.removeAll(indices);
        st.bytes = bytes;
      }
    } finally {
      _scanning = false;
      notifyListeners();
    }
  }

  /// 开始下载整本（或指定区间 / 指定章节集合），已缓存的章节会自动跳过。
  Future<OfflineDownloadProgress> startBookDownload(
    Book book,
    BookStore store, {
    int from = 0,
    int? to,
    Iterable<int>? onlyIndices,
  }) async {
    await store.ensureChaptersLoaded(book.id);
    final st = stateFor(book);
    st.totalChapters = book.chapterCount;

    // 如果已经在跑，允许把新请求的章节追加到队列
    final diskCached = await store.cachedChapterIndices(book.id);
    st.cachedIndices
      ..clear()
      ..addAll(diskCached);

    final total = book.chapters.length;
    final requested = <int>[];
    if (onlyIndices != null) {
      for (final idx in onlyIndices) {
        if (idx >= 0 && idx < total && !st.cachedIndices.contains(idx)) {
          requested.add(idx);
        }
      }
    } else if (total > 0) {
      final start = from.clamp(0, total - 1);
      final end = (to ?? total - 1).clamp(start, total - 1);
      for (var i = start; i <= end; i++) {
        if (!st.cachedIndices.contains(i)) {
          requested.add(i);
        }
      }
    }

    if (requested.isEmpty) {
      st.paused = false;
      st.pausedIndices.clear();
      st.bytes = await store.bookCacheBytes(book.id);
      notifyListeners();
      return OfflineDownloadProgress(
        done: st.cachedCount,
        total: st.totalChapters,
        failed: st.failedCount,
        currentChapter: st.totalChapters,
        finished: true,
        cancelled: false,
      );
    }

    final existingJob = _jobs[book.id];
    if (existingJob != null && st.running) {
      for (final idx in requested) {
        if (!st.downloadingIndices.contains(idx) &&
            !st.waitingIndices.contains(idx)) {
          st.failedIndices.remove(idx);
          st.pausedIndices.remove(idx);
          st.waitingIndices.add(idx);
          existingJob.queue.add(idx);
        }
      }
      notifyListeners();
      return OfflineDownloadProgress(
        done: st.cachedCount,
        total: st.totalChapters,
        failed: st.failedCount,
        currentChapter: st.currentChapter,
        finished: false,
        cancelled: false,
      );
    }

    final queue = Queue<int>.from(requested);
    final job = _ActiveJob(queue: queue);
    _jobs[book.id] = job;

    st.running = true;
    st.paused = false;
    for (final idx in requested) {
      st.failedIndices.remove(idx);
      st.pausedIndices.remove(idx);
      st.waitingIndices.add(idx);
    }
    notifyListeners();

    final content = _contentFactory(book, store);
    var sessionDone = 0;
    var sessionFailed = 0;
    var notifyBudget = 0;

    void notifyThrottled({bool force = false}) {
      notifyBudget++;
      if (force || notifyBudget <= 6 || notifyBudget % 3 == 0) {
        notifyListeners();
      }
    }

    Future<void> worker() async {
      while (true) {
        if (job.cancelRequested || job.pauseRequested) return;
        if (job.queue.isEmpty) return;
        final idx = job.queue.removeFirst();
        st.waitingIndices.remove(idx);
        st.downloadingIndices.add(idx);
        st.currentChapter = idx;
        notifyThrottled();
        try {
          final text = await content.chapterText(idx);
          st.downloadingIndices.remove(idx);
          if (text.trim().isEmpty) {
            st.failedIndices.add(idx);
            sessionFailed++;
          } else {
            st.cachedIndices.add(idx);
            st.failedIndices.remove(idx);
            sessionDone++;
          }
        } catch (_) {
          st.downloadingIndices.remove(idx);
          st.failedIndices.add(idx);
          sessionFailed++;
        }
        notifyThrottled();
      }
    }

    try {
      final workerCount = concurrency < requested.length
          ? concurrency
          : requested.length;
      await Future.wait(List.generate(workerCount, (_) => worker()));
    } finally {
      try {
        await content.dispose();
      } catch (_) {}
      if (job.pauseRequested) {
        st.paused = true;
        st.pausedIndices.addAll(st.waitingIndices);
        st.pausedIndices.addAll(job.queue);
      }
      st.waitingIndices.clear();
      st.downloadingIndices.clear();
      job.queue.clear();
      st.running = false;
      _jobs.remove(book.id);
      st.bytes = await store.bookCacheBytes(book.id);
      notifyListeners();
    }

    return OfflineDownloadProgress(
      done: sessionDone,
      total: requested.length,
      failed: sessionFailed,
      currentChapter: st.currentChapter,
      finished: true,
      cancelled: job.cancelRequested || job.pauseRequested,
    );
  }

  /// 暂停一本书的下载（剩余等待章节转为「暂停」，可随时继续）。
  void pauseBook(String bookId) {
    final job = _jobs[bookId];
    final st = _states[bookId];
    if (job != null && st != null && st.running) {
      job.pauseRequested = true;
      st.paused = true;
      st.pausedIndices.addAll(st.waitingIndices);
      st.waitingIndices.clear();
      notifyListeners();
    }
  }

  /// 暂停全部正在进行的下载任务。
  void pauseAll() {
    for (final id in _jobs.keys.toList()) {
      pauseBook(id);
    }
  }

  /// 继续下载已暂停的章节。
  Future<OfflineDownloadProgress> resumeBook(Book book, BookStore store) {
    final st = stateFor(book);
    final resumeList = st.pausedIndices.toList()..sort();
    st.paused = false;
    if (resumeList.isEmpty) {
      return startBookDownload(book, store);
    }
    return startBookDownload(book, store, onlyIndices: resumeList);
  }

  /// 重试失败章节（单章或整本全部失败章节）。
  Future<OfflineDownloadProgress> retryFailed(
    Book book,
    BookStore store, {
    int? singleChapter,
  }) {
    final st = stateFor(book);
    if (singleChapter != null) {
      return startBookDownload(book, store, onlyIndices: [singleChapter]);
    }
    final list = st.failedIndices.toList()..sort();
    return startBookDownload(book, store, onlyIndices: list);
  }

  /// 重试全部书籍的所有失败章节。
  Future<void> retryAllFailed(BookStore store) async {
    for (final book in store.books) {
      if (book.format != BookFormat.online) continue;
      final st = _states[book.id];
      if (st != null && st.failedIndices.isNotEmpty && !st.running) {
        unawaited(retryFailed(book, store));
      }
    }
  }

  /// 批量缓存书架中全部在线书。
  Future<void> cacheAllOnlineBooks(BookStore store) async {
    for (final book in store.books) {
      if (book.format != BookFormat.online) continue;
      final st = stateFor(book);
      if (!st.running && st.cachedCount < book.chapterCount) {
        unawaited(startBookDownload(book, store));
      }
    }
  }

  /// 下载单个章节。
  Future<OfflineDownloadProgress> downloadSingleChapter(
    Book book,
    BookStore store,
    int chapterIndex,
  ) => startBookDownload(book, store, onlyIndices: [chapterIndex]);

  /// 删除单章离线缓存。
  Future<void> deleteChapterCache(
    Book book,
    BookStore store,
    int chapterIndex,
  ) async {
    await store.deleteCachedChapter(book.id, chapterIndex);
    final st = stateFor(book);
    st.cachedIndices.remove(chapterIndex);
    st.failedIndices.remove(chapterIndex);
    st.pausedIndices.remove(chapterIndex);
    st.bytes = await store.bookCacheBytes(book.id);
    notifyListeners();
  }

  /// 清空整本书的离线缓存。
  Future<void> clearBookCache(Book book, BookStore store) async {
    final job = _jobs[book.id];
    if (job != null) {
      job.cancelRequested = true;
      job.queue.clear();
    }
    await store.clearBookCache(book.id);
    final st = stateFor(book);
    st.cachedIndices.clear();
    st.failedIndices.clear();
    st.pausedIndices.clear();
    st.waitingIndices.clear();
    st.paused = false;
    st.bytes = 0;
    notifyListeners();
  }

  /// 清空全部缓存。
  Future<void> clearAllCache(BookStore store) async {
    for (final job in _jobs.values) {
      job.cancelRequested = true;
      job.queue.clear();
    }
    await store.clearCache();
    for (final st in _states.values) {
      st.cachedIndices.clear();
      st.failedIndices.clear();
      st.pausedIndices.clear();
      st.waitingIndices.clear();
      st.paused = false;
      st.bytes = 0;
    }
    notifyListeners();
  }
}
