// 在线书籍详情页（秒开 + 无阻塞加载 + 首源失败自动切换 + 统一换源面板）。
//
// 对标 Legado MD3 体验：
// - 进入立即展示搜索结果已有的封面、书名、作者、分类、简介与最新章节；
// - 目录在后台异步加载，首源 401/超时/空目录时自动静默尝试最多 3 个备选源；
// - 彻底移除竖排书源胶囊墙与挤字按钮，改为清爽全宽操作栏与统一换源面板。
import 'dart:async';

import 'package:flutter/material.dart';

import '../../data/book_store.dart';
import '../../data/models.dart';
import '../../data/prefs.dart';
import '../../source/online_book_service.dart';
import '../../source/online_repo.dart';
import '../../source/source_store.dart';
import '../reader/reader_page.dart';
import 'source_search_page.dart';
import 'source_switch_sheet.dart';

export '../../source/online_book_service.dart' show OnlineBookVariant;

class OnlineBookPage extends StatefulWidget {
  const OnlineBookPage({
    super.key,
    required this.bookStore,
    required this.prefs,
    required this.variants,
    this.serviceOverride,
    this.sourceStoreOverride,
  });

  final BookStore bookStore;
  final AppPrefs prefs;
  final List<OnlineBookVariant> variants;
  final OnlineBookService? serviceOverride;
  final SourceStore? sourceStoreOverride;

  @override
  State<OnlineBookPage> createState() => _OnlineBookPageState();
}

class _OnlineBookPageState extends State<OnlineBookPage> {
  late final OnlineBookService _service =
      widget.serviceOverride ?? OnlineBookService();
  late final bool _ownsService = widget.serviceOverride == null;
  late final List<OnlineBookVariant> _variants = _dedupeAndSort(
    widget.variants,
  );
  final Map<String, OnlineBookInfo> _infoCache = {};
  final Set<String> _autoTriedKeys = {};
  final ScrollController _scrollController = ScrollController();

  int _loadSeq = 0;
  int _sel = 0;
  bool _loading = true;
  bool _reverseToc = false;
  String? _error;
  OnlineBookInfo? _info;
  List<ChapterRef> _chapters = const [];
  bool _busy = false;

  SourceStore? get _sourceStore =>
      widget.sourceStoreOverride ?? SourceStore.shared;

  List<OnlineBookVariant> _dedupeAndSort(List<OnlineBookVariant> input) {
    final seen = <String>{};
    final out = <OnlineBookVariant>[];
    for (final v in input) {
      final url = (v.book.bookUrl ?? '').trim();
      final k = '${v.source.bookSourceUrl}|$url';
      if (!seen.add(k)) continue;
      out.add(v);
    }
    final store = _sourceStore;
    out.sort((a, b) {
      final ap = store?.isPinned(a.source.bookSourceUrl) == true ? 1 : 0;
      final bp = store?.isPinned(b.source.bookSourceUrl) == true ? 1 : 0;
      if (ap != bp) return bp.compareTo(ap);
      final al = (a.book.latestChapterTitle?.trim().isNotEmpty == true) ? 1 : 0;
      final bl = (b.book.latestChapterTitle?.trim().isNotEmpty == true) ? 1 : 0;
      if (al != bl) return bl.compareTo(al);
      return b.source.weight.compareTo(a.source.weight);
    });
    return out;
  }

  OnlineBookVariant get _variant => _variants[_sel];
  String get _bookUrl => (_variant.book.bookUrl ?? '').trim();
  String get _variantKey => '${_variant.source.bookSourceUrl}|$_bookUrl';

  /// 跨变体聚合的最完整展示信息，确保首帧秒开且不空着。
  String get _displayName {
    final fromInfo = _info?.name?.trim();
    if (fromInfo != null && fromInfo.isNotEmpty) return fromInfo;
    for (final v in [_variant, ..._variants]) {
      final n = v.book.name?.trim();
      if (n != null && n.isNotEmpty) return n;
    }
    return '未命名';
  }

  String get _displayAuthor {
    final fromInfo = cleanDisplayAuthor(_info?.author);
    if (fromInfo.isNotEmpty) return fromInfo;
    for (final v in [_variant, ..._variants]) {
      final a = cleanDisplayAuthor(v.book.author);
      if (a.isNotEmpty) return a;
    }
    return '';
  }

  String? get _displayCover {
    final fromInfo = _info?.coverUrl?.trim();
    if (fromInfo != null && fromInfo.isNotEmpty) return fromInfo;
    for (final v in [_variant, ..._variants]) {
      final c = v.book.coverUrl?.trim();
      if (c != null && c.isNotEmpty) return c;
    }
    return null;
  }

  String get _displayIntro {
    final fromInfo = _info?.intro?.trim() ?? '';
    final fromSeed = _variant.book.intro?.trim() ?? '';
    if (fromInfo.length >= fromSeed.length && fromInfo.isNotEmpty) {
      return fromInfo;
    }
    if (fromSeed.isNotEmpty) return fromSeed;
    for (final v in _variants) {
      final s = v.book.intro?.trim() ?? '';
      if (s.isNotEmpty) return s;
    }
    return '';
  }

  List<String> get _displayTags {
    final raw =
        (_info?.kind?.trim().isNotEmpty == true
            ? _info!.kind!
            : _variant.book.kind ?? '') +
        ((_variant.book.wordCount?.trim().isNotEmpty == true)
            ? ',${_variant.book.wordCount}'
            : '');
    final out = <String>[];
    final seen = <String>{};
    for (final part in raw.split(RegExp(r'[,，/|·\s]+'))) {
      final t = part.trim();
      if (t.isEmpty || t.length > 10) continue;
      if (seen.add(t)) out.add(t);
      if (out.length >= 4) break;
    }
    return out;
  }

  String get _displayLastChapter {
    if (_info?.lastChapter?.trim().isNotEmpty == true) {
      return _info!.lastChapter!.trim();
    }
    if (_chapters.isNotEmpty && _chapters.last.title.trim().isNotEmpty) {
      return _chapters.last.title.trim();
    }
    return _variant.book.latestChapterTitle?.trim() ?? '';
  }

  String get _displayUpdateTime {
    if (_info?.updateTime?.trim().isNotEmpty == true) {
      return _info!.updateTime!.trim();
    }
    return _variant.book.time?.trim() ?? '';
  }

  /// 书架里已有的同一本书（任一来源变体命中即算）。
  Book? get _shelfBook {
    for (final v in _variants) {
      final url = (v.book.bookUrl ?? '').trim();
      if (url.isEmpty) continue;
      final b = widget.bookStore.onlineByPath(url);
      if (b != null) return b;
    }
    return null;
  }

  @override
  void initState() {
    super.initState();
    _load(allowAutoFallback: true);
  }

  @override
  void dispose() {
    _scrollController.dispose();
    if (_ownsService) _service.dispose();
    super.dispose();
  }

  Future<void> _load({
    bool allowAutoFallback = false,
    String? fallbackFromName,
  }) async {
    final seq = ++_loadSeq;
    if (_bookUrl.isEmpty) {
      setState(() {
        _loading = false;
        _error = '这本书缺少详情页地址';
      });
      return;
    }

    final cached = _infoCache[_variantKey];
    if (cached != null) {
      setState(() {
        _info = cached;
        _chapters = cached.chapters;
        _loading = false;
        _error = cached.chapters.isEmpty ? '目录为空（可能源规则失效或站点改版）' : null;
      });
      return;
    }

    setState(() {
      _loading = true;
      _error = null;
      _info = null;
      _chapters = const [];
    });

    try {
      final info = await _service
          .fetchInfo(_variant.source, _bookUrl, seed: _variant.book)
          .timeout(const Duration(seconds: 25));
      if (!mounted || seq != _loadSeq) return;
      if (info.chapters.isEmpty &&
          allowAutoFallback &&
          _autoTriedKeys.length < 3) {
        final nextIdx = _findNextUntriedIndex();
        if (nextIdx != null) {
          final prevName = fallbackFromName ?? _variant.source.bookSourceName;
          _autoTriedKeys.add(_variantKey);
          setState(() => _sel = nextIdx);
          await _load(allowAutoFallback: true, fallbackFromName: prevName);
          return;
        }
      }
      _infoCache[_variantKey] = info;
      setState(() {
        _info = info;
        _chapters = info.chapters;
        _loading = false;
        _error = info.chapters.isEmpty ? '目录为空（可能源规则失效或站点改版）' : null;
      });
      if (fallbackFromName != null && info.chapters.isNotEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              '「$fallbackFromName」暂不可用，已自动切换至「${_variant.source.bookSourceName}」',
            ),
            duration: const Duration(seconds: 2),
          ),
        );
      }
    } catch (e) {
      if (!mounted || seq != _loadSeq) return;
      _autoTriedKeys.add(_variantKey);
      if (allowAutoFallback && _autoTriedKeys.length < 4) {
        final nextIdx = _findNextUntriedIndex();
        if (nextIdx != null) {
          final prevName = fallbackFromName ?? _variant.source.bookSourceName;
          setState(() => _sel = nextIdx);
          await _load(allowAutoFallback: true, fallbackFromName: prevName);
          return;
        }
      }
      setState(() {
        _loading = false;
        _error = '$e';
      });
    }
  }

  int? _findNextUntriedIndex() {
    for (var i = 0; i < _variants.length; i++) {
      if (i == _sel) continue;
      final v = _variants[i];
      final key = '${v.source.bookSourceUrl}|${(v.book.bookUrl ?? '').trim()}';
      if (!_autoTriedKeys.contains(key)) return i;
    }
    return null;
  }

  void _switchSource(int index) {
    if (index == _sel || _busy) return;
    setState(() => _sel = index);
    _load(allowAutoFallback: false);
  }

  Future<void> _openSourcePicker() async {
    final store = _sourceStore;
    if (store == null) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('书源模块尚未初始化')));
      return;
    }
    final picked = await showOnlineVariantPickerSheet(
      context,
      sourceStore: store,
      bookTitle: _displayName,
      bookAuthor: _displayAuthor,
      currentUrl: _bookUrl,
      initialVariants: _variants,
      cachedInfos: _infoCache,
      serviceOverride: widget.serviceOverride,
    );
    if (picked == null || !mounted) return;
    final idx = _variants.indexWhere(
      (v) =>
          v.book.bookUrl == picked.book.bookUrl &&
          v.source.bookSourceUrl == picked.source.bookSourceUrl,
    );
    if (idx >= 0) {
      _switchSource(idx);
    } else {
      setState(() {
        _variants.add(picked);
        _sel = _variants.length - 1;
      });
      _load(allowAutoFallback: false);
    }
  }

  // ---------- 书架 / 换源 / 阅读 ----------

  Future<void> _addToShelf({bool silent = false}) async {
    if (_shelfBook != null || _busy) return;
    if (_chapters.isEmpty) {
      if (!silent && mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('目录为空，不能加入书架（可先换源）')));
      }
      return;
    }
    setState(() => _busy = true);
    try {
      final id = Book.newId();
      final coverUrl = _displayCover;

      final book = Book(
        id: id,
        title: _displayName,
        author: _displayAuthor,
        format: BookFormat.online,
        path: _bookUrl,
        sourceUrl: _variant.source.bookSourceUrl,
        originName: _variant.source.bookSourceName,
        bookType: _variant.source.bookSourceType,
        mangaMode: _variant.source.bookSourceType == 2,
        generatedCover: true,
        intro: _displayIntro,
        chapters: _chapters,
      );
      widget.bookStore.addOnline(book);
      await widget.bookStore.flush();
      if (coverUrl != null && coverUrl.isNotEmpty) {
        final referer = _bookUrl;
        unawaited(
          () async {
            final path = await widget.bookStore.downloadOnlineCover(
              coverUrl,
              id,
              refererUrl: referer,
            );
            if (path == null || widget.bookStore.byId(id)?.coverPath != null) {
              return;
            }
            await widget.bookStore.updateCover(
              id,
              coverPath: path,
              generatedCover: false,
            );
            if (mounted) setState(() {});
          }().catchError((Object _) {}),
        );
      }
      if (!mounted) return;
      setState(() {});
      if (!silent) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('已加入书架，可以随时接着看啦')));
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('保存失败，请检查存储空间后重试')));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 已入架但当前选中的是另一个来源 → 换源（保留进度，清空旧缓存）。
  Future<void> _switchShelfSource(Book shelf) async {
    if (_busy) return;
    if (_chapters.isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('该来源目录为空，无法切换（可先换源）')));
      }
      return;
    }
    setState(() => _busy = true);
    try {
      await widget.bookStore.switchOnlineSource(
        shelf.id,
        path: _bookUrl,
        sourceUrl: _variant.source.bookSourceUrl,
        chapters: _chapters,
        title: _displayName,
        author: _displayAuthor,
        intro: _displayIntro,
        bookType: _variant.source.bookSourceType,
      );
      await widget.bookStore.flush();
      if (!mounted) return;
      setState(() {});
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已切换书源：${_variant.source.bookSourceName}')),
      );
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('保存失败，请检查存储空间后重试')));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _openReader(int chapterIndex) async {
    if (_chapters.isEmpty) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('目录尚未就绪，请稍候或切换书源')));
      return;
    }
    final shelf = _shelfBook;
    if (shelf == null) {
      await _addToShelf(silent: true);
    } else if (shelf.path != _bookUrl) {
      await _switchShelfSource(shelf);
    }
    final book = widget.bookStore.onlineByPath(_bookUrl);
    if (book == null || !mounted) return;
    widget.bookStore.touch(book.id);
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => ReaderPage(
          store: widget.bookStore,
          prefs: widget.prefs,
          bookId: book.id,
          chapterIndex: chapterIndex,
        ),
      ),
    );
    if (mounted) setState(() {});
  }

  // ---------- 界面 ----------

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final author = _displayAuthor;
    final intro = _displayIntro;
    final coverUrl = _displayCover;
    final lastChapter = _displayLastChapter;
    final updateTime = _displayUpdateTime;
    final tags = _displayTags;

    final shelf = _shelfBook;
    final inShelf = shelf != null && shelf.path == _bookUrl;
    final shelfFromOther = shelf != null && shelf.path != _bookUrl
        ? _sourceStore?.byUrl(shelf.sourceUrl ?? '')?.bookSourceName
        : null;
    final readIndex = inShelf
        ? shelf.safeChapterIndex.clamp(
            0,
            _chapters.isEmpty ? 0 : _chapters.length - 1,
          )
        : 0;
    final hasProgress = inShelf && readIndex > 0;

    return Scaffold(
      appBar: AppBar(
        title: Text(
          _displayName,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w800),
        ),
        actions: [
          IconButton(
            tooltip: '换源',
            icon: const Icon(Icons.swap_horiz_rounded),
            onPressed: _openSourcePicker,
          ),
        ],
      ),
      body: CustomScrollView(
        controller: _scrollController,
        slivers: [
          // 顶部秒开书籍信息卡（带柔和底色渐变）
          SliverToBoxAdapter(
            child: Container(
              margin: const EdgeInsets.fromLTRB(16, 8, 16, 0),
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [
                    scheme.primaryContainer.withValues(alpha: .36),
                    scheme.surfaceContainerHighest.withValues(alpha: .42),
                  ],
                ),
                borderRadius: BorderRadius.circular(18),
                border: Border.all(
                  color: scheme.outlineVariant.withValues(alpha: .35),
                ),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _Cover(url: coverUrl, title: _displayName),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          _displayName,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 18,
                            fontWeight: FontWeight.w900,
                            height: 1.28,
                          ),
                        ),
                        if (_variant.source.bookSourceType == 1 ||
                            _variant.source.bookSourceType == 2) ...[
                          const SizedBox(height: 5),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 7,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: _variant.source.bookSourceType == 1
                                  ? scheme.tertiaryContainer
                                  : scheme.secondaryContainer,
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  _variant.source.bookSourceType == 1
                                      ? Icons.headphones_rounded
                                      : Icons.collections_rounded,
                                  size: 12,
                                  color: _variant.source.bookSourceType == 1
                                      ? scheme.onTertiaryContainer
                                      : scheme.onSecondaryContainer,
                                ),
                                const SizedBox(width: 3),
                                Text(
                                  _variant.source.bookSourceType == 1
                                      ? '有声'
                                      : '漫画',
                                  style: TextStyle(
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w700,
                                    color: _variant.source.bookSourceType == 1
                                        ? scheme.onTertiaryContainer
                                        : scheme.onSecondaryContainer,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                        const SizedBox(height: 6),
                        if (author.isNotEmpty)
                          GestureDetector(
                            onTap: () {
                              final store = _sourceStore;
                              if (store == null) {
                                ScaffoldMessenger.of(context).showSnackBar(
                                  const SnackBar(content: Text('书源模块尚未初始化')),
                                );
                                return;
                              }
                              Navigator.of(context).push(
                                MaterialPageRoute(
                                  builder: (_) => SourceSearchPage(
                                    store: store,
                                    bookStore: widget.bookStore,
                                    prefs: widget.prefs,
                                    initialQuery: author,
                                  ),
                                ),
                              );
                            },
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Flexible(
                                  child: Text(
                                    author,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 13,
                                      color: scheme.primary,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 2),
                                Icon(
                                  Icons.search_rounded,
                                  size: 13,
                                  color: scheme.primary,
                                ),
                              ],
                            ),
                          ),
                        const SizedBox(height: 6),
                        // 紧凑单行可点击书源指示器（替代旧的 20 源胶囊瀑布流）
                        InkWell(
                          borderRadius: BorderRadius.circular(8),
                          onTap: _openSourcePicker,
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 4,
                            ),
                            decoration: BoxDecoration(
                              color: scheme.surface.withValues(alpha: .72),
                              borderRadius: BorderRadius.circular(8),
                              border: Border.all(
                                color: scheme.outlineVariant.withValues(
                                  alpha: .55,
                                ),
                              ),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Flexible(
                                  child: Text(
                                    _variant.source.bookSourceName,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      fontSize: 11.5,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                ),
                                if (_variants.length > 1) ...[
                                  const SizedBox(width: 4),
                                  Text(
                                    '共 ${_variants.length} 源',
                                    style: TextStyle(
                                      fontSize: 11,
                                      color: scheme.primary,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ],
                                const SizedBox(width: 2),
                                Icon(
                                  Icons.expand_more_rounded,
                                  size: 15,
                                  color: scheme.onSurfaceVariant,
                                ),
                              ],
                            ),
                          ),
                        ),
                        if (tags.isNotEmpty) ...[
                          const SizedBox(height: 8),
                          Wrap(
                            spacing: 5,
                            runSpacing: 5,
                            children: [
                              for (final t in tags)
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 7,
                                    vertical: 2,
                                  ),
                                  decoration: BoxDecoration(
                                    color: scheme.secondaryContainer.withValues(
                                      alpha: .7,
                                    ),
                                    borderRadius: BorderRadius.circular(6),
                                  ),
                                  child: Text(
                                    t,
                                    style: TextStyle(
                                      fontSize: 10.5,
                                      color: scheme.onSecondaryContainer,
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),

          // 全宽清爽操作栏（彻底杜绝 3 行竖字按钮）
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
              child: Row(
                children: [
                  Expanded(child: _leftButton(shelf, inShelf)),
                  const SizedBox(width: 8),
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: _openSourcePicker,
                      style: OutlinedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                      ),
                      icon: const Icon(Icons.swap_horiz_rounded, size: 17),
                      label: Text(
                        _variants.length > 1 ? '换源(${_variants.length})' : '换源',
                        maxLines: 1,
                        softWrap: false,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: FilledButton.icon(
                      onPressed: _chapters.isEmpty
                          ? null
                          : () => _openReader(readIndex),
                      style: FilledButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                      ),
                      icon: Icon(
                        _variant.source.bookSourceType == 1
                            ? Icons.headphones_rounded
                            : _variant.source.bookSourceType == 2
                            ? Icons.collections_rounded
                            : Icons.auto_stories_rounded,
                        size: 17,
                      ),
                      label: Text(
                        _variant.source.bookSourceType == 1
                            ? (hasProgress ? '继续收听' : '开始收听')
                            : _variant.source.bookSourceType == 2
                            ? (hasProgress ? '继续看漫' : '开始看漫')
                            : (hasProgress ? '继续阅读' : '开始阅读'),
                        maxLines: 1,
                        softWrap: false,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),

          // 最新章节 / 更新时间 / 章节数 状态栏
          if (lastChapter.isNotEmpty ||
              updateTime.isNotEmpty ||
              _chapters.isNotEmpty ||
              shelfFromOther != null)
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 9,
                  ),
                  decoration: BoxDecoration(
                    color: scheme.surfaceContainerHighest.withValues(
                      alpha: .42,
                    ),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (hasProgress && _chapters.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 3),
                          child: Text(
                            '在读：${_chapters[readIndex].title}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w700,
                              color: scheme.primary,
                            ),
                          ),
                        ),
                      if (lastChapter.isNotEmpty)
                        Text(
                          '最新：$lastChapter',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 12),
                        ),
                      if (_chapters.isNotEmpty || updateTime.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.only(top: 2),
                          child: Text(
                            [
                              if (_chapters.isNotEmpty)
                                '共 ${_chapters.length} 章',
                              if (updateTime.isNotEmpty) '更新：$updateTime',
                            ].join(' · '),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11.5,
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                      if (shelfFromOther != null)
                        Padding(
                          padding: const EdgeInsets.only(top: 2),
                          child: Text(
                            '书架版本来自：$shelfFromOther',
                            style: TextStyle(
                              fontSize: 11.5,
                              color: scheme.primary,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),

          // 简介
          if (intro.isNotEmpty)
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 2),
                child: _ExpandableIntro(text: intro),
              ),
            ),

          // 目录标题栏（正序/倒序切换 + 状态指示）
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(18, 12, 10, 4),
              child: Row(
                children: [
                  Icon(
                    Icons.format_list_bulleted_rounded,
                    size: 17,
                    color: scheme.primary,
                  ),
                  const SizedBox(width: 6),
                  const Text(
                    '目录',
                    style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800),
                  ),
                  if (_chapters.isNotEmpty) ...[
                    const SizedBox(width: 8),
                    Text(
                      '${_chapters.length} 章',
                      style: TextStyle(
                        fontSize: 12,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                  const Spacer(),
                  if (_chapters.length > 1)
                    TextButton.icon(
                      onPressed: () =>
                          setState(() => _reverseToc = !_reverseToc),
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                      ),
                      icon: Icon(
                        _reverseToc
                            ? Icons.arrow_upward_rounded
                            : Icons.arrow_downward_rounded,
                        size: 15,
                      ),
                      label: Text(
                        _reverseToc ? '倒序' : '正序',
                        style: const TextStyle(fontSize: 12),
                      ),
                    ),
                ],
              ),
            ),
          ),

          // 目录加载中 / 内联失败卡片（绝不把整个详情页替换成全屏报错）/ 章节列表
          if (_loading)
            const SliverToBoxAdapter(
              child: Padding(
                padding: EdgeInsets.fromLTRB(18, 8, 18, 36),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    LinearProgressIndicator(minHeight: 2.5),
                    SizedBox(height: 12),
                    Text('正在从当前书源加载最新目录…', style: TextStyle(fontSize: 12.5)),
                  ],
                ),
              ),
            )
          else if (_error != null)
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 6, 16, 36),
                child: Container(
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: scheme.errorContainer.withValues(alpha: .35),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(
                      color: scheme.error.withValues(alpha: .28),
                    ),
                  ),
                  child: Column(
                    children: [
                      Icon(
                        Icons.cloud_off_rounded,
                        size: 32,
                        color: scheme.error.withValues(alpha: .85),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        '目录加载失败：$_error',
                        textAlign: TextAlign.center,
                        style: const TextStyle(fontSize: 13, height: 1.5),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '简介已保留，可重试当前源或一键切换到其他可用源',
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 11.5,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(height: 12),
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          FilledButton.icon(
                            onPressed: () => _load(allowAutoFallback: false),
                            icon: const Icon(Icons.refresh_rounded, size: 17),
                            label: const Text('重试'),
                          ),
                          const SizedBox(width: 10),
                          OutlinedButton.icon(
                            onPressed: _openSourcePicker,
                            icon: const Icon(
                              Icons.swap_horiz_rounded,
                              size: 17,
                            ),
                            label: const Text('换个书源'),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            )
          else
            SliverList.builder(
              itemCount: _chapters.length,
              itemBuilder: (context, i) {
                final realIdx = _reverseToc ? _chapters.length - 1 - i : i;
                final ch = _chapters[realIdx];
                final isReading = inShelf && realIdx == readIndex;
                return ListTile(
                  dense: true,
                  visualDensity: VisualDensity.compact,
                  title: Text(
                    ch.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13.5,
                      color: isReading ? scheme.primary : null,
                      fontWeight: isReading ? FontWeight.w700 : null,
                    ),
                  ),
                  trailing: isReading
                      ? Icon(
                          Icons.bookmark_rounded,
                          size: 16,
                          color: scheme.primary,
                        )
                      : null,
                  onTap: () => _openReader(realIdx),
                );
              },
            ),
          const SliverPadding(padding: EdgeInsets.only(bottom: 30)),
        ],
      ),
    );
  }

  Widget _leftButton(Book? shelf, bool inShelf) {
    final compactStyle = OutlinedButton.styleFrom(
      padding: const EdgeInsets.symmetric(horizontal: 10),
    );
    if (shelf == null) {
      return OutlinedButton.icon(
        onPressed: _busy || _chapters.isEmpty ? null : () => _addToShelf(),
        style: compactStyle,
        icon: _busy
            ? const SizedBox(
                width: 14,
                height: 14,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : const Icon(Icons.bookmark_add_outlined, size: 17),
        label: const Text(
          '加书架',
          maxLines: 1,
          softWrap: false,
          overflow: TextOverflow.ellipsis,
        ),
      );
    }
    if (inShelf) {
      return OutlinedButton.icon(
        onPressed: null,
        style: compactStyle,
        icon: const Icon(Icons.check_rounded, size: 17),
        label: const Text(
          '已在书架',
          maxLines: 1,
          softWrap: false,
          overflow: TextOverflow.ellipsis,
        ),
      );
    }
    return OutlinedButton.icon(
      onPressed: _busy || _chapters.isEmpty
          ? null
          : () => _switchShelfSource(shelf),
      style: compactStyle,
      icon: _busy
          ? const SizedBox(
              width: 14,
              height: 14,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : const Icon(Icons.swap_horiz_rounded, size: 17),
      label: const Text(
        '切至此源',
        maxLines: 1,
        softWrap: false,
        overflow: TextOverflow.ellipsis,
      ),
    );
  }
}

class _Cover extends StatelessWidget {
  const _Cover({required this.url, required this.title});

  final String? url;
  final String title;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final placeholder = Container(
      width: 96,
      height: 132,
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            scheme.primary.withValues(alpha: .55),
            scheme.secondary.withValues(alpha: .55),
          ],
        ),
        borderRadius: BorderRadius.circular(12),
      ),
      alignment: Alignment.center,
      padding: const EdgeInsets.all(8),
      child: Text(
        title,
        maxLines: 3,
        overflow: TextOverflow.ellipsis,
        textAlign: TextAlign.center,
        style: const TextStyle(
          color: Colors.white,
          fontSize: 12,
          fontWeight: FontWeight.w700,
          height: 1.3,
        ),
      ),
    );
    final u = url ?? '';
    if (u.isEmpty) return placeholder;
    return ClipRRect(
      borderRadius: BorderRadius.circular(12),
      child: Image.network(
        u,
        width: 96,
        height: 132,
        fit: BoxFit.cover,
        errorBuilder: (_, _, _) => placeholder,
        loadingBuilder: (_, child, progress) =>
            progress == null ? child : placeholder,
      ),
    );
  }
}

/// 简介：默认最多 5 行，点击「展开全部」查看全文。
class _ExpandableIntro extends StatefulWidget {
  const _ExpandableIntro({required this.text});

  final String text;

  @override
  State<_ExpandableIntro> createState() => _ExpandableIntroState();
}

class _ExpandableIntroState extends State<_ExpandableIntro> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest.withValues(alpha: .42),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            widget.text.trim(),
            maxLines: _expanded ? null : 5,
            overflow: _expanded ? null : TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 12.5, height: 1.65),
          ),
          const SizedBox(height: 4),
          GestureDetector(
            onTap: () => setState(() => _expanded = !_expanded),
            child: Text(
              _expanded ? '收起' : '展开全部',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w700,
                color: scheme.primary,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
