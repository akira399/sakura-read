// 在线搜索：一次输入，多源并发搜索；同书多源自动合并展示，详情页可切换来源。
import 'dart:async';

import 'package:flutter/material.dart';

import '../../data/book_store.dart';
import '../../data/prefs.dart';
import '../../features/book_source/source_debugger_page.dart';
import '../../source/models.dart';
import '../../source/online_repo.dart';
import '../../source/source_store.dart';
import '../widgets/kanban_mascot.dart';
import 'online_book_page.dart';

class SourceSearchPage extends StatefulWidget {
  const SourceSearchPage({
    super.key,
    required this.store,
    required this.bookStore,
    required this.prefs,
    this.initialQuery,
  });

  final SourceStore store;
  final BookStore bookStore;
  final AppPrefs prefs;

  /// 打开时预填并自动搜索的关键词（从书架搜索携带过来）。
  final String? initialQuery;

  @override
  State<SourceSearchPage> createState() => _SourceSearchPageState();
}

/// 合并后的「一本书」：同名同作者的结果聚合，保存各来源变体（保持书源顺序）。
class _MergedBook {
  final List<OnlineBookVariant> variants = [];

  /// 与搜索关键词的相关性（取各变体最高分），用于排序。
  int rank = 0;

  /// 首次出现顺序（稳定排序的兜底键）。
  int order = 0;

  SearchBook get lead => variants.first.book;

  String get title => (lead.name ?? '（未命名）').trim();

  String get author {
    for (final v in variants) {
      final a = cleanDisplayAuthor(v.book.author);
      if (a.isNotEmpty) return a;
    }
    return '';
  }

  String? get bestCoverUrl {
    for (final v in variants) {
      final c = (v.book.coverUrl ?? '').trim();
      if (c.isNotEmpty) return c;
    }
    return null;
  }

  String get bestLatestChapter {
    for (final v in variants) {
      final l = (v.book.latestChapterTitle ?? '').trim();
      if (l.isNotEmpty) return l;
    }
    return '';
  }

  String get bestIntro {
    for (final v in variants) {
      final s = (v.book.intro ?? '').trim();
      if (s.isNotEmpty) return s;
    }
    return '';
  }
}

class _SourceSearchPageState extends State<SourceSearchPage> {
  final TextEditingController _controller = TextEditingController();
  OnlineRepo? _repo;

  List<BookSource> _active = const [];
  final Map<String, _MergedBook> _groups = {};
  final Set<String> _seenUrls = <String>{};
  final List<SourceSearchResult> _failures = [];
  List<_MergedBook> _cachedMerged = const [];
  int _doneCount = 0;
  int _rawCount = 0;
  Timer? _uiTimer;
  bool _dirty = false;
  bool _searching = false;
  int _searchSeq = 0;

  /// 当前搜索关键词（用于结果相关性排序）。
  String _keyword = '';

  /// 搜索范围：`all` / `pinned` / `group:<name>`。
  String _scopeTag = 'all';

  /// 精准搜索：仅展示书名或作者精准匹配的条目。
  bool _exactOnly = false;

  @override
  void initState() {
    super.initState();
    final q = widget.initialQuery?.trim() ?? '';
    if (q.isNotEmpty) {
      _controller.text = q;
      // 首帧后再发起搜索（避免 initState 阶段用到 context 弹提示）
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _start();
      });
    }
  }

  @override
  void dispose() {
    _uiTimer?.cancel();
    _repo?.dispose();
    _controller.dispose();
    super.dispose();
  }

  void _consumeResult(SourceSearchResult r) {
    _doneCount++;
    _rawCount += r.books.length;
    if (!r.ok) _failures.add(r);
    var count = 0;
    for (final b in r.books) {
      if (count >= 40) break;
      final url = (b.bookUrl ?? '').trim();
      if (url.isEmpty) continue;
      if (!_seenUrls.add('${r.source.bookSourceUrl}|$url')) continue;
      count++;
      final key = bookMergeKey(b);
      var group = _groups[key];
      if (group == null) {
        group = _MergedBook()..order = _groups.length;
        _groups[key] = group;
      }
      group.variants.add(OnlineBookVariant(r.source, b));
      final s = bookRelevanceScore(b, _keyword);
      if (s > group.rank) group.rank = s;
    }
    _dirty = true;
    _scheduleUiFlush();
  }

  void _scheduleUiFlush() {
    if (_uiTimer != null) return;
    _uiTimer = Timer(const Duration(milliseconds: 220), () {
      _uiTimer = null;
      if (!mounted || !_dirty) return;
      _flushUi();
    });
  }

  List<BookSource> _resolveScopedSources() {
    final enabled = widget.store.enabled;
    if (_scopeTag == 'pinned') {
      return enabled
          .where((s) => widget.store.isPinned(s.bookSourceUrl))
          .toList();
    }
    if (_scopeTag.startsWith('group:')) {
      final grp = _scopeTag.substring(6);
      return enabled
          .where(
            (s) => SourceStore.splitGroups(s.bookSourceGroup).contains(grp),
          )
          .toList();
    }
    return enabled;
  }

  String _scopeLabel() {
    if (_scopeTag == 'pinned') return '范围：仅置顶';
    if (_scopeTag.startsWith('group:')) return '分组：${_scopeTag.substring(6)}';
    return '范围：全部书源';
  }

  Future<void> _pickSearchScope() async {
    final enabled = widget.store.enabled;
    final groupCounts = <String, int>{};
    for (final s in enabled) {
      for (final g in SourceStore.splitGroups(s.bookSourceGroup)) {
        groupCounts[g] = (groupCounts[g] ?? 0) + 1;
      }
    }
    final groups = groupCounts.keys.toList()
      ..sort((a, b) => groupCounts[b]!.compareTo(groupCounts[a]!));
    final pinnedCount = enabled
        .where((s) => widget.store.isPinned(s.bookSourceUrl))
        .length;

    final picked = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.only(bottom: 16),
          children: [
            const Padding(
              padding: EdgeInsets.fromLTRB(20, 0, 20, 8),
              child: Text(
                '选择搜索书源范围',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800),
              ),
            ),
            ListTile(
              leading: const Icon(Icons.public_rounded),
              title: Text('全部启用书源 (${enabled.length})'),
              trailing: _scopeTag == 'all'
                  ? const Icon(Icons.check_rounded)
                  : null,
              onTap: () => Navigator.pop(ctx, 'all'),
            ),
            if (pinnedCount > 0)
              ListTile(
                leading: const Icon(Icons.push_pin_rounded),
                title: Text('仅置顶书源 ($pinnedCount)'),
                trailing: _scopeTag == 'pinned'
                    ? const Icon(Icons.check_rounded)
                    : null,
                onTap: () => Navigator.pop(ctx, 'pinned'),
              ),
            for (final g in groups)
              ListTile(
                leading: const Icon(Icons.folder_outlined),
                title: Text('$g (${groupCounts[g]})'),
                trailing: _scopeTag == 'group:$g'
                    ? const Icon(Icons.check_rounded)
                    : null,
                onTap: () => Navigator.pop(ctx, 'group:$g'),
              ),
          ],
        ),
      ),
    );
    if (picked == null || picked == _scopeTag || !mounted) return;
    setState(() => _scopeTag = picked);
    if (_controller.text.trim().isNotEmpty && _active.isNotEmpty) {
      unawaited(_start());
    }
  }

  void _flushUi({bool? searching}) {
    _dirty = false;
    final all = _groups.values.toList(growable: false);
    all.sort((a, b) {
      final c = b.rank.compareTo(a.rank);
      if (c != 0) return c;
      final c2 = b.variants.length.compareTo(a.variants.length);
      if (c2 != 0) return c2;
      return a.order.compareTo(b.order);
    });
    final list = _exactOnly
        ? [
            for (final m in all)
              if (normalizeBookTitle(m.title) == normalizeBookTitle(_keyword) ||
                  (normalizeAuthorName(_keyword).isNotEmpty &&
                      normalizeAuthorName(m.author) ==
                          normalizeAuthorName(_keyword)))
                m,
          ]
        : all;
    setState(() {
      _cachedMerged = list;
      if (searching != null) _searching = searching;
    });
  }

  Future<void> _start() async {
    final key = _controller.text.trim();
    if (key.isEmpty || _searching) return;

    final enabled = _resolveScopedSources();
    if (enabled.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            _scopeTag == 'all'
                ? '还没有启用的书源，请先在「设置 → 书源管理」导入'
                : '当前所选范围下没有启用的书源，请切换范围',
          ),
        ),
      );
      return;
    }

    widget.prefs.addSearchHistory(key);
    _uiTimer?.cancel();
    _uiTimer = null;
    final seq = ++_searchSeq;
    setState(() {
      _searching = true;
      _active = enabled;
      _keyword = key;
      _groups.clear();
      _seenUrls.clear();
      _failures.clear();
      _cachedMerged = const [];
      _doneCount = 0;
      _rawCount = 0;
      _dirty = false;
    });

    _repo?.dispose();
    final repo = _repo = OnlineRepo(
      store: widget.store,
      concurrency: widget.prefs.searchConcurrency,
      perSourceTimeout: Duration(seconds: widget.prefs.searchTimeout),
    );
    await repo.searchAll(
      key,
      sourcesOverride: enabled,
      onSourceDone: (r) {
        if (!mounted || seq != _searchSeq) return;
        _consumeResult(r);
      },
    );
    if (!mounted || seq != _searchSeq) return;
    _uiTimer?.cancel();
    _uiTimer = null;
    _flushUi(searching: false);
  }

  Future<void> _searchOptions() async {
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('搜索设置'),
        content: StatefulBuilder(
          builder: (ctx, update) => Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      widget.prefs.searchConcurrency >
                              OnlineRepo.maxEffectiveConcurrency
                          ? '并发书源数：${widget.prefs.searchConcurrency}（实际最高 ${OnlineRepo.maxEffectiveConcurrency}）'
                          : '并发书源数：${widget.prefs.searchConcurrency}',
                    ),
                  ),
                  TextButton(
                    onPressed: () async {
                      final ctrl = TextEditingController(
                        text: '${widget.prefs.searchConcurrency}',
                      );
                      final v = await showDialog<int>(
                        context: ctx,
                        builder: (dCtx) => AlertDialog(
                          title: const Text('自定义并发数'),
                          content: TextField(
                            controller: ctrl,
                            keyboardType: TextInputType.number,
                            decoration: const InputDecoration(
                              labelText: '同时搜索的书源个数',
                              helperText: '1 ~ 999（实际并发上限 128）',
                            ),
                          ),
                          actions: [
                            TextButton(
                              onPressed: () => Navigator.pop(dCtx),
                              child: const Text('取消'),
                            ),
                            FilledButton(
                              onPressed: () => Navigator.pop(
                                dCtx,
                                int.tryParse(ctrl.text.trim()),
                              ),
                              child: const Text('确定'),
                            ),
                          ],
                        ),
                      );
                      if (v != null) {
                        update(
                          () => widget.prefs.setSearchOptions(
                            v.clamp(1, 999),
                            widget.prefs.searchTimeout,
                          ),
                        );
                      }
                    },
                    child: const Text('自定义'),
                  ),
                ],
              ),
              Slider(
                value: widget.prefs.searchConcurrency.clamp(1, 64).toDouble(),
                min: 1,
                max: 64,
                divisions: 63,
                onChanged: (v) => update(
                  () => widget.prefs.setSearchOptions(
                    v.round(),
                    widget.prefs.searchTimeout,
                  ),
                ),
              ),
              Text('单源限时：${widget.prefs.searchTimeout} 秒'),
              Slider(
                value: widget.prefs.searchTimeout.clamp(5, 30).toDouble(),
                min: 5,
                max: 30,
                divisions: 5,
                onChanged: (v) => update(
                  () => widget.prefs.setSearchOptions(
                    widget.prefs.searchConcurrency,
                    v.round(),
                  ),
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('完成'),
          ),
        ],
      ),
    );
  }

  /// 搜索设置 dialog helper above; results are incrementally aggregated into [_groups].

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        titleSpacing: 0,
        title: TextField(
          controller: _controller,
          autofocus: (widget.initialQuery?.trim().isEmpty ?? true),
          textInputAction: TextInputAction.search,
          onSubmitted: (_) => _start(),
          decoration: const InputDecoration(
            hintText: '搜索书名 / 作者',
            border: InputBorder.none,
          ),
        ),
        actions: [
          IconButton(
            tooltip: '搜索设置',
            icon: const Icon(Icons.tune),
            onPressed: _searching ? null : _searchOptions,
          ),
          if (_searching)
            IconButton(
              tooltip: '停止搜索',
              icon: const Icon(Icons.stop_circle_outlined),
              onPressed: () {
                _searchSeq++;
                _uiTimer?.cancel();
                _uiTimer = null;
                _repo?.dispose();
                _repo = null;
                _flushUi(searching: false);
              },
            ),
          IconButton(
            tooltip: '搜索',
            onPressed: _searching ? null : _start,
            icon: _searching
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.search_rounded),
          ),
        ],
      ),
      body: _buildBody(context),
    );
  }

  Widget _buildScopeBar(BuildContext context) {
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.fromLTRB(12, 6, 12, 2),
      child: Row(
        children: [
          ActionChip(
            avatar: const Icon(Icons.filter_list_rounded, size: 16),
            label: Text(_scopeLabel(), style: const TextStyle(fontSize: 11.5)),
            visualDensity: VisualDensity.compact,
            materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
            onPressed: _searching ? null : _pickSearchScope,
          ),
          const SizedBox(width: 6),
          FilterChip(
            selected: _exactOnly,
            label: const Text('精准搜索', style: TextStyle(fontSize: 11.5)),
            visualDensity: VisualDensity.compact,
            materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
            onSelected: (v) {
              _exactOnly = v;
              _flushUi();
            },
          ),
        ],
      ),
    );
  }

  bool _isInShelf(_MergedBook m) {
    for (final v in m.variants) {
      final url = (v.book.bookUrl ?? '').trim();
      if (url.isNotEmpty && widget.bookStore.onlineByPath(url) != null) {
        return true;
      }
    }
    final nt = normalizeBookTitle(m.title);
    final na = normalizeAuthorName(m.author);
    if (nt.isEmpty) return false;
    for (final b in widget.bookStore.books) {
      if (normalizeBookTitle(b.title) == nt) {
        final ba = normalizeAuthorName(b.author);
        if (na.isEmpty || ba.isEmpty || ba == na) return true;
      }
    }
    return false;
  }

  Widget _buildBody(BuildContext context) {
    if (_active.isEmpty) {
      return Column(
        children: [
          _buildScopeBar(context),
          Expanded(
            child: _IdleView(
              hasSources: !widget.store.isEmpty,
              history: widget.prefs.searchHistory,
              onSelectHistory: (q) {
                _controller.text = q;
                _controller.selection = TextSelection.collapsed(
                  offset: q.length,
                );
                unawaited(_start());
              },
              onDeleteHistory: (q) =>
                  setState(() => widget.prefs.removeSearchHistory(q)),
              onClearHistory: () =>
                  setState(() => widget.prefs.clearSearchHistory()),
              onHintTap: () => _controller.text.isEmpty ? null : _start(),
              onOpenAiStudio: () => Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) => SourceDebuggerPage(
                    store: widget.store,
                    prefs: widget.prefs,
                    initialTab: 1,
                  ),
                ),
              ),
            ),
          ),
        ],
      );
    }
    final scheme = Theme.of(context).colorScheme;
    final merged = _cachedMerged;
    final hiddenByExact = _exactOnly && _groups.isNotEmpty && merged.isEmpty;
    final headerCount =
        2 +
        (_failures.isNotEmpty ? 1 : 0) +
        (!_searching && merged.isEmpty && _doneCount == _active.length ? 1 : 0);

    return ListView.builder(
      padding: const EdgeInsets.only(bottom: 40),
      itemCount: headerCount + merged.length,
      itemBuilder: (context, index) {
        if (index == 0) return _buildScopeBar(context);
        if (index == 1) {
          return Padding(
            padding: const EdgeInsets.fromLTRB(16, 6, 16, 2),
            child: Text(
              _searching
                  ? '已完成 $_doneCount / ${_active.length} 个书源 · 已找到 ${merged.length} 本'
                  : '搜索完成：${merged.length} 本（原始 $_rawCount 条 · $_doneCount 个书源）',
              style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
            ),
          );
        }
        var cur = 2;
        if (_failures.isNotEmpty) {
          if (index == cur) return _failuresNotice(context, _failures);
          cur++;
        }
        if (!_searching && merged.isEmpty && _doneCount == _active.length) {
          if (index == cur) {
            return Padding(
              padding: const EdgeInsets.fromLTRB(20, 26, 20, 10),
              child: Column(
                children: [
                  Text(
                    hiddenByExact
                        ? '没有精准匹配「$_keyword」的结果（已过滤 ${_groups.length} 本相关书）'
                        : '没有找到结果',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 13,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  if (hiddenByExact) ...[
                    const SizedBox(height: 10),
                    OutlinedButton(
                      onPressed: () {
                        _exactOnly = false;
                        _flushUi();
                      },
                      child: const Text('关闭精准搜索查看全部'),
                    ),
                  ],
                ],
              ),
            );
          }
          cur++;
        }
        return _mergedTile(context, merged[index - headerCount]);
      },
    );
  }

  Widget _failuresNotice(
    BuildContext context,
    List<SourceSearchResult> failures,
  ) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 6, 16, 2),
      child: Material(
        color: scheme.errorContainer.withValues(alpha: .5),
        borderRadius: BorderRadius.circular(10),
        child: InkWell(
          borderRadius: BorderRadius.circular(10),
          onTap: () => showDialog<void>(
            context: context,
            builder: (ctx) => AlertDialog(
              title: const Text('书源错误'),
              content: SingleChildScrollView(
                child: Text(
                  failures
                      .map((r) => '${r.source.bookSourceName}：${r.error}')
                      .join('\n\n'),
                  style: const TextStyle(fontSize: 12.5, height: 1.6),
                ),
              ),
              actions: [
                IconButton(
                  tooltip: '搜索设置',
                  icon: const Icon(Icons.tune),
                  onPressed: _searching ? null : _searchOptions,
                ),
                if (_searching)
                  IconButton(
                    tooltip: '停止搜索',
                    icon: const Icon(Icons.stop_circle_outlined),
                    onPressed: () {
                      _searchSeq++;
                      _repo?.dispose();
                      _repo = null;
                      setState(() => _searching = false);
                    },
                  ),
                TextButton(
                  onPressed: () => Navigator.pop(ctx),
                  child: const Text('知道了'),
                ),
              ],
            ),
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
            child: Row(
              children: [
                Icon(
                  Icons.error_outline_rounded,
                  size: 15,
                  color: scheme.error,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    '${failures.length} 个书源搜索失败（点击查看）',
                    style: TextStyle(fontSize: 12, color: scheme.error),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _mergedTile(BuildContext context, _MergedBook m) {
    final scheme = Theme.of(context).colorScheme;
    final latest = m.bestLatestChapter;
    final intro = m.bestIntro;
    final sources = m.variants
        .map((v) => v.source.bookSourceName)
        .toSet()
        .join(' / ');
    final inShelf = _isInShelf(m);
    final primaryType = m.variants.isNotEmpty
        ? m.variants.first.source.bookSourceType
        : 0;
    return ListTile(
      leading: _cover(context, m.bestCoverUrl),
      title: Row(
        children: [
          Flexible(
            child: Text(
              m.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 14.5,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
          if (primaryType == 1 || primaryType == 2) ...[
            const SizedBox(width: 6),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
              decoration: BoxDecoration(
                color: primaryType == 1
                    ? scheme.tertiaryContainer
                    : scheme.secondaryContainer,
                borderRadius: BorderRadius.circular(5),
              ),
              child: Text(
                primaryType == 1 ? '有声' : '漫画',
                style: TextStyle(
                  fontSize: 9.5,
                  fontWeight: FontWeight.w700,
                  color: primaryType == 1
                      ? scheme.onTertiaryContainer
                      : scheme.onSecondaryContainer,
                ),
              ),
            ),
          ],
          if (inShelf) ...[
            const SizedBox(width: 6),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
              decoration: BoxDecoration(
                color: scheme.primaryContainer,
                borderRadius: BorderRadius.circular(5),
              ),
              child: Text(
                '已在书架',
                style: TextStyle(
                  fontSize: 9.5,
                  fontWeight: FontWeight.w700,
                  color: scheme.onPrimaryContainer,
                ),
              ),
            ),
          ],
        ],
      ),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            [
              if (m.author.isNotEmpty) m.author,
              if (m.variants.length > 1) '${m.variants.length} 个来源',
              if (latest.isNotEmpty) '最新：$latest',
            ].join(' · '),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 12),
          ),
          const SizedBox(height: 1),
          Text(
            intro.isNotEmpty
                ? '$sources · ${intro.replaceAll('\n', ' ')}'
                : sources,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 10.5, color: scheme.onSurfaceVariant),
          ),
        ],
      ),
      isThreeLine: true,
      trailing: const Icon(Icons.chevron_right_rounded, size: 20),
      onTap: () => _openMerged(context, m),
    );
  }

  void _openMerged(BuildContext context, _MergedBook m) {
    final readable = [
      for (final v in m.variants)
        if (v.source.bookInfoRule != null || v.source.tocRule != null) v,
    ];
    if (readable.isEmpty) {
      _showUnsupportedSheet(context, m);
      return;
    }
    readable.sort((a, b) {
      final ap = widget.store.isPinned(a.source.bookSourceUrl) ? 1 : 0;
      final bp = widget.store.isPinned(b.source.bookSourceUrl) ? 1 : 0;
      if (ap != bp) return bp.compareTo(ap);
      final al = (a.book.latestChapterTitle?.trim().isNotEmpty == true) ? 1 : 0;
      final bl = (b.book.latestChapterTitle?.trim().isNotEmpty == true) ? 1 : 0;
      if (al != bl) return bl.compareTo(al);
      return b.source.weight.compareTo(a.source.weight);
    });
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => OnlineBookPage(
          bookStore: widget.bookStore,
          prefs: widget.prefs,
          variants: readable,
          sourceStoreOverride: widget.store,
        ),
      ),
    );
  }

  void _showUnsupportedSheet(BuildContext context, _MergedBook m) {
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                m.title,
                style: const TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.w800,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                [
                  if (m.author.isNotEmpty) m.author,
                  '来源：${m.variants.map((v) => v.source.bookSourceName).toSet().join(' / ')}',
                ].join(' · '),
                style: TextStyle(
                  fontSize: 12.5,
                  color: Theme.of(ctx).colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 14),
              Row(
                children: [
                  Icon(
                    Icons.info_outline_rounded,
                    size: 16,
                    color: Theme.of(ctx).colorScheme.primary,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      '该来源暂不支持在线阅读（缺少详情/目录规则）\n'
                      '可在「设置 → 书源管理」导入更完整的书源',
                      style: TextStyle(
                        fontSize: 12,
                        color: Theme.of(ctx).colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _cover(BuildContext context, String? url) {
    final placeholder = Container(
      width: 42,
      height: 58,
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.primary.withValues(alpha: .12),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Icon(
        Icons.menu_book_rounded,
        size: 20,
        color: Theme.of(context).colorScheme.primary.withValues(alpha: .7),
      ),
    );
    if (url == null || url.isEmpty) return placeholder;
    return ClipRRect(
      borderRadius: BorderRadius.circular(8),
      child: Image.network(
        url,
        width: 42,
        height: 58,
        fit: BoxFit.cover,
        errorBuilder: (_, _, _) => placeholder,
        loadingBuilder: (_, child, progress) =>
            progress == null ? child : placeholder,
      ),
    );
  }
}

class _IdleView extends StatelessWidget {
  const _IdleView({
    required this.hasSources,
    this.history = const [],
    this.onSelectHistory,
    this.onDeleteHistory,
    this.onClearHistory,
    this.onHintTap,
    this.onOpenAiStudio,
  });

  final bool hasSources;
  final List<String> history;
  final ValueChanged<String>? onSelectHistory;
  final ValueChanged<String>? onDeleteHistory;
  final VoidCallback? onClearHistory;
  final VoidCallback? onHintTap;
  final VoidCallback? onOpenAiStudio;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return ListView(
      padding: const EdgeInsets.all(20),
      children: [
        if (history.isNotEmpty) ...[
          Row(
            children: [
              const Text(
                '搜索历史',
                style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w800),
              ),
              const Spacer(),
              TextButton(
                onPressed: onClearHistory,
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                ),
                child: const Text('清空', style: TextStyle(fontSize: 12)),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final q in history)
                InputChip(
                  label: Text(q, style: const TextStyle(fontSize: 12)),
                  visualDensity: VisualDensity.compact,
                  onPressed: () => onSelectHistory?.call(q),
                  onDeleted: () => onDeleteHistory?.call(q),
                ),
            ],
          ),
          const SizedBox(height: 24),
        ],
        Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const KanbanMascot(size: 140),
              const SizedBox(height: 14),
              Text(
                hasSources ? '输入关键词，一次搜索所有书源' : '先导入书源，或贴入小说站链接由 AI 一键生成',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 13.5,
                  height: 1.6,
                  color: scheme.onSurfaceVariant,
                ),
              ),
              if (onOpenAiStudio != null) ...[
                const SizedBox(height: 14),
                FilledButton.tonalIcon(
                  onPressed: onOpenAiStudio,
                  icon: const Icon(Icons.auto_awesome_rounded, size: 18),
                  label: const Text('没有想要的站点？试试 AI 一键写源'),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}
