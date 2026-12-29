import 'dart:async';

import 'package:flutter/material.dart';

import '../core/theme/sakura_tokens.dart';
import '../data/book_store.dart';
import '../data/models.dart';
import '../data/offline_download_manager.dart';
import '../util/format.dart';

enum _CacheBookFilter { all, cached, active, failed }

/// 离线缓存管理页：查看每本在线书的缓存进度、逐章状态，支持续传、重试失败与单章/整本清理。
class CacheManagePage extends StatefulWidget {
  const CacheManagePage({
    super.key,
    required this.store,
    this.manager,
    this.initialExpandedBookId,
  });

  final BookStore store;
  final OfflineDownloadManager? manager;
  final String? initialExpandedBookId;

  @override
  State<CacheManagePage> createState() => _CacheManagePageState();
}

class _CacheManagePageState extends State<CacheManagePage> {
  OfflineDownloadManager get _mgr =>
      widget.manager ?? OfflineDownloadManager.instance;

  final Set<String> _expandedBookIds = <String>{};
  final TextEditingController _searchCtrl = TextEditingController();
  bool _searching = false;
  String _query = '';
  _CacheBookFilter _filter = _CacheBookFilter.all;

  @override
  void initState() {
    super.initState();
    if (widget.initialExpandedBookId != null) {
      _expandedBookIds.add(widget.initialExpandedBookId!);
    }
    unawaited(_initialRefresh());
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  Future<void> _initialRefresh() async {
    await _mgr.refreshFromDisk(widget.store);
    if (!mounted) return;
    if (widget.initialExpandedBookId != null) {
      await widget.store.ensureChaptersLoaded(widget.initialExpandedBookId!);
    } else {
      // 默认展开第一本已有缓存或正在下载的书，打开即可直观看到逐章状态
      final online = _sortedOnlineBooks();
      if (online.isNotEmpty) {
        final firstActive = online.firstWhere((b) {
          final st = _mgr.stateFor(b);
          return st.running || st.cachedCount > 0 || st.failedCount > 0;
        }, orElse: () => online.first);
        _expandedBookIds.add(firstActive.id);
        await widget.store.ensureChaptersLoaded(firstActive.id);
      }
    }
    if (mounted) setState(() {});
  }

  List<Book> _sortedOnlineBooks() {
    final books = widget.store.books
        .where((b) => b.format == BookFormat.online)
        .toList();
    books.sort((a, b) {
      final sa = _mgr.stateFor(a);
      final sb = _mgr.stateFor(b);
      if (sa.running != sb.running) return sa.running ? -1 : 1;
      if ((sa.failedCount > 0) != (sb.failedCount > 0)) {
        return sa.failedCount > 0 ? -1 : 1;
      }
      final cc = sb.cachedCount.compareTo(sa.cachedCount);
      if (cc != 0) return cc;
      return b.lastReadAt.compareTo(a.lastReadAt);
    });
    return books;
  }

  List<Book> _filteredBooks(List<Book> books) {
    final q = _query.trim().toLowerCase();
    return books.where((book) {
      final st = _mgr.stateFor(book);
      switch (_filter) {
        case _CacheBookFilter.all:
          break;
        case _CacheBookFilter.cached:
          if (st.cachedCount == 0) return false;
        case _CacheBookFilter.active:
          if (!st.running && st.pausedCount == 0 && st.waitingCount == 0) {
            return false;
          }
        case _CacheBookFilter.failed:
          if (st.failedCount == 0) return false;
      }
      if (q.isEmpty) return true;
      if (book.title.toLowerCase().contains(q) ||
          book.author.toLowerCase().contains(q)) {
        return true;
      }
      return book.chapters.any((c) => c.title.toLowerCase().contains(q));
    }).toList();
  }

  Future<void> _toggleExpand(Book book) async {
    final willExpand = !_expandedBookIds.contains(book.id);
    setState(() {
      if (willExpand) {
        _expandedBookIds.add(book.id);
      } else {
        _expandedBookIds.remove(book.id);
      }
    });
    if (willExpand) {
      await widget.store.ensureChaptersLoaded(book.id);
      await _mgr.refreshFromDisk(widget.store, onlyBookId: book.id);
    }
  }

  Future<void> _confirmClearBook(Book book) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('清空《${book.title}》缓存？'),
        content: const Text('仅删除已离线保存的正文缓存，书架记录与阅读进度不会丢失。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.redAccent),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('清空'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    await _mgr.clearBookCache(book, widget.store);
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text('已清空《${book.title}》的离线缓存')));
  }

  Future<void> _showBatchSheet() async {
    final scheme = Theme.of(context).colorScheme;
    final hasRunning = _mgr.totalDownloading > 0 || _mgr.totalWaiting > 0;
    final hasFailed = _mgr.totalFailed > 0;
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: Icon(Icons.download_rounded, color: scheme.primary),
              title: const Text('缓存全部书架在线书'),
              subtitle: const Text('自动跳过已缓存章节，补齐未下载内容'),
              onTap: () {
                Navigator.pop(ctx);
                unawaited(_mgr.cacheAllOnlineBooks(widget.store));
              },
            ),
            if (hasFailed)
              ListTile(
                leading: const Icon(
                  Icons.refresh_rounded,
                  color: Colors.orange,
                ),
                title: Text('重试全部失败章节（${_mgr.totalFailed} 章）'),
                onTap: () {
                  Navigator.pop(ctx);
                  unawaited(_mgr.retryAllFailed(widget.store));
                },
              ),
            if (hasRunning)
              ListTile(
                leading: const Icon(Icons.pause_circle_outline_rounded),
                title: const Text('暂停全部下载任务'),
                onTap: () {
                  Navigator.pop(ctx);
                  _mgr.pauseAll();
                },
              ),
            ListTile(
              leading: const Icon(
                Icons.delete_sweep_outlined,
                color: Colors.redAccent,
              ),
              title: const Text('清空全部离线缓存'),
              subtitle: Text('当前占用 ${formatBytes(_mgr.totalBytes)}'),
              onTap: () async {
                Navigator.pop(ctx);
                final ok = await showDialog<bool>(
                  context: context,
                  builder: (dCtx) => AlertDialog(
                    title: const Text('清空全部缓存？'),
                    content: const Text('将删除所有在线书的离线章节缓存，无法恢复。'),
                    actions: [
                      TextButton(
                        onPressed: () => Navigator.pop(dCtx, false),
                        child: const Text('取消'),
                      ),
                      FilledButton(
                        style: FilledButton.styleFrom(
                          backgroundColor: Colors.redAccent,
                        ),
                        onPressed: () => Navigator.pop(dCtx, true),
                        child: const Text('清空'),
                      ),
                    ],
                  ),
                );
                if (ok == true) {
                  await _mgr.clearAllCache(widget.store);
                }
              },
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final sakura = context.sakura;
    final scheme = Theme.of(context).colorScheme;

    return AnimatedBuilder(
      animation: Listenable.merge([widget.store, _mgr]),
      builder: (context, _) {
        final allOnline = _sortedOnlineBooks();
        final books = _filteredBooks(allOnline);
        final q = _query.trim().toLowerCase();

        return Scaffold(
          backgroundColor: sakura.canvas,
          floatingActionButton: allOnline.isEmpty
              ? null
              : FloatingActionButton(
                  heroTag: 'cache-manage-fab',
                  tooltip: '批量缓存操作',
                  onPressed: _showBatchSheet,
                  child: Icon(
                    _mgr.totalDownloading > 0
                        ? Icons.downloading_rounded
                        : Icons.download_rounded,
                  ),
                ),
          body: SafeArea(
            child: CustomScrollView(
              slivers: [
                SliverToBoxAdapter(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
                    child: Row(
                      children: [
                        IconButton.filledTonal(
                          onPressed: () => Navigator.of(context).maybePop(),
                          icon: const Icon(Icons.arrow_back_rounded),
                          tooltip: '返回',
                        ),
                        const Spacer(),
                        if (_searching)
                          Expanded(
                            flex: 6,
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                              ),
                              child: TextField(
                                controller: _searchCtrl,
                                autofocus: true,
                                decoration: InputDecoration(
                                  hintText: '搜索书名或章节名…',
                                  isDense: true,
                                  filled: true,
                                  fillColor: scheme.surfaceContainerHighest
                                      .withValues(alpha: 0.6),
                                  border: OutlineInputBorder(
                                    borderRadius: BorderRadius.circular(14),
                                    borderSide: BorderSide.none,
                                  ),
                                  contentPadding: const EdgeInsets.symmetric(
                                    horizontal: 12,
                                    vertical: 8,
                                  ),
                                  suffixIcon: IconButton(
                                    icon: const Icon(
                                      Icons.close_rounded,
                                      size: 18,
                                    ),
                                    onPressed: () {
                                      _searchCtrl.clear();
                                      setState(() {
                                        _query = '';
                                        _searching = false;
                                      });
                                    },
                                  ),
                                ),
                                onChanged: (v) => setState(() => _query = v),
                              ),
                            ),
                          )
                        else
                          IconButton.filledTonal(
                            onPressed: () => setState(() => _searching = true),
                            icon: const Icon(Icons.search_rounded),
                            tooltip: '搜索书籍或章节',
                          ),
                        const SizedBox(width: 6),
                        PopupMenuButton<_CacheBookFilter>(
                          tooltip: '筛选状态',
                          initialValue: _filter,
                          onSelected: (v) => setState(() => _filter = v),
                          itemBuilder: (_) => const [
                            PopupMenuItem(
                              value: _CacheBookFilter.all,
                              child: Text('全部在线书'),
                            ),
                            PopupMenuItem(
                              value: _CacheBookFilter.cached,
                              child: Text('仅已缓存'),
                            ),
                            PopupMenuItem(
                              value: _CacheBookFilter.active,
                              child: Text('下载中 / 暂停'),
                            ),
                            PopupMenuItem(
                              value: _CacheBookFilter.failed,
                              child: Text('存在失败章节'),
                            ),
                          ],
                          child: Container(
                            width: 40,
                            height: 40,
                            decoration: BoxDecoration(
                              color: _filter == _CacheBookFilter.all
                                  ? scheme.secondaryContainer.withValues(
                                      alpha: 0.7,
                                    )
                                  : scheme.primary.withValues(alpha: 0.16),
                              shape: BoxShape.circle,
                            ),
                            child: Icon(
                              Icons.filter_alt_outlined,
                              size: 20,
                              color: _filter == _CacheBookFilter.all
                                  ? scheme.onSecondaryContainer
                                  : scheme.primary,
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        IconButton.filledTonal(
                          onPressed: _mgr.scanning
                              ? null
                              : () => _mgr.refreshFromDisk(widget.store),
                          icon: _mgr.scanning
                              ? const SizedBox(
                                  width: 18,
                                  height: 18,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                )
                              : const Icon(Icons.refresh_rounded),
                          tooltip: '刷新缓存状态',
                        ),
                      ],
                    ),
                  ),
                ),
                // 标题与全局统计栏
                SliverToBoxAdapter(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(18, 10, 18, 8),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.baseline,
                          textBaseline: TextBaseline.alphabetic,
                          children: [
                            Text(
                              '缓存管理',
                              style: TextStyle(
                                fontSize: 28,
                                fontWeight: FontWeight.w800,
                                color: sakura.inkPrimary,
                                letterSpacing: -0.3,
                              ),
                            ),
                            const SizedBox(width: 10),
                            if (_mgr.totalBytes > 0)
                              Text(
                                formatBytes(_mgr.totalBytes),
                                style: TextStyle(
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w600,
                                  color: sakura.inkSecondary,
                                ),
                              ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        Text(
                          '下载中:${_mgr.totalDownloading} | 等待:${_mgr.totalWaiting} | 暂停:${_mgr.totalPaused} | 失败:${_mgr.totalFailed} | 已缓存:${_mgr.totalCached}',
                          key: const ValueKey('cache-manage-summary'),
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                            color: sakura.inkPrimary.withValues(alpha: 0.85),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                if (books.isEmpty)
                  SliverFillRemaining(
                    hasScrollBody: false,
                    child: Center(
                      child: Padding(
                        padding: const EdgeInsets.all(28),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.cloud_done_outlined,
                              size: 46,
                              color: sakura.inkSecondary.withValues(
                                alpha: 0.65,
                              ),
                            ),
                            const SizedBox(height: 12),
                            Text(
                              allOnline.isEmpty
                                  ? '书架里还没有在线书籍'
                                  : '当前筛选条件下没有匹配的书籍',
                              style: TextStyle(
                                fontSize: 14,
                                fontWeight: FontWeight.w600,
                                color: sakura.inkSecondary,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  )
                else ...[
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(18, 12, 18, 8),
                      child: Text(
                        '书架书籍（${books.length}）',
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w700,
                          color: scheme.primary,
                        ),
                      ),
                    ),
                  ),
                  for (final book in books) ...[
                    SliverToBoxAdapter(
                      child: _buildBookCard(context, book, sakura, scheme),
                    ),
                    if (_expandedBookIds.contains(book.id))
                      _buildChapterSliver(context, book, q, sakura, scheme),
                  ],
                  const SliverToBoxAdapter(child: SizedBox(height: 92)),
                ],
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildBookCard(
    BuildContext context,
    Book book,
    SakuraColors sakura,
    ColorScheme scheme,
  ) {
    final st = _mgr.stateFor(book);
    final expanded = _expandedBookIds.contains(book.id);
    final total = book.chapterCount;
    final canDownloadMore = st.cachedCount < total || st.failedCount > 0;

    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 4, 14, 6),
      child: Material(
        color: scheme.primaryContainer.withValues(alpha: 0.36),
        borderRadius: BorderRadius.circular(20),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () => _toggleExpand(book),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 14, 12, 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(
                      expanded
                          ? Icons.keyboard_arrow_down_rounded
                          : Icons.keyboard_arrow_right_rounded,
                      color: sakura.inkPrimary,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            book.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 15.5,
                              fontWeight: FontWeight.w800,
                              color: sakura.inkPrimary,
                            ),
                          ),
                          if (book.author.trim().isNotEmpty)
                            Text(
                              book.author,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12,
                                color: sakura.inkSecondary,
                              ),
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: scheme.surface.withValues(alpha: 0.72),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Text(
                        '${st.cachedCount}/$total',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          color: sakura.inkPrimary,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                ClipRRect(
                  borderRadius: BorderRadius.circular(999),
                  child: LinearProgressIndicator(
                    value: st.cachedFraction,
                    minHeight: 5,
                    backgroundColor: scheme.onSurface.withValues(alpha: 0.1),
                    color: scheme.primary,
                  ),
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        '下载中 ${st.downloadingCount} · 等待 ${st.waitingCount} · 暂停 ${st.pausedCount} · 失败 ${st.failedCount}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.5,
                          color: sakura.inkSecondary,
                        ),
                      ),
                    ),
                    if (st.running)
                      IconButton(
                        tooltip: '暂停下载',
                        visualDensity: VisualDensity.compact,
                        icon: Icon(
                          Icons.pause_circle_outline_rounded,
                          color: scheme.primary,
                        ),
                        onPressed: () => _mgr.pauseBook(book.id),
                      )
                    else if (st.paused && st.pausedCount > 0)
                      IconButton(
                        tooltip: '继续下载',
                        visualDensity: VisualDensity.compact,
                        icon: Icon(
                          Icons.play_circle_outline_rounded,
                          color: scheme.primary,
                        ),
                        onPressed: () =>
                            unawaited(_mgr.resumeBook(book, widget.store)),
                      )
                    else if (st.failedCount > 0)
                      IconButton(
                        tooltip: '重试失败章节',
                        visualDensity: VisualDensity.compact,
                        icon: const Icon(
                          Icons.refresh_rounded,
                          color: Colors.orange,
                        ),
                        onPressed: () =>
                            unawaited(_mgr.retryFailed(book, widget.store)),
                      )
                    else if (canDownloadMore)
                      IconButton(
                        tooltip: '开始离线缓存',
                        visualDensity: VisualDensity.compact,
                        icon: Icon(
                          Icons.download_for_offline_outlined,
                          color: scheme.primary,
                        ),
                        onPressed: () => unawaited(
                          _mgr.startBookDownload(book, widget.store),
                        ),
                      ),
                    IconButton(
                      tooltip: '清空本书缓存',
                      visualDensity: VisualDensity.compact,
                      icon: Icon(
                        Icons.delete_outline_rounded,
                        color: st.cachedCount > 0 || st.failedCount > 0
                            ? sakura.inkPrimary
                            : sakura.inkSecondary.withValues(alpha: 0.65),
                      ),
                      onPressed: st.cachedCount > 0 || st.failedCount > 0
                          ? () => _confirmClearBook(book)
                          : null,
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildChapterSliver(
    BuildContext context,
    Book book,
    String query,
    SakuraColors sakura,
    ColorScheme scheme,
  ) {
    final st = _mgr.stateFor(book);
    if (book.chapters.isEmpty) {
      return SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(26, 8, 26, 12),
          child: Text(
            book.storedChapterCount > 0 ? '正在加载章节目录…' : '暂无目录信息',
            style: TextStyle(
              fontSize: 12.5,
              color: sakura.inkSecondary.withValues(alpha: 0.65),
            ),
          ),
        ),
      );
    }

    // 按搜索关键词过滤章节（关键词为空时直接按原索引 O(1) 访问，2400 章零拷贝）
    final bookTitleMatches =
        query.isEmpty ||
        book.title.toLowerCase().contains(query) ||
        book.author.toLowerCase().contains(query);
    final filteredIndices = bookTitleMatches
        ? null
        : <int>[
            for (var i = 0; i < book.chapters.length; i++)
              if (book.chapters[i].title.toLowerCase().contains(query)) i,
          ];
    final count = filteredIndices?.length ?? book.chapters.length;

    return SliverList.builder(
      itemCount: count,
      itemBuilder: (context, pos) {
        final idx = filteredIndices != null ? filteredIndices[pos] : pos;
        final chapter = book.chapters[idx];
        final status = st.statusOf(idx);
        final (label, color) = switch (status) {
          ChapterCacheStatus.cached => ('下载完成', scheme.primary),
          ChapterCacheStatus.downloading => ('下载中…', Colors.blueAccent),
          ChapterCacheStatus.waiting => ('等待下载', sakura.inkSecondary),
          ChapterCacheStatus.paused => ('已暂停', Colors.amber.shade800),
          ChapterCacheStatus.failed => ('下载失败', scheme.error),
          ChapterCacheStatus.notCached => (
            '未缓存',
            sakura.inkSecondary.withValues(alpha: 0.65),
          ),
        };

        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 3),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      chapter.title.trim().isEmpty
                          ? '第 ${idx + 1} 章'
                          : chapter.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        color: sakura.inkPrimary,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      label,
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w500,
                        color: color,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              switch (status) {
                ChapterCacheStatus.downloading => const SizedBox(
                  width: 34,
                  height: 34,
                  child: Center(
                    child: SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                  ),
                ),
                ChapterCacheStatus.cached => IconButton(
                  tooltip: '删除本章缓存',
                  visualDensity: VisualDensity.compact,
                  style: IconButton.styleFrom(
                    backgroundColor: scheme.surfaceContainerHighest.withValues(
                      alpha: 0.55,
                    ),
                  ),
                  icon: Icon(
                    Icons.delete_outline_rounded,
                    size: 18,
                    color: sakura.inkPrimary,
                  ),
                  onPressed: () => unawaited(
                    _mgr.deleteChapterCache(book, widget.store, idx),
                  ),
                ),
                ChapterCacheStatus.failed => IconButton(
                  tooltip: '重试本章',
                  visualDensity: VisualDensity.compact,
                  style: IconButton.styleFrom(
                    backgroundColor: scheme.errorContainer.withValues(
                      alpha: 0.6,
                    ),
                  ),
                  icon: Icon(
                    Icons.refresh_rounded,
                    size: 18,
                    color: scheme.error,
                  ),
                  onPressed: () => unawaited(
                    _mgr.retryFailed(book, widget.store, singleChapter: idx),
                  ),
                ),
                ChapterCacheStatus.notCached ||
                ChapterCacheStatus.paused ||
                ChapterCacheStatus.waiting => IconButton(
                  tooltip: '下载本章',
                  visualDensity: VisualDensity.compact,
                  style: IconButton.styleFrom(
                    backgroundColor: scheme.surfaceContainerHighest.withValues(
                      alpha: 0.55,
                    ),
                  ),
                  icon: Icon(
                    Icons.download_outlined,
                    size: 18,
                    color: sakura.inkSecondary,
                  ),
                  onPressed: status == ChapterCacheStatus.waiting
                      ? null
                      : () => unawaited(
                          _mgr.downloadSingleChapter(book, widget.store, idx),
                        ),
                ),
              },
            ],
          ),
        );
      },
    );
  }
}
