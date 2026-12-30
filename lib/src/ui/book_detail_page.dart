import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../data/book_store.dart';
import '../data/models.dart';
import '../data/offline_download_manager.dart';
import '../data/offline_downloader.dart';
import '../data/prefs.dart';
import '../source/source_store.dart';
import '../theme/app_theme.dart';
import 'cache_manage_page.dart';
import 'reader/reader_page.dart';
import 'folder_picker_page.dart';
import 'source/online_cover_picker_sheet.dart';
import 'source/source_search_page.dart';
import 'source/source_switch_sheet.dart';
import 'widgets/book_cover.dart';
import 'widgets/cute.dart';

/// 书籍详情页：封面 / 信息 / 简介 / 目录 / 离线缓存。
class BookDetailPage extends StatefulWidget {
  const BookDetailPage({
    super.key,
    required this.store,
    required this.prefs,
    required this.bookId,
  });

  final BookStore store;
  final AppPrefs prefs;
  final String bookId;

  @override
  State<BookDetailPage> createState() => _BookDetailPageState();
}

class _BookDetailPageState extends State<BookDetailPage> {
  OfflineDownloadManager get _mgr => OfflineDownloadManager.instance;

  /// 当前下载进度（null = 没在下载）。
  OfflineDownloadProgress? _progress;

  /// 已缓存章节数（进度展示用）。
  int? _cachedCount;

  bool _autoSwitchTriggered = false;

  BookStore get store => widget.store;

  Book? get _book => store.byId(widget.bookId);

  void _onDownloadChanged() {
    if (!mounted) return;
    final st = _mgr.peekState(widget.bookId);
    setState(() {
      _progress = st?.toOfflineProgress();
      if (st != null) _cachedCount = st.cachedCount;
    });
  }

  @override
  void initState() {
    super.initState();
    _mgr.addListener(_onDownloadChanged);
    _progress = _mgr.peekState(widget.bookId)?.toOfflineProgress();
    _refreshCachedCount();
    store.ensureChaptersLoaded(widget.bookId).then((_) {
      if (!mounted) return;
      setState(() {});
      if (!_autoSwitchTriggered && (_book?.isOnlineShell ?? false)) {
        _autoSwitchTriggered = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) unawaited(_autoSwitchForShellBook());
        });
      }
    });
  }

  Future<void> _autoSwitchForShellBook() async {
    final book = _book;
    if (book == null || !book.isOnlineShell) return;
    final sourceStore = SourceStore.shared;
    if (sourceStore == null || sourceStore.enabled.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('尚未导入可用书源，请先去「书源管理」导入书源后再换源')),
      );
      return;
    }
    await _switchSource(context, book);
  }

  @override
  void dispose() {
    _mgr.removeListener(_onDownloadChanged);
    super.dispose();
  }

  Future<void> _refreshCachedCount() async {
    final n = await store.cachedChapterCount(widget.bookId);
    if (mounted) setState(() => _cachedCount = n);
  }

  /// 缓存整本（在线书）：逐章抓取并落盘，可随时暂停并在缓存管理页查看详情。
  Future<void> _downloadAll() async {
    final book = _book;
    if (book == null) return;
    if (_mgr.isBookRunning(book.id)) return;
    await store.ensureChaptersLoaded(book.id);
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context);

    final result = await _mgr.startBookDownload(book, store);

    if (!mounted) return;
    await _refreshCachedCount();
    if (!mounted) return;

    final ok = _cachedCount ?? _mgr.stateFor(book).cachedCount;
    messenger.showSnackBar(
      SnackBar(
        content: Text(
          result.cancelled
              ? '已暂停（已缓存 $ok 章，下次可继续）'
              : result.failed == 0
              ? '整本已缓存，断网也能读啦 🎀'
              : '已缓存 $ok 章，${result.failed} 章失败（可在缓存管理重试）',
        ),
        duration: const Duration(seconds: 3),
      ),
    );
  }

  Future<void> _exportTxt() async {
    final book = _book;
    if (book == null) return;
    final messenger = ScaffoldMessenger.of(context);
    final saved = await store.exportCachedOnlineBookToTxt(book);
    if (!mounted) return;
    messenger.showSnackBar(
      SnackBar(
        content: Text(saved == null ? '还没有已缓存的章节，请先缓存后再导出' : '已导出 TXT：$saved'),
        duration: const Duration(seconds: 4),
      ),
    );
  }

  Future<void> _editBookInfo() async {
    final book = _book;
    if (book == null) return;
    final titleCtrl = TextEditingController(text: book.title);
    final authorCtrl = TextEditingController(text: book.author);
    final introCtrl = TextEditingController(text: book.intro);
    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('编辑书籍信息'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: titleCtrl,
                decoration: const InputDecoration(labelText: '书名'),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: authorCtrl,
                decoration: const InputDecoration(labelText: '作者'),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: introCtrl,
                maxLines: 4,
                minLines: 2,
                decoration: const InputDecoration(labelText: '简介'),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    if (saved == true && mounted) {
      store.updateBookInfo(
        book.id,
        title: titleCtrl.text,
        author: authorCtrl.text,
        intro: introCtrl.text,
      );
    }
    titleCtrl.dispose();
    authorCtrl.dispose();
    introCtrl.dispose();
  }

  Future<void> _pickLocalCover() async {
    final picked = await Navigator.of(context).push<List<String>>(
      MaterialPageRoute(
        builder: (_) =>
            const FolderPickerPage(mode: PickerMode.images, title: '选择新封面'),
      ),
    );
    if (picked == null || picked.isEmpty || _book == null) return;
    try {
      final src = File(picked.first);
      if (await src.length() > 20 * 1024 * 1024) throw StateError('too large');
      await store.coverDir.create(recursive: true);
      final target =
          '${store.coverDir.path}/${_book!.id}-${DateTime.now().microsecondsSinceEpoch}.img';
      await src.copy(target);
      await store.updateCover(
        _book!.id,
        coverPath: target,
        generatedCover: false,
      );
      if (mounted) setState(() {});
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('封面导入失败')));
      }
    }
  }

  Future<void> _pickOnlineCover() async {
    final book = _book;
    if (book == null) return;
    final sourceStore = SourceStore.shared;
    if (sourceStore == null) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('书源模块尚未初始化')));
      }
      return;
    }
    final savedPath = await showOnlineCoverPickerSheet(
      context,
      book: book,
      bookStore: store,
      sourceStore: sourceStore,
      prefs: widget.prefs,
    );
    if (savedPath == null || !mounted) return;
    final current = _book;
    if (current == null) return;
    await store.updateCover(
      current.id,
      coverPath: savedPath,
      generatedCover: false,
    );
    if (!mounted) return;
    setState(() {});
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('已更换在线封面 🎀')));
  }

  Future<void> _resetCover() async {
    final book = _book;
    if (book == null) return;
    await store.updateCover(book.id, coverPath: null, generatedCover: true);
    if (mounted) setState(() {});
  }

  Future<void> _showCoverOptions() async {
    final book = _book;
    if (book == null) return;
    final hasCustomCover = book.coverPath != null && !book.generatedCover;
    final choice = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        top: false,
        child: SingleChildScrollView(
          padding: const EdgeInsets.only(bottom: 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                leading: const Icon(Icons.public_rounded),
                title: const Text('在线搜索各书源封面'),
                subtitle: const Text('从已启用书源搜集本书封面候选'),
                onTap: () => Navigator.pop(ctx, 'online'),
              ),
              ListTile(
                leading: const Icon(Icons.photo_library_outlined),
                title: const Text('从本地图片选择封面'),
                onTap: () => Navigator.pop(ctx, 'local'),
              ),
              if (hasCustomCover)
                ListTile(
                  leading: const Icon(Icons.restore_rounded),
                  title: const Text('恢复默认封面'),
                  onTap: () => Navigator.pop(ctx, 'reset'),
                ),
            ],
          ),
        ),
      ),
    );
    if (!mounted) return;
    switch (choice) {
      case 'online':
        await _pickOnlineCover();
      case 'local':
        await _pickLocalCover();
      case 'reset':
        await _resetCover();
    }
  }

  void _searchByAuthor(String author) {
    final trimmed = author.trim();
    if (trimmed.isEmpty || trimmed == '佚名') return;
    final sourceStore = SourceStore.shared;
    if (sourceStore == null) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('书源模块尚未初始化')));
      return;
    }
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => SourceSearchPage(
          store: sourceStore,
          bookStore: store,
          prefs: widget.prefs,
          initialQuery: trimmed,
        ),
      ),
    );
  }

  /// 清空本书缓存。
  Future<void> _clearCache() async {
    final book = _book;
    if (book != null) {
      await _mgr.clearBookCache(book, store);
    } else {
      await store.clearBookCache(widget.bookId);
    }
    await _refreshCachedCount();
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('已清除本书缓存')));
  }

  void _openCacheManage() {
    Navigator.of(context)
        .push(
          MaterialPageRoute<void>(
            builder: (_) => CacheManagePage(
              store: store,
              initialExpandedBookId: widget.bookId,
            ),
          ),
        )
        .then((_) => _refreshCachedCount());
  }

  /// 目录区锚点：「查看目录」快捷入口直接滚到这里。
  final GlobalKey _chaptersKey = GlobalKey();

  void _jumpToChapters() {
    final ctx = _chaptersKey.currentContext;
    if (ctx == null) return;
    Scrollable.ensureVisible(
      ctx,
      duration: const Duration(milliseconds: 260),
      curve: Curves.easeOut,
      alignment: 0,
    );
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: store,
      builder: (context, _) {
        final book = store.byId(widget.bookId);
        if (book == null) {
          return Scaffold(
            appBar: AppBar(),
            body: const Center(child: Text('这本书不在书架里了')),
          );
        }
        final isOnline = book.format == BookFormat.online;
        final isShell = book.isOnlineShell;
        return Scaffold(
          floatingActionButton: FloatingActionButton.small(
            heroTag: 'edit-cover-${book.id}',
            tooltip: '更换封面',
            onPressed: _showCoverOptions,
            child: const Icon(Icons.image_outlined),
          ),
          body: CustomScrollView(
            slivers: [
              SliverToBoxAdapter(
                child: _Header(
                  book: book,
                  store: store,
                  onEditInfo: _editBookInfo,
                  onTapCover: _showCoverOptions,
                  onTapAuthor:
                      book.author.trim().isNotEmpty &&
                          book.author.trim() != '佚名'
                      ? () => _searchByAuthor(book.author)
                      : null,
                ),
              ),
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
                  child: _Actions(
                    book: book,
                    onContinue: () => _openReader(context, book),
                    onOpenChapters: _jumpToChapters,
                    onSwitchSource: isOnline
                        ? () => _switchSource(context, book)
                        : null,
                    onDownload:
                        isOnline && !isShell && !_mgr.isBookRunning(book.id)
                        ? _downloadAll
                        : null,
                  ),
                ),
              ),
              // 离线缓存状态 / 下载进度（仅已绑定书源的在线书）
              if (isOnline && !isShell)
                SliverToBoxAdapter(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
                    child: _OfflineCard(
                      book: book,
                      cachedCount: _cachedCount,
                      progress: _progress,
                      onDownload: _downloadAll,
                      onCancel: () => _mgr.pauseBook(book.id),
                      onClear: _clearCache,
                      onExportTxt: _exportTxt,
                      onManageCache: _openCacheManage,
                    ),
                  ),
                ),
              if (book.intro.isNotEmpty)
                SliverToBoxAdapter(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(16, 14, 16, 0),
                    child: _IntroCard(intro: book.intro),
                  ),
                ),
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(20, 18, 20, 8),
                  child: Row(
                    key: _chaptersKey,
                    children: [
                      Icon(
                        Icons.format_list_numbered_rounded,
                        size: 18,
                        color: Theme.of(context).colorScheme.primary,
                      ),
                      const SizedBox(width: 8),
                      Text(
                        '目录 · 共 ${book.chapterCount} 章',
                        style: const TextStyle(
                          fontWeight: FontWeight.w800,
                          fontSize: 15,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 30),
                sliver: isShell
                    ? SliverToBoxAdapter(
                        child: SoftCard(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const SectionTitle(
                                icon: Icons.swap_horiz_rounded,
                                title: '尚未绑定书源目录',
                              ),
                              const SizedBox(height: 8),
                              Text(
                                book.chapterIndex > 0
                                    ? '已保留备份进度：第 ${book.chapterIndex + 1} 章${book.latestChapterTitle.isNotEmpty ? '（${book.latestChapterTitle}）' : ''}'
                                    : '点击下方按钮自动在本地书源中搜索并绑定目录',
                                style: TextStyle(
                                  fontSize: 12.5,
                                  height: 1.5,
                                  color: Theme.of(context)
                                      .colorScheme
                                      .onSurfaceVariant,
                                ),
                              ),
                              const SizedBox(height: 12),
                              FilledButton.icon(
                                onPressed: () => _switchSource(context, book),
                                icon: const Icon(Icons.swap_horiz_rounded),
                                label: const Text('自动换源搜索'),
                              ),
                            ],
                          ),
                        ),
                      )
                    : book.chapters.isEmpty && book.storedChapterCount > 0
                    ? const SliverToBoxAdapter(
                        child: Padding(
                          padding: EdgeInsets.symmetric(vertical: 28),
                          child: Center(
                            child: SizedBox(
                              width: 24,
                              height: 24,
                              child: CircularProgressIndicator(
                                strokeWidth: 2.2,
                              ),
                            ),
                          ),
                        ),
                      )
                    : SliverList.separated(
                        itemCount: book.chapters.length,
                        separatorBuilder: (_, _) => const SizedBox(height: 6),
                        itemBuilder: (context, index) => _ChapterTile(
                          book: book,
                          index: index,
                          onTap: () => _openChapter(context, book, index),
                        ),
                      ),
              ),
            ],
          ),
        );
      },
    );
  }

  Future<void> _openReader(BuildContext context, Book book) async {
    var target = book;
    if (book.isOnlineShell) {
      final ok = await _switchSource(context, book);
      if (!ok || !mounted) return;
      target = store.byId(book.id) ?? book;
    }
    if (!context.mounted) return;
    store.touch(target.id);
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => ReaderPage(
          store: store,
          prefs: widget.prefs,
          bookId: target.id,
          chapterIndex: target.isOnlineShell
              ? target.chapterIndex
              : target.safeChapterIndex,
          charOffset: target.charOffset,
        ),
      ),
    );
  }

  void _openChapter(BuildContext context, Book book, int index) {
    store.touch(book.id);
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => ReaderPage(
          store: store,
          prefs: widget.prefs,
          bookId: book.id,
          chapterIndex: index,
          charOffset: index == book.safeChapterIndex ? book.charOffset : 0,
        ),
      ),
    );
  }

  /// 在线书换源：自动搜索候选 → 选择 → 切换（保留阅读进度）。
  Future<bool> _switchSource(BuildContext context, Book book) async {
    final sourceStore = SourceStore.shared;
    if (sourceStore == null) return false;
    final messenger = ScaffoldMessenger.of(context);
    final ok = await showSourceSwitchSheet(
      context,
      bookStore: store,
      sourceStore: sourceStore,
      book: book,
    );
    if (ok) {
      messenger.showSnackBar(const SnackBar(content: Text('已换源 🎀')));
    }
    return ok;
  }
}

class _Header extends StatelessWidget {
  const _Header({
    required this.book,
    required this.store,
    this.onEditInfo,
    this.onTapCover,
    this.onTapAuthor,
  });

  final Book book;
  final BookStore store;
  final VoidCallback? onEditInfo;
  final VoidCallback? onTapCover;
  final VoidCallback? onTapAuthor;

  @override
  Widget build(BuildContext context) {
    final topPad = MediaQuery.paddingOf(context).top;
    // 头部即渐变容器本身：渐变铺满整个头部（含状态栏区域），状态栏透明 →
    // 头部颜色直接透到状态栏底下（用户偏好这种透明观感）。
    return Stack(
      children: [
        // 背景：封面模糊 + 主题渐变
        Positioned.fill(
          child: Container(
            decoration: BoxDecoration(
              gradient: SakuraTheme.headerGradient(context),
            ),
          ),
        ),
        Positioned.fill(
          child: RepaintBoundary(
            child: ClipRect(
              child: ImageFiltered(
                imageFilter: ui.ImageFilter.blur(sigmaX: 22, sigmaY: 22),
                child: Opacity(
                  opacity: .45,
                  child: SizedBox.expand(
                    child: FittedBox(
                      fit: BoxFit.cover,
                      child: SizedBox(
                        width: 240,
                        height: 320,
                        child: BookCover(book: book, radius: 0),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
        Positioned.fill(
          child: DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [
                  const Color(0xFF1F1624).withValues(alpha: .42),
                  const Color(0xFF1F1624).withValues(alpha: .62),
                ],
              ),
            ),
          ),
        ),
        Container(
          padding: EdgeInsets.fromLTRB(8, topPad + 4, 16, 20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  IconButton(
                    onPressed: () => Navigator.of(context).pop(),
                    icon: const Icon(
                      Icons.arrow_back_rounded,
                      color: Colors.white,
                    ),
                  ),
                  const Spacer(),
                  if (onEditInfo != null)
                    IconButton(
                      onPressed: onEditInfo,
                      tooltip: '编辑书籍信息',
                      icon: const Icon(
                        Icons.edit_outlined,
                        color: Colors.white,
                      ),
                    ),
                ],
              ),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  GestureDetector(
                    onTap: onTapCover,
                    child: Hero(
                      tag: 'book-cover-${book.id}',
                      child: RepaintBoundary(
                        child: SizedBox(
                          width: 112,
                          height: 156,
                          child: Stack(
                            fit: StackFit.expand,
                            children: [
                              BookCover(
                                book: book,
                                radius: 14,
                                elevated: true,
                                showTextOnGenerated: false,
                              ),
                              if (onTapCover != null)
                                Positioned(
                                  right: 6,
                                  bottom: 6,
                                  child: Container(
                                    padding: const EdgeInsets.all(4),
                                    decoration: BoxDecoration(
                                      color: Colors.black.withValues(
                                        alpha: 0.55,
                                      ),
                                      borderRadius: BorderRadius.circular(8),
                                    ),
                                    child: const Icon(
                                      Icons.photo_camera_outlined,
                                      size: 13,
                                      color: Colors.white,
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 16),
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            book.title,
                            maxLines: 3,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 21,
                              fontWeight: FontWeight.w900,
                              height: 1.25,
                            ),
                          ),
                          const SizedBox(height: 8),
                          if (onTapAuthor != null)
                            InkWell(
                              onTap: onTapAuthor,
                              borderRadius: BorderRadius.circular(8),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  vertical: 2,
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Flexible(
                                      child: Text(
                                        book.author.trim(),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          color: Colors.white.withValues(
                                            alpha: .94,
                                          ),
                                          fontSize: 13,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 4),
                                    const Icon(
                                      Icons.search_rounded,
                                      size: 13,
                                      color: Colors.white70,
                                    ),
                                  ],
                                ),
                              ),
                            )
                          else
                            Text(
                              book.author.isEmpty ? '佚名' : book.author,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: Colors.white.withValues(alpha: .9),
                                fontSize: 13,
                              ),
                            ),
                          const SizedBox(height: 12),
                          Wrap(
                            spacing: 8,
                            runSpacing: 6,
                            children: [
                              _chip(book.formatLabel),
                              _chip('${book.chapterCount} 章'),
                              if (book.totalChars > 0)
                                _chip(_charsLabel(book.totalChars)),
                              if (book.finished) _chip('已读完'),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }

  static String _charsLabel(int chars) {
    if (chars >= 10000) {
      return '${(chars / 10000).toStringAsFixed(1)} 万字';
    }
    return '$chars 字';
  }

  Widget _chip(String text) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
    decoration: BoxDecoration(
      color: Colors.white.withValues(alpha: .22),
      borderRadius: BorderRadius.circular(20),
    ),
    child: Text(
      text,
      style: const TextStyle(
        color: Colors.white,
        fontSize: 11,
        fontWeight: FontWeight.w700,
      ),
    ),
  );
}

class _Actions extends StatelessWidget {
  const _Actions({
    required this.book,
    required this.onContinue,
    required this.onOpenChapters,
    this.onSwitchSource,
    this.onDownload,
  });

  final Book book;
  final VoidCallback onContinue;
  final VoidCallback onOpenChapters;
  final VoidCallback? onSwitchSource;

  /// 「缓存整本」入口（仅在线书提供）。
  final VoidCallback? onDownload;

  @override
  Widget build(BuildContext context) {
    final started = book.lastReadAt > 0 && !book.finished;
    final scheme = Theme.of(context).colorScheme;
    // 用户反馈（截图借鉴「阅读」详情页）：四个圆角图标入口 + 底部主按钮，
    // 比原来「一排按钮 + 进度胶囊」更好扫读。
    Widget tile(IconData icon, String label, VoidCallback? onTap) {
      return Expanded(
        child: InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 10),
            child: Column(
              children: [
                Icon(
                  icon,
                  size: 22,
                  color: onTap == null
                      ? scheme.onSurfaceVariant.withValues(alpha: .4)
                      : scheme.primary,
                ),
                const SizedBox(height: 6),
                Text(
                  label,
                  style: TextStyle(
                    fontSize: 11.5,
                    color: onTap == null
                        ? scheme.onSurfaceVariant.withValues(alpha: .5)
                        : scheme.onSurface,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return Column(
      children: [
        SoftCard(
          radius: 18,
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
          color: scheme.surface,
          child: Row(
            children: [
              tile(Icons.menu_book_rounded, '目录', onOpenChapters),
              tile(Icons.swap_horiz_rounded, '换源', onSwitchSource),
              tile(Icons.cloud_download_rounded, '缓存', onDownload),
              tile(Icons.insights_rounded, '进度 ${book.progressLabel}', null),
            ],
          ),
        ),
        const SizedBox(height: 10),
        SizedBox(
          width: double.infinity,
          child: FilledButton.icon(
            onPressed: onContinue,
            icon: const Icon(Icons.auto_stories_rounded, size: 20),
            label: Text(
              book.isOnlineShell
                  ? '选源并开始阅读'
                  : book.finished
                  ? '重新阅读'
                  : started
                  ? '继续阅读 · 第 ${book.safeChapterIndex + 1} 章'
                  : '开始阅读',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ),
      ],
    );
  }
}

/// 离线缓存卡片（仅在线书）：显示已缓存章节 / 下载进度 / 操作按钮。
///
/// 用户反馈「不支持离线缓存」：这里让用户能把整本提前下好，
/// 之后地铁 / 飞机上断网也能接着读。
class _OfflineCard extends StatelessWidget {
  const _OfflineCard({
    required this.book,
    required this.cachedCount,
    required this.progress,
    required this.onDownload,
    required this.onCancel,
    required this.onClear,
    this.onExportTxt,
    this.onManageCache,
  });

  final Book book;

  /// 已缓存章节数（null = 还在统计）。
  final int? cachedCount;

  /// 下载进度（null = 空闲）。
  final OfflineDownloadProgress? progress;

  final VoidCallback onDownload;
  final VoidCallback onCancel;
  final VoidCallback onClear;
  final VoidCallback? onExportTxt;
  final VoidCallback? onManageCache;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final total = book.chapterCount;
    final cached = cachedCount ?? 0;
    final p = progress;
    final downloading = p != null;

    return SoftCard(
      radius: 18,
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                Icons.cloud_download_rounded,
                size: 18,
                color: scheme.primary,
              ),
              const SizedBox(width: 8),
              const Text(
                '离线缓存',
                style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w800),
              ),
              const Spacer(),
              Text(
                cachedCount == null ? '统计中…' : '已缓存 $cached / $total 章',
                style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
              ),
            ],
          ),
          const SizedBox(height: 6),
          if (downloading) ...[
            ClipRRect(
              borderRadius: BorderRadius.circular(6),
              child: LinearProgressIndicator(value: p.fraction, minHeight: 7),
            ),
            const SizedBox(height: 6),
            Row(
              children: [
                Expanded(
                  child: Text(
                    '正在缓存第 ${p.currentChapter + 1} 章 · '
                    '${p.done}/${p.total}'
                    '${p.failed > 0 ? '（${p.failed} 章失败）' : ''}',
                    style: TextStyle(
                      fontSize: 11.5,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ),
                TextButton(
                  onPressed: onCancel,
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                  ),
                  child: const Text('暂停', style: TextStyle(fontSize: 12.5)),
                ),
              ],
            ),
          ] else ...[
            Text(
              cached >= total && total > 0
                  ? '整本已缓存，断网也能读啦～'
                  : '提前缓存整本，没网时也能接着看',
              style: TextStyle(fontSize: 11.5, color: scheme.onSurfaceVariant),
            ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                OutlinedButton.icon(
                  onPressed: onDownload,
                  style: OutlinedButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                  ),
                  icon: const Icon(Icons.download_rounded, size: 17),
                  label: Text(
                    cached > 0 && cached < total ? '继续缓存' : '缓存整本',
                    style: const TextStyle(fontSize: 12.5),
                  ),
                ),
                if (onManageCache != null)
                  OutlinedButton.icon(
                    onPressed: onManageCache,
                    style: OutlinedButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                    ),
                    icon: const Icon(Icons.inventory_2_outlined, size: 17),
                    label: const Text('缓存管理', style: TextStyle(fontSize: 12.5)),
                  ),
                if (cached > 0) ...[
                  if (onExportTxt != null)
                    OutlinedButton.icon(
                      onPressed: onExportTxt,
                      style: OutlinedButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                      ),
                      icon: const Icon(Icons.save_alt_rounded, size: 17),
                      label: const Text(
                        '导出 TXT',
                        style: TextStyle(fontSize: 12.5),
                      ),
                    ),
                  TextButton.icon(
                    onPressed: onClear,
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                    ),
                    icon: const Icon(Icons.delete_outline_rounded, size: 17),
                    label: const Text('清除缓存', style: TextStyle(fontSize: 12.5)),
                  ),
                ],
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _IntroCard extends StatefulWidget {
  const _IntroCard({required this.intro});

  final String intro;

  @override
  State<_IntroCard> createState() => _IntroCardState();
}

class _IntroCardState extends State<_IntroCard> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return SoftCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SectionTitle(icon: Icons.menu_book_rounded, title: '简介'),
          const SizedBox(height: 10),
          Text(
            widget.intro,
            maxLines: _expanded ? null : 3,
            overflow: _expanded ? null : TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 13,
              height: 1.7,
              color: scheme.onSurface.withValues(alpha: .86),
            ),
          ),
          if (widget.intro.length > 90)
            Align(
              alignment: Alignment.centerRight,
              child: TextButton(
                onPressed: () => setState(() => _expanded = !_expanded),
                child: Text(_expanded ? '收起' : '展开'),
              ),
            ),
        ],
      ),
    );
  }
}

class _ChapterTile extends StatelessWidget {
  const _ChapterTile({
    required this.book,
    required this.index,
    required this.onTap,
  });

  final Book book;
  final int index;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final chapter = book.chapters[index];
    final isCurrent = index == book.safeChapterIndex && book.lastReadAt > 0;
    final isRead =
        index < book.safeChapterIndex ||
        (index == book.safeChapterIndex && book.finished);
    return Material(
      color: isCurrent ? scheme.primary.withValues(alpha: .12) : scheme.surface,
      borderRadius: BorderRadius.circular(14),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(14),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
          child: Row(
            children: [
              SizedBox(
                width: 30,
                child: isRead
                    ? Icon(Icons.check_rounded, size: 17, color: scheme.primary)
                    : Text(
                        '${index + 1}',
                        style: TextStyle(
                          fontWeight: FontWeight.w800,
                          fontSize: 12.5,
                          color: isCurrent ? scheme.primary : null,
                        ),
                      ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  chapter.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontWeight: isCurrent ? FontWeight.w900 : FontWeight.w500,
                    fontSize: 14,
                    color: isRead && !isCurrent
                        ? scheme.onSurfaceVariant
                        : null,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Text(
                chapter.charCount > 0 ? '${chapter.charCount} 字' : '',
                style: TextStyle(
                  fontSize: 10.5,
                  color: scheme.onSurfaceVariant,
                ),
              ),
              if (isCurrent) ...[
                const SizedBox(width: 6),
                Icon(
                  Icons.play_circle_fill_rounded,
                  color: scheme.primary,
                  size: 22,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
