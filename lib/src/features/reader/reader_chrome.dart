import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../../data/models.dart';
import '../../data/offline_downloader.dart';
import '../../data/prefs.dart';

/// 阅读器顶栏 / 底栏协调色板：完全跟随当前阅读纸色 [ReaderBg]。
///
/// 消除旧版「浅色顶栏 + 漆黑底栏」的视觉割裂：
/// - 日间纸色（纸白 / 米黄 / 护眼绿 / 浅灰）：暖白或浅纸色半透明磨砂 + 细描边；
/// - 夜间纸色（夜间 / 纯黑）：深炭墨半透明磨砂 + 柔白发丝描边。
@immutable
class ReaderChromePalette {
  const ReaderChromePalette({
    required this.isDark,
    required this.surface,
    required this.frostedSurface,
    required this.foreground,
    required this.secondary,
    required this.disabled,
    required this.border,
    required this.shadow,
    required this.accent,
    required this.sliderInactive,
    required this.pillFill,
  });

  final bool isDark;
  final Color surface;
  final Color frostedSurface;
  final Color foreground;
  final Color secondary;
  final Color disabled;
  final Color border;
  final Color shadow;
  final Color accent;
  final Color sliderInactive;
  final Color pillFill;

  factory ReaderChromePalette.from(ReaderBg bg, ColorScheme scheme) {
    final isDark =
        ThemeData.estimateBrightnessForColor(bg.color) == Brightness.dark;
    if (isDark) {
      final base = Color.lerp(bg.color, const Color(0xFF1F212B), 0.68)!;
      return ReaderChromePalette(
        isDark: true,
        surface: base.withValues(alpha: 0.96),
        frostedSurface: base.withValues(alpha: 0.80),
        foreground: const Color(0xFFECEEF4),
        secondary: const Color(0xFFA6ACBA),
        disabled: const Color(0x52A6ACBA),
        border: Colors.white.withValues(alpha: 0.11),
        shadow: Colors.black.withValues(alpha: 0.42),
        accent: scheme.primary,
        sliderInactive: Colors.white.withValues(alpha: 0.16),
        pillFill: Colors.white.withValues(alpha: 0.08),
      );
    }

    final base = Color.lerp(bg.color, const Color(0xFFFFFCF7), 0.42)!;
    final ink = bg.textColor;
    return ReaderChromePalette(
      isDark: false,
      surface: base.withValues(alpha: 0.96),
      frostedSurface: base.withValues(alpha: 0.82),
      foreground: ink,
      secondary: ink.withValues(alpha: 0.62),
      disabled: ink.withValues(alpha: 0.30),
      border: ink.withValues(alpha: 0.11),
      shadow: Colors.black.withValues(alpha: 0.09),
      accent: scheme.primary,
      sliderInactive: ink.withValues(alpha: 0.16),
      pillFill: ink.withValues(alpha: 0.06),
    );
  }
}

/// 顶栏 / 底栏统一底板（协调色 + 细描边 + 可选实时磨砂）。
class ReaderChromeSurface extends StatelessWidget {
  const ReaderChromeSurface({
    super.key,
    required this.palette,
    required this.frosted,
    required this.radius,
    required this.border,
    required this.shadowOffset,
    required this.child,
  });

  final ReaderChromePalette palette;
  final bool frosted;
  final BorderRadius radius;
  final BoxBorder border;
  final Offset shadowOffset;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final decoration = BoxDecoration(
      color: frosted ? palette.frostedSurface : palette.surface,
      borderRadius: radius,
      border: border,
      boxShadow: [
        BoxShadow(color: palette.shadow, blurRadius: 16, offset: shadowOffset),
      ],
    );
    final box = DecoratedBox(decoration: decoration, child: child);
    if (!frosted) return box;
    return ClipRRect(
      borderRadius: radius,
      child: BackdropFilter(
        filter: ui.ImageFilter.blur(sigmaX: 20, sigmaY: 20),
        child: box,
      ),
    );
  }
}

/// 阅读器顶栏。
class ReaderTopBar extends StatelessWidget {
  const ReaderTopBar({
    super.key,
    required this.visible,
    required this.bg,
    required this.frosted,
    required this.book,
    required this.chapterIndex,
    required this.offlineProgress,
    required this.currentChapterUrl,
    required this.annotationCount,
    required this.onBack,
    required this.onShowXray,
    required this.onShowAnnotations,
    required this.onShowChapters,
    this.sourceName,
    this.onSearchBook,
    this.onOpenEpubOriginal,
    this.onDownloadWholeBook,
    this.onShowSourceSwitch,
    this.onOpenChapterSource,
    this.onAskBook,
    this.onShowMore,
  });

  final bool visible;
  final ReaderBg bg;
  final bool frosted;
  final Book? book;
  final int chapterIndex;
  final OfflineDownloadProgress? offlineProgress;
  final String? currentChapterUrl;
  final int annotationCount;
  final String? sourceName;
  final VoidCallback onBack;
  final VoidCallback onShowXray;
  final VoidCallback onShowAnnotations;
  final VoidCallback onShowChapters;
  final VoidCallback? onSearchBook;
  final VoidCallback? onOpenEpubOriginal;
  final VoidCallback? onDownloadWholeBook;
  final VoidCallback? onShowSourceSwitch;
  final VoidCallback? onOpenChapterSource;
  final VoidCallback? onAskBook;
  final VoidCallback? onShowMore;

  static const _actionConstraints = BoxConstraints(minWidth: 40, minHeight: 40);
  static const _actionPadding = EdgeInsets.all(8);

  @override
  Widget build(BuildContext context) {
    final palette = ReaderChromePalette.from(bg, Theme.of(context).colorScheme);
    final b = book;
    final isOnline = b?.format == BookFormat.online;
    final trimmedSource = sourceName?.trim() ?? '';
    final chapterTitle =
        (b != null && chapterIndex >= 0 && chapterIndex < b.chapters.length)
        ? b.chapters[chapterIndex].title.trim()
        : '';
    final chapterSubtitle = chapterTitle.isNotEmpty
        ? chapterTitle
        : (b != null ? '第 ${chapterIndex + 1}/${b.chapterCount} 章' : '');
    return AnimatedPositioned(
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOutCubic,
      left: 0,
      right: 0,
      top: visible ? 0 : -180,
      child: IgnorePointer(
        ignoring: !visible,
        child: ReaderChromeSurface(
          palette: palette,
          frosted: frosted,
          radius: const BorderRadius.vertical(bottom: Radius.circular(18)),
          border: Border(
            bottom: BorderSide(color: palette.border, width: 0.75),
          ),
          shadowOffset: const Offset(0, 4),
          child: SafeArea(
            bottom: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(8, 2, 8, 10),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      IconButton(
                        onPressed: onBack,
                        constraints: _actionConstraints,
                        padding: _actionPadding,
                        icon: Icon(
                          Icons.arrow_back_rounded,
                          color: palette.foreground,
                        ),
                        tooltip: '返回',
                      ),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              b?.title ?? '',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: palette.foreground,
                                fontWeight: FontWeight.w800,
                                fontSize: 15,
                                letterSpacing: 0.1,
                              ),
                            ),
                            if (b != null &&
                                (!isOnline || trimmedSource.isEmpty)) ...[
                              const SizedBox(height: 1),
                              if (offlineProgress != null)
                                _buildOfflineProgressRow(palette)
                              else
                                Text(
                                  '第 ${chapterIndex + 1}/${b.chapterCount} 章',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    color: palette.secondary,
                                    fontSize: 11,
                                  ),
                                ),
                            ],
                          ],
                        ),
                      ),
                      if (isOnline && onDownloadWholeBook != null)
                        IconButton(
                          onPressed: onDownloadWholeBook,
                          constraints: _actionConstraints,
                          padding: _actionPadding,
                          icon: Icon(
                            offlineProgress != null
                                ? Icons.cloud_sync_rounded
                                : Icons.cloud_download_outlined,
                            color: palette.foreground,
                          ),
                          tooltip: '离线缓存',
                        ),
                      if (isOnline && onShowSourceSwitch != null)
                        IconButton(
                          onPressed: onShowSourceSwitch,
                          constraints: _actionConstraints,
                          padding: _actionPadding,
                          icon: Icon(
                            Icons.swap_horiz_rounded,
                            color: palette.foreground,
                          ),
                          tooltip: '换源',
                        ),
                      if (!isOnline && onSearchBook != null)
                        IconButton(
                          onPressed: onSearchBook,
                          constraints: _actionConstraints,
                          padding: _actionPadding,
                          icon: Icon(
                            Icons.search_rounded,
                            color: palette.foreground,
                          ),
                          tooltip: '书内搜索',
                        ),
                      if (b?.format == BookFormat.epub &&
                          onOpenEpubOriginal != null)
                        IconButton(
                          tooltip: '原书排版（插图与注释）',
                          constraints: _actionConstraints,
                          padding: _actionPadding,
                          icon: Icon(
                            Icons.auto_stories_outlined,
                            color: palette.foreground,
                          ),
                          onPressed: onOpenEpubOriginal,
                        ),
                      if (onAskBook != null)
                        IconButton(
                          onPressed: onAskBook,
                          constraints: _actionConstraints,
                          padding: _actionPadding,
                          icon: Icon(
                            Icons.auto_awesome_outlined,
                            color: palette.foreground,
                          ),
                          tooltip: 'AI 问书',
                        ),
                      if (onShowMore != null)
                        IconButton(
                          onPressed: onShowMore,
                          constraints: _actionConstraints,
                          padding: _actionPadding,
                          icon: Icon(
                            Icons.more_vert_rounded,
                            color: palette.foreground,
                          ),
                          tooltip: '更多阅读操作',
                        ),
                    ],
                  ),
                  if (b != null && isOnline && trimmedSource.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(12, 2, 10, 0),
                      child: Row(
                        children: [
                          Expanded(
                            child: offlineProgress != null
                                ? _buildOfflineProgressRow(palette)
                                : Text(
                                    chapterSubtitle,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      color: palette.secondary,
                                      fontSize: 11.5,
                                    ),
                                  ),
                          ),
                          const SizedBox(width: 10),
                          ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 175),
                            child: Tooltip(
                              message: '在浏览器打开本章原网页',
                              child: InkWell(
                                borderRadius: BorderRadius.circular(999),
                                onTap: onOpenChapterSource,
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                    vertical: 2,
                                  ),
                                  decoration: BoxDecoration(
                                    color: palette.accent.withValues(
                                      alpha: 0.12,
                                    ),
                                    borderRadius: BorderRadius.circular(999),
                                    border: Border.all(
                                      color: palette.accent.withValues(
                                        alpha: 0.25,
                                      ),
                                      width: 0.6,
                                    ),
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Flexible(
                                        child: Text(
                                          trimmedSource,
                                          key: const ValueKey(
                                            'reader-top-source-name',
                                          ),
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            color: palette.foreground
                                                .withValues(alpha: 0.88),
                                            fontSize: 11,
                                            fontWeight: FontWeight.w600,
                                          ),
                                        ),
                                      ),
                                      if (onOpenChapterSource != null) ...[
                                        const SizedBox(width: 3),
                                        Icon(
                                          Icons.open_in_new_rounded,
                                          size: 11,
                                          color: palette.foreground.withValues(
                                            alpha: 0.72,
                                          ),
                                        ),
                                      ],
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildOfflineProgressRow(ReaderChromePalette palette) {
    return Row(
      children: [
        SizedBox(
          width: 46,
          height: 5,
          child: ClipRRect(
            borderRadius: BorderRadius.circular(3),
            child: LinearProgressIndicator(
              value: offlineProgress!.fraction,
              minHeight: 5,
              color: palette.accent,
              backgroundColor: palette.sliderInactive,
            ),
          ),
        ),
        const SizedBox(width: 6),
        Flexible(
          child: Text(
            '缓存 ${offlineProgress!.done}/${offlineProgress!.total}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(color: palette.secondary, fontSize: 11),
          ),
        ),
      ],
    );
  }
}

/// 阅读器底栏（与顶栏同源协调色 + 无重叠进度条 + 均分功能按钮）。
class ReaderBottomBar extends StatelessWidget {
  const ReaderBottomBar({
    super.key,
    required this.visible,
    required this.bg,
    required this.frosted,
    required this.book,
    required this.chapterIndex,
    required this.progress,
    required this.ttsActive,
    required this.onPrevChapter,
    required this.onNextChapter,
    required this.onShowChapters,
    required this.onShowBookmarks,
    required this.onStartTts,
    required this.onShowSettings,
    required this.onJumpProgress,
    this.onShowSourceSwitch,
    this.onToggleNightMode,
    this.onToggleAutoRead,
    this.autoReadActive = false,
    this.chapterPageIndex,
    this.chapterPageCount,
    this.chapterProgressMode = true,
  });

  final bool visible;
  final ReaderBg bg;
  final bool frosted;
  final Book? book;
  final int chapterIndex;
  final double progress;
  final int? chapterPageIndex;
  final int? chapterPageCount;
  final bool chapterProgressMode;
  final bool ttsActive;
  final VoidCallback onPrevChapter;
  final VoidCallback onNextChapter;
  final VoidCallback onShowChapters;
  final VoidCallback onShowBookmarks;
  final VoidCallback onStartTts;
  final VoidCallback onShowSettings;
  final ValueChanged<double> onJumpProgress;
  final VoidCallback? onShowSourceSwitch;
  final VoidCallback? onToggleNightMode;
  final VoidCallback? onToggleAutoRead;
  final bool autoReadActive;

  @override
  Widget build(BuildContext context) {
    final palette = ReaderChromePalette.from(bg, Theme.of(context).colorScheme);
    final b = book;
    final hasPrev = chapterIndex > 0;
    final hasNext = b != null && chapterIndex < b.chapterCount - 1;

    return AnimatedPositioned(
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOutCubic,
      left: 0,
      right: 0,
      bottom: visible ? 0 : -240,
      child: IgnorePointer(
        ignoring: !visible,
        child: ReaderChromeSurface(
          palette: palette,
          frosted: frosted,
          radius: const BorderRadius.vertical(top: Radius.circular(22)),
          border: Border(top: BorderSide(color: palette.border, width: 0.75)),
          shadowOffset: const Offset(0, -4),
          child: SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(14, 10, 14, 8),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _ReaderProgressSlider(
                    progress: progress,
                    palette: palette,
                    book: b,
                    chapterPageIndex: chapterPageIndex,
                    chapterPageCount: chapterPageCount,
                    chapterProgressMode: chapterProgressMode,
                    onJump: onJumpProgress,
                  ),
                  const SizedBox(height: 4),
                  Row(
                    children: [
                      Expanded(
                        child: _ChromeActionButton(
                          icon: Icons.skip_previous_rounded,
                          label: '上一章',
                          enabled: hasPrev,
                          palette: palette,
                          onTap: onPrevChapter,
                        ),
                      ),
                      Expanded(
                        child: _ChromeActionButton(
                          icon: Icons.format_list_bulleted_rounded,
                          label: '目录',
                          palette: palette,
                          onTap: onShowChapters,
                        ),
                      ),
                      if (onToggleNightMode != null)
                        Expanded(
                          child: _ChromeActionButton(
                            icon: palette.isDark
                                ? Icons.light_mode_outlined
                                : Icons.dark_mode_outlined,
                            label: palette.isDark ? '日间' : '夜间',
                            palette: palette,
                            onTap: onToggleNightMode!,
                          ),
                        )
                      else
                        Expanded(
                          child: _ChromeActionButton(
                            icon: Icons.bookmark_border_rounded,
                            label: '书签',
                            palette: palette,
                            onTap: onShowBookmarks,
                          ),
                        ),
                      Expanded(
                        child: _ChromeActionButton(
                          icon: ttsActive
                              ? Icons.record_voice_over_rounded
                              : Icons.record_voice_over_outlined,
                          label: '朗读',
                          highlighted: ttsActive,
                          palette: palette,
                          onTap: onStartTts,
                        ),
                      ),
                      if (onToggleAutoRead != null)
                        Expanded(
                          child: _ChromeActionButton(
                            icon: autoReadActive
                                ? Icons.pause_circle_outline_rounded
                                : Icons.play_circle_outline_rounded,
                            label: '自动',
                            highlighted: autoReadActive,
                            palette: palette,
                            onTap: onToggleAutoRead!,
                          ),
                        ),
                      if (b?.format == BookFormat.online &&
                          onShowSourceSwitch != null)
                        Expanded(
                          child: _ChromeActionButton(
                            icon: Icons.swap_horiz_rounded,
                            label: '换源',
                            palette: palette,
                            onTap: onShowSourceSwitch!,
                          ),
                        ),
                      Expanded(
                        child: _ChromeActionButton(
                          icon: Icons.tune_rounded,
                          label: '设置',
                          palette: palette,
                          onTap: onShowSettings,
                        ),
                      ),
                      Expanded(
                        child: _ChromeActionButton(
                          icon: Icons.skip_next_rounded,
                          label: '下一章',
                          enabled: hasNext,
                          palette: palette,
                          onTap: onNextChapter,
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _ChromeActionButton extends StatelessWidget {
  const _ChromeActionButton({
    required this.icon,
    required this.label,
    required this.palette,
    required this.onTap,
    this.enabled = true,
    this.highlighted = false,
  });

  final IconData icon;
  final String label;
  final ReaderChromePalette palette;
  final VoidCallback onTap;
  final bool enabled;
  final bool highlighted;

  @override
  Widget build(BuildContext context) {
    final color = !enabled
        ? palette.disabled
        : highlighted
        ? palette.accent
        : palette.foreground;
    return InkWell(
      onTap: enabled ? onTap : null,
      borderRadius: BorderRadius.circular(12),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 6),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, color: color, size: 21),
            const SizedBox(height: 3),
            Text(
              label,
              maxLines: 1,
              softWrap: false,
              overflow: TextOverflow.fade,
              style: TextStyle(
                color: color,
                fontSize: 10.5,
                fontWeight: highlighted ? FontWeight.w700 : FontWeight.w500,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ReaderProgressSlider extends StatefulWidget {
  const _ReaderProgressSlider({
    required this.progress,
    required this.palette,
    required this.onJump,
    this.book,
    this.chapterPageIndex,
    this.chapterPageCount,
    this.chapterProgressMode = true,
  });

  final double progress;
  final ReaderChromePalette palette;
  final ValueChanged<double> onJump;
  final Book? book;
  final int? chapterPageIndex;
  final int? chapterPageCount;
  final bool chapterProgressMode;

  @override
  State<_ReaderProgressSlider> createState() => _ReaderProgressSliderState();
}

class _ReaderProgressSliderState extends State<_ReaderProgressSlider> {
  double? _dragging;

  int? _displayPage(double value) {
    final total = widget.chapterPageCount;
    if (total == null || total <= 0) return null;
    if (total == 1) return 1;
    if (_dragging == null && widget.chapterPageIndex != null) {
      return (widget.chapterPageIndex! + 1).clamp(1, total);
    }
    return ((value * (total - 1)).round() + 1).clamp(1, total);
  }

  String _previewLabel(double value) {
    final pct = (value * 100).round();
    if (widget.chapterProgressMode) {
      final total = widget.chapterPageCount;
      final page = _displayPage(value);
      if (page != null && total != null && total > 0) {
        return '本章 · 第 $page/$total 页 · $pct%';
      }
      return '本章进度 · $pct%';
    }
    final b = widget.book;
    if (b == null || b.chapterCount == 0) {
      return '$pct%';
    }
    final idx = (value * b.chapterCount).floor().clamp(0, b.chapterCount - 1);
    final title = idx < b.chapters.length ? b.chapters[idx].title : '';
    if (title.isEmpty) return '第 ${idx + 1}/${b.chapterCount} 章 · $pct%';
    return '第 ${idx + 1}/${b.chapterCount} 章 · $title · $pct%';
  }

  String _pillLabel(double value) {
    if (widget.chapterProgressMode) {
      final total = widget.chapterPageCount;
      final page = _displayPage(value);
      if (page != null && total != null && total > 0) {
        return '$page/$total';
      }
    }
    return '${(value * 100).round()}%';
  }

  @override
  Widget build(BuildContext context) {
    final value = (_dragging ?? widget.progress).clamp(0.0, 1.0);
    final palette = widget.palette;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (_dragging != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
              decoration: BoxDecoration(
                color: palette.pillFill,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: palette.border, width: 0.75),
              ),
              child: Text(
                _previewLabel(value),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: palette.foreground,
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ),
        Row(
          children: [
            Expanded(
              child: SliderTheme(
                data: SliderTheme.of(context).copyWith(
                  trackHeight: 3,
                  activeTrackColor: palette.accent,
                  inactiveTrackColor: palette.sliderInactive,
                  thumbColor: palette.accent,
                  overlayColor: palette.accent.withValues(alpha: 0.16),
                  thumbShape: const RoundSliderThumbShape(
                    enabledThumbRadius: 7,
                  ),
                  overlayShape: const RoundSliderOverlayShape(
                    overlayRadius: 15,
                  ),
                ),
                child: Slider(
                  value: value,
                  onChanged: (v) => setState(() => _dragging = v),
                  onChangeEnd: (v) {
                    setState(() => _dragging = null);
                    widget.onJump(v);
                  },
                ),
              ),
            ),
            const SizedBox(width: 8),
            Container(
              constraints: const BoxConstraints(minWidth: 48),
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              decoration: BoxDecoration(
                color: palette.pillFill,
                borderRadius: BorderRadius.circular(10),
              ),
              alignment: Alignment.center,
              child: Text(
                _pillLabel(value),
                maxLines: 1,
                softWrap: false,
                style: TextStyle(
                  color: palette.secondary,
                  fontSize: 11.5,
                  fontWeight: FontWeight.w700,
                  fontFeatures: const [ui.FontFeature.tabularFigures()],
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }
}
