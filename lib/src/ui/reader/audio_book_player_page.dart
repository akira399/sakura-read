import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../../data/book_store.dart';
import '../../data/models.dart';
import '../../data/prefs.dart';
import '../../platform/audio_book_player.dart';
import '../../source/legado_native_engine.dart';
import '../../source/models.dart';
import '../../source/online_book_service.dart';
import '../../source/source_store.dart';
import '../source/source_switch_sheet.dart';
import '../widgets/book_cover.dart';

typedef AudioTrackLoader = Future<ResolvedAudioTrack?> Function(
  BookSource source,
  ChapterRef chapter,
  int index,
);

/// 全屏有声书播放器（沉浸封面氛围背景 + 后台通知控制 + 倍速 + 定时关闭 + 断点续听 + 换源）。
class AudioBookPlayerPage extends StatefulWidget {
  const AudioBookPlayerPage({
    super.key,
    required this.book,
    required this.store,
    required this.prefs,
    this.initialChapter = 0,
    this.initialPositionSeconds = 0,
    this.playerOverride,
    this.trackLoaderOverride,
    this.sourceStoreOverride,
  });

  final Book book;
  final BookStore store;
  final AppPrefs prefs;
  final int initialChapter;
  final int initialPositionSeconds;
  final AudioBookPlayer? playerOverride;
  final AudioTrackLoader? trackLoaderOverride;
  final SourceStore? sourceStoreOverride;

  @override
  State<AudioBookPlayerPage> createState() => _AudioBookPlayerPageState();
}

class _AudioBookPlayerPageState extends State<AudioBookPlayerPage> {
  late final AudioBookPlayer _player =
      widget.playerOverride ?? AudioBookPlayer.instance;
  final OnlineBookService _service = OnlineBookService();
  Timer? _persistTimer;
  late int _chapterIndex;
  bool _resolving = false;
  String? _loadError;
  double? _dragMs;
  bool _reverseToc = false;

  Book get _book => widget.store.byId(widget.book.id) ?? widget.book;
  SourceStore? get _sourceStore =>
      widget.sourceStoreOverride ?? SourceStore.shared;

  BookSource? get _source {
    final url = _book.sourceUrl;
    if (url == null || url.isEmpty) return null;
    return _sourceStore?.byUrl(url);
  }

  ChapterRef? get _chapter {
    final list = _book.chapters;
    if (list.isEmpty || _chapterIndex < 0 || _chapterIndex >= list.length) {
      return null;
    }
    return list[_chapterIndex];
  }

  @override
  void initState() {
    super.initState();
    final maxIdx = _book.chapters.isEmpty ? 0 : _book.chapters.length - 1;
    _chapterIndex = widget.initialChapter.clamp(0, maxIdx);
    _player.addListener(_onPlayerChanged);
    _player.onNextRequested = _nextChapter;
    _player.onPrevRequested = _prevChapter;
    _player.onTrackCompleted = _handleCompleted;

    // 定期保存断点进度（每 5 秒）
    _persistTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      if (_player.activeBookId == _book.id && _player.isPlaying) {
        _saveProgress();
      }
    });

    final alreadySame =
        _player.activeBookId == _book.id &&
        _player.activeChapterIndex == _chapterIndex &&
        (_player.isPlaying || _player.state == AudioPlayState.paused);
    if (!alreadySame) {
      unawaited(
        _loadAndPlay(
          _chapterIndex,
          startPositionMs: widget.initialPositionSeconds > 0
              ? widget.initialPositionSeconds * 1000
              : 0,
        ),
      );
    }
  }

  @override
  void dispose() {
    _persistTimer?.cancel();
    _saveProgress();
    _player.removeListener(_onPlayerChanged);
    if (_player.onNextRequested == _nextChapter) {
      _player.onNextRequested = null;
    }
    if (_player.onPrevRequested == _prevChapter) {
      _player.onPrevRequested = null;
    }
    if (_player.onTrackCompleted == _handleCompleted) {
      _player.onTrackCompleted = null;
    }
    if (!widget.prefs.ttsContinueOnExitReader &&
        _player.activeBookId == _book.id) {
      unawaited(_player.stop());
    }
    _service.dispose();
    super.dispose();
  }

  void _onPlayerChanged() {
    if (mounted) setState(() {});
  }

  void _saveProgress() {
    final posSec = (_player.positionMs / 1000).floor();
    widget.store.updateProgress(
      _book.id,
      chapter: _chapterIndex,
      offset: posSec > 0 ? posSec : 0,
    );
  }

  Future<void> _loadAndPlay(int index, {int startPositionMs = 0}) async {
    final chapters = _book.chapters;
    if (chapters.isEmpty || index < 0 || index >= chapters.length) return;
    final chapter = chapters[index];
    final source = _source;
    if (source == null) {
      setState(() {
        _chapterIndex = index;
        _resolving = false;
        _loadError = '找不到对应的有声书源，请先换源';
      });
      return;
    }

    setState(() {
      _chapterIndex = index;
      _resolving = true;
      _loadError = null;
      _dragMs = null;
    });

    try {
      final track = widget.trackLoaderOverride != null
          ? await widget.trackLoaderOverride!(source, chapter, index)
          : await _service.fetchAudioTrack(
              source,
              chapter.href ?? '',
              book: {
                'name': _book.title,
                'author': _book.author,
                'bookUrl': _book.path,
                'origin': source.bookSourceUrl,
                'originName': source.bookSourceName,
              },
              chapter: {
                'title': chapter.title,
                'url': chapter.href ?? '',
                'index': index,
              },
            );
      if (!mounted || index != _chapterIndex) return;
      if (track == null || track.url.trim().isEmpty) {
        setState(() {
          _resolving = false;
          _loadError = '未能解析出可播放音频地址（可尝试重试或换源）';
        });
        return;
      }
      setState(() => _resolving = false);
      await _player.playTrack(
        bookId: _book.id,
        chapterIndex: index,
        url: track.url,
        headers: track.headers,
        title: _book.title,
        subtitle: chapter.title,
        startPositionMs: startPositionMs,
        overlayEnabled: widget.prefs.ttsFloatingOverlay,
      );
      _saveProgress();
    } catch (e) {
      if (!mounted || index != _chapterIndex) return;
      setState(() {
        _resolving = false;
        _loadError = '加载音频失败：$e';
      });
    }
  }

  void _handleCompleted() {
    if (_chapterIndex + 1 < _book.chapters.length) {
      _nextChapter();
    } else {
      widget.store.updateProgress(_book.id, chapter: _chapterIndex, offset: 0);
    }
  }

  void _prevChapter() {
    if (_chapterIndex > 0) {
      _saveProgress();
      unawaited(_loadAndPlay(_chapterIndex - 1));
    }
  }

  void _nextChapter() {
    if (_chapterIndex + 1 < _book.chapters.length) {
      _saveProgress();
      unawaited(_loadAndPlay(_chapterIndex + 1));
    }
  }

  Future<void> _switchSource() async {
    final store = _sourceStore;
    if (store == null) return;
    final ok = await showSourceSwitchSheet(
      context,
      bookStore: widget.store,
      sourceStore: store,
      book: _book,
    );
    if (ok && mounted) {
      final maxIdx = _book.chapters.isEmpty ? 0 : _book.chapters.length - 1;
      unawaited(_loadAndPlay(_chapterIndex.clamp(0, maxIdx)));
    }
  }

  Future<void> _showSpeedSheet() async {
    const speeds = [0.75, 1.0, 1.25, 1.5, 1.75, 2.0];
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 4, 20, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                '播放语速',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800),
              ),
              const SizedBox(height: 14),
              Wrap(
                spacing: 10,
                runSpacing: 10,
                children: [
                  for (final s in speeds)
                    ChoiceChip(
                      label: Text('${s}x'),
                      selected: (_player.speed - s).abs() < 0.01,
                      onSelected: (_) {
                        unawaited(_player.setSpeed(s));
                        Navigator.pop(ctx);
                      },
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _showSleepTimerSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Padding(
                padding: EdgeInsets.only(bottom: 8),
                child: Text(
                  '定时关闭',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800),
                ),
              ),
              ListTile(
                title: const Text('不定时'),
                trailing:
                    _player.sleepRemaining == null && !_player.sleepAfterChapter
                    ? const Icon(Icons.check_rounded)
                    : null,
                onTap: () {
                  _player.setSleepTimer(null);
                  Navigator.pop(ctx);
                },
              ),
              for (final mins in const [15, 30, 60])
                ListTile(
                  title: Text('$mins 分钟后暂停'),
                  onTap: () {
                    _player.setSleepTimer(Duration(minutes: mins));
                    Navigator.pop(ctx);
                  },
                ),
              ListTile(
                title: const Text('播完本集后暂停'),
                trailing: _player.sleepAfterChapter
                    ? const Icon(Icons.check_rounded)
                    : null,
                onTap: () {
                  _player.setSleepTimer(null, afterChapter: true);
                  Navigator.pop(ctx);
                },
              ),
              const SizedBox(height: 8),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _showChapterSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      constraints: BoxConstraints(
        maxHeight: MediaQuery.sizeOf(context).height * 0.72,
      ),
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheet) {
          final chapters = _book.chapters;
          return Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 12, 8),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        '目录 · 共 ${chapters.length} 集',
                        style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ),
                    TextButton.icon(
                      onPressed: () =>
                          setSheet(() => _reverseToc = !_reverseToc),
                      icon: const Icon(Icons.swap_vert_rounded, size: 18),
                      label: Text(_reverseToc ? '正序' : '倒序'),
                    ),
                  ],
                ),
              ),
              const Divider(height: 1),
              Expanded(
                child: ListView.builder(
                  itemCount: chapters.length,
                  itemBuilder: (_, i) {
                    final idx = _reverseToc ? chapters.length - 1 - i : i;
                    final ch = chapters[idx];
                    final active = idx == _chapterIndex;
                    return ListTile(
                      dense: true,
                      leading: active
                          ? Icon(
                              Icons.graphic_eq_rounded,
                              color: Theme.of(ctx).colorScheme.primary,
                              size: 20,
                            )
                          : Text(
                              '${idx + 1}',
                              style: TextStyle(
                                fontSize: 12,
                                color: Theme.of(ctx)
                                    .colorScheme
                                    .onSurfaceVariant,
                              ),
                            ),
                      title: Text(
                        ch.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontWeight: active
                              ? FontWeight.w700
                              : FontWeight.w400,
                          color: active
                              ? Theme.of(ctx).colorScheme.primary
                              : null,
                        ),
                      ),
                      onTap: () {
                        Navigator.pop(ctx);
                        unawaited(_loadAndPlay(idx));
                      },
                    );
                  },
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  static String _fmtMs(int ms) {
    if (ms <= 0) return '00:00';
    final totalSec = ms ~/ 1000;
    final h = totalSec ~/ 3600;
    final m = (totalSec % 3600) ~/ 60;
    final s = totalSec % 60;
    if (h > 0) {
      return '$h:${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
    }
    return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
  }

  String _sleepLabel() {
    if (_player.sleepAfterChapter) return '本集后';
    final rem = _player.sleepRemaining;
    if (rem == null) return '定时';
    final m = rem.inMinutes;
    final s = rem.inSeconds % 60;
    return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final totalMs = _player.durationMs > 0 ? _player.durationMs : 1;
    final currentMs = (_dragMs ?? _player.positionMs.toDouble()).clamp(
      0.0,
      totalMs.toDouble(),
    );
    final chapterTitle = _chapter?.title ?? '暂无剧集';
    final sourceName = _source?.bookSourceName ?? _book.originName;
    final error = _loadError ?? _player.errorMessage;
    final isLoading = _resolving || _player.isLoading;

    return Scaffold(
      backgroundColor: const Color(0xFF141118),
      body: Stack(
        fit: StackFit.expand,
        children: [
          // 模糊封面氛围背景
          RepaintBoundary(
            child: ImageFiltered(
              imageFilter: ui.ImageFilter.blur(sigmaX: 28, sigmaY: 28),
              child: Opacity(
                opacity: 0.48,
                child: SizedBox.expand(
                  child: FittedBox(
                    fit: BoxFit.cover,
                    child: SizedBox(
                      width: 240,
                      height: 320,
                      child: BookCover(
                        book: _book,
                        radius: 0,
                        showTextOnGenerated: false,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
          DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [
                  const Color(0xFF141118).withValues(alpha: 0.58),
                  const Color(0xFF141118).withValues(alpha: 0.88),
                  const Color(0xFF120F16),
                ],
              ),
            ),
          ),
          SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
              child: Column(
                children: [
                  // 顶栏
                  Row(
                    children: [
                      IconButton(
                        onPressed: () => Navigator.of(context).maybePop(),
                        icon: const Icon(
                          Icons.keyboard_arrow_down_rounded,
                          color: Colors.white,
                          size: 30,
                        ),
                      ),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.center,
                          children: [
                            Text(
                              _book.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 15,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            Text(
                              sourceName.isEmpty ? '有声书' : '有声 · $sourceName',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: Colors.white60,
                                fontSize: 11.5,
                              ),
                            ),
                          ],
                        ),
                      ),
                      IconButton(
                        tooltip: '换源',
                        onPressed: _switchSource,
                        icon: const Icon(
                          Icons.swap_horiz_rounded,
                          color: Colors.white,
                        ),
                      ),
                    ],
                  ),
                  if (_player.sleepRemaining != null ||
                      _player.sleepAfterChapter)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 4,
                        ),
                        decoration: BoxDecoration(
                          color: scheme.primary.withValues(alpha: 0.28),
                          borderRadius: BorderRadius.circular(999),
                        ),
                        child: Text(
                          '定时关闭 · ${_sleepLabel()}',
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ),
                  Expanded(
                    child: LayoutBuilder(
                      builder: (context, constraints) {
                        final coverH = (constraints.maxHeight * 0.62).clamp(
                          110.0,
                          280.0,
                        );
                        final coverW = coverH * 0.76;
                        return Center(
                          child: SingleChildScrollView(
                            padding: const EdgeInsets.symmetric(vertical: 8),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                AnimatedScale(
                                  scale: _player.isPlaying ? 1.0 : 0.93,
                                  duration: const Duration(milliseconds: 280),
                                  curve: Curves.easeOutCubic,
                                  child: Hero(
                                    tag: 'book-cover-${_book.id}',
                                    child: RepaintBoundary(
                                      child: Container(
                                        width: coverW,
                                        height: coverH,
                                        decoration: BoxDecoration(
                                          borderRadius: BorderRadius.circular(
                                            20,
                                          ),
                                          boxShadow: [
                                            BoxShadow(
                                              color: Colors.black.withValues(
                                                alpha: 0.45,
                                              ),
                                              blurRadius: 28,
                                              offset: const Offset(0, 14),
                                            ),
                                          ],
                                        ),
                                        child: BookCover(
                                          book: _book,
                                          radius: 20,
                                          elevated: false,
                                          showTextOnGenerated: false,
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                                const SizedBox(height: 18),
                                Text(
                                  chapterTitle,
                                  maxLines: 2,
                                  textAlign: TextAlign.center,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 18,
                                    fontWeight: FontWeight.w800,
                                  ),
                                ),
                                const SizedBox(height: 6),
                                Text(
                                  _book.chapters.isEmpty
                                      ? '暂无剧集'
                                      : '第 ${_chapterIndex + 1} / ${_book.chapters.length} 集'
                                            '${_book.author.isEmpty ? '' : ' · ${_book.author}'}',
                                  style: const TextStyle(
                                    color: Colors.white60,
                                    fontSize: 12.5,
                                  ),
                                ),
                                if (error != null) ...[
                                  const SizedBox(height: 10),
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 12,
                                      vertical: 6,
                                    ),
                                    decoration: BoxDecoration(
                                      color: Colors.redAccent.withValues(
                                        alpha: 0.2,
                                      ),
                                      borderRadius: BorderRadius.circular(12),
                                    ),
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Flexible(
                                          child: Text(
                                            error,
                                            maxLines: 2,
                                            overflow: TextOverflow.ellipsis,
                                            style: const TextStyle(
                                              color: Color(0xFFFFB4AB),
                                              fontSize: 12,
                                            ),
                                          ),
                                        ),
                                        const SizedBox(width: 8),
                                        TextButton(
                                          onPressed: () => unawaited(
                                            _loadAndPlay(
                                              _chapterIndex,
                                              startPositionMs:
                                                  _player.positionMs,
                                            ),
                                          ),
                                          child: const Text('重试'),
                                        ),
                                      ],
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                  // 进度条
                  SliderTheme(
                    data: SliderTheme.of(context).copyWith(
                      trackHeight: 4,
                      thumbShape: const RoundSliderThumbShape(
                        enabledThumbRadius: 7,
                      ),
                      activeTrackColor: scheme.primary,
                      inactiveTrackColor: Colors.white24,
                      thumbColor: Colors.white,
                    ),
                    child: Slider(
                      value: currentMs,
                      max: totalMs.toDouble(),
                      onChanged: _player.durationMs > 0
                          ? (v) => setState(() => _dragMs = v)
                          : null,
                      onChangeEnd: _player.durationMs > 0
                          ? (v) {
                              setState(() => _dragMs = null);
                              unawaited(_player.seekTo(v.round()));
                            }
                          : null,
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text(
                          _fmtMs(currentMs.round()),
                          style: const TextStyle(
                            color: Colors.white70,
                            fontSize: 11.5,
                          ),
                        ),
                        Text(
                          _player.durationMs > 0
                              ? _fmtMs(_player.durationMs)
                              : (_player.bufferedPercent > 0
                                    ? '缓冲 ${_player.bufferedPercent}%'
                                    : '--:--'),
                          style: const TextStyle(
                            color: Colors.white70,
                            fontSize: 11.5,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                  // 主播放控制行
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                    children: [
                      IconButton(
                        tooltip: '上一集',
                        onPressed: _chapterIndex > 0 ? _prevChapter : null,
                        icon: const Icon(Icons.skip_previous_rounded, size: 32),
                        color: Colors.white,
                        disabledColor: Colors.white30,
                      ),
                      IconButton(
                        tooltip: '快退 15 秒',
                        onPressed: () => unawaited(_player.skipBy(-15)),
                        icon: const Icon(Icons.replay_10_rounded, size: 28),
                        color: Colors.white,
                      ),
                      SizedBox(
                        width: 68,
                        height: 68,
                        child: FilledButton(
                          style: FilledButton.styleFrom(
                            shape: const CircleBorder(),
                            padding: EdgeInsets.zero,
                          ),
                          onPressed: isLoading
                              ? null
                              : () {
                                  if (_loadError != null ||
                                      _player.state == AudioPlayState.error ||
                                      _player.state == AudioPlayState.idle) {
                                    unawaited(
                                      _loadAndPlay(
                                        _chapterIndex,
                                        startPositionMs: _player.positionMs,
                                      ),
                                    );
                                  } else {
                                    unawaited(_player.togglePlayPause());
                                    _saveProgress();
                                  }
                                },
                          child: isLoading
                              ? const SizedBox(
                                  width: 26,
                                  height: 26,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2.5,
                                    color: Colors.white,
                                  ),
                                )
                              : Icon(
                                  _player.isPlaying
                                      ? Icons.pause_rounded
                                      : Icons.play_arrow_rounded,
                                  size: 36,
                                ),
                        ),
                      ),
                      IconButton(
                        tooltip: '快进 15 秒',
                        onPressed: () => unawaited(_player.skipBy(15)),
                        icon: const Icon(Icons.forward_30_rounded, size: 28),
                        color: Colors.white,
                      ),
                      IconButton(
                        tooltip: '下一集',
                        onPressed: _chapterIndex + 1 < _book.chapters.length
                            ? _nextChapter
                            : null,
                        icon: const Icon(Icons.skip_next_rounded, size: 32),
                        color: Colors.white,
                        disabledColor: Colors.white30,
                      ),
                    ],
                  ),
                  const SizedBox(height: 18),
                  // 底部快捷栏：语速 / 定时 / 目录 / 换源
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceAround,
                    children: [
                      _QuickAction(
                        icon: Icons.speed_rounded,
                        label: '${_player.speed}x',
                        onTap: _showSpeedSheet,
                      ),
                      _QuickAction(
                        icon: Icons.timer_outlined,
                        label: _sleepLabel(),
                        onTap: _showSleepTimerSheet,
                      ),
                      _QuickAction(
                        icon: Icons.format_list_bulleted_rounded,
                        label: '目录',
                        onTap: _showChapterSheet,
                      ),
                      _QuickAction(
                        icon: Icons.swap_horiz_rounded,
                        label: '换源',
                        onTap: _switchSource,
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _QuickAction extends StatelessWidget {
  const _QuickAction({
    required this.icon,
    required this.label,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, color: Colors.white70, size: 22),
            const SizedBox(height: 4),
            Text(
              label,
              style: const TextStyle(
                color: Colors.white70,
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
