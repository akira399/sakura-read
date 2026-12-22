import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../data/book_store.dart';
import '../../data/models.dart';
import '../../data/pet_store.dart';
import '../../data/prefs.dart';
import '../../platform/native_bridge.dart';
import '../../platform/pdf_engine.dart';

/// Visual color treatment applied at GPU layer (zero re-render cost).
enum PdfVisualMode { original, sepia, night }

extension PdfVisualModeX on PdfVisualMode {
  String get label => switch (this) {
    PdfVisualMode.original => '原色',
    PdfVisualMode.sepia => '护眼',
    PdfVisualMode.night => '夜间',
  };

  IconData get icon => switch (this) {
    PdfVisualMode.original => Icons.brightness_high_rounded,
    PdfVisualMode.sepia => Icons.auto_stories_rounded,
    PdfVisualMode.night => Icons.dark_mode_rounded,
  };

  Color get canvasColor => switch (this) {
    PdfVisualMode.original => const Color(0xFFEBECEE),
    PdfVisualMode.sepia => const Color(0xFFF0E4CA),
    PdfVisualMode.night => const Color(0xFF141518),
  };

  Color get chromeBg => switch (this) {
    PdfVisualMode.original => const Color(0xF5FFFFFF),
    PdfVisualMode.sepia => const Color(0xF5F6ECDA),
    PdfVisualMode.night => const Color(0xF51E2025),
  };

  Color get chromeFg => switch (this) {
    PdfVisualMode.original => const Color(0xFF1F2329),
    PdfVisualMode.sepia => const Color(0xFF3E3020),
    PdfVisualMode.night => const Color(0xFFE6E8EC),
  };

  ColorFilter? get colorFilter => switch (this) {
    PdfVisualMode.original => null,
    PdfVisualMode.sepia => const ColorFilter.matrix(<double>[
      0.95,
      0.04,
      0.00,
      0,
      10,
      0.03,
      0.90,
      0.02,
      0,
      4,
      0.00,
      0.04,
      0.74,
      0,
      -8,
      0,
      0,
      0,
      1,
      0,
    ]),
    PdfVisualMode.night => const ColorFilter.matrix(<double>[
      -0.88,
      0,
      0,
      0,
      235,
      0,
      -0.88,
      0,
      0,
      235,
      0,
      0,
      -0.88,
      0,
      238,
      0,
      0,
      0,
      1,
      0,
    ]),
  };

  PdfVisualMode get next => switch (this) {
    PdfVisualMode.original => PdfVisualMode.sepia,
    PdfVisualMode.sepia => PdfVisualMode.night,
    PdfVisualMode.night => PdfVisualMode.original,
  };
}

typedef PdfPageLoader = Future<PdfRenderedPage?> Function(
  int pageIndex, {
  required int targetWidth,
  required int quality,
});

/// Native Android PDF reader backed by [PdfEngine] (`android.graphics.pdf.PdfRenderer`).
class PdfReaderPage extends StatefulWidget {
  const PdfReaderPage({
    super.key,
    required this.book,
    required this.store,
    required this.prefs,
    this.initialPage,
    this.initialPageCount,
    this.pageLoader,
  });

  final Book book;
  final BookStore store;
  final AppPrefs prefs;
  final int? initialPage;

  /// Optional overrides for widget testing without a real Android device.
  final int? initialPageCount;
  final PdfPageLoader? pageLoader;

  @override
  State<PdfReaderPage> createState() => _PdfReaderPageState();
}

class _PdfReaderPageState extends State<PdfReaderPage> {
  static const int _maxCachedPages = 12;
  static const int _maxCachedThumbs = 36;

  final LinkedHashMap<int, PdfRenderedPage> _pageCache = LinkedHashMap();
  final Map<int, Future<PdfRenderedPage?>> _inFlight = {};
  final LinkedHashMap<int, Uint8List> _thumbCache = LinkedHashMap();

  String? _docId;
  int _pageCount = 0;
  int _currentPage = 0;
  double? _sliderValue;
  bool _loading = true;
  String? _error;

  bool _showBars = true;
  bool _verticalScroll = false;
  PdfVisualMode _visualMode = PdfVisualMode.original;
  bool _pageZoomed = false;

  PageController? _pageController;
  ScrollController? _scrollController;
  final Map<int, double> _pageAspectRatios = {};
  int _renderTargetWidth = 1080;

  bool get _hasMockLoader => widget.pageLoader != null;

  @override
  void initState() {
    super.initState();
    _currentPage = (widget.initialPage ?? widget.book.chapterIndex).clamp(
      0,
      math.max(0, (widget.initialPageCount ?? widget.book.chapterCount) - 1),
    );
    _syncSystemUi();
    final pet = PetStore.shared;
    if (pet != null) {
      pet.setReaderActive(true);
      pet.onReadingSessionStart();
    }
    widget.store.touch(widget.book.id);
    if (widget.prefs.volumeKeyPaging) {
      NativeBridge.bindVolumeKeyHandler(_onVolumeKey);
      unawaited(NativeBridge.setVolumeKeyPaging(true));
    }
    unawaited(_open());
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final mq = MediaQuery.maybeOf(context);
    if (mq != null) {
      final px = (mq.size.width * mq.devicePixelRatio * 1.15).round();
      _renderTargetWidth = px.clamp(720, 1800);
    }
  }

  @override
  void dispose() {
    if (widget.prefs.volumeKeyPaging) {
      unawaited(NativeBridge.setVolumeKeyPaging(false));
    }
    unawaited(
      SystemChrome.setEnabledSystemUIMode(
        SystemUiMode.edgeToEdge,
        overlays: SystemUiOverlay.values,
      ),
    );
    PetStore.shared?.setReaderActive(false);
    final docId = _docId;
    _docId = null;
    if (docId != null && docId.isNotEmpty) {
      unawaited(PdfEngine.closeDocument(docId));
    }
    _pageController?.dispose();
    _scrollController?.dispose();
    super.dispose();
  }

  void _syncSystemUi() {
    if (widget.prefs.readerHideStatusBar && !_showBars) {
      unawaited(
        SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky),
      );
    } else {
      unawaited(
        SystemChrome.setEnabledSystemUIMode(
          SystemUiMode.edgeToEdge,
          overlays: SystemUiOverlay.values,
        ),
      );
    }
  }

  void _onVolumeKey(String action) {
    if (!mounted || _pageCount <= 0) return;
    if (action == 'next') {
      _jumpToPage(_currentPage + 1);
    } else if (action == 'prev') {
      _jumpToPage(_currentPage - 1);
    }
  }

  Future<void> _open() async {
    try {
      if (_hasMockLoader) {
        await Future<void>.value();
        if (!mounted) return;
        final count = widget.initialPageCount ?? widget.book.chapterCount;
        if (count <= 0) {
          throw StateError('PDF 没有可显示的页面');
        }
        _finishOpen(count);
        return;
      }
      final opened = await PdfEngine.openDocument(widget.book.path);
      if (!mounted) {
        if (opened != null) await PdfEngine.closeDocument(opened.docId);
        return;
      }
      if (opened == null || opened.pageCount <= 0) {
        setState(() {
          _loading = false;
          _error = '无法打开该 PDF 文件（可能已损坏、受密码保护或已被移动）';
        });
        return;
      }
      _docId = opened.docId;
      _finishOpen(opened.pageCount);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '打开 PDF 失败：$e';
      });
    }
  }

  void _finishOpen(int count) {
    final safePage = _currentPage.clamp(0, count - 1);
    _pageController?.dispose();
    _scrollController?.dispose();
    _pageController = PageController(initialPage: safePage);
    _scrollController = ScrollController();
    setState(() {
      _pageCount = count;
      _currentPage = safePage;
      _loading = false;
      _error = null;
    });
    _saveProgress(safePage);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _prefetchAround(safePage);
    });
  }

  Future<PdfRenderedPage?> _loadPage(
    int pageIndex, {
    int? targetWidth,
    int quality = 86,
  }) {
    if (pageIndex < 0 || pageIndex >= _pageCount) {
      return Future.value(null);
    }
    final isThumb = targetWidth != null && targetWidth <= 320;
    if (!isThumb) {
      final cached = _pageCache.remove(pageIndex);
      if (cached != null) {
        _pageCache[pageIndex] = cached;
        return Future.value(cached);
      }
    }
    final pendingKey = isThumb ? -(pageIndex + 1) : pageIndex;
    final existing = _inFlight[pendingKey];
    if (existing != null) return existing;

    final width = targetWidth ?? _renderTargetWidth;
    final Future<PdfRenderedPage?> future = _hasMockLoader
        ? widget.pageLoader!(pageIndex, targetWidth: width, quality: quality)
        : (_docId == null
              ? Future.value(null)
              : PdfEngine.renderPage(
                  docId: _docId!,
                  pageIndex: pageIndex,
                  targetWidth: width,
                  quality: quality,
                ));

    _inFlight[pendingKey] = future;
    future
        .then((page) {
          if (page == null) return;
          _pageAspectRatios[pageIndex] = page.aspectRatio;
          if (isThumb) {
            _thumbCache.remove(pageIndex);
            _thumbCache[pageIndex] = page.bytes;
            while (_thumbCache.length > _maxCachedThumbs) {
              _thumbCache.remove(_thumbCache.keys.first);
            }
          } else {
            _pageCache.remove(pageIndex);
            _pageCache[pageIndex] = page;
            while (_pageCache.length > _maxCachedPages) {
              _pageCache.remove(_pageCache.keys.first);
            }
          }
        })
        .catchError((Object _) {})
        .whenComplete(() {
          _inFlight.remove(pendingKey);
        });
    return future;
  }

  void _prefetchAround(int center) {
    for (final delta in const [0, 1, -1, 2]) {
      final target = center + delta;
      if (target >= 0 && target < _pageCount) {
        unawaited(_loadPage(target));
      }
    }
  }

  void _saveProgress(int pageIndex) {
    if (_pageCount <= 0) return;
    widget.store.updateProgress(
      widget.book.id,
      chapter: pageIndex,
      offset: 0,
      finished: pageIndex >= _pageCount - 1,
    );
  }

  void _onPageChanged(int index) {
    if (index == _currentPage) return;
    setState(() {
      _currentPage = index;
      _sliderValue = null;
      _pageZoomed = false;
    });
    _prefetchAround(index);
    _saveProgress(index);
  }

  void _jumpToPage(int index) {
    if (_pageCount <= 0) return;
    final target = index.clamp(0, _pageCount - 1);
    setState(() {
      _currentPage = target;
      _sliderValue = null;
      _pageZoomed = false;
    });
    _prefetchAround(target);
    _saveProgress(target);
    if (_verticalScroll) {
      final sc = _scrollController;
      if (sc != null && sc.hasClients) {
        final estItemHeight = _estimatedScrollItemHeight(context);
        sc.jumpTo(
          (target * estItemHeight).clamp(0.0, sc.position.maxScrollExtent),
        );
      }
    } else {
      final pc = _pageController;
      if (pc != null && pc.hasClients) {
        pc.jumpToPage(target);
      }
    }
  }

  double _estimatedScrollItemHeight(BuildContext context) {
    final width = MediaQuery.sizeOf(context).width;
    final ratio = _pageAspectRatios[_currentPage] ?? 0.72;
    return (width / ratio) + 12;
  }

  void _toggleBars() {
    setState(() => _showBars = !_showBars);
    _syncSystemUi();
  }

  void _toggleScrollMode() {
    setState(() {
      _verticalScroll = !_verticalScroll;
      _pageZoomed = false;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _jumpToPage(_currentPage);
    });
  }

  Future<void> _showJumpDialog() async {
    final ctrl = TextEditingController(text: '${_currentPage + 1}');
    final picked = await showDialog<int>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('跳转到指定页'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          keyboardType: TextInputType.number,
          decoration: InputDecoration(
            labelText: '页码（1 - $_pageCount）',
            hintText: '输入页码',
          ),
          onSubmitted: (v) => Navigator.pop(ctx, int.tryParse(v.trim())),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, int.tryParse(ctrl.text.trim())),
            child: const Text('跳转'),
          ),
        ],
      ),
    );
    ctrl.dispose();
    if (picked != null && mounted) {
      _jumpToPage(picked - 1);
    }
  }

  Future<void> _showThumbnailSheet() async {
    if (_pageCount <= 0) return;
    final selected = await showModalBottomSheet<int>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) {
        final initialRow = (_currentPage / 3).floor();
        final gridCtrl = ScrollController(
          initialScrollOffset: math.max(0.0, initialRow * 176.0 - 120.0),
        );
        return SafeArea(
          child: SizedBox(
            height: MediaQuery.sizeOf(ctx).height * 0.72,
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                  child: Row(
                    children: [
                      const Text(
                        '页面缩略图',
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const Spacer(),
                      Text(
                        '共 $_pageCount 页',
                        style: TextStyle(
                          fontSize: 12.5,
                          color: Theme.of(ctx).colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                const Divider(height: 1),
                Expanded(
                  child: GridView.builder(
                    controller: gridCtrl,
                    padding: const EdgeInsets.all(12),
                    gridDelegate:
                        const SliverGridDelegateWithFixedCrossAxisCount(
                          crossAxisCount: 3,
                          mainAxisSpacing: 10,
                          crossAxisSpacing: 10,
                          childAspectRatio: 0.68,
                        ),
                    itemCount: _pageCount,
                    itemBuilder: (_, idx) {
                      final isCurrent = idx == _currentPage;
                      return InkWell(
                        borderRadius: BorderRadius.circular(10),
                        onTap: () => Navigator.pop(ctx, idx),
                        child: Container(
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(
                              color: isCurrent
                                  ? Theme.of(ctx).colorScheme.primary
                                  : Theme.of(ctx).colorScheme.outlineVariant,
                              width: isCurrent ? 2.2 : 1,
                            ),
                            color: Colors.white,
                          ),
                          clipBehavior: Clip.antiAlias,
                          child: Stack(
                            fit: StackFit.expand,
                            children: [
                              _PdfThumbTile(
                                pageIndex: idx,
                                cachedBytes: _thumbCache[idx],
                                loader: () => _loadPage(
                                  idx,
                                  targetWidth: 240,
                                  quality: 72,
                                ),
                              ),
                              Positioned(
                                left: 0,
                                right: 0,
                                bottom: 0,
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                    vertical: 3,
                                  ),
                                  color: isCurrent
                                      ? Theme.of(ctx).colorScheme.primary
                                            .withValues(alpha: 0.9)
                                      : Colors.black.withValues(alpha: 0.55),
                                  child: Text(
                                    '${idx + 1}',
                                    textAlign: TextAlign.center,
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontSize: 11,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
    if (selected != null && mounted) {
      _jumpToPage(selected);
    }
  }

  @override
  Widget build(BuildContext context) {
    final progressPct = _pageCount > 0
        ? (((_currentPage + 1) / _pageCount) * 100).round()
        : 0;
    return Scaffold(
      backgroundColor: _visualMode.canvasColor,
      body: Stack(
        children: [
          Positioned.fill(child: _buildBody()),
          if (!_loading && _error == null) ...[
            if (_showBars) _buildTopBar(progressPct),
            if (_showBars) _buildBottomBar(),
            if (!_showBars)
              Positioned(
                right: 12,
                bottom: MediaQuery.paddingOf(context).bottom + 10,
                child: IgnorePointer(
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 9,
                      vertical: 3,
                    ),
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.35),
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      '${_currentPage + 1} / $_pageCount · $progressPct%',
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 11,
                        fontFeatures: [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ],
      ),
    );
  }

  Widget _buildBody() {
    if (_loading) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const CircularProgressIndicator(),
            const SizedBox(height: 12),
            Text('正在打开 PDF…', style: TextStyle(color: _visualMode.chromeFg)),
          ],
        ),
      );
    }
    if (_error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.picture_as_pdf_outlined, size: 48),
              const SizedBox(height: 12),
              Text(
                _error!,
                textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 14),
              ),
              const SizedBox(height: 16),
              FilledButton(
                onPressed: () => Navigator.of(context).pop(),
                child: const Text('返回书架'),
              ),
            ],
          ),
        ),
      );
    }

    if (_verticalScroll) {
      return GestureDetector(
        behavior: HitTestBehavior.translucent,
        onTap: _toggleBars,
        child: InteractiveViewer(
          minScale: 1.0,
          maxScale: 3.5,
          child: NotificationListener<ScrollNotification>(
            onNotification: (n) {
              if (n is ScrollEndNotification && _pageCount > 0) {
                final est = _estimatedScrollItemHeight(context);
                if (est > 0) {
                  final idx = (n.metrics.pixels / est).round().clamp(
                    0,
                    _pageCount - 1,
                  );
                  if (idx != _currentPage) {
                    setState(() => _currentPage = idx);
                    _prefetchAround(idx);
                    _saveProgress(idx);
                  }
                }
              }
              return false;
            },
            child: ListView.builder(
              controller: _scrollController,
              padding: EdgeInsets.only(
                top: MediaQuery.paddingOf(context).top + 8,
                bottom: MediaQuery.paddingOf(context).bottom + 16,
              ),
              itemCount: _pageCount,
              itemBuilder: (_, idx) {
                final ratio = _pageAspectRatios[idx] ?? 0.72;
                return Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 6,
                  ),
                  child: AspectRatio(
                    aspectRatio: ratio,
                    child: _PdfPageCanvas(
                      pageIndex: idx,
                      cached: _pageCache[idx],
                      visualMode: _visualMode,
                      loadPage: () => _loadPage(idx),
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      );
    }

    return PageView.builder(
      controller: _pageController,
      physics: _pageZoomed
          ? const NeverScrollableScrollPhysics()
          : const PageScrollPhysics(),
      itemCount: _pageCount,
      onPageChanged: _onPageChanged,
      itemBuilder: (_, idx) => _ZoomablePdfPage(
        pageIndex: idx,
        cached: _pageCache[idx],
        visualMode: _visualMode,
        loadPage: () => _loadPage(idx),
        onTapCenter: _toggleBars,
        onTapPrev: () => _jumpToPage(_currentPage - 1),
        onTapNext: () => _jumpToPage(_currentPage + 1),
        onZoomChanged: (zoomed) {
          if (_pageZoomed != zoomed && mounted) {
            setState(() => _pageZoomed = zoomed);
          }
        },
      ),
    );
  }

  Widget _buildTopBar(int progressPct) {
    final topPad = MediaQuery.paddingOf(context).top;
    return Positioned(
      left: 0,
      right: 0,
      top: 0,
      child: Material(
        color: _visualMode.chromeBg,
        elevation: 2,
        child: Padding(
          padding: EdgeInsets.fromLTRB(4, topPad + 4, 8, 6),
          child: Row(
            children: [
              IconButton(
                tooltip: '返回',
                icon: Icon(
                  Icons.arrow_back_rounded,
                  color: _visualMode.chromeFg,
                ),
                onPressed: () => Navigator.of(context).pop(),
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      widget.book.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                        color: _visualMode.chromeFg,
                      ),
                    ),
                    Text(
                      '第 ${_currentPage + 1} / $_pageCount 页 · $progressPct%',
                      style: TextStyle(
                        fontSize: 11.5,
                        color: _visualMode.chromeFg.withValues(alpha: 0.68),
                      ),
                    ),
                  ],
                ),
              ),
              IconButton(
                tooltip: '页面缩略图',
                icon: Icon(
                  Icons.grid_view_rounded,
                  color: _visualMode.chromeFg,
                ),
                onPressed: _showThumbnailSheet,
              ),
              IconButton(
                tooltip: '切换显示模式（当前：${_visualMode.label}）',
                icon: Icon(_visualMode.icon, color: _visualMode.chromeFg),
                onPressed: () => setState(() => _visualMode = _visualMode.next),
              ),
              IconButton(
                tooltip: _verticalScroll ? '切换横向翻页' : '切换纵向滚动',
                icon: Icon(
                  _verticalScroll
                      ? Icons.menu_book_rounded
                      : Icons.view_day_outlined,
                  color: _visualMode.chromeFg,
                ),
                onPressed: _toggleScrollMode,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildBottomBar() {
    final bottomPad = MediaQuery.paddingOf(context).bottom;
    final sliderMax = math.max(1, _pageCount - 1).toDouble();
    final curVal = (_sliderValue ?? _currentPage.toDouble()).clamp(
      0.0,
      sliderMax,
    );
    return Positioned(
      left: 0,
      right: 0,
      bottom: 0,
      child: Material(
        color: _visualMode.chromeBg,
        elevation: 4,
        child: Padding(
          padding: EdgeInsets.fromLTRB(12, 8, 12, bottomPad + 10),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  IconButton(
                    tooltip: '上一页',
                    icon: Icon(
                      Icons.chevron_left_rounded,
                      color: _visualMode.chromeFg,
                    ),
                    onPressed: _currentPage > 0
                        ? () => _jumpToPage(_currentPage - 1)
                        : null,
                  ),
                  Expanded(
                    child: Slider(
                      value: curVal,
                      min: 0,
                      max: sliderMax,
                      divisions: _pageCount > 1 ? _pageCount - 1 : null,
                      label: '第 ${curVal.round() + 1} 页',
                      onChanged: _pageCount > 1
                          ? (v) => setState(() => _sliderValue = v)
                          : null,
                      onChangeEnd: _pageCount > 1
                          ? (v) => _jumpToPage(v.round())
                          : null,
                    ),
                  ),
                  IconButton(
                    tooltip: '下一页',
                    icon: Icon(
                      Icons.chevron_right_rounded,
                      color: _visualMode.chromeFg,
                    ),
                    onPressed: _currentPage < _pageCount - 1
                        ? () => _jumpToPage(_currentPage + 1)
                        : null,
                  ),
                ],
              ),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                children: [
                  _BottomAction(
                    icon: Icons.pin_outlined,
                    label: '跳页',
                    color: _visualMode.chromeFg,
                    onTap: _showJumpDialog,
                  ),
                  _BottomAction(
                    icon: Icons.grid_view_rounded,
                    label: '缩略图',
                    color: _visualMode.chromeFg,
                    onTap: _showThumbnailSheet,
                  ),
                  _BottomAction(
                    icon: _visualMode.icon,
                    label: _visualMode.label,
                    color: _visualMode.chromeFg,
                    onTap: () => setState(() => _visualMode = _visualMode.next),
                  ),
                  _BottomAction(
                    icon: _verticalScroll
                        ? Icons.view_carousel_outlined
                        : Icons.view_day_outlined,
                    label: _verticalScroll ? '翻页' : '滚动',
                    color: _visualMode.chromeFg,
                    onTap: _toggleScrollMode,
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _BottomAction extends StatelessWidget {
  const _BottomAction({
    required this.icon,
    required this.label,
    required this.color,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final Color color;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 20, color: color),
            const SizedBox(height: 2),
            Text(label, style: TextStyle(fontSize: 11, color: color)),
          ],
        ),
      ),
    );
  }
}

class _ZoomablePdfPage extends StatefulWidget {
  const _ZoomablePdfPage({
    required this.pageIndex,
    required this.cached,
    required this.visualMode,
    required this.loadPage,
    required this.onTapCenter,
    required this.onTapPrev,
    required this.onTapNext,
    required this.onZoomChanged,
  });

  final int pageIndex;
  final PdfRenderedPage? cached;
  final PdfVisualMode visualMode;
  final Future<PdfRenderedPage?> Function() loadPage;
  final VoidCallback onTapCenter;
  final VoidCallback onTapPrev;
  final VoidCallback onTapNext;
  final ValueChanged<bool> onZoomChanged;

  @override
  State<_ZoomablePdfPage> createState() => _ZoomablePdfPageState();
}

class _ZoomablePdfPageState extends State<_ZoomablePdfPage> {
  final TransformationController _transform = TransformationController();
  Offset _doubleTapPos = Offset.zero;

  @override
  void initState() {
    super.initState();
    _transform.addListener(_handleTransform);
  }

  @override
  void dispose() {
    _transform.removeListener(_handleTransform);
    _transform.dispose();
    super.dispose();
  }

  void _handleTransform() {
    final scale = _transform.value.getMaxScaleOnAxis();
    widget.onZoomChanged(scale > 1.04);
  }

  void _handleDoubleTap() {
    final currentScale = _transform.value.getMaxScaleOnAxis();
    if (currentScale > 1.05) {
      _transform.value = Matrix4.identity();
      return;
    }
    const targetScale = 2.2;
    final x = -_doubleTapPos.dx * (targetScale - 1);
    final y = -_doubleTapPos.dy * (targetScale - 1);
    _transform.value = Matrix4.identity()
      ..translateByDouble(x, y, 0, 1)
      ..scaleByDouble(targetScale, targetScale, 1, 1);
  }

  @override
  Widget build(BuildContext context) {
    final width = MediaQuery.sizeOf(context).width;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onDoubleTapDown: (d) => _doubleTapPos = d.localPosition,
      onDoubleTap: _handleDoubleTap,
      onTapUp: (d) {
        if (_transform.value.getMaxScaleOnAxis() > 1.05) {
          widget.onTapCenter();
          return;
        }
        final fx = d.localPosition.dx / math.max(1.0, width);
        if (fx < 0.25) {
          widget.onTapPrev();
        } else if (fx > 0.75) {
          widget.onTapNext();
        } else {
          widget.onTapCenter();
        }
      },
      child: InteractiveViewer(
        transformationController: _transform,
        minScale: 1.0,
        maxScale: 4.0,
        child: Center(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
            child: _PdfPageCanvas(
              pageIndex: widget.pageIndex,
              cached: widget.cached,
              visualMode: widget.visualMode,
              loadPage: widget.loadPage,
            ),
          ),
        ),
      ),
    );
  }
}

class _PdfPageCanvas extends StatefulWidget {
  const _PdfPageCanvas({
    required this.pageIndex,
    required this.cached,
    required this.visualMode,
    required this.loadPage,
  });

  final int pageIndex;
  final PdfRenderedPage? cached;
  final PdfVisualMode visualMode;
  final Future<PdfRenderedPage?> Function() loadPage;

  @override
  State<_PdfPageCanvas> createState() => _PdfPageCanvasState();
}

class _PdfPageCanvasState extends State<_PdfPageCanvas> {
  PdfRenderedPage? _page;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    _page = widget.cached;
    if (_page == null) {
      unawaited(_fetch());
    }
  }

  @override
  void didUpdateWidget(covariant _PdfPageCanvas oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.pageIndex != widget.pageIndex) {
      _page = widget.cached;
      _failed = false;
      if (_page == null) {
        unawaited(_fetch());
      }
    } else if (_page == null && widget.cached != null) {
      _page = widget.cached;
    }
  }

  Future<void> _fetch() async {
    try {
      final res = await widget.loadPage();
      if (!mounted) return;
      setState(() {
        _page = res;
        _failed = res == null;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _failed = true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final page = _page;
    if (page == null) {
      return Container(
        color: widget.visualMode == PdfVisualMode.night
            ? const Color(0xFF1F2126)
            : Colors.white,
        alignment: Alignment.center,
        child: _failed
            ? const Text('该页渲染失败', style: TextStyle(fontSize: 12))
            : const CircularProgressIndicator(strokeWidth: 2),
      );
    }
    Widget img = Image.memory(
      page.bytes,
      fit: BoxFit.contain,
      gaplessPlayback: true,
    );
    final filter = widget.visualMode.colorFilter;
    if (filter != null) {
      img = ColorFiltered(colorFilter: filter, child: img);
    }
    return DecoratedBox(
      decoration: BoxDecoration(
        color: widget.visualMode == PdfVisualMode.night
            ? const Color(0xFF1F2126)
            : Colors.white,
        boxShadow: const [
          BoxShadow(
            color: Color(0x22000000),
            blurRadius: 10,
            offset: Offset(0, 3),
          ),
        ],
      ),
      child: img,
    );
  }
}

class _PdfThumbTile extends StatefulWidget {
  const _PdfThumbTile({
    required this.pageIndex,
    required this.cachedBytes,
    required this.loader,
  });

  final int pageIndex;
  final Uint8List? cachedBytes;
  final Future<PdfRenderedPage?> Function() loader;

  @override
  State<_PdfThumbTile> createState() => _PdfThumbTileState();
}

class _PdfThumbTileState extends State<_PdfThumbTile> {
  Uint8List? _bytes;

  @override
  void initState() {
    super.initState();
    _bytes = widget.cachedBytes;
    if (_bytes == null) {
      unawaited(
        widget
            .loader()
            .then((page) {
              if (!mounted || page == null) return;
              setState(() => _bytes = page.bytes);
            })
            .catchError((Object _) {}),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final bytes = _bytes;
    if (bytes == null) {
      return const Center(
        child: SizedBox(
          width: 18,
          height: 18,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
      );
    }
    return Image.memory(bytes, fit: BoxFit.cover, gaplessPlayback: true);
  }
}
