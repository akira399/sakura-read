// 统一换源面板（对标 Legado MD3 换源体验）：
// - 0ms 秒出已知来源变体，需要时可流式搜索更多源；
// - 默认开启「精准匹配」，过滤《剑来仙剑》《剑来江湖》等无关书；
// - 每张卡片直接显示书源名、作者、最新章节 + 更新时间 +（可选/已缓存）总章节数；
// - 支持置顶常用源（持久化）、筛选关键词、按综合/最新/速度/章节数排序、一键禁用失效源；
// - 可选开启「加载章节数」，后台轻量并发探测候选源目录数与可用性。
import 'dart:async';

import 'package:flutter/material.dart';

import '../../data/book_store.dart';
import '../../data/models.dart';
import '../../source/models.dart';
import '../../source/online_book_service.dart';
import '../../source/online_repo.dart';
import '../../source/source_store.dart';

/// 排序维度。
enum _SwitchSortMode { smart, latest, speed, chapters }

/// 打开书架/阅读器内换源面板；成功换源返回 true。
Future<bool> showSourceSwitchSheet(
  BuildContext context, {
  required BookStore bookStore,
  required SourceStore sourceStore,
  required Book book,
  OnlineBookService? serviceOverride,
  List<OnlineBookVariant> initialVariants = const [],
  Map<String, OnlineBookInfo> cachedInfos = const {},
}) async {
  final ok = await showModalBottomSheet<bool>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (_) => _SourceSwitchSheet(
      bookStore: bookStore,
      sourceStore: sourceStore,
      book: book,
      bookTitle: book.title,
      bookAuthor: book.author,
      currentUrl: book.path,
      serviceOverride: serviceOverride,
      initialVariants: initialVariants,
      cachedInfos: cachedInfos,
    ),
  );
  return ok == true;
}

/// 打开详情页的来源选择面板；选中某个变体后返回该 [OnlineBookVariant]。
Future<OnlineBookVariant?> showOnlineVariantPickerSheet(
  BuildContext context, {
  required SourceStore sourceStore,
  required String bookTitle,
  String bookAuthor = '',
  required String currentUrl,
  List<OnlineBookVariant> initialVariants = const [],
  Map<String, OnlineBookInfo> cachedInfos = const {},
  OnlineBookService? serviceOverride,
}) {
  return showModalBottomSheet<OnlineBookVariant>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (_) => _SourceSwitchSheet(
      sourceStore: sourceStore,
      bookTitle: bookTitle,
      bookAuthor: bookAuthor,
      currentUrl: currentUrl,
      serviceOverride: serviceOverride,
      initialVariants: initialVariants,
      cachedInfos: cachedInfos,
    ),
  );
}

class _Candidate {
  _Candidate({
    required this.source,
    required this.book,
    required this.score,
    required this.order,
    required this.exact,
    this.elapsedMs = 0,
  });

  final BookSource source;
  final SearchBook book;
  final int score;
  final int order;
  final bool exact;
  final int elapsedMs;

  String get url => (book.bookUrl ?? '').trim();
  String get key => '${source.bookSourceUrl}|$url';
  String get name => (book.name ?? '').trim();
  String get author => cleanDisplayAuthor(book.author);
}

class _ProbeState {
  _ProbeState({
    this.loading = false,
    this.info,
    this.error,
    this.elapsedMs = 0,
  });

  final bool loading;
  final OnlineBookInfo? info;
  final String? error;
  final int elapsedMs;

  int? get chapterCount => info?.chapters.length;
}

class _SourceSwitchSheet extends StatefulWidget {
  const _SourceSwitchSheet({
    this.bookStore,
    this.book,
    required this.sourceStore,
    required this.bookTitle,
    required this.bookAuthor,
    required this.currentUrl,
    this.serviceOverride,
    this.initialVariants = const [],
    this.cachedInfos = const {},
  });

  final BookStore? bookStore;
  final Book? book;
  final SourceStore sourceStore;
  final String bookTitle;
  final String bookAuthor;
  final String currentUrl;
  final OnlineBookService? serviceOverride;
  final List<OnlineBookVariant> initialVariants;
  final Map<String, OnlineBookInfo> cachedInfos;

  bool get isShelfSwitch => bookStore != null && book != null;

  @override
  State<_SourceSwitchSheet> createState() => _SourceSwitchSheetState();
}

class _SourceSwitchSheetState extends State<_SourceSwitchSheet> {
  late final OnlineBookService _service =
      widget.serviceOverride ?? OnlineBookService();
  late final bool _ownsService = widget.serviceOverride == null;
  final TextEditingController _filterController = TextEditingController();

  bool _searching = false;
  int _doneCount = 0;
  int _totalCount = 0;
  String? _error;
  final List<_Candidate> _allCandidates = <_Candidate>[];
  List<_Candidate> _visibleCandidates = const [];
  final Set<String> _seen = <String>{};
  final Map<String, _ProbeState> _probes = {};
  int _orderSeq = 0;
  int? _busyIndex;

  bool _exactMatchOnly = true;
  bool _loadChapterCounts = false;
  bool _probeRunning = false;
  int _probeEpoch = 0;
  _SwitchSortMode _sortMode = _SwitchSortMode.smart;
  String _filterQuery = '';

  late bool _preserveMeta = widget.book == null
      ? true
      : (!widget.book!.generatedCover || widget.book!.intro.trim().isNotEmpty);

  OnlineRepo? _repo;
  Timer? _uiTimer;
  bool _dirty = false;

  @override
  void initState() {
    super.initState();
    widget.sourceStore.addListener(_onStoreChanged);
    _seedInitialVariants();
    _rebuildSorted();
    // 已有多个来源时 0ms 秒出，不主动打满全源网络；仅 0~1 个来源时自动搜更多源。
    if (_allCandidates.length <= 1) {
      _searchMore();
    }
  }

  @override
  void dispose() {
    widget.sourceStore.removeListener(_onStoreChanged);
    _probeEpoch++;
    _uiTimer?.cancel();
    _filterController.dispose();
    _repo?.dispose();
    if (_ownsService) _service.dispose();
    super.dispose();
  }

  void _onStoreChanged() {
    if (!mounted) return;
    setState(_rebuildSorted);
  }

  void _seedInitialVariants() {
    for (final entry in widget.cachedInfos.entries) {
      _probes[entry.key] = _ProbeState(info: entry.value);
    }
    for (final v in widget.initialVariants) {
      final url = (v.book.bookUrl ?? '').trim();
      if (url.isEmpty) continue;
      final key = '${v.source.bookSourceUrl}|$url';
      if (!_seen.add(key)) continue;
      _allCandidates.add(
        _Candidate(
          source: v.source,
          book: v.book,
          score: bookRelevanceScore(v.book, widget.bookTitle),
          order: _orderSeq++,
          exact: isExactSourceMatch(
            v.book,
            bookTitle: widget.bookTitle,
            bookAuthor: widget.bookAuthor,
          ),
        ),
      );
      if (!_probes.containsKey(key)) {
        final infoByUrl = widget.cachedInfos[url];
        if (infoByUrl != null) {
          _probes[key] = _ProbeState(info: infoByUrl);
        }
      }
    }
  }

  String _latestLabel(_Candidate c) {
    final probe = _probes[c.key];
    final info = probe?.info;
    final rawLatest =
        (info?.lastChapter?.trim().isNotEmpty == true
            ? info!.lastChapter!.trim()
            : null) ??
        (info != null && info.chapters.isNotEmpty
            ? info.chapters.last.title.trim()
            : null) ??
        (c.book.latestChapterTitle?.trim().isNotEmpty == true
            ? c.book.latestChapterTitle!.trim()
            : null) ??
        '';
    final rawTime =
        (info?.updateTime?.trim().isNotEmpty == true
            ? info!.updateTime!.trim()
            : null) ??
        (c.book.time?.trim().isNotEmpty == true ? c.book.time!.trim() : null) ??
        '';
    if (rawLatest.isEmpty && rawTime.isEmpty) return '';
    if (rawLatest.isEmpty) return rawTime;
    if (rawTime.isEmpty) return rawLatest;
    return '$rawLatest · $rawTime';
  }

  int _effectiveElapsed(_Candidate c) {
    final probeMs = _probes[c.key]?.elapsedMs ?? 0;
    if (probeMs > 0) return probeMs;
    return c.elapsedMs;
  }

  void _rebuildSorted() {
    final q = _filterQuery.trim().toLowerCase();
    final filtered = <_Candidate>[];
    for (final c in _allCandidates) {
      if (_exactMatchOnly && !c.exact) continue;
      if (q.isNotEmpty) {
        final hay =
            '${c.source.bookSourceName} ${c.name} ${c.author} ${_latestLabel(c)}'
                .toLowerCase();
        if (!hay.contains(q)) continue;
      }
      filtered.add(c);
    }

    filtered.sort((a, b) {
      // 置顶源永远排在最前
      final ap = widget.sourceStore.isPinned(a.source.bookSourceUrl) ? 1 : 0;
      final bp = widget.sourceStore.isPinned(b.source.bookSourceUrl) ? 1 : 0;
      if (ap != bp) return bp.compareTo(ap);

      // 已知失效源沉底（但不隐藏，便于手动重试或禁用）
      final aErr = _probes[a.key]?.error != null ? 1 : 0;
      final bErr = _probes[b.key]?.error != null ? 1 : 0;
      if (aErr != bErr) return aErr.compareTo(bErr);

      switch (_sortMode) {
        case _SwitchSortMode.chapters:
          final ac = _probes[a.key]?.chapterCount ?? -1;
          final bc = _probes[b.key]?.chapterCount ?? -1;
          if (ac != bc) return bc.compareTo(ac);
        case _SwitchSortMode.speed:
          final ae = _effectiveElapsed(a);
          final be = _effectiveElapsed(b);
          final aVal = ae > 0 ? ae : 1 << 20;
          final bVal = be > 0 ? be : 1 << 20;
          if (aVal != bVal) return aVal.compareTo(bVal);
        case _SwitchSortMode.latest:
          final al = _latestLabel(a);
          final bl = _latestLabel(b);
          if (al.isNotEmpty != bl.isNotEmpty) return al.isNotEmpty ? -1 : 1;
          final ac = _probes[a.key]?.chapterCount ?? -1;
          final bc = _probes[b.key]?.chapterCount ?? -1;
          if (ac != bc) return bc.compareTo(ac);
        case _SwitchSortMode.smart:
          if (a.exact != b.exact) return a.exact ? -1 : 1;
          final al = _latestLabel(a).isNotEmpty ? 1 : 0;
          final bl = _latestLabel(b).isNotEmpty ? 1 : 0;
          if (al != bl) return bl.compareTo(al);
          final sc = b.score.compareTo(a.score);
          if (sc != 0) return sc;
          final wc = b.source.weight.compareTo(a.source.weight);
          if (wc != 0) return wc;
      }
      return a.order.compareTo(b.order);
    });

    _visibleCandidates = List.unmodifiable(filtered);
  }

  void _scheduleUiFlush() {
    _dirty = true;
    if (_uiTimer != null) return;
    _uiTimer = Timer(const Duration(milliseconds: 200), () {
      _uiTimer = null;
      if (!mounted || !_dirty) return;
      _dirty = false;
      setState(_rebuildSorted);
    });
  }

  Future<void> _searchMore() async {
    if (_searching) return;
    try {
      final enabled = widget.sourceStore.enabled;
      if (enabled.isEmpty) {
        setState(() {
          _searching = false;
          if (_allCandidates.isEmpty) _error = '还没有启用的书源';
        });
        return;
      }
      setState(() {
        _searching = true;
        _doneCount = 0;
        _totalCount = enabled.length;
        _error = null;
      });

      final repo = _repo = OnlineRepo(
        store: widget.sourceStore,
        concurrency: OnlineRepo.defaultConcurrency,
        perSourceTimeout: const Duration(seconds: 10),
      );
      await repo.searchAll(
        widget.bookTitle,
        onSourceDone: (r) {
          if (!mounted) return;
          _doneCount++;
          if (r.ok) {
            for (final b in r.books) {
              final url = (b.bookUrl ?? '').trim();
              if (url.isEmpty) continue;
              final key = '${r.source.bookSourceUrl}|$url';
              if (!_seen.add(key)) continue;
              _allCandidates.add(
                _Candidate(
                  source: r.source,
                  book: b,
                  score: bookRelevanceScore(b, widget.bookTitle),
                  order: _orderSeq++,
                  exact: isExactSourceMatch(
                    b,
                    bookTitle: widget.bookTitle,
                    bookAuthor: widget.bookAuthor,
                  ),
                  elapsedMs: r.elapsedMs,
                ),
              );
            }
          }
          _scheduleUiFlush();
        },
      );
      _uiTimer?.cancel();
      _uiTimer = null;
      if (!mounted) return;
      setState(() {
        _rebuildSorted();
        _searching = false;
        if (_allCandidates.isEmpty) _error = '没有找到可用的换源结果';
      });
      if (_loadChapterCounts) {
        unawaited(_runProbeQueue());
      }
    } catch (e) {
      _uiTimer?.cancel();
      _uiTimer = null;
      if (!mounted) return;
      setState(() {
        _rebuildSorted();
        _searching = false;
        if (_allCandidates.isEmpty) _error = '$e';
      });
    }
  }

  Future<void> _probeOne(_Candidate c, int epoch) async {
    final existing = _probes[c.key];
    if (existing != null && (existing.info != null || existing.loading)) return;
    if (!mounted || epoch != _probeEpoch) return;
    setState(() {
      _probes[c.key] = _ProbeState(loading: true);
    });
    final started = DateTime.now();
    try {
      final info = await _service
          .fetchInfo(c.source, c.url, seed: c.book)
          .timeout(const Duration(seconds: 12));
      if (!mounted || epoch != _probeEpoch) return;
      final elapsed = DateTime.now().difference(started).inMilliseconds;
      setState(() {
        _probes[c.key] = _ProbeState(
          info: info,
          error: info.chapters.isEmpty ? '空目录' : null,
          elapsedMs: elapsed,
        );
        _rebuildSorted();
      });
    } catch (e) {
      if (!mounted || epoch != _probeEpoch) return;
      final elapsed = DateTime.now().difference(started).inMilliseconds;
      setState(() {
        _probes[c.key] = _ProbeState(error: '$e', elapsedMs: elapsed);
        _rebuildSorted();
      });
    }
  }

  Future<void> _runProbeQueue() async {
    if (_probeRunning) return;
    final epoch = ++_probeEpoch;
    final targets = [
      for (final c in _visibleCandidates.take(18))
        if (_probes[c.key]?.info == null && _probes[c.key]?.loading != true) c,
    ];
    if (targets.isEmpty) return;
    setState(() => _probeRunning = true);
    var next = 0;
    Future<void> worker() async {
      while (mounted && epoch == _probeEpoch && _loadChapterCounts) {
        final i = next++;
        if (i >= targets.length) return;
        await _probeOne(targets[i], epoch);
      }
    }

    await Future.wait(List.generate(3, (_) => worker()));
    if (mounted && epoch == _probeEpoch) {
      setState(() => _probeRunning = false);
    }
  }

  Future<void> _pick(int index) async {
    if (_busyIndex != null) return;
    final cand = _visibleCandidates[index];
    if (!widget.isShelfSwitch) {
      _repo?.cancel();
      _probeEpoch++;
      Navigator.of(context).pop(OnlineBookVariant(cand.source, cand.book));
      return;
    }

    _repo?.cancel();
    _probeEpoch++;
    setState(() {
      _searching = false;
      _busyIndex = index;
    });
    try {
      final cached = _probes[cand.key]?.info;
      final info =
          cached ??
          await _service.fetchInfo(cand.source, cand.url, seed: cand.book);
      if (info.chapters.isEmpty) {
        if (mounted) {
          ScaffoldMessenger.of(context)
              .showSnackBar(const SnackBar(content: Text('该来源目录为空，无法切换')));
        }
        return;
      }
      final bookId = widget.book!.id;
      final bookStore = widget.bookStore!;
      final coverUrl = (info.coverUrl ?? cand.book.coverUrl ?? '').trim();
      final needCover = widget.book!.coverPath == null && coverUrl.isNotEmpty;
      await bookStore.switchOnlineSource(
        bookId,
        path: cand.url,
        sourceUrl: cand.source.bookSourceUrl,
        chapters: info.chapters,
        title: info.name ?? cand.name,
        author: info.author ?? cand.author,
        intro: info.intro,
        preserveMeta: _preserveMeta,
        bookType: cand.source.bookSourceType,
        originName: cand.source.bookSourceName,
        tocUrl: info.tocUrl,
      );
      if (needCover) {
        unawaited(
          () async {
            final saved = await bookStore.downloadOnlineCover(
              coverUrl,
              bookId,
              refererUrl: cand.url,
            );
            if (saved != null && bookStore.byId(bookId)?.coverPath == null) {
              await bookStore.updateCover(
                bookId,
                coverPath: saved,
                generatedCover: false,
              );
            }
          }().catchError((Object _) {}),
        );
      }
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('换源失败：$e')));
      }
    } finally {
      if (mounted) setState(() => _busyIndex = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final currentSource = widget.sourceStore
        .byUrl(widget.book?.sourceUrl ?? '')
        ?.bookSourceName;
    final exactHiddenCount = _allCandidates.length - _visibleCandidates.length;

    return SafeArea(
      child: SizedBox(
        height: MediaQuery.sizeOf(context).height * 0.78,
        child: Column(
          children: [
            // 顶部标题栏
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 0, 10, 4),
              child: Row(
                children: [
                  const Icon(Icons.swap_horiz_rounded, size: 19),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          '换源 · ${widget.bookTitle}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                        if (_searching)
                          Text(
                            '正在搜索更多书源 ($_doneCount/$_totalCount)…',
                            style: TextStyle(
                              fontSize: 11,
                              color: scheme.onSurfaceVariant,
                            ),
                          )
                        else if (currentSource != null)
                          Text(
                            '当前：$currentSource · 共 ${_visibleCandidates.length} 个候选源',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11,
                              color: scheme.onSurfaceVariant,
                            ),
                          )
                        else
                          Text(
                            '共 ${_visibleCandidates.length} 个候选源',
                            style: TextStyle(
                              fontSize: 11,
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                      ],
                    ),
                  ),
                  if (_searching)
                    IconButton(
                      tooltip: '停止搜索',
                      icon: const Icon(Icons.stop_circle_outlined, size: 21),
                      onPressed: () {
                        _repo?.cancel();
                        setState(() {
                          _searching = false;
                          if (_allCandidates.isEmpty) _error = '已停止搜索，暂无结果';
                        });
                      },
                    )
                  else
                    IconButton(
                      tooltip: '搜更多书源',
                      icon: const Icon(Icons.refresh_rounded, size: 21),
                      onPressed: _searchMore,
                    ),
                  PopupMenuButton<_SwitchSortMode>(
                    tooltip: '排序方式',
                    initialValue: _sortMode,
                    icon: const Icon(Icons.sort_rounded, size: 21),
                    onSelected: (mode) => setState(() {
                      _sortMode = mode;
                      _rebuildSorted();
                    }),
                    itemBuilder: (_) => const [
                      PopupMenuItem(
                        value: _SwitchSortMode.smart,
                        child: Text('综合推荐'),
                      ),
                      PopupMenuItem(
                        value: _SwitchSortMode.latest,
                        child: Text('最新章节优先'),
                      ),
                      PopupMenuItem(
                        value: _SwitchSortMode.chapters,
                        child: Text('章节数最多'),
                      ),
                      PopupMenuItem(
                        value: _SwitchSortMode.speed,
                        child: Text('响应速度最快'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            if (_searching)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
                child: LinearProgressIndicator(
                  minHeight: 2.5,
                  value: _totalCount > 0 ? _doneCount / _totalCount : null,
                ),
              ),
            // 筛选输入框
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 4, 14, 4),
              child: TextField(
                controller: _filterController,
                textInputAction: TextInputAction.search,
                onChanged: (v) => setState(() {
                  _filterQuery = v;
                  _rebuildSorted();
                }),
                decoration: InputDecoration(
                  hintText: '筛选书源名、作者或最新章节…',
                  isDense: true,
                  prefixIcon: const Icon(Icons.search_rounded, size: 18),
                  suffixIcon: _filterQuery.isEmpty
                      ? null
                      : IconButton(
                          tooltip: '清空',
                          icon: const Icon(Icons.close_rounded, size: 16),
                          onPressed: () {
                            _filterController.clear();
                            setState(() {
                              _filterQuery = '';
                              _rebuildSorted();
                            });
                          },
                        ),
                  filled: true,
                  fillColor: scheme.surfaceContainerHighest.withValues(
                    alpha: .55,
                  ),
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 9,
                  ),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(14),
                    borderSide: BorderSide.none,
                  ),
                ),
              ),
            ),
            // 开关芯片行
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.fromLTRB(14, 2, 14, 6),
              child: Row(
                children: [
                  FilterChip(
                    selected: _exactMatchOnly,
                    label: const Text('精准匹配', style: TextStyle(fontSize: 11.5)),
                    visualDensity: VisualDensity.compact,
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    onSelected: (v) => setState(() {
                      _exactMatchOnly = v;
                      _rebuildSorted();
                    }),
                  ),
                  const SizedBox(width: 6),
                  FilterChip(
                    selected: _loadChapterCounts,
                    showCheckmark: !_probeRunning,
                    avatar: _probeRunning
                        ? const SizedBox(
                            width: 12,
                            height: 12,
                            child: CircularProgressIndicator(strokeWidth: 1.8),
                          )
                        : null,
                    label: const Text(
                      '加载章节数',
                      style: TextStyle(fontSize: 11.5),
                    ),
                    visualDensity: VisualDensity.compact,
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    onSelected: (v) {
                      setState(() => _loadChapterCounts = v);
                      if (v) {
                        unawaited(_runProbeQueue());
                      } else {
                        _probeEpoch++;
                        setState(() => _probeRunning = false);
                      }
                    },
                  ),
                  if (widget.isShelfSwitch) ...[
                    const SizedBox(width: 6),
                    FilterChip(
                      selected: _preserveMeta,
                      label: const Text(
                        '保留原封面与简介',
                        style: TextStyle(fontSize: 11.5),
                      ),
                      visualDensity: VisualDensity.compact,
                      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      onSelected: (v) => setState(() => _preserveMeta = v),
                    ),
                  ],
                ],
              ),
            ),
            Expanded(child: _buildList(context, scheme, exactHiddenCount)),
          ],
        ),
      ),
    );
  }

  Widget _buildList(
    BuildContext context,
    ColorScheme scheme,
    int exactHiddenCount,
  ) {
    if (_visibleCandidates.isEmpty && _searching) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const CircularProgressIndicator(),
            const SizedBox(height: 14),
            Text(
              '正在并发搜索书源（$_doneCount / $_totalCount）…',
              style: const TextStyle(fontSize: 13),
            ),
          ],
        ),
      );
    }
    if (_visibleCandidates.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 28),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                _exactMatchOnly && exactHiddenCount > 0
                    ? '没有精准匹配《${widget.bookTitle}》的结果\n（已过滤 $exactHiddenCount 个相似/衍生书）'
                    : (_error ?? '没有符合条件的候选书源'),
                textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 13, height: 1.6),
              ),
              if (_exactMatchOnly && exactHiddenCount > 0) ...[
                const SizedBox(height: 12),
                OutlinedButton(
                  onPressed: () => setState(() {
                    _exactMatchOnly = false;
                    _rebuildSorted();
                  }),
                  child: const Text('关闭精准匹配查看全部'),
                ),
              ],
            ],
          ),
        ),
      );
    }

    return ListView.separated(
      padding: const EdgeInsets.fromLTRB(14, 0, 14, 18),
      itemCount: _visibleCandidates.length,
      separatorBuilder: (_, _) => const SizedBox(height: 7),
      itemBuilder: (context, i) {
        final c = _visibleCandidates[i];
        final isCurrent = c.url == widget.currentUrl;
        final isPinned = widget.sourceStore.isPinned(c.source.bookSourceUrl);
        final busy = _busyIndex == i;
        final probe = _probes[c.key];
        final latest = _latestLabel(c);
        final chapterCount = probe?.chapterCount;
        final elapsed = _effectiveElapsed(c);

        return Material(
          color: isCurrent
              ? scheme.primaryContainer.withValues(alpha: .42)
              : scheme.surfaceContainerHighest.withValues(alpha: .48),
          borderRadius: BorderRadius.circular(14),
          child: InkWell(
            borderRadius: BorderRadius.circular(14),
            onTap: isCurrent || busy ? null : () => _pick(i),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(6, 10, 4, 10),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  // 左侧置顶按钮（📌）
                  IconButton(
                    tooltip: isPinned ? '取消置顶' : '置顶此书源',
                    visualDensity: VisualDensity.compact,
                    icon: Icon(
                      isPinned
                          ? Icons.push_pin_rounded
                          : Icons.push_pin_outlined,
                      size: 19,
                      color: isPinned
                          ? scheme.primary
                          : scheme.onSurfaceVariant.withValues(alpha: .7),
                    ),
                    onPressed: () =>
                        widget.sourceStore.togglePinned(c.source.bookSourceUrl),
                  ),
                  // 中间信息列
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Flexible(
                              child: Text(
                                c.source.bookSourceName,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 13.5,
                                  fontWeight: FontWeight.w800,
                                ),
                              ),
                            ),
                            if (isCurrent) ...[
                              const SizedBox(width: 6),
                              _TagPill(
                                label: '当前',
                                bg: scheme.primary,
                                fg: scheme.onPrimary,
                              ),
                            ],
                            if (probe?.loading == true) ...[
                              const SizedBox(width: 6),
                              const SizedBox(
                                width: 12,
                                height: 12,
                                child: CircularProgressIndicator(
                                  strokeWidth: 1.6,
                                ),
                              ),
                            ] else if (chapterCount != null &&
                                chapterCount > 0) ...[
                              const SizedBox(width: 6),
                              _TagPill(
                                label: '$chapterCount 章',
                                bg: scheme.secondaryContainer,
                                fg: scheme.onSecondaryContainer,
                              ),
                            ] else if (probe?.error != null) ...[
                              const SizedBox(width: 6),
                              _TagPill(
                                label: '暂不可用',
                                bg: scheme.errorContainer,
                                fg: scheme.onErrorContainer,
                              ),
                            ],
                          ],
                        ),
                        const SizedBox(height: 2),
                        Text(
                          [
                            if (!_exactMatchOnly && c.name.isNotEmpty) c.name,
                            if (c.author.isNotEmpty) c.author,
                            if (elapsed > 0) '${elapsed}ms',
                          ].join(' · '),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11.5,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          latest.isNotEmpty ? latest : '未提供最新章节（点右侧菜单可校验章节数）',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11.5,
                            color: latest.isNotEmpty
                                ? scheme.onSurface.withValues(alpha: .82)
                                : scheme.onSurfaceVariant.withValues(
                                    alpha: .72,
                                  ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (busy)
                    const Padding(
                      padding: EdgeInsets.symmetric(horizontal: 10),
                      child: SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                    )
                  else
                    PopupMenuButton<String>(
                      tooltip: '更多操作',
                      icon: Icon(
                        Icons.more_vert_rounded,
                        size: 19,
                        color: scheme.onSurfaceVariant,
                      ),
                      onSelected: (action) {
                        if (action == 'pin') {
                          widget.sourceStore.togglePinned(
                            c.source.bookSourceUrl,
                          );
                        } else if (action == 'probe') {
                          unawaited(_probeOne(c, _probeEpoch));
                        } else if (action == 'disable') {
                          widget.sourceStore.setEnabled(
                            c.source.bookSourceUrl,
                            false,
                          );
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(
                              content: Text(
                                '已禁用书源「${c.source.bookSourceName}」',
                              ),
                            ),
                          );
                        }
                      },
                      itemBuilder: (_) => [
                        PopupMenuItem(
                          value: 'pin',
                          child: Text(isPinned ? '取消置顶' : '置顶书源'),
                        ),
                        const PopupMenuItem(
                          value: 'probe',
                          child: Text('校验章节数'),
                        ),
                        const PopupMenuItem(
                          value: 'disable',
                          child: Text('禁用此书源'),
                        ),
                      ],
                    ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _TagPill extends StatelessWidget {
  const _TagPill({required this.label, required this.bg, required this.fg});

  final String label;
  final Color bg;
  final Color fg;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        label,
        style: TextStyle(fontSize: 10, fontWeight: FontWeight.w700, color: fg),
      ),
    );
  }
}
