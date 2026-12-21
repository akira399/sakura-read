import 'package:flutter/material.dart';

/// 漫画阅读器视图（支持条漫竖屏无缝滚动 + 日漫横屏翻页 + 双指缩放 + 失败重试）。
class MangaReaderView extends StatefulWidget {
  const MangaReaderView({
    super.key,
    required this.images,
    this.headers = const {},
    this.chapterTitle = '',
    this.onPrevChapter,
    this.onNextChapter,
    this.onExitMangaMode,
    this.onShowChapters,
  });

  final List<String> images;
  final Map<String, String> headers;
  final String chapterTitle;
  final VoidCallback? onPrevChapter;
  final VoidCallback? onNextChapter;
  final VoidCallback? onExitMangaMode;
  final VoidCallback? onShowChapters;

  static final RegExp _imgMarkerRe = RegExp(
    r'\[img:\s*([^\]]+)\]',
    caseSensitive: false,
  );
  static final RegExp _htmlImgRe = RegExp(
    r'''<img[^>]+(?:data-src|data-original|src)=["']([^"']+)["']''',
    caseSensitive: false,
  );

  /// 从章节文本/HTML 提取全部图片地址。
  static List<String> extractImageUrls(String raw) {
    final out = <String>[];
    for (final m in _imgMarkerRe.allMatches(raw)) {
      final url = m.group(1)?.trim() ?? '';
      if (url.startsWith('http://') || url.startsWith('https://')) {
        out.add(url);
      }
    }
    if (out.isEmpty) {
      for (final m in _htmlImgRe.allMatches(raw)) {
        final url = m.group(1)?.trim() ?? '';
        if (url.startsWith('http://') || url.startsWith('https://')) {
          out.add(url);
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
        .trim();
    return plain.length < imgs.length * 40;
  }

  @override
  State<MangaReaderView> createState() => _MangaReaderViewState();
}

class _MangaReaderViewState extends State<MangaReaderView> {
  bool _vertical = true;
  bool _gapless = true;
  bool _showBar = true;
  int _currentPage = 0;

  Widget _buildImage(String url, int index) {
    return GestureDetector(
      onTap: () => setState(() => _showBar = !_showBar),
      child: Padding(
        padding: EdgeInsets.only(bottom: _gapless ? 0 : 8),
        child: InteractiveViewer(
          minScale: 1.0,
          maxScale: 4.0,
          child: Image.network(
            url,
            headers: widget.headers.isEmpty ? null : widget.headers,
            fit: BoxFit.fitWidth,
            width: double.infinity,
            loadingBuilder: (context, child, progress) {
              if (progress == null) return child;
              final expected = progress.expectedTotalBytes;
              return Container(
                height: 280,
                color: Colors.black,
                alignment: Alignment.center,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    CircularProgressIndicator(
                      value: expected != null
                          ? progress.cumulativeBytesLoaded / expected
                          : null,
                    ),
                    const SizedBox(height: 8),
                    Text(
                      '第 ${index + 1} 页加载中…',
                      style: const TextStyle(color: Colors.white70),
                    ),
                  ],
                ),
              );
            },
            errorBuilder: (context, _, _) => Container(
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
                      imageCache.evict(NetworkImage(url));
                      setState(() {});
                    },
                    child: const Text('重试'),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final total = widget.images.length;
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
          else if (_vertical)
            ListView.builder(
              padding: EdgeInsets.zero,
              itemCount: total,
              itemBuilder: (_, i) => _buildImage(widget.images[i], i),
            )
          else
            PageView.builder(
              itemCount: total,
              onPageChanged: (i) => setState(() => _currentPage = i),
              itemBuilder: (_, i) =>
                  Center(child: _buildImage(widget.images[i], i)),
            ),
          if (_showBar) ...[
            Positioned(
              left: 0,
              right: 0,
              top: 0,
              child: Container(
                color: Colors.black.withValues(alpha: 0.72),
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
                      _vertical ? '共 $total 页' : '${_currentPage + 1}/$total',
                      style: const TextStyle(
                        color: Colors.white70,
                        fontSize: 12,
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
                color: Colors.black.withValues(alpha: 0.78),
                padding: EdgeInsets.fromLTRB(
                  8,
                  8,
                  8,
                  MediaQuery.paddingOf(context).bottom + 8,
                ),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceAround,
                  children: [
                    IconButton(
                      tooltip: '上一章',
                      onPressed: widget.onPrevChapter,
                      icon: const Icon(
                        Icons.skip_previous_rounded,
                        color: Colors.white,
                      ),
                    ),
                    TextButton.icon(
                      onPressed: () => setState(() => _vertical = !_vertical),
                      icon: Icon(
                        _vertical
                            ? Icons.view_stream_rounded
                            : Icons.view_carousel_rounded,
                        color: Colors.white,
                        size: 18,
                      ),
                      label: Text(
                        _vertical ? '条漫' : '翻页',
                        style: const TextStyle(color: Colors.white),
                      ),
                    ),
                    TextButton.icon(
                      onPressed: () => setState(() => _gapless = !_gapless),
                      icon: Icon(
                        _gapless
                            ? Icons.unfold_less_rounded
                            : Icons.unfold_more_rounded,
                        color: Colors.white,
                        size: 18,
                      ),
                      label: Text(
                        _gapless ? '无缝' : '留白',
                        style: const TextStyle(color: Colors.white),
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
                      tooltip: '下一章',
                      onPressed: widget.onNextChapter,
                      icon: const Icon(
                        Icons.skip_next_rounded,
                        color: Colors.white,
                      ),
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
