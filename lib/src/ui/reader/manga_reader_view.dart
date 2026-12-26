import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../source/legado_native_engine.dart';
import '../../source/models.dart';

/// 漫画阅读模式：条漫竖滑 / 日漫右向左翻页 / 左向右翻页。
enum MangaReadMode { webtoon, rtl, ltr }

extension MangaReadModeX on MangaReadMode {
  String get label => switch (this) {
    MangaReadMode.webtoon => '条漫',
    MangaReadMode.rtl => '日漫',
    MangaReadMode.ltr => '左→右',
  };

  IconData get icon => switch (this) {
    MangaReadMode.webtoon => Icons.view_stream_rounded,
    MangaReadMode.rtl => Icons.arrow_back_rounded,
    MangaReadMode.ltr => Icons.arrow_forward_rounded,
  };

  MangaReadMode get next => switch (this) {
    MangaReadMode.webtoon => MangaReadMode.rtl,
    MangaReadMode.rtl => MangaReadMode.ltr,
    MangaReadMode.ltr => MangaReadMode.webtoon,
  };
}

/// 漫画阅读器视图（参考 Mihon/Tachiyomi & 阅读 3.0 体验）：
/// - 支持条漫竖屏无缝滚动 + 日漫(右→左) / 左→右 翻页
/// - 外层双指/双击平滑缩放 + 翻页热区
/// - 原生 OkHttp 防盗链图片拉取 + LRU 内存缓存 + 预加载后续 4 页
/// - 夜间柔光护眼 + 底部页码拖动条 + 章节末尾「下一话」卡片 + 悬浮页码胶囊
class MangaReaderView extends StatefulWidget {
  const MangaReaderView({
    super.key,
    required this.images,
    this.headers = const {},
    this.chapterTitle = '',
    this.chapterUrl = '',
    this.source,
    this.initialPage = 0,
    this.onPageChanged,
    this.onPrevChapter,
    this.onNextChapter,
    this.onExitMangaMode,
    this.onShowChapters,
    this.onSwitchSource,
    this.imageFetcher,
  });

  final List<String> images;
  final Map<String, String> headers;
  final String chapterTitle;
  final String chapterUrl;
  final BookSource? source;
  final int initialPage;
  final ValueChanged<int>? onPageChanged;
  final VoidCallback? onPrevChapter;
  final VoidCallback? onNextChapter;
  final VoidCallback? onExitMangaMode;
  final VoidCallback? onShowChapters;
  final VoidCallback? onSwitchSource;
  final Future<Uint8List?> Function(String url)? imageFetcher;

  static final RegExp _imgMarkerRe = RegExp(
    r'\[img:\s*([^\]]+)\]',
    caseSensitive: false,
  );
  static final RegExp _htmlImgRe = RegExp(
    r'''<img[^>]+(?:data-src|data-original|data-lazy-src|data-echo|src)=["']([^"']+)["']''',
    caseSensitive: false,
  );
  static final RegExp _imgExtRe = RegExp(
    r'\.(?:jpe?g|png|webp|gif|avif|bmp)(?:[?#][^\s]*)?$',
    caseSensitive: false,
  );

  /// 从章节文本/HTML 提取全部图片地址（去重且保序）。
  static List<String> extractImageUrls(String raw) {
    final seen = <String>{};
    final out = <String>[];
    void addIfValid(String? v) {
      final url = v?.trim() ?? '';
      if ((url.startsWith('http://') || url.startsWith('https://')) &&
          seen.add(url)) {
        out.add(url);
      }
    }

    for (final m in _imgMarkerRe.allMatches(raw)) {
      addIfValid(m.group(1));
    }
    if (out.isEmpty) {
      for (final m in _htmlImgRe.allMatches(raw)) {
        addIfValid(m.group(1));
      }
    }
    if (out.isEmpty) {
      final lines = raw
          .split(RegExp(r'[\r\n]+'))
          .map((e) => e.trim())
          .where((e) => e.isNotEmpty)
          .toList();
      final allUrls =
          lines.isNotEmpty &&
          lines.every(
            (l) => l.startsWith('http://') || l.startsWith('https://'),
          );
      for (final line in lines) {
        if (allUrls ||
            ((line.startsWith('http://') || line.startsWith('https://')) &&
                _imgExtRe.hasMatch(line))) {
          addIfValid(line);
        }
      }
    }
    return out;
  }

  /// 判断章节是否主要为漫画/图片内容。
  static bool isMangaChapter(String raw) {
    final imgs = extractImageUrls(raw);
    if (imgs.length < 2) return false;
    final plain = raw
        .replaceAll(_imgMarkerRe, '')
        .replaceAll(RegExp(r'<[^>]+>'), '')
        .replaceAll(RegExp(r'https?://\S+'), '')
        .trim();
    return plain.length < imgs.length * 40;
  }

  @override
  State<MangaReaderView> createState() => _MangaReaderViewState();
}

class _MangaReaderViewState extends State<MangaReaderView>
    with SingleTickerProviderStateMixin {
  static const int _maxCacheEntries = 24;

  MangaReadMode _mode = MangaReadMode.webtoon;
  bool _gapless = true;
  bool _dimFilter = false;
  bool _showBar = true;
  late int _currentPage;
  double? _scrubValue;

  final LinkedHashMap<String, Uint8List> _byteCache = LinkedHashMap();
  final Map<String, Future<Uint8List?>> _inFlight = {};
  final Set<String> _failedUrls = {};
  late final PageController _pageController;
  final ScrollController _scrollController = ScrollController();
  final TransformationController _zoomController = TransformationController();
  late final AnimationController _zoomAnimController;
  Animation<Matrix4>? _zoomAnimation;

  @override
  void initState() {
    super.initState();
    final maxIdx = widget.images.isEmpty ? 0 : widget.images.length - 1;
    _currentPage = widget.initialPage.clamp(0, maxIdx);
    _pageController = PageController(initialPage: _currentPage);
    _zoomAnimController =
        AnimationController(
          vsync: this,
          duration: const Duration(milliseconds: 220),
        )..addListener(() {
          final anim = _zoomAnimation;
          if (anim != null) _zoomController.value = anim.value;
        });
    _scrollController.addListener(_handleScroll);
    _preloadAround(_currentPage);
  }

  @override
  void didUpdateWidget(covariant MangaReaderView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!listEquals(oldWidget.images, widget.images)) {
      _failedUrls.clear();
      _currentPage = 0;
      _scrubValue = null;
      _zoomController.value = Matrix4.identity();
      if (_pageController.hasClients) _pageController.jumpToPage(0);
      if (_scrollController.hasClients) _scrollController.jumpTo(0);
      _preloadAround(0);
    }
  }

  @override
  void dispose() {
    _zoomAnimController.dispose();
    _zoomController.dispose();
    _scrollController.removeListener(_handleScroll);
    _scrollController.dispose();
    _pageController.dispose();
    super.dispose();
  }

  bool get _useCustomBytes =>
      widget.imageFetcher != null ||
      (LegadoNativeEngine.isAvailable && widget.source != null);

  Future<Uint8List?> _fetchBytes(String url) {
    final cached = _byteCache.remove(url);
    if (cached != null) {
      _byteCache[url] = cached; // LRU bump
      return Future.value(cached);
    }
    final existing = _inFlight[url];
    if (existing != null) return existing;

    final future = () async {
      try {
        final bytes = widget.imageFetcher != null
            ? await widget.imageFetcher!(url)
            : await LegadoNativeEngine.fetchImageBytes(
                widget.source!,
                url,
                refererUrl: widget.chapterUrl,
              );
        if (bytes != null && bytes.isNotEmpty) {
          _failedUrls.remove(url);
          _byteCache[url] = bytes;
          while (_byteCache.length > _maxCacheEntries) {
            _byteCache.remove(_byteCache.keys.first);
          }
        } else {
          _failedUrls.add(url);
        }
        return bytes;
      } catch (_) {
        _failedUrls.add(url);
        return null;
      } finally {
        _inFlight.remove(url);
      }
    }();
    _inFlight[url] = future;
    return future;
  }

  void _preloadAround(int center) {
    if (!_useCustomBytes) return;
    final total = widget.images.length;
    for (var i = center; i < (center + 4).clamp(0, total); i++) {
      final url = widget.images[i];
      if (!_byteCache.containsKey(url) && !_failedUrls.contains(url)) {
        unawaited(_fetchBytes(url));
      }
    }
  }

  void _setPage(int index, {bool report = true}) {
    if (widget.images.isEmpty) return;
    final clamped = index.clamp(0, widget.images.length - 1);
    if (clamped == _currentPage) return;
    setState(() => _currentPage = clamped);
    _preloadAround(clamped);
    if (report) widget.onPageChanged?.call(clamped);
  }

  void _handleScroll() {
    if (!_scrollController.hasClients || widget.images.isEmpty) return;
    if (_showBar && _scrollController.position.pixels > 80) {
      setState(() => _showBar = false);
    }
    final maxScroll = _scrollController.position.maxScrollExtent;
    if (maxScroll <= 0) return;
    final ratio = (_scrollController.position.pixels / maxScroll).clamp(
      0.0,
      1.0,
    );
    final est = (ratio * (widget.images.length - 1)).round();
    if (est != _currentPage) {
      _currentPage = est;
      _preloadAround(est);
      widget.onPageChanged?.call(est);
      if (mounted) setState(() {});
    }
  }

  void _jumpToPage(int index) {
    final clamped = index.clamp(0, widget.images.length - 1);
    _setPage(clamped);
    if (_mode == MangaReadMode.webtoon) {
      if (_scrollController.hasClients && widget.images.length > 1) {
        final maxScroll = _scrollController.position.maxScrollExtent;
        final target = maxScroll * (clamped / (widget.images.length - 1));
        _scrollController.jumpTo(target);
      }
    } else if (_pageController.hasClients) {
      _pageController.jumpToPage(clamped);
    }
  }

  void _handleDoubleTap(TapDownDetails details) {
    final currentScale = _zoomController.value.getMaxScaleOnAxis();
    final Matrix4 end;
    if (currentScale > 1.2) {
      end = Matrix4.identity();
    } else {
      final pos = details.localPosition;
      const scale = 2.4;
      end = Matrix4.identity()
        ..translateByDouble(-pos.dx * (scale - 1), -pos.dy * (scale - 1), 0, 1)
        ..scaleByDouble(scale, scale, 1, 1);
    }
    _zoomAnimation = Matrix4Tween(begin: _zoomController.value, end: end)
        .animate(
          CurvedAnimation(
            parent: _zoomAnimController,
            curve: Curves.easeOutCubic,
          ),
        );
    _zoomAnimController.forward(from: 0);
  }

  void _handleTapUp(TapUpDetails details, double width) {
    if (_mode == MangaReadMode.webtoon) {
      setState(() => _showBar = !_showBar);
      return;
    }
    final dx = details.localPosition.dx;
    if (dx < width * 0.30) {
      // Left zone
      if (_mode == MangaReadMode.rtl) {
        if (_currentPage + 1 < widget.images.length) {
          _pageController.nextPage(
            duration: const Duration(milliseconds: 220),
            curve: Curves.easeOutCubic,
          );
        } else {
          widget.onNextChapter?.call();
        }
      } else {
        if (_currentPage > 0) {
          _pageController.previousPage(
            duration: const Duration(milliseconds: 220),
            curve: Curves.easeOutCubic,
          );
        } else {
          widget.onPrevChapter?.call();
        }
      }
    } else if (dx > width * 0.70) {
      // Right zone
      if (_mode == MangaReadMode.rtl) {
        if (_currentPage > 0) {
          _pageController.previousPage(
            duration: const Duration(milliseconds: 220),
            curve: Curves.easeOutCubic,
          );
        } else {
          widget.onPrevChapter?.call();
        }
      } else {
        if (_currentPage + 1 < widget.images.length) {
          _pageController.nextPage(
            duration: const Duration(milliseconds: 220),
            curve: Curves.easeOutCubic,
          );
        } else {
          widget.onNextChapter?.call();
        }
      }
    } else {
      setState(() => _showBar = !_showBar);
    }
  }

  Widget _buildErrorBox(String url, int index) => Container(
    height: 220,
    color: const Color(0xFF1A1A1D),
    alignment: Alignment.center,
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        const Icon(
          Icons.broken_image_outlined,
          color: Colors.white54,
          size: 32,
        ),
        const SizedBox(height: 6),
        Text(
          '第 ${index + 1} 页加载失败，点击重试',
          style: const TextStyle(color: Colors.white60, fontSize: 12),
        ),
        TextButton(
          onPressed: () {
            _failedUrls.remove(url);
            _byteCache.remove(url);
            imageCache.evict(NetworkImage(url));
            setState(() {});
          },
          child: const Text('重试'),
        ),
      ],
    ),
  );

  Widget _buildLoadingBox(int index, {double? progress}) => Container(
    height: 280,
    color: Colors.black,
    alignment: Alignment.center,
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        CircularProgressIndicator(value: progress),
        const SizedBox(height: 8),
        Text(
          '第 ${index + 1} 页加载中…',
          style: const TextStyle(color: Colors.white70, fontSize: 12),
        ),
      ],
    ),
  );

  Widget _buildImageContent(String url, int index) {
    Widget img;
    if (_useCustomBytes) {
      final cached = _byteCache[url];
      if (cached != null) {
        img = Image.memory(
          cached,
          fit: _mode == MangaReadMode.webtoon
              ? BoxFit.fitWidth
              : BoxFit.contain,
          width: double.infinity,
          gaplessPlayback: true,
        );
      } else {
        img = FutureBuilder<Uint8List?>(
          future: _fetchBytes(url),
          builder: (context, snapshot) {
            if (snapshot.connectionState != ConnectionState.done) {
              return _buildLoadingBox(index);
            }
            final bytes = snapshot.data;
            if (bytes == null || bytes.isEmpty) {
              return _buildErrorBox(url, index);
            }
            return Image.memory(
              bytes,
              fit: _mode == MangaReadMode.webtoon
                  ? BoxFit.fitWidth
                  : BoxFit.contain,
              width: double.infinity,
              gaplessPlayback: true,
            );
          },
        );
      }
    } else {
      img = Image.network(
        url,
        headers: widget.headers.isEmpty ? null : widget.headers,
        fit: _mode == MangaReadMode.webtoon ? BoxFit.fitWidth : BoxFit.contain,
        width: double.infinity,
        loadingBuilder: (context, child, progress) {
          if (progress == null) return child;
          final expected = progress.expectedTotalBytes;
          return _buildLoadingBox(
            index,
            progress: expected != null
                ? progress.cumulativeBytesLoaded / expected
                : null,
          );
        },
        errorBuilder: (context, _, _) => _buildErrorBox(url, index),
      );
    }

    if (_dimFilter) {
      img = ColorFiltered(
        colorFilter: const ColorFilter.matrix(<double>[
          0.74,
          0,
          0,
          0,
          0,
          0,
          0.72,
          0,
          0,
          0,
          0,
          0,
          0.66,
          0,
          0,
          0,
          0,
          0,
          1,
          0,
        ]),
        child: img,
      );
    }
    return Padding(
      padding: EdgeInsets.only(
        bottom: _mode == MangaReadMode.webtoon && !_gapless ? 8 : 0,
      ),
      child: img,
    );
  }

  Widget _buildChapterEndFooter() {
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 36, horizontal: 24),
      color: const Color(0xFF0E0E10),
      child: Column(
        children: [
          Text(
            '本章已结束 · 共 ${widget.images.length} 页',
            style: const TextStyle(color: Colors.white60, fontSize: 13),
          ),
          const SizedBox(height: 16),
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              if (widget.onShowChapters != null) ...[
                OutlinedButton.icon(
                  onPressed: widget.onShowChapters,
                  icon: const Icon(
                    Icons.format_list_bulleted_rounded,
                    size: 18,
                  ),
                  label: const Text('返回目录'),
                ),
                const SizedBox(width: 12),
              ],
              if (widget.onNextChapter != null)
                FilledButton.icon(
                  onPressed: widget.onNextChapter,
                  icon: const Icon(Icons.skip_next_rounded, size: 18),
                  label: const Text('下一话'),
                ),
            ],
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final total = widget.images.length;
    final displayPage = total == 0
        ? 0
        : (_scrubValue?.round() ?? _currentPage + 1);
    final width = MediaQuery.sizeOf(context).width;

    return Container(
      color: Colors.black,
      child: Stack(
        children: [
          if (total == 0)
            const Center(
              child: Text(
                '本章未解析到漫画图片',
                style: TextStyle(color: Colors.white70),
              ),
            )
          else
            GestureDetector(
              onDoubleTapDown: _handleDoubleTap,
              onDoubleTap: () {},
              onTapUp: (d) => _handleTapUp(d, width),
              child: InteractiveViewer(
                transformationController: _zoomController,
                minScale: 1.0,
                maxScale: 3.5,
                child: _mode == MangaReadMode.webtoon
                    ? ListView.builder(
                        controller: _scrollController,
                        padding: EdgeInsets.zero,
                        itemCount: total + 1,
                        itemBuilder: (_, i) {
                          if (i == total) return _buildChapterEndFooter();
                          return _buildImageContent(widget.images[i], i);
                        },
                      )
                    : PageView.builder(
                        controller: _pageController,
                        reverse: _mode == MangaReadMode.rtl,
                        itemCount: total,
                        onPageChanged: _setPage,
                        itemBuilder: (_, i) => Center(
                          child: _buildImageContent(widget.images[i], i),
                        ),
                      ),
              ),
            ),

          // 隐藏控制栏时右下角悬浮极简页码胶囊
          if (!_showBar && total > 0)
            Positioned(
              right: 12,
              bottom: MediaQuery.paddingOf(context).bottom + 12,
              child: IgnorePointer(
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: 0.62),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    '${_currentPage + 1} / $total',
                    style: const TextStyle(
                      color: Colors.white70,
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
            ),

          if (_showBar) ...[
            Positioned(
              left: 0,
              right: 0,
              top: 0,
              child: Container(
                color: Colors.black.withValues(alpha: 0.78),
                padding: EdgeInsets.only(
                  top: MediaQuery.paddingOf(context).top + 4,
                  bottom: 8,
                  left: 8,
                  right: 8,
                ),
                child: Row(
                  children: [
                    if (widget.onExitMangaMode != null)
                      IconButton(
                        onPressed: widget.onExitMangaMode,
                        icon: const Icon(
                          Icons.arrow_back_rounded,
                          color: Colors.white,
                        ),
                      ),
                    Expanded(
                      child: Text(
                        widget.chapterTitle.isEmpty
                            ? '漫画模式'
                            : widget.chapterTitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 15,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    Text(
                      total == 0 ? '0/0' : '$displayPage/$total',
                      style: const TextStyle(
                        color: Colors.white70,
                        fontSize: 12,
                      ),
                    ),
                    if (widget.onSwitchSource != null)
                      IconButton(
                        tooltip: '换源',
                        onPressed: widget.onSwitchSource,
                        icon: const Icon(
                          Icons.swap_horiz_rounded,
                          color: Colors.white,
                        ),
                      ),
                  ],
                ),
              ),
            ),
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              child: Container(
                color: Colors.black.withValues(alpha: 0.84),
                padding: EdgeInsets.fromLTRB(
                  10,
                  6,
                  10,
                  MediaQuery.paddingOf(context).bottom + 6,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (total > 1)
                      SliderTheme(
                        data: SliderTheme.of(context).copyWith(
                          trackHeight: 3,
                          thumbShape: const RoundSliderThumbShape(
                            enabledThumbRadius: 6,
                          ),
                        ),
                        child: Slider(
                          min: 1,
                          max: total.toDouble(),
                          value: displayPage.clamp(1, total).toDouble(),
                          onChanged: (v) => setState(() => _scrubValue = v),
                          onChangeEnd: (v) {
                            setState(() => _scrubValue = null);
                            _jumpToPage(v.round() - 1);
                          },
                        ),
                      ),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceAround,
                      children: [
                        IconButton(
                          tooltip: '上一话',
                          onPressed: widget.onPrevChapter,
                          icon: const Icon(
                            Icons.skip_previous_rounded,
                            color: Colors.white,
                          ),
                        ),
                        TextButton.icon(
                          onPressed: () {
                            setState(() {
                              _mode = _mode.next;
                              _zoomController.value = Matrix4.identity();
                            });
                          },
                          icon: Icon(_mode.icon, color: Colors.white, size: 17),
                          label: Text(
                            _mode.label,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 12,
                            ),
                          ),
                        ),
                        TextButton.icon(
                          onPressed: () => setState(() => _gapless = !_gapless),
                          icon: Icon(
                            _gapless
                                ? Icons.unfold_less_rounded
                                : Icons.unfold_more_rounded,
                            color: Colors.white,
                            size: 17,
                          ),
                          label: Text(
                            _gapless ? '无缝' : '留白',
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 12,
                            ),
                          ),
                        ),
                        IconButton(
                          tooltip: '夜间柔光',
                          onPressed: () =>
                              setState(() => _dimFilter = !_dimFilter),
                          icon: Icon(
                            _dimFilter
                                ? Icons.brightness_low_rounded
                                : Icons.brightness_medium_rounded,
                            color: _dimFilter
                                ? Theme.of(context).colorScheme.primary
                                : Colors.white,
                          ),
                        ),
                        if (widget.onShowChapters != null)
                          IconButton(
                            tooltip: '目录',
                            onPressed: widget.onShowChapters,
                            icon: const Icon(
                              Icons.format_list_bulleted_rounded,
                              color: Colors.white,
                            ),
                          ),
                        IconButton(
                          tooltip: '下一话',
                          onPressed: widget.onNextChapter,
                          icon: const Icon(
                            Icons.skip_next_rounded,
                            color: Colors.white,
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
