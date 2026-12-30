// 发现页：按书源分类浏览书单。
//
// 结构与体验：
//   1. 智能排序：已验证可用 > 置顶 > 未失效 > 权重高 > 静态优先 > 顺序/名称；
//   2. 自动挑源：首次进入发现页若默认源失败，自动快速尝试后续候选直到找到有书的源；
//   3. 并发健康检测：一键并发检测全部发现源可用性，可筛选「仅看可用源」，并可一键关闭失效发现源（不影响搜书）；
//   4. 可搜索、按分组筛选的高性能书源选择器（ListView.builder，千源不卡顿）+ 置顶常用源；
//   5. 分页加载更多书单。
import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/material.dart';

import '../../core/theme/sakura_layout.dart';
import '../../data/book_store.dart';
import '../../data/prefs.dart';
import '../../features/book_source/source_debugger_page.dart';
import '../../features/rss/rss_page.dart';
import '../../source/legado_native_engine.dart';
import '../../source/models.dart';
import '../../source/online_repo.dart';
import '../../source/source_store.dart';
import '../widgets/cute.dart';
import 'online_book_page.dart';

/// 单个书源的发现页健康检测快照。
class _ExploreHealth {
  const _ExploreHealth({
    required this.ok,
    this.bookCount = 0,
    this.elapsedMs = 0,
    this.error,
  });

  final bool ok;
  final int bookCount;
  final int elapsedMs;
  final String? error;
}

/// 同名书的多个来源。
class _MergedBook {
  _MergedBook(this.title, this.author);

  final String title;
  final String author;
  final List<(BookSource, SearchBook)> variants = [];

  SearchBook get lead => variants.first.$2;
}

class DiscoverPage extends StatefulWidget {
  const DiscoverPage({
    super.key,
    required this.bookStore,
    required this.prefs,
    required this.sourceStore,
  });

  final BookStore bookStore;
  final AppPrefs prefs;
  final SourceStore sourceStore;

  @override
  State<DiscoverPage> createState() => _DiscoverPageState();
}

class _DiscoverPageState extends State<DiscoverPage> {
  static int _probeSeq = 0;

  late final OnlineRepo _repo = OnlineRepo(
    store: widget.sourceStore,
    perSourceTimeout: const Duration(seconds: 8),
  );
  final ScrollController _scrollController = ScrollController();

  /// 会话级健康缓存与分类缓存（切 tab / 重进页面保留）。
  final Map<String, _ExploreHealth> _healthMap = {};
  final Map<String, List<ExploreCategory>> _catCache = {};

  /// 支持发现页的书源。
  List<BookSource> _sources = const [];

  /// 当前选中的书源。
  BookSource? _source;

  /// 当前源的分类。
  List<ExploreCategory> _categories = const [];

  /// 当前选中的分类。
  ExploreCategory? _category;

  int _loadSeq = 0;
  bool _loading = false;
  bool _loadingMore = false;
  bool _hasMore = true;
  int _page = 1;
  String? _statusHint;
  String? _error;
  List<_MergedBook> _books = const [];

  /// 并发健康检测状态。
  bool _probing = false;
  bool _probeCancelled = false;
  bool _onlyWorking = false;
  int _probeDone = 0;
  int _probeTotal = 0;
  String _probeCancelGroup = '';

  /// 当前模式：0 = 书源发现，1 = RSS 订阅。
  int _mode = 0;

  /// 统计信息（无可用源时提示用）。
  ({int capable, int total, int jsOnly})? _stats;

  Set<String> get _workingUrls => {
    for (final e in _healthMap.entries)
      if (e.value.ok) e.key,
  };

  Set<String> get _failedUrls => {
    for (final e in _healthMap.entries)
      if (!e.value.ok) e.key,
  };

  bool get _isTestEnv => Platform.environment['FLUTTER_TEST'] == 'true';

  List<BookSource> get _displaySources {
    if (!_onlyWorking) return _sources;
    final working = _workingUrls;
    final filtered = _sources
        .where((s) => working.contains(s.bookSourceUrl))
        .toList();
    return filtered.isEmpty ? _sources : filtered;
  }

  @override
  void initState() {
    super.initState();
    _scrollController.addListener(_onScroll);
    widget.sourceStore.addListener(_onStoreChanged);
    _reloadSources(autoSelect: true, autoFallback: !_isTestEnv);
  }

  @override
  void dispose() {
    _stopProbe(notify: false);
    _scrollController.dispose();
    _repo.dispose();
    widget.sourceStore.removeListener(_onStoreChanged);
    super.dispose();
  }

  void _onScroll() {
    if (_loading || _loadingMore || !_hasMore) return;
    if (!_scrollController.hasClients) return;
    final pos = _scrollController.position;
    if (pos.pixels >= pos.maxScrollExtent - 280) {
      _loadMore();
    }
  }

  List<BookSource> _sortedCapable() => _repo.exploreCapableSources(
    workingUrls: _workingUrls,
    failedUrls: _failedUrls,
  );

  List<ExploreCategory> _syncCatsFor(BookSource s) {
    final cached = _catCache[s.bookSourceUrl];
    if (cached != null && cached.isNotEmpty) return cached;
    final parsed = OnlineRepo.parseExploreCategories(s);
    if (parsed.isNotEmpty) _catCache[s.bookSourceUrl] = parsed;
    return parsed;
  }

  Future<List<ExploreCategory>> _resolveCatsFor(BookSource s) async {
    final syncCats = _syncCatsFor(s);
    if (syncCats.isNotEmpty) return syncCats;
    if (OnlineRepo.hasJsExplore(s)) {
      final asyncCats = await OnlineRepo.parseExploreCategoriesAsync(s);
      if (asyncCats.isNotEmpty) {
        _catCache[s.bookSourceUrl] = asyncCats;
      }
      return asyncCats;
    }
    return const [];
  }

  void _onStoreChanged() {
    if (!mounted) return;
    final list = _sortedCapable();
    final keep = _source;
    final keepAlive =
        keep != null && list.any((s) => s.bookSourceUrl == keep.bookSourceUrl);
    setState(() {
      _sources = list;
      _stats = _repo.exploreStats();
      if (_onlyWorking && _workingUrls.isEmpty) _onlyWorking = false;
      if (keepAlive) return;
      _books = const [];
      _error = null;
      _statusHint = null;
      if (list.isEmpty) {
        _source = null;
        _categories = const [];
        _category = null;
        return;
      }
      _source = list.first;
      _categories = _syncCatsFor(list.first);
      _category = _categories.isEmpty ? null : _categories.first;
    });
    if (!keepAlive && _source != null) {
      unawaited(_selectSource(_source!, autoFallback: !_isTestEnv));
    }
  }

  /// 重新枚举支持发现页的书源。
  void _reloadSources({bool autoSelect = false, bool autoFallback = false}) {
    final list = _sortedCapable();
    setState(() {
      _sources = list;
      _stats = _repo.exploreStats();
      if (list.isEmpty) {
        _source = null;
        _categories = const [];
        _category = null;
        _books = const [];
        _error = null;
        _statusHint = null;
        return;
      }
      if (_source == null ||
          autoSelect ||
          !list.any((s) => s.bookSourceUrl == _source!.bookSourceUrl)) {
        _source = list.first;
        _categories = _syncCatsFor(list.first);
        _category = _categories.isNotEmpty ? _categories.first : null;
      }
    });
    final current = _source;
    if (current != null && !autoSelect && _category != null) {
      _load();
    } else if (current != null && autoSelect) {
      if (_isTestEnv) {
        if (_category != null) _load();
      } else {
        unawaited(_selectSource(current, autoFallback: autoFallback));
      }
    }
  }

  /// 切换书源（支持异步求值 `@js:` / `<js>` exploreUrl；可选自动回退查找可用源）。
  Future<void> _selectSource(BookSource s, {bool autoFallback = false}) async {
    if (autoFallback && _workingUrls.isEmpty && _sources.length > 1) {
      await _autoFindWorkingSource(startFrom: s);
      return;
    }
    final seq = ++_loadSeq;
    final syncCats = _syncCatsFor(s);
    setState(() {
      _source = s;
      _categories = syncCats;
      _category = syncCats.isNotEmpty ? syncCats.first : null;
      _books = const [];
      _error = null;
      _statusHint = null;
      _page = 1;
      _hasMore = true;
      _loading = true;
    });
    if (syncCats.isEmpty && OnlineRepo.hasJsExplore(s)) {
      final asyncCats = await _resolveCatsFor(s);
      if (!mounted || seq != _loadSeq) return;
      if (asyncCats.isEmpty) {
        _healthMap[s.bookSourceUrl] = const _ExploreHealth(
          ok: false,
          error: '分类脚本未返回可用分类',
        );
        setState(() {
          _loading = false;
          _error = '该书源的分类脚本未返回有效分类';
        });
        return;
      }
      setState(() {
        _categories = asyncCats;
        _category = asyncCats.first;
      });
    }
    if (_category == null) {
      if (!mounted || seq != _loadSeq) return;
      setState(() {
        _loading = false;
        _error = '该书源没有可用分类';
      });
      return;
    }
    await _load(existingSeq: seq);
  }

  /// 自动按优先级尝试最多 6 个候选源，命中第一个有书单的源立即展示。
  Future<void> _autoFindWorkingSource({BookSource? startFrom}) async {
    final seq = ++_loadSeq;
    final candidates = <BookSource>[
      ?startFrom,
      for (final s in _sources)
        if (startFrom == null || s.bookSourceUrl != startFrom.bookSourceUrl) s,
    ].take(6).toList();
    if (candidates.isEmpty) return;

    setState(() {
      _loading = true;
      _error = null;
      _books = const [];
      _page = 1;
      _hasMore = true;
    });

    BookSource? lastSource;
    List<ExploreCategory> lastCats = const [];
    String? lastError;

    for (var i = 0; i < candidates.length; i++) {
      if (!mounted || seq != _loadSeq) return;
      final candidate = candidates[i];
      lastSource = candidate;
      setState(() {
        _source = candidate;
        _statusHint = '正在自动挑选可用发现源 (${i + 1}/${candidates.length})…';
      });
      final cats = await _resolveCatsFor(candidate);
      if (!mounted || seq != _loadSeq) return;
      if (cats.isEmpty) {
        _healthMap[candidate.bookSourceUrl] = const _ExploreHealth(
          ok: false,
          error: '无有效分类',
        );
        lastError = '该书源未解析到有效分类';
        continue;
      }
      lastCats = cats;
      final result = await _repo.exploreSource(
        candidate,
        cats.first,
        page: 1,
        timeout: const Duration(seconds: 6),
      );
      if (!mounted || seq != _loadSeq) return;
      final merged = _merge([result]);
      if (result.error == null && merged.isNotEmpty) {
        _healthMap[candidate.bookSourceUrl] = _ExploreHealth(
          ok: true,
          bookCount: merged.length,
          elapsedMs: result.elapsedMs,
        );
        setState(() {
          _loading = false;
          _statusHint = null;
          _error = null;
          _source = candidate;
          _categories = cats;
          _category = cats.first;
          _books = merged;
          _sources = _sortedCapable();
          _page = 1;
          _hasMore = merged.length >= 5;
        });
        return;
      }
      final err = result.error ?? '未解析到书单';
      lastError = err;
      _healthMap[candidate.bookSourceUrl] = _ExploreHealth(
        ok: false,
        elapsedMs: result.elapsedMs,
        error: err,
      );
    }

    if (!mounted || seq != _loadSeq) return;
    setState(() {
      _loading = false;
      _statusHint = null;
      _source = lastSource;
      _categories = lastCats;
      _category = lastCats.isNotEmpty ? lastCats.first : null;
      _sources = _sortedCapable();
      _error =
          '已自动尝试前 ${candidates.length} 个书源仍未拿到书单（$lastError），可点下方「一键筛选可用源」';
    });
  }

  /// 一键跳到下一个非失效发现源。
  void _nextSource() {
    final pool = _displaySources;
    if (pool.isEmpty) return;
    final curUrl = _source?.bookSourceUrl;
    final startIdx = curUrl == null
        ? -1
        : pool.indexWhere((s) => s.bookSourceUrl == curUrl);
    for (var offset = 1; offset <= pool.length; offset++) {
      final cand = pool[(startIdx + offset) % pool.length];
      if (_healthMap[cand.bookSourceUrl]?.ok == false && pool.length > 1) {
        continue;
      }
      unawaited(_selectSource(cand));
      return;
    }
    unawaited(_selectSource(pool[(startIdx + 1) % pool.length]));
  }

  /// 切换分类。
  void _selectCategory(ExploreCategory c) {
    if (_category?.title == c.title && _category?.url == c.url) return;
    setState(() {
      _category = c;
      _books = const [];
      _error = null;
      _statusHint = null;
      _page = 1;
      _hasMore = true;
    });
    _load();
  }

  Future<void> _load({int? existingSeq}) async {
    final seq = existingSeq ?? ++_loadSeq;
    final source = _source;
    final category = _category;
    if (source == null || category == null) {
      if (mounted && seq == _loadSeq) setState(() => _loading = false);
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
      _statusHint = null;
      _page = 1;
      _hasMore = true;
    });
    final result = await _repo.exploreSource(source, category, page: 1);
    if (!mounted || seq != _loadSeq) return;
    final merged = _merge([result]);
    final ok = result.error == null && merged.isNotEmpty;
    _healthMap[source.bookSourceUrl] = _ExploreHealth(
      ok: ok,
      bookCount: merged.length,
      elapsedMs: result.elapsedMs,
      error: ok ? null : (result.error ?? '未解析到书单'),
    );
    setState(() {
      _loading = false;
      _books = merged;
      _hasMore = ok && merged.length >= 5;
      _sources = _sortedCapable();
      if (result.error != null) {
        _error = '抓取失败：${result.error}';
      } else if (merged.isEmpty) {
        _error = '这个分类没有解析到书单（该源可能改版或规则不兼容）';
      }
    });
  }

  Future<void> _loadMore() async {
    final source = _source;
    final category = _category;
    if (source == null || category == null || _loadingMore || !_hasMore) return;
    final seq = _loadSeq;
    final nextPage = _page + 1;
    setState(() => _loadingMore = true);
    final result = await _repo.exploreSource(source, category, page: nextPage);
    if (!mounted || seq != _loadSeq) return;
    if (result.error != null || result.books.isEmpty) {
      setState(() {
        _loadingMore = false;
        _hasMore = false;
      });
      return;
    }
    final existingKeys = <String>{
      for (final m in _books) '${m.title}::${m.author}'.toLowerCase(),
    };
    final incoming = _merge([result]);
    final fresh = incoming
        .where((m) => existingKeys.add('${m.title}::${m.author}'.toLowerCase()))
        .toList();
    setState(() {
      _loadingMore = false;
      _page = nextPage;
      _books = [..._books, ...fresh];
      _hasMore = fresh.isNotEmpty;
    });
  }

  /// 并发检测全部发现源可用性（并发 16，单源超时 6s，可随时取消）。
  Future<void> _probeDiscoverSources() async {
    if (_probing) {
      _stopProbe();
      return;
    }
    final targets = List<BookSource>.of(_sources);
    if (targets.isEmpty) return;

    final group = 'discover_probe_${++_probeSeq}';
    setState(() {
      _probing = true;
      _probeCancelled = false;
      _probeDone = 0;
      _probeTotal = targets.length;
      _probeCancelGroup = group;
    });

    var next = 0;
    const workerCount = 16;
    final firstWorkingShown = _workingUrls.isNotEmpty;
    var autoPickedOnce = firstWorkingShown;

    Future<void> worker() async {
      while (!_probeCancelled && mounted) {
        final i = next++;
        if (i >= targets.length) return;
        final s = targets[i];
        try {
          final cats = await _resolveCatsFor(s);
          if (_probeCancelled || !mounted) return;
          if (cats.isEmpty) {
            _healthMap[s.bookSourceUrl] = const _ExploreHealth(
              ok: false,
              error: '无有效分类',
            );
          } else {
            final res = await _repo.exploreSource(
              s,
              cats.first,
              page: 1,
              timeout: const Duration(seconds: 6),
              cancelGroup: group,
            );
            if (_probeCancelled || !mounted) return;
            final merged = _merge([res]);
            final ok = res.error == null && merged.isNotEmpty;
            _healthMap[s.bookSourceUrl] = _ExploreHealth(
              ok: ok,
              bookCount: merged.length,
              elapsedMs: res.elapsedMs,
              error: ok ? null : (res.error ?? '未解析到书单'),
            );
            if (ok && !autoPickedOnce && _books.isEmpty && !_loading) {
              autoPickedOnce = true;
              setState(() {
                _source = s;
                _categories = cats;
                _category = cats.first;
                _books = merged;
                _error = null;
                _page = 1;
                _hasMore = merged.length >= 5;
              });
            }
          }
        } catch (e) {
          if (!_probeCancelled) {
            _healthMap[s.bookSourceUrl] = _ExploreHealth(
              ok: false,
              error: '$e',
            );
          }
        } finally {
          if (mounted && !_probeCancelled) {
            setState(() {
              _probeDone++;
              if (_probeDone % 5 == 0 || _probeDone == _probeTotal) {
                _sources = _sortedCapable();
              }
            });
          }
        }
      }
    }

    final n = targets.length < workerCount ? targets.length : workerCount;
    await Future.wait(List.generate(n, (_) => worker()));
    if (!mounted) return;
    setState(() {
      _probing = false;
      _sources = _sortedCapable();
      if (_workingUrls.isNotEmpty && _error != null) {
        _onlyWorking = true;
      }
    });
  }

  void _stopProbe({bool notify = true}) {
    _probeCancelled = true;
    final group = _probeCancelGroup;
    if (group.isNotEmpty) {
      unawaited(LegadoNativeEngine.cancelGroup(group));
    }
    if (notify && mounted) {
      setState(() {
        _probing = false;
        _sources = _sortedCapable();
      });
    }
  }

  void _disableFailedExploreSources() {
    final failed = _failedUrls;
    if (failed.isEmpty) return;
    final changed = widget.sourceStore.setExploreEnabledAll(failed, false);
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text('已关闭 $changed 个失效发现源（不影响搜书功能）')));
  }

  /// 多源结果 → 同名同作者合并。
  List<_MergedBook> _merge(List<SourceExploreResult> results) {
    final map = <String, _MergedBook>{};
    for (final r in results) {
      for (final b in r.books) {
        final name = b.name ?? '';
        if (name.isEmpty) continue;
        final key = '$name::${b.author ?? ''}'.toLowerCase();
        final m = map.putIfAbsent(key, () => _MergedBook(name, b.author ?? ''));
        m.variants.add((r.source, b));
      }
    }
    return map.values.toList();
  }

  @override
  Widget build(BuildContext context) {
    final shortLandscape = SakuraLayout.isShortLandscape(context);
    return Scaffold(
      appBar: AppBar(
        toolbarHeight: shortLandscape ? 46 : null,
        title: SegmentedButton<int>(
          segments: const [
            ButtonSegment(value: 0, label: Text('发现')),
            ButtonSegment(value: 1, label: Text('RSS')),
          ],
          selected: {_mode},
          showSelectedIcon: false,
          onSelectionChanged: (s) => setState(() => _mode = s.first),
          style: const ButtonStyle(visualDensity: VisualDensity.compact),
        ),
        actions: _mode == 1
            ? null
            : [
                Padding(
                  padding: const EdgeInsets.only(right: 4),
                  child: TextButton.icon(
                    onPressed: _openAiSourceStudio,
                    icon: const Icon(Icons.auto_awesome_rounded, size: 17),
                    label: const Text('AI 写源'),
                  ),
                ),
                IconButton(
                  tooltip: '查找书源',
                  icon: const Icon(Icons.search),
                  onPressed: _sources.isEmpty ? null : _openSourcePicker,
                ),
                IconButton(
                  onPressed: () => _reloadSources(),
                  icon: const Icon(Icons.refresh_rounded),
                  tooltip: '重新检测书源',
                ),
              ],
      ),
      body: _mode == 1
          ? const RssPage(embedded: true)
          : _sources.isEmpty
          ? _buildEmpty()
          : SafeArea(
              top: false,
              bottom: false,
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(
                    maxWidth: SakuraLayout.contentMaxWidth,
                  ),
                  child: Column(
                    children: [
                      _buildSourceSelector(),
                      if (_probing ||
                          _workingUrls.isNotEmpty ||
                          _failedUrls.length >= 2)
                        _buildProbeBanner(),
                      if (_categories.isNotEmpty) _buildCategoryBar(),
                      const Divider(height: 1),
                      Expanded(child: _buildList()),
                    ],
                  ),
                ),
              ),
            ),
    );
  }

  Future<void> _openSourcePicker() async {
    final all = _sources;
    final groups = <String>{};
    for (final s in all) {
      final raw = (s.bookSourceGroup ?? '').trim();
      if (raw.isEmpty) continue;
      for (final g in raw.split(RegExp(r'[,，;；\s]+'))) {
        final t = g.trim();
        if (t.isNotEmpty) groups.add(t);
      }
    }
    final sortedGroups = groups.toList()..sort();
    var filter = '';
    var selectedGroup = _onlyWorking && _workingUrls.isNotEmpty
        ? '__working__'
        : '__all__';

    final selected = await showModalBottomSheet<BookSource>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, update) {
          final scheme = Theme.of(ctx).colorScheme;
          final working = _workingUrls;
          final filtered = all.where((s) {
            if (selectedGroup == '__working__' &&
                !working.contains(s.bookSourceUrl)) {
              return false;
            }
            if (selectedGroup != '__all__' && selectedGroup != '__working__') {
              final g = s.bookSourceGroup ?? '';
              if (!g.contains(selectedGroup)) return false;
            }
            if (filter.isEmpty) return true;
            return '${s.bookSourceName} ${s.bookSourceGroup ?? ''} ${s.bookSourceUrl}'
                .toLowerCase()
                .contains(filter);
          }).toList();

          return SafeArea(
            child: SizedBox(
              height: MediaQuery.sizeOf(ctx).height * 0.78,
              child: Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                    child: TextField(
                      decoration: InputDecoration(
                        hintText: '按书源名、分组或网址筛选（共 ${all.length} 个）',
                        prefixIcon: const Icon(Icons.search_rounded, size: 19),
                        isDense: true,
                        filled: true,
                        fillColor: scheme.surfaceContainerHighest.withValues(
                          alpha: .55,
                        ),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(14),
                          borderSide: BorderSide.none,
                        ),
                      ),
                      onChanged: (v) => update(() => filter = v.toLowerCase()),
                    ),
                  ),
                  SizedBox(
                    height: 40,
                    child: ListView(
                      scrollDirection: Axis.horizontal,
                      padding: const EdgeInsets.symmetric(horizontal: 14),
                      children: [
                        ChoiceChip(
                          label: Text('全部 (${all.length})'),
                          selected: selectedGroup == '__all__',
                          visualDensity: VisualDensity.compact,
                          onSelected: (_) =>
                              update(() => selectedGroup = '__all__'),
                        ),
                        const SizedBox(width: 6),
                        ChoiceChip(
                          label: Text('已验证可用 (${working.length})'),
                          selected: selectedGroup == '__working__',
                          visualDensity: VisualDensity.compact,
                          onSelected: (_) =>
                              update(() => selectedGroup = '__working__'),
                        ),
                        for (final g in sortedGroups.take(24)) ...[
                          const SizedBox(width: 6),
                          ChoiceChip(
                            label: Text(g),
                            selected: selectedGroup == g,
                            visualDensity: VisualDensity.compact,
                            onSelected: (_) => update(() => selectedGroup = g),
                          ),
                        ],
                      ],
                    ),
                  ),
                  const SizedBox(height: 6),
                  const Divider(height: 1),
                  Expanded(
                    child: filtered.isEmpty
                        ? const Center(child: Text('没有匹配的发现书源'))
                        : ListView.builder(
                            itemCount: filtered.length,
                            itemBuilder: (ctx, idx) {
                              final s = filtered[idx];
                              final url = s.bookSourceUrl;
                              final health = _healthMap[url];
                              final pinned = widget.sourceStore.isPinned(url);
                              final isCurrent = _source?.bookSourceUrl == url;
                              return ListTile(
                                selected: isCurrent,
                                dense: true,
                                title: Row(
                                  children: [
                                    if (pinned) ...[
                                      Icon(
                                        Icons.push_pin_rounded,
                                        size: 13,
                                        color: scheme.primary,
                                      ),
                                      const SizedBox(width: 4),
                                    ],
                                    Expanded(
                                      child: Text(
                                        s.bookSourceName,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(
                                          fontWeight: FontWeight.w700,
                                        ),
                                      ),
                                    ),
                                    if (health != null)
                                      _healthBadge(ctx, health)
                                    else if (OnlineRepo.hasJsExplore(s) &&
                                        !_catCache.containsKey(url))
                                      _miniChip(
                                        ctx,
                                        'JS',
                                        scheme.tertiaryContainer,
                                        scheme.onTertiaryContainer,
                                      ),
                                  ],
                                ),
                                subtitle: Text(
                                  [
                                    if ((s.bookSourceGroup ?? '')
                                        .trim()
                                        .isNotEmpty)
                                      s.bookSourceGroup!.trim(),
                                    s.bookSourceUrl,
                                  ].join(' · '),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(fontSize: 11),
                                ),
                                trailing: IconButton(
                                  tooltip: pinned ? '取消置顶' : '置顶该书源',
                                  icon: Icon(
                                    pinned
                                        ? Icons.push_pin_rounded
                                        : Icons.push_pin_outlined,
                                    size: 18,
                                    color: pinned
                                        ? scheme.primary
                                        : scheme.onSurfaceVariant,
                                  ),
                                  onPressed: () {
                                    widget.sourceStore.togglePinned(url);
                                    update(() {});
                                  },
                                ),
                                onTap: () => Navigator.pop(ctx, s),
                              );
                            },
                          ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
    if (selected != null && mounted) {
      unawaited(_selectSource(selected));
    }
  }

  Widget _healthBadge(BuildContext context, _ExploreHealth h) {
    final scheme = Theme.of(context).colorScheme;
    if (h.ok) {
      return _miniChip(
        context,
        '可用 · ${h.bookCount}本 · ${h.elapsedMs}ms',
        Colors.green.withValues(alpha: .15),
        Colors.green.shade800,
      );
    }
    return _miniChip(
      context,
      '失效',
      scheme.errorContainer.withValues(alpha: .8),
      scheme.onErrorContainer,
    );
  }

  Widget _miniChip(BuildContext context, String text, Color bg, Color fg) {
    return Container(
      margin: const EdgeInsets.only(left: 6),
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        text,
        style: TextStyle(fontSize: 10, fontWeight: FontWeight.w700, color: fg),
      ),
    );
  }

  /// 空状态：没有任何书源支持发现页。
  Widget _buildEmpty() {
    final s = _stats;
    final js = s?.jsOnly ?? 0;
    final shortLandscape = SakuraLayout.isShortLandscape(context);
    final bottomClearance =
        MediaQuery.paddingOf(context).bottom + (shortLandscape ? 84 : 104);
    return SafeArea(
      top: false,
      bottom: false,
      child: EmptyState(
        icon: Icons.explore_outlined,
        title: '没有可用的发现页书源',
        subtitle:
            '共启用 ${s?.total ?? 0} 个书源，其中没有一个开启了有效的发现规则\n'
            '${js > 0 ? '（另有 $js 个书源使用 JS 脚本生成分类，需在 Android 端运行）\n' : ''}'
            '\n'
            '发现页支持行格式（:: 或 && 分隔）、JSON 数组及 JS 动态分类；\n'
            '可贴入小说网站链接用 AI 一键生成，或在「书源管理」导入规则',
        bottomClearance: bottomClearance,
        actions: [
          FilledButton.icon(
            onPressed: _openAiSourceStudio,
            icon: const Icon(Icons.auto_awesome_rounded),
            label: const Text('AI 一键写源'),
          ),
          OutlinedButton.icon(
            onPressed: () => _reloadSources(),
            icon: const Icon(Icons.refresh_rounded),
            label: const Text('重新检测'),
          ),
        ],
      ),
    );
  }

  void _openAiSourceStudio() {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => SourceDebuggerPage(
          store: widget.sourceStore,
          prefs: widget.prefs,
          initialTab: 1,
        ),
      ),
    );
  }

  /// 现代化书源选择器栏（替代千源卡顿的 DropdownButton）。
  Widget _buildSourceSelector() {
    final scheme = Theme.of(context).colorScheme;
    final cur = _source;
    final health = cur == null ? null : _healthMap[cur.bookSourceUrl];
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 8, 6),
      child: Row(
        children: [
          Expanded(
            child: InkWell(
              onTap: _openSourcePicker,
              borderRadius: BorderRadius.circular(12),
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerHighest.withValues(alpha: .55),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Row(
                  children: [
                    Icon(Icons.source_rounded, size: 17, color: scheme.primary),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        cur?.bookSourceName ?? '选择发现书源',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    if (health != null) _healthBadge(context, health),
                    if (cur != null &&
                        health == null &&
                        OnlineRepo.hasJsExplore(cur) &&
                        !_catCache.containsKey(cur.bookSourceUrl))
                      _miniChip(
                        context,
                        'JS',
                        scheme.tertiaryContainer,
                        scheme.onTertiaryContainer,
                      ),
                    const SizedBox(width: 2),
                    Icon(
                      Icons.keyboard_arrow_down_rounded,
                      size: 19,
                      color: scheme.onSurfaceVariant,
                    ),
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(width: 4),
          IconButton(
            tooltip: '换下一个源',
            visualDensity: VisualDensity.compact,
            onPressed: _sources.length > 1 ? _nextSource : null,
            icon: const Icon(Icons.skip_next_rounded, size: 21),
          ),
          TextButton.icon(
            style: TextButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 8),
            ),
            onPressed: _probeDiscoverSources,
            icon: Icon(
              _probing ? Icons.stop_circle_outlined : Icons.fact_check_outlined,
              size: 17,
            ),
            label: Text(
              _probing ? '停止' : '筛选可用',
              style: const TextStyle(fontSize: 12),
            ),
          ),
        ],
      ),
    );
  }

  /// 检测进度与「仅看可用 / 一键关闭失效发现源」提示条。
  Widget _buildProbeBanner() {
    final scheme = Theme.of(context).colorScheme;
    final okCount = _workingUrls.length;
    final failCount = _failedUrls.length;
    final progress = _probeTotal > 0 ? _probeDone / _probeTotal : null;
    return Container(
      margin: const EdgeInsets.fromLTRB(12, 0, 12, 6),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: scheme.secondaryContainer.withValues(alpha: .42),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  _probing
                      ? '正在检测发现源 $_probeDone/$_probeTotal · 可用 $okCount · 失效 $failCount'
                      : '已检测：可用 $okCount · 失效 $failCount',
                  style: TextStyle(
                    fontSize: 11.5,
                    color: scheme.onSecondaryContainer,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              if (okCount > 0)
                FilterChip(
                  label: const Text('仅看可用', style: TextStyle(fontSize: 11)),
                  selected: _onlyWorking,
                  visualDensity: VisualDensity.compact,
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  onSelected: (v) => setState(() => _onlyWorking = v),
                ),
              if (!_probing && failCount > 0) ...[
                const SizedBox(width: 6),
                TextButton(
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 6),
                    minimumSize: Size.zero,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  onPressed: _disableFailedExploreSources,
                  child: Text(
                    '关闭 $failCount 个失效',
                    style: TextStyle(fontSize: 11, color: scheme.error),
                  ),
                ),
              ],
            ],
          ),
          if (_probing) ...[
            const SizedBox(height: 4),
            ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: LinearProgressIndicator(value: progress, minHeight: 3),
            ),
          ],
        ],
      ),
    );
  }

  /// 分类标签条。
  Widget _buildCategoryBar() {
    return SizedBox(
      height: 44,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
        itemCount: _categories.length,
        separatorBuilder: (_, _) => const SizedBox(width: 8),
        itemBuilder: (context, i) {
          final c = _categories[i];
          return ChoiceChip(
            label: Text(c.title),
            selected: _category?.title == c.title && _category?.url == c.url,
            onSelected: (_) => _selectCategory(c),
            visualDensity: VisualDensity.compact,
          );
        },
      ),
    );
  }

  Widget _buildList() {
    if (_loading) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const CircularProgressIndicator(),
            if (_statusHint != null) ...[
              const SizedBox(height: 12),
              Text(
                _statusHint!,
                style: TextStyle(
                  fontSize: 12.5,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ],
        ),
      );
    }
    final shortLandscape = SakuraLayout.isShortLandscape(context);
    final bottomClearance =
        MediaQuery.paddingOf(context).bottom + (shortLandscape ? 84 : 104);
    final error = _error;
    if (error != null) {
      return EmptyState(
        icon: Icons.cloud_off_rounded,
        title: '没有拿到书单',
        subtitle: error,
        bottomClearance: bottomClearance,
        actions: [
          FilledButton.icon(
            onPressed: _probeDiscoverSources,
            icon: Icon(
              _probing ? Icons.stop_circle_outlined : Icons.fact_check_outlined,
              size: 18,
            ),
            label: Text(_probing ? '停止筛选' : '一键筛选可用源'),
          ),
          if (_sources.length > 1)
            OutlinedButton.icon(
              onPressed: _nextSource,
              icon: const Icon(Icons.skip_next_rounded, size: 18),
              label: const Text('换下一个源'),
            ),
          OutlinedButton.icon(
            onPressed: _openSourcePicker,
            icon: const Icon(Icons.search_rounded, size: 18),
            label: const Text('切换书源'),
          ),
          OutlinedButton.icon(
            onPressed: _load,
            icon: const Icon(Icons.refresh_rounded, size: 18),
            label: const Text('重试'),
          ),
        ],
      );
    }
    final isWide = SakuraLayout.isWide(context);
    final bottomPad = MediaQuery.paddingOf(context).bottom + 100;
    final showFooter = _hasMore || _loadingMore;
    final itemCount = _books.length + (showFooter ? 1 : 0);

    Widget buildFooter() => Padding(
      padding: const EdgeInsets.symmetric(vertical: 12),
      child: Center(
        child: _loadingMore
            ? const SizedBox(
                width: 22,
                height: 22,
                child: CircularProgressIndicator(strokeWidth: 2.2),
              )
            : TextButton.icon(
                onPressed: _loadMore,
                icon: const Icon(Icons.expand_more_rounded, size: 18),
                label: Text('加载第 ${_page + 1} 页'),
              ),
      ),
    );

    return RefreshIndicator(
      onRefresh: _load,
      child: isWide
          ? GridView.builder(
              controller: _scrollController,
              padding: EdgeInsets.fromLTRB(12, 8, 12, bottomPad),
              itemCount: itemCount,
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 2,
                mainAxisSpacing: 8,
                crossAxisSpacing: 12,
                mainAxisExtent: 92,
              ),
              itemBuilder: (context, i) => i >= _books.length
                  ? buildFooter()
                  : _buildTile(context, _books[i]),
            )
          : ListView.separated(
              controller: _scrollController,
              padding: EdgeInsets.fromLTRB(12, 8, 12, bottomPad),
              itemCount: itemCount,
              separatorBuilder: (_, _) => const SizedBox(height: 6),
              itemBuilder: (context, i) => i >= _books.length
                  ? buildFooter()
                  : _buildTile(context, _books[i]),
            ),
    );
  }

  Widget _buildTile(BuildContext context, _MergedBook m) {
    final scheme = Theme.of(context).colorScheme;
    final b = m.lead;
    final sources = m.variants
        .map((v) => v.$1.bookSourceName)
        .toSet()
        .join(' / ');
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      leading: _cover(context, b.coverUrl),
      title: Text(
        m.title,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(fontSize: 14.5, fontWeight: FontWeight.w700),
      ),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            [
              if (m.author.isNotEmpty) m.author,
              if ((b.latestChapterTitle ?? '').isNotEmpty)
                '最新：${b.latestChapterTitle}',
            ].join(' · '),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 12),
          ),
          const SizedBox(height: 1),
          Text(
            sources,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 10.5, color: scheme.onSurfaceVariant),
          ),
        ],
      ),
      isThreeLine: true,
      trailing: const Icon(Icons.chevron_right_rounded, size: 20),
      onTap: () => _open(context, m),
    );
  }

  /// 打开书籍详情。
  void _open(BuildContext context, _MergedBook m) {
    final readable = <OnlineBookVariant>[];
    for (final (source, book) in m.variants) {
      if (source.bookInfoRule != null || source.tocRule != null) {
        readable.add(OnlineBookVariant(source, book));
      }
    }
    if (readable.isEmpty) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('该书来源暂不支持在线阅读（缺少详情/目录规则）')));
      return;
    }
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => OnlineBookPage(
          bookStore: widget.bookStore,
          prefs: widget.prefs,
          variants: readable,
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
