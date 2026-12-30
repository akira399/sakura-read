import 'epub_document_page.dart';

import 'dart:async';

import 'package:flutter/foundation.dart' show compute;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

import '../../data/book_source.dart';
import '../../data/book_store.dart';
import '../../data/chinese_converter.dart';
import '../../data/epub_parser.dart';
import '../../data/image_header.dart';
import '../../data/models.dart';
import '../../data/paginator.dart';
import '../../data/offline_download_manager.dart';
import '../../data/offline_downloader.dart';
import '../../data/pet_store.dart';
import '../../data/prefs.dart';
import '../../data/stats_store.dart';
import '../../data/tts_role.dart';
import '../../data/txt_parser.dart';
import '../../data/xray.dart';
import '../../features/ai_companion/book_ask_sheet.dart';
import '../../features/ai_companion/book_notes_portability.dart';
import '../../features/book_source/replace_rule.dart';
import '../../features/book_source/replace_rule_store.dart';
import '../../features/reader/annotation_models.dart';
import '../../features/reader/annotation_sheet.dart';
import '../../features/reader/chapter_paginator_cache.dart';
import '../../features/reader/chapter_review_sheet.dart';
import '../../features/reader/dict_lookup_sheet.dart';
import '../../features/reader/image_viewer_page.dart';
import '../../features/reader/reader_chrome.dart';
import '../../features/reader/simulation_turn.dart';
import '../../features/reader/txt_toc_rule_store.dart';
import '../../features/reader/txt_toc_rules_page.dart';
import '../library_search_page.dart';
import '../cache_manage_page.dart';
import '../../platform/native_bridge.dart';
import '../../platform/tts_service.dart';
import '../../platform/url_launcher.dart';
import '../../source/online_book_service.dart';
import '../../source/source_store.dart';
import '../source/source_switch_sheet.dart';
import '../widgets/battery_badge.dart';
import '../widgets/tts_mini_player.dart';
import 'audio_book_player_page.dart';
import 'cover_turn.dart';
import 'manga_reader_view.dart';
import 'page_snap_physics.dart';
import 'pdf_reader_page.dart';
import 'reader_settings_panel.dart';
import 'tts_bar.dart';

/// 正文净化钩子类型：供替换净化规则引擎无缝接入。
typedef ReaderTextPurifier = String Function(
  String text, {
  String? bookTitle,
  String? sourceUrl,
});

/// 段内「问小樱 (AI)」回调类型：供 AI 伴读模块接入内联伴读浮层。
typedef ReaderAskAiCallback = void Function(
  BuildContext context, {
  required String bookId,
  required String bookTitle,
  required String chapterTitle,
  required String excerpt,
});

/// 沉浸式小说阅读器：仿真 3D 卷页 / 覆盖 / 滑动 / 淡入 / 滚动五种模式。
class ReaderPage extends StatefulWidget {
  const ReaderPage({
    super.key,
    required this.store,
    required this.prefs,
    required this.bookId,
    this.chapterIndex,
    this.charOffset,
    this.textPurifier,
    this.onAskAi,
    this.forceReflow = false,
  });

  /// 可选全局正文净化钩子（当页面未单独传入 [textPurifier] 时生效）。
  static ReaderTextPurifier? defaultTextPurifier;

  /// 可选全局段内 AI 伴读回调（当页面未单独传入 [onAskAi] 时生效）。
  static ReaderAskAiCallback? defaultAskAiHandler;

  final BookStore store;
  final AppPrefs prefs;
  final String bookId;
  final int? chapterIndex;
  final int? charOffset;
  final ReaderTextPurifier? textPurifier;
  final ReaderAskAiCallback? onAskAi;
  final bool forceReflow;

  @override
  State<ReaderPage> createState() => _ReaderPageState();
}

class _ReaderPageState extends State<ReaderPage> with WidgetsBindingObserver {
  BookContent? _content;
  String _chapterText = '';
  List<PageSlice> _pages = [];
  int _chapterIndex = 0;
  int _pageIndex = 0;
  int _targetOffset = 0;
  bool _loading = true;
  bool _revealed = false;
  bool _paginationComplete = false;
  String? _error;
  bool _barsVisible = true;
  Timer? _hideTimer;
  Timer? _saveTimer;
  String _layoutSig = '';
  int _paginateGen = 0;
  Size _viewport = Size.zero;
  final ChapterPaginatorCache _cache = ChapterPaginatorCache();

  // ---- 划线与批注（直连 SQLite annotations DAO） ----
  late final ReaderAnnotationStore _annotations = ReaderAnnotationStore(
    database: widget.store.database,
  );

  // ---- 人物（X-Ray）：从正文里识别出人名，支持正文高亮与一键跳转 ----
  XrayIndex? _xray;
  bool _xrayLoading = false;
  String? _xrayError;
  final ValueNotifier<int> _xrayRev = ValueNotifier<int>(0);

  // ---- 跨章连页（翻越章界时无缝衔接） ----
  List<_FlowPage> _flow = [];
  int _flowChapterStart = 0;
  int _flowIndex = 0;
  bool _flowDirty = false;
  bool _pendingCross = false;
  GlobalKey<_PagedReaderState> _pagerKey = GlobalKey<_PagedReaderState>();
  GlobalKey<SimulationTurnViewState> _simKey =
      GlobalKey<SimulationTurnViewState>();
  GlobalKey<_ScrollReaderState> _scrollKey = GlobalKey<_ScrollReaderState>();

  // ---- 滚动阅读的章节流（相邻章节拼进同一个列表，实现无缝衔接） ----
  /// 已接入滚动流的连续章节（含正文），按章节号升序。
  final List<_ScrollChapterText> _scrollFlow = [];

  /// 正在把某章正文接进滚动流（避免重复请求）。
  bool _scrollFlowLoading = false;
  bool? _lastKeepAwake;
  Timer? _clockTimer;
  String _clock = '';
  int? _batteryLevel;
  bool _batteryCharging = false;

  // ---- 阅读计时（统计用；仅前台活跃时累计，单次 ≤90 秒防挂机） ----
  Timer? _readTimer;
  bool _readingActive = true;
  DateTime _lastActiveAt = DateTime.now();

  /// 原生层当前是否正在接管音量键（避免重复下发）。
  bool _volumeKeyActive = false;

  // ---- 朗读（TTS） ----
  final TtsService _tts = TtsService.instance;

  /// 是否处于朗读模式（显示控制条）。
  bool _ttsActive = false;

  /// 本章插图目录（EPUB 有插图时非空；正文里的图片标记从这里加载）。
  String? _imageDir;

  /// 全局离线缓存管理器（与「缓存管理」页实时联动）。
  OfflineDownloadManager get _downloadManager =>
      OfflineDownloadManager.instance;

  /// 离线下载进度（null = 未在下载）。
  OfflineDownloadProgress? _offlineProgress;

  void _onDownloadManagerChanged() {
    if (!mounted) return;
    final p = _downloadManager.peekState(widget.bookId)?.toOfflineProgress();
    if (p == null && _offlineProgress == null) return;
    setState(() => _offlineProgress = p);
  }

  /// 当前章节的朗读段落（含原文偏移，用于自动跟随）。
  List<SpeechParagraph> _ttsParagraphs = const [];

  String _lastChineseConvert = 'off';
  bool _autoReadActive = false;
  Timer? _autoReadTimer;
  double? _brightnessOsd;
  Timer? _brightnessOsdTimer;

  Book? get _book => widget.store.byId(widget.bookId);

  double _safeTop = 0;
  double _safeBottom = 0;
  bool? _lastHideStatusBar;
  bool _redirectedOut = false;
  bool _autoShellSwitchPrompted = false;

  void _syncSystemUiMode() {
    final hide = widget.prefs.readerHideStatusBar;
    if (_lastHideStatusBar == hide) return;
    _lastHideStatusBar = hide;
    SystemChrome.setEnabledSystemUIMode(
      hide ? SystemUiMode.immersiveSticky : SystemUiMode.edgeToEdge,
    );
  }

  TextStyle get _textStyle => TextStyle(
    fontSize: widget.prefs.fontSize,
    fontWeight: widget.prefs.readerFontWeight,
    height: widget.prefs.lineHeight,
    letterSpacing: widget.prefs.letterSpacing,
    fontFamily: widget.prefs.fontFamily.isEmpty
        ? null
        : widget.prefs.fontFamily,
    color: widget.prefs.readerBg.textColor,
  );

  @override
  void initState() {
    super.initState();
    _downloadManager.addListener(_onDownloadManagerChanged);
    _offlineProgress = _downloadManager
        .peekState(widget.bookId)
        ?.toOfflineProgress();
    final book = _book;
    if (book != null &&
        book.format == BookFormat.epub &&
        widget.prefs.preferEpubOriginal &&
        !widget.forceReflow) {
      _redirectedOut = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        Navigator.of(context).pushReplacement(
          MaterialPageRoute(
            builder: (_) => EpubDocumentPage(
              book: book,
              store: widget.store,
              prefs: widget.prefs,
              chapter: widget.chapterIndex ?? book.safeChapterIndex,
            ),
          ),
        );
      });
      return;
    }
    if (book != null && book.format == BookFormat.pdf) {
      _redirectedOut = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        Navigator.of(context).pushReplacement(
          MaterialPageRoute(
            builder: (_) => PdfReaderPage(
              book: book,
              store: widget.store,
              prefs: widget.prefs,
              initialPage: widget.chapterIndex ?? book.chapterIndex,
            ),
          ),
        );
      });
      return;
    }
    if (book != null && book.bookType == 1) {
      _redirectedOut = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        Navigator.of(context).pushReplacement(
          MaterialPageRoute(
            builder: (_) => AudioBookPlayerPage(
              book: book,
              store: widget.store,
              prefs: widget.prefs,
              initialChapter: widget.chapterIndex ?? book.safeChapterIndex,
              initialPositionSeconds: widget.charOffset ?? book.charOffset,
            ),
          ),
        );
      });
      return;
    }
    _chapterIndex =
        widget.chapterIndex ??
        (book != null && book.isOnlineShell
            ? book.chapterIndex
            : book?.safeChapterIndex) ??
        0;
    _targetOffset = widget.charOffset ?? book?.charOffset ?? 0;
    _lastChineseConvert = widget.prefs.chineseConvert;
    WidgetsBinding.instance.addObserver(this);
    widget.prefs.addListener(_onPrefsChanged);
    _annotations.addListener(_onAnnotationsChanged);
    _tts.addListener(_onTtsStateChanged);
    unawaited(_annotations.loadForBook(widget.bookId));
    _syncSystemUiMode();
    _syncKeepAwake();
    _loadChapter(revealBars: true);
    _scheduleHide();
    _startClock();
    _startReadingTimer();
    _bindVolumeKeys();
    _syncBrightnessAndOrientation();
    // 桌宠：进入阅读器隐藏悬浮物；每天首次阅读送点心
    final pet = PetStore.shared;
    if (pet != null) {
      pet.setReaderActive(true);
      pet.onReadingSessionStart();
    }
  }

  void _onAnnotationsChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _downloadManager.removeListener(_onDownloadManagerChanged);
    _hideTimer?.cancel();
    _clockTimer?.cancel();
    _saveTimer?.cancel();
    _readTimer?.cancel();
    _autoReadTimer?.cancel();
    _brightnessOsdTimer?.cancel();
    _settleReading();
    unawaited(NativeBridge.setScreenBrightness(null));
    unawaited(NativeBridge.setScreenOrientation('system'));
    // 按设置决定退出阅读页时是否继续后台听书
    _tts.onParagraph = null;
    _tts.onFinished = null;
    _tts.onSleepStopped = null;
    if (!widget.prefs.ttsContinueOnExitReader &&
        (_tts.speaking || _tts.paused || _ttsActive)) {
      unawaited(_tts.stop());
    }
    _xrayRev.dispose();
    _jumpFlashTimer?.cancel();
    _tts.removeListener(_onTtsStateChanged);
    _annotations.removeListener(_onAnnotationsChanged);
    _annotations.dispose();
    if (!_redirectedOut) {
      PetStore.shared?.setReaderActive(false);
    }
    WidgetsBinding.instance.removeObserver(this);
    _saveProgress();
    widget.prefs.removeListener(_onPrefsChanged);
    NativeBridge.setKeepScreenOn(false);
    // 离开阅读页必须解除音量键接管，否则书架页音量键会失灵
    unawaited(NativeBridge.setVolumeKeyPaging(false));
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    _content?.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _readingActive = true;
      _lastActiveAt = DateTime.now();
    } else if (state == AppLifecycleState.paused) {
      _settleReading();
      _saveProgress();
      _readingActive = false;
    }
  }

  // ---------- 音量键翻页 ----------

  /// 绑定原生音量键翻页：音量下 = 下一页，音量上 = 上一页。
  void _bindVolumeKeys() {
    NativeBridge.bindVolumeKeyHandler((action) {
      if (!mounted) return;
      if (action == 'next') {
        _nextPage();
      } else if (action == 'prev') {
        _prevPage();
      }
    });
    unawaited(NativeBridge.setVolumeKeyPaging(widget.prefs.volumeKeyPaging));
    _volumeKeyActive = widget.prefs.volumeKeyPaging;
  }

  // ---------- 阅读计时 ----------

  void _startReadingTimer() {
    _lastActiveAt = DateTime.now();
    _readTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      _settleReading();
    });
  }

  /// 把上次结算以来的活跃阅读时长记入统计（未在前台时忽略）。
  void _settleReading() {
    final stats = StatsStore.shared;
    if (!_readingActive || stats == null) return;
    final now = DateTime.now();
    final delta = now.difference(_lastActiveAt).inSeconds;
    _lastActiveAt = now;
    if (delta > 0) {
      stats.addReadingSeconds(delta);
      // 桌宠：本次阅读时长兑换点心（增量式累计）
      PetStore.shared?.onReadingTick(delta);
    }
  }

  Timer? _jumpFlashTimer;
  ({int chapter, int start, int end})? _jumpFlashRange;

  void _jumpToWithFlash(int chapter, int offset, {int length = 60}) {
    unawaited(_goToChapter(chapter, offset));
    _jumpFlashTimer?.cancel();
    if (offset > 0) {
      setState(() {
        _jumpFlashRange = (
          chapter: chapter,
          start: offset,
          end: offset + length,
        );
      });
      _jumpFlashTimer = Timer(const Duration(milliseconds: 2400), () {
        if (!mounted) return;
        setState(() => _jumpFlashRange = null);
      });
    } else if (_jumpFlashRange != null) {
      setState(() => _jumpFlashRange = null);
    }
  }

  ({int chapter, int start, int end})? get _activeHighlightRange =>
      _currentTtsHighlightRange ?? _jumpFlashRange;

  void _onTtsStateChanged() {
    if (!mounted) return;
    if (_ttsActive && !_tts.speaking && !_tts.paused && _tts.total == 0) {
      _ttsActive = false;
    }
    setState(() {});
  }

  ({int chapter, int start, int end})? get _currentTtsHighlightRange {
    if (!_ttsActive || (!_tts.speaking && !_tts.paused)) return null;
    final idx = _tts.index;
    if (idx < 0 || idx >= _ttsParagraphs.length) return null;
    final p = _ttsParagraphs[idx];
    final s = p.offset.clamp(0, _chapterText.length);
    var e = idx + 1 < _ttsParagraphs.length
        ? _ttsParagraphs[idx + 1].offset.clamp(s, _chapterText.length)
        : _chapterText.length;
    while (e > s) {
      final c = _chapterText.codeUnitAt(e - 1);
      if (c == 0x0A || c == 0x0D || c == 0x20 || c == 0x3000) {
        e--;
      } else {
        break;
      }
    }
    if (e <= s) return null;
    return (chapter: _chapterIndex, start: s, end: e);
  }

  String _chapterTitleFor(int index) {
    final chapters = _book?.chapters;
    if (chapters != null && index >= 0 && index < chapters.length) {
      final t = chapters[index].title.trim();
      if (t.isNotEmpty) return t;
    }
    return '第 ${index + 1} 章';
  }

  void _onPrefsChanged() {
    if (!mounted) return;
    _syncSystemUiMode();
    _syncKeepAwake();
    _syncVolumeKeys();
    final convert = widget.prefs.chineseConvert;
    if (convert != _lastChineseConvert) {
      _lastChineseConvert = convert;
      unawaited(_loadChapter());
      return;
    }
    setState(() {
      _reconcileFlow();
    });
  }

  /// 音量键翻页开关变化时，同步给原生层（避免无谓地拦截音量键）。
  void _syncVolumeKeys() {
    final wanted = widget.prefs.volumeKeyPaging;
    if (wanted == _volumeKeyActive) return;
    _volumeKeyActive = wanted;
    unawaited(NativeBridge.setVolumeKeyPaging(wanted));
  }

  void _syncKeepAwake() {
    final value = widget.prefs.keepScreenOn;
    if (_lastKeepAwake == value) return;
    _lastKeepAwake = value;
    NativeBridge.setKeepScreenOn(value);
  }

  // ---------- 页脚状态（时间 / 电量） ----------

  void _startClock() {
    _tickClock();
    _clockTimer = Timer.periodic(const Duration(seconds: 20), (_) {
      _tickClock();
    });
  }

  void _tickClock() {
    final now = DateTime.now();
    if (mounted) {
      setState(() {
        _clock =
            '${now.hour.toString().padLeft(2, '0')}:'
            '${now.minute.toString().padLeft(2, '0')}';
      });
    }
    NativeBridge.batteryStatus().then((status) {
      if (!mounted || status == null) return;
      setState(() {
        _batteryLevel = status.level;
        _batteryCharging = status.charging;
      });
    });
  }

  // ---------- 内容加载 ----------

  Future<void> _loadChapter({bool revealBars = false}) async {
    setState(() {
      _loading = true;
      _revealed = false;
      _paginationComplete = false;
      _error = null;
      if (revealBars) _barsVisible = true;
    });
    try {
      final book = _book;
      if (book == null) throw '这本书不在书架里了';
      await widget.store.ensureChaptersLoaded(book.id);
      if (book.isOnlineShell) {
        if (!mounted) return;
        setState(() {
          _loading = false;
          _barsVisible = true;
          _error = '这本书尚未绑定书源，请选择一个书源后开始阅读';
        });
        if (!_autoShellSwitchPrompted) {
          _autoShellSwitchPrompted = true;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) unawaited(_showSourceSwitch());
          });
        }
        return;
      }
      _content ??= createBookContent(book, widget.store);
      // 插图目录（EPUB 专用；图片在导入时已抽到 <cacheDir>/img/）
      final imgDir = '${widget.store.chapterCacheDir(book.id).path}/img';
      if (mounted) {
        if (_imageDir != imgDir) _imageDir = imgDir;
      }
      var raw = _cache.getRawText(_chapterIndex);
      final rawCached = raw != null;
      raw ??= await _content!.chapterText(_chapterIndex);
      _cache.putRawText(_chapterIndex, raw);
      if (!mounted) return;
      _chapterText = _processText(_chapterIndex, raw);
      _layoutSig = '';
      // 滚动流的起点永远跟着「当前章」走：换章后重建，
      // 避免上一章残留的拼接内容把新位置挤到错误的地方。
      _resetScrollFlow();
      // 预加载命中时直接同帧切换（消除翻到章尾时的"顿一下"）
      List<PageSlice>? prePages;
      String? preSig;
      if (rawCached && widget.prefs.pageMode != PageTurnMode.scroll) {
        preSig = _layoutSigFor(_chapterIndex, _chapterText);
        prePages = _cache.getPages(preSig);
      }
      setState(() {
        _loading = false;
        if (prePages != null && preSig != null) {
          _pages = prePages;
          _pageIndex = _pageForOffset(prePages, _targetOffset);
          _pagerKey = GlobalKey<_PagedReaderState>();
          _simKey = GlobalKey<SimulationTurnViewState>();
          _revealed = true;
          _paginationComplete = true;
          _layoutSig = preSig;
          _reconcileFlow();
        }
      });
      // 如果当前本书本章节正在后台听书，重新打开阅读页时无损接回控制条与段落跟随
      final reattachTts =
          (_tts.speaking || _tts.paused) &&
          _tts.activeBookId == book.id &&
          _tts.activeChapterIndex == _chapterIndex;
      if (reattachTts) {
        if (_tts.activeSpeechParagraphs.isNotEmpty) {
          _ttsParagraphs = _tts.activeSpeechParagraphs;
        } else {
          _ttsParagraphs = splitForSpeechWithOffsets(_chapterText);
        }
        _ttsActive = true;
        _tts.onParagraph = _onTtsParagraph;
        _tts.onFinished = _onTtsChapterFinished;
        _tts.onSleepStopped = () {
          if (!mounted) return;
          setState(() => _ttsActive = false);
          _toastLate('已按定时设置停止朗读');
        };
      }
      if (prePages != null) {
        _afterPageChanged();
        unawaited(_preloadNearbyChapters());
      }
      // 后台把全书人名扫一遍（只做一次；结果用于正文高亮与「人物」面板）
      if (_xray == null && !_xrayLoading && _xrayError == null) {
        unawaited(_ensureXray());
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '$e';
      });
    }
  }

  Size? _resolveImageSize(String imageName) {
    final dir = _imageDir;
    if (dir == null || dir.isEmpty || imageName.isEmpty) return null;
    return readImageSizeFromFile('$dir/$imageName');
  }

  String _processText(int chapterIndex, String raw) {
    final book = _book;
    final useReplace = book?.useReplace ?? true;
    final delSameTitle = book?.delSameTitle ?? false;
    final reSegment = book?.reSegment ?? false;
    final reverseContent = book?.reverseContent ?? false;
    final purifier = widget.textPurifier ?? ReaderPage.defaultTextPurifier;
    final convertMode = widget.prefs.chineseConvert;
    final key =
        '${chapterIndex}_${widget.prefs.paragraphIndent}_${convertMode}_${useReplace}_${delSameTitle}_${reSegment}_${reverseContent}_${purifier.hashCode}';
    final cached = _cache.getProcessedText(key);
    if (cached != null) return cached;
    var text = raw
        .replaceAll('\uFEFF', '')
        .replaceAll('\r\n', '\n')
        .replaceAll('\r', '\n');
    if (useReplace && purifier != null) {
      text = purifier(text, bookTitle: book?.title, sourceUrl: book?.sourceUrl);
    }
    text = ChineseConverter.convert(text, convertMode);
    final title =
        (book != null && chapterIndex < book.chapters.length
                ? book.chapters[chapterIndex].title
                : '')
            .trim();
    String squash(String s) => s.replaceAll(RegExp(r'[\s\u3000]+'), '');
    final t = squash(title);
    final probe = t.length < 6 ? t : t.substring(0, 6);

    final rawLines = text.split('\n');
    final expandedLines = <String>[];
    final splitRe = RegExp(r'(?<=[。！？…”』」])\s*(?=[^。！？…”』」\n])');
    for (final rl in rawLines) {
      if (reSegment &&
          rl.length > 120 &&
          !rl.trimLeft().startsWith(EpubParser.imageMarkerPrefix)) {
        expandedLines.addAll(rl.split(splitRe));
      } else {
        expandedLines.add(rl);
      }
    }

    final normalized = <String>[];
    var seenFirstText = false;
    var hasTitleAtHead = false;
    for (final rawLine in expandedLines) {
      final trimmed = rawLine.replaceAll(
        RegExp(r'^[ \t\u00A0\u3000]+|[ \t\u00A0\u3000]+$'),
        '',
      );
      if (trimmed.isEmpty) continue;
      if (trimmed.startsWith(EpubParser.imageMarkerPrefix)) {
        normalized.add(trimmed);
        continue;
      }
      var line = trimmed;
      final isFirstText = !seenFirstText;
      if (isFirstText) {
        seenFirstText = true;
        hasTitleAtHead = probe.isNotEmpty && squash(line).startsWith(probe);
        if (delSameTitle && hasTitleAtHead) {
          continue;
        }
      }
      final isHeadingLine = isFirstText && hasTitleAtHead;
      if (widget.prefs.paragraphIndent &&
          !isHeadingLine &&
          !line.startsWith('［')) {
        line = '　　$line';
      }
      normalized.add(line);
      if (isHeadingLine) {
        normalized.add('');
      }
    }
    if (reverseContent) {
      text = normalized.reversed.join('\n');
    } else {
      text = normalized.join('\n');
    }

    // 章节标题：在线阅读的正文容器不含标题、部分 EPUB 也不含 →
    // 正文开头若找不到标题，就在文首补一行（纯图片章节不补，免得遮挡插图/封面）。
    final hasProse = text
        .replaceAll(RegExp('\u0001IMG:[^\u0001]*\u0001'), '')
        .trim()
        .isNotEmpty;
    if (hasProse &&
        title.isNotEmpty &&
        text.isNotEmpty &&
        !hasTitleAtHead &&
        !delSameTitle) {
      text = '$title\n\n$text';
    }
    _cache.putProcessedText(key, text);
    return text;
  }

  Future<void> _goToChapter(int index, int offset) async {
    final book = _book;
    if (book == null || index < 0 || index >= book.chapterCount) return;
    _saveProgress();
    setState(() {
      _chapterIndex = index;
      _targetOffset = offset < 0 ? 1 << 30 : offset;
      _pageIndex = 0;
      _pages = [];
      _scrollFlow.clear();
      _pagerKey = GlobalKey<_PagedReaderState>();
      _simKey = GlobalKey<SimulationTurnViewState>();
      _scrollKey = GlobalKey<_ScrollReaderState>();
    });
    await _loadChapter();
  }

  // ---------- 分页 ----------

  void _maybeRelayout(BoxConstraints constraints) {
    if (_loading || _error != null) return;
    if (constraints.maxWidth <= 0 || constraints.maxHeight <= 0) return;
    _viewport = Size(constraints.maxWidth, constraints.maxHeight);
    final sig = _layoutSigFor(_chapterIndex, _chapterText);
    if (sig == _layoutSig) return;
    _layoutSig = sig;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _layoutSig != sig) return;
      _startLayout();
    });
  }

  /// 布局签名（章节号 + 视口 + 阅读设置），用于分页缓存键与预加载对齐。
  String _layoutSigFor(int chapterIndex, String chapterText) {
    final p = widget.prefs;
    return '$chapterIndex|${widget.bookId}|'
        '${_viewport.width.round()}x${_viewport.height.round()}|'
        '${p.fontSize}|${p.lineHeight}|${p.paragraphSpacing}|'
        '${p.letterSpacing}|${p.readerMarginLeft}|${p.readerMarginRight}|'
        '${_effectiveMarginLeft.toStringAsFixed(1)}|'
        '${_effectiveMarginRight.toStringAsFixed(1)}|'
        '${p.fontFamily}|${p.readerFontWeightIndex}|${p.paragraphIndent}|'
        '${p.textJustify}|${p.pageMode.name}|${p.readerHideStatusBar}|'
        '${_topReserve.round()}|${_bottomReserve.round()}|'
        '${p.chineseConvert}|${p.pageTurnContinuation}|'
        '${chapterText.length}|${chapterText.hashCode}';
  }

  Size _bodySize() {
    final width = (_contentWidth).clamp(60, 4000).toDouble();
    final contReserve = widget.prefs.pageTurnContinuation ? 18.0 : 0.0;
    final height =
        (_viewport.height - _topReserve - _bottomReserve - contReserve - 4.0)
            .clamp(60, 4000)
            .toDouble();
    return Size(width, height);
  }

  /// 平板 / 折叠屏上把正文版心收窄并居中。
  ///
  /// 用户反馈「希望适配一下平板」：宽屏如果仍按手机边距铺满，一行会排到
  /// 40+ 字，眼睛要来回扫。这里把可读宽度限制在 [_maxColumnWidth] 以内，
  /// 多出来的空间均分成左右留白；手机竖屏（宽度本来就小）完全不受影响。
  static const double _maxColumnWidth = 680;

  /// 实际可用的正文宽度（已扣除版心收窄后的左右留白）。
  double get _contentWidth {
    final w = _viewport.width;
    if (w <= 0) return 0;
    final inner =
        (w - widget.prefs.readerMarginLeft - widget.prefs.readerMarginRight)
            .clamp(60.0, double.infinity)
            .toDouble();
    if (inner <= _maxColumnWidth) return inner;
    return _maxColumnWidth;
  }

  double get _wideExtraMarginH {
    final w = _viewport.width;
    if (w <= 0) return 0;
    final inner =
        w - widget.prefs.readerMarginLeft - widget.prefs.readerMarginRight;
    if (inner <= _maxColumnWidth) return 0;
    return (inner - _maxColumnWidth) / 2;
  }

  /// 左侧真正要留出的宽度（含平板居中带来的额外留白）。
  double get _effectiveMarginLeft {
    final w = _viewport.width;
    if (w <= 0) return widget.prefs.readerMarginLeft;
    return (widget.prefs.readerMarginLeft + _wideExtraMarginH)
        .clamp(0.0, (w - 60).clamp(0.0, w))
        .toDouble();
  }

  /// 右侧真正要留出的宽度（含平板居中带来的额外留白）。
  double get _effectiveMarginRight {
    final w = _viewport.width;
    if (w <= 0) return widget.prefs.readerMarginRight;
    return (widget.prefs.readerMarginRight + _wideExtraMarginH)
        .clamp(0.0, (w - 60).clamp(0.0, w))
        .toDouble();
  }

  /// 顶部留白（保留状态栏或页眉时自动保障最小安全高度，杜绝文字与页眉叠字）。
  double get _topReserve {
    final baseTop = widget.prefs.readerHideStatusBar ? 0.0 : _safeTop;
    final minHeader = widget.prefs.readerHeaderVisible
        ? baseTop + 28.0
        : baseTop;
    final wanted = widget.prefs.readerPaddingTop;
    return wanted > minHeader ? wanted : minHeader;
  }

  /// 底部留白（显示页脚时保证至少预留 30px + 底部手势安全区，杜绝最后一行与页脚重叠）。
  double get _bottomReserve {
    final minFooter = widget.prefs.readerFooterVisible
        ? _safeBottom + 30.0
        : _safeBottom;
    final wanted = widget.prefs.readerPaddingBottom;
    return wanted > minFooter ? wanted : minFooter;
  }

  Future<void> _startLayout() async {
    final gen = ++_paginateGen;
    final sig = _layoutSig;
    if (widget.prefs.pageMode == PageTurnMode.scroll) {
      setState(() {
        _revealed = true;
        _paginationComplete = true;
      });
      return;
    }
    final text = _chapterText;
    if (text.isEmpty) {
      setState(() {
        _pages = [];
        _revealed = true;
        _paginationComplete = true;
      });
      return;
    }
    final cached = _cache.getPages(sig);
    if (cached != null) {
      final idx = _pageForOffset(cached, _targetOffset);
      setState(() {
        _pages = cached;
        _pageIndex = idx;
        _pagerKey = GlobalKey<_PagedReaderState>();
        _simKey = GlobalKey<SimulationTurnViewState>();
        _revealed = true;
        _paginationComplete = true;
        _reconcileFlow();
      });
      _afterPageChanged();
      unawaited(_preloadChapter(_chapterIndex + 1));
      unawaited(_preloadChapter(_chapterIndex - 1));
      return;
    }

    final session = PaginatorSession(
      style: _textStyle,
      size: _bodySize(),
      align: widget.prefs.textJustify ? TextAlign.justify : TextAlign.left,
      paragraphSpacing: widget.prefs.paragraphSpacing,
      imageSizeResolver: _resolveImageSize,
    );
    final pages = <PageSlice>[];
    setState(() {
      _pages = pages;
      _pageIndex = 0;
      _pagerKey = GlobalKey<_PagedReaderState>();
      _simKey = GlobalKey<SimulationTurnViewState>();
    });

    var offset = 0;
    var count = 0;
    while (offset < text.length && gen == _paginateGen && mounted) {
      final slice = session.nextPage(text, offset);
      pages.add(slice);
      final end = slice.end <= offset ? offset + 1 : slice.end;
      offset = session.skipLeadingNewlines(text, end);
      count++;
      if (!_revealed && (offset >= text.length || offset > _targetOffset)) {
        setState(() {
          _revealed = true;
          _pageIndex = _pageForOffset(pages, _targetOffset);
          _reconcileFlow();
        });
        _afterPageChanged();
      }
      if (count % 2 == 0) {
        setState(_reconcileFlow);
        await Future<void>.delayed(Duration.zero);
      }
    }
    session.dispose();
    if (!mounted || gen != _paginateGen) return;
    _cache.putPages(sig, pages);
    setState(() {
      _paginationComplete = true;
      if (!_revealed) {
        _revealed = true;
        _pageIndex = _pageForOffset(pages, _targetOffset);
      }
      _reconcileFlow();
    });
    _afterPageChanged();
    // 静默预加载相邻章节：翻到章尾继续滑动时可以“秒进”下一章
    unawaited(_preloadNearbyChapters());
  }

  // ---------- 跨章连页（翻越章界时无缝衔接） ----------

  bool get _isSimulation => widget.prefs.pageMode == PageTurnMode.simulation;

  bool get _isPagerIdle => _isSimulation
      ? (_simKey.currentState?.isIdle ?? true)
      : (_pagerKey.currentState?.isIdle ?? true);

  void _shiftPager(int delta) {
    if (delta == 0) return;
    if (_isSimulation) {
      _simKey.currentState?.shiftPages(delta);
    } else {
      _pagerKey.currentState?.shiftPages(delta.toDouble());
    }
  }

  void _animatePagerNext() {
    if (_isSimulation) {
      _simKey.currentState?.animateNext();
    } else {
      _pagerKey.currentState?.animateNext();
    }
  }

  void _animatePagerPrev() {
    if (_isSimulation) {
      _simKey.currentState?.animatePrev();
    } else {
      _pagerKey.currentState?.animatePrev();
    }
  }

  void _jumpPagerTo(int index) {
    if (_isSimulation) {
      _simKey.currentState?.jumpToIndex(index);
    } else {
      _pagerKey.currentState?.jumpToIndex(index);
    }
  }

  /// 取某章处理后的正文（未加载时返回 null）。
  String? _textOfChapter(int chapter) {
    if (chapter < 0) return null;
    final raw = _cache.getRawText(chapter);
    if (raw == null) return null;
    return _processText(chapter, raw);
  }

  /// 取某章已缓存的分页结果（未分页 / 未加载时返回 null）。
  List<PageSlice>? _cachedPagesOf(int chapter) {
    final text = _textOfChapter(chapter);
    if (text == null) return null;
    return _cache.getPages(_layoutSigFor(chapter, text));
  }

  static String _sliceText(String text, PageSlice p) =>
      text.substring(p.start, p.end <= text.length ? p.end : text.length);

  /// 重建跨章页流：`[上一章最后一页? | 本章全部页 | 下一章全部页?]`。
  /// 若当前页在新流中的下标发生变化，做一次“无动画对齐”
  /// （视觉内容不变，只在静止状态下执行，因此不会打断手势或动画）。
  void _reconcileFlow() {
    final book = _book;
    if (book == null) return;
    if (_pages.isEmpty) {
      _flow = const <_FlowPage>[];
      _flowChapterStart = 0;
      _flowIndex = 0;
      return;
    }
    String? continuationFor(String text, List<PageSlice> pages, int i) {
      if (!widget.prefs.pageTurnContinuation || i <= 0 || i >= pages.length) {
        return null;
      }
      final cur = pages[i];
      if (cur.start <= 0 || cur.start >= text.length) return null;
      if (text.codeUnitAt(cur.start - 1) == 0x0A) return null;
      final prevText = _sliceText(text, pages[i - 1]).trimRight();
      if (prevText.isEmpty) return null;
      final lines = prevText.split('\n');
      for (var k = lines.length - 1; k >= 0; k--) {
        final line = lines[k].trim();
        if (line.isEmpty || line.startsWith(EpubParser.imageMarkerPrefix)) {
          continue;
        }
        return line.length > 26
            ? '…${line.substring(line.length - 26)}'
            : '…$line';
      }
      return null;
    }

    final flow = <_FlowPage>[];
    // 头部：上一章最后一页（用于往回翻的平滑衔接）
    final prevPages = _cachedPagesOf(_chapterIndex - 1);
    final prevText = _textOfChapter(_chapterIndex - 1);
    if (prevPages != null && prevPages.isNotEmpty && prevText != null) {
      flow.add(
        _FlowPage(
          _chapterIndex - 1,
          _sliceText(prevText, prevPages.last),
          prevPages.last.start,
          prevPages.last.blocks,
          continuationFor(prevText, prevPages, prevPages.length - 1),
          prevPages.last.adjustedLineHeight,
        ),
      );
    }
    final head = flow.length;
    // 本章全部页
    final curText = _textOfChapter(_chapterIndex) ?? _chapterText;
    for (var i = 0; i < _pages.length; i++) {
      final p = _pages[i];
      flow.add(
        _FlowPage(
          _chapterIndex,
          _sliceText(curText, p),
          p.start,
          p.blocks,
          continuationFor(curText, _pages, i),
          p.adjustedLineHeight,
        ),
      );
    }
    // 下一章全部页（已预加载时纳入，可以连续向前翻过章界）
    final nextPages = _cachedPagesOf(_chapterIndex + 1);
    final nextText = _textOfChapter(_chapterIndex + 1);
    if (nextPages != null && nextText != null) {
      for (var i = 0; i < nextPages.length; i++) {
        final p = nextPages[i];
        flow.add(
          _FlowPage(
            _chapterIndex + 1,
            _sliceText(nextText, p),
            p.start,
            p.blocks,
            continuationFor(nextText, nextPages, i),
            p.adjustedLineHeight,
          ),
        );
      }
    }
    final newIndex = (head + _pageIndex).clamp(0, flow.length - 1).toInt();
    final delta = newIndex - _flowIndex;
    _flow = flow;
    _flowChapterStart = head;
    _flowIndex = newIndex;
    if (delta != 0) {
      _shiftPager(delta);
    }
  }

  /// 预加载完成后的页流刷新：静止时立即执行，否则等本次滚动结束。
  void _requestFlowExtend() {
    if (!mounted) return;
    if (!_isPagerIdle) {
      _flowDirty = true;
      return;
    }
    setState(_reconcileFlow);
  }

  void _onFlowPageChanged(int flowIdx) {
    _flowIndex = flowIdx;
    final local = flowIdx - _flowChapterStart;
    if (local >= 0 && local < _pages.length) {
      _pendingCross = false;
      setState(() => _pageIndex = local);
      _afterPageChanged();
    } else {
      // 越过章界：先不动数据，让手势 / 动画自然完成，落稳后再落章
      _pendingCross = true;
    }
  }

  /// 滚动 / 动画停止后：处理跨章落章与延后的页流刷新。
  void _onReaderSettled() {
    if (!_pendingCross && !_flowDirty) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (_pendingCross) {
        _commitCross();
      }
      if (_flowDirty && _isPagerIdle) {
        _flowDirty = false;
        setState(_reconcileFlow);
      }
    });
  }

  /// 落章：把“已经翻到的那一页”正式记到相邻章节上（无动画、无重挂载）。
  void _commitCross() {
    _pendingCross = false;
    final book = _book;
    if (book == null) return;
    final local = _flowIndex - _flowChapterStart;
    if (local >= 0 && local < _pages.length) return; // 又翻回本章了
    if (local >= _pages.length) {
      // —— 向前翻入下一章 ——
      final nextIdx = _chapterIndex + 1;
      final nextPages = _cachedPagesOf(nextIdx);
      if (nextPages == null || nextPages.isEmpty) {
        _goToChapter(nextIdx.clamp(0, book.chapterCount - 1), 0);
        return;
      }
      final nextLocal = (local - _pages.length)
          .clamp(0, nextPages.length - 1)
          .toInt();
      setState(() {
        _chapterIndex = nextIdx;
        _pages = nextPages;
        _pageIndex = nextLocal;
        _chapterText = _textOfChapter(nextIdx) ?? _chapterText;
        _layoutSig = _layoutSigFor(nextIdx, _chapterText);
        _revealed = true;
        _paginationComplete = true;
        _reconcileFlow();
      });
      _afterPageChanged();
      unawaited(_preloadChapter(_chapterIndex + 1));
      unawaited(_preloadChapter(_chapterIndex - 1));
    } else {
      // —— 向后翻回上一章（落在最后一页） ——
      final prevIdx = _chapterIndex - 1;
      final prevPages = _cachedPagesOf(prevIdx);
      if (prevPages == null || prevPages.isEmpty) {
        _goToChapter(prevIdx.clamp(0, book.chapterCount - 1), -1);
        return;
      }
      setState(() {
        _chapterIndex = prevIdx;
        _pages = prevPages;
        _pageIndex = prevPages.length - 1;
        _chapterText = _textOfChapter(prevIdx) ?? _chapterText;
        _layoutSig = _layoutSigFor(prevIdx, _chapterText);
        _revealed = true;
        _paginationComplete = true;
        _reconcileFlow();
      });
      _afterPageChanged();
      unawaited(_preloadChapter(_chapterIndex + 1));
      unawaited(_preloadChapter(_chapterIndex - 1));
    }
  }

  // ---------- 滚动阅读的章节流 ----------

  /// 当前接进滚动视图的章节（首章是正在读的章）。
  ///
  /// 只有滚动模式才需要「多章拼接」：把已经预读好的下一章直接塞进同一个
  /// 列表，用户一路往下滑就自然进入下一章，中间不会有跳转、闪屏或卡顿。
  List<_ScrollChapterText> get _scrollChapters {
    if (_scrollFlow.isEmpty) {
      return [_ScrollChapterText(chapter: _chapterIndex, text: _chapterText)];
    }
    // 当前章一定在流里：换章 / 换源后上层会清空流，这里再兜一次底，
    // 避免出现「流里没有当前章」导致定位到错误段落。
    if (!_scrollFlow.any((c) => c.chapter == _chapterIndex)) {
      return [
        _ScrollChapterText(chapter: _chapterIndex, text: _chapterText),
        ..._scrollFlow.where((c) => c.chapter > _chapterIndex),
      ];
    }
    return List<_ScrollChapterText>.of(_scrollFlow);
  }

  /// 复位滚动流（换书 / 跳章 / 换源时调用）。
  void _resetScrollFlow() {
    _scrollFlow
      ..clear()
      ..add(_ScrollChapterText(chapter: _chapterIndex, text: _chapterText));
  }

  /// 把下一章接进滚动流（滚到已加载内容的末尾时自动触发）。
  ///
  /// 只往前接；同一时间最多一个请求在飞，避免用户快速滑动时重复取正文。
  Future<void> _extendScrollFlow() async {
    if (widget.prefs.pageMode != PageTurnMode.scroll) return;
    if (_scrollFlowLoading) return;
    final book = _book;
    if (book == null) return;
    // 流为空时先把「当前章」放进去，否则会出现「只有下一章」的错位。
    if (_scrollFlow.isEmpty) {
      _scrollFlow.add(
        _ScrollChapterText(chapter: _chapterIndex, text: _chapterText),
      );
    }
    final last = _scrollFlow.last.chapter;
    final next = last + 1;
    if (next >= book.chapterCount) return;
    _scrollFlowLoading = true;
    try {
      _content ??= createBookContent(book, widget.store);
      var raw = _cache.getRawText(next);
      raw ??= await _content!.chapterText(next);
      _cache.putRawText(next, raw);
      if (!mounted) return;
      final text = _processText(next, raw);
      if (_scrollFlow.any((c) => c.chapter == next)) return;
      setState(() {
        _scrollFlow.add(_ScrollChapterText(chapter: next, text: text));
      });
    } catch (_) {
      // 取下一章失败就安静停下：用户仍能看到已加载的内容
    } finally {
      _scrollFlowLoading = false;
    }
  }

  /// 把上一章插到滚动流最前面（用户往上滚回首段时自动触发）。
  ///
  /// 与 [_extendScrollFlow] 对称：只有反向滚到已加载内容的最前面才补，
  /// 同一次只补一章，避免一次性把整本书都读进内存。
  Future<void> _prependScrollFlow() async {
    if (widget.prefs.pageMode != PageTurnMode.scroll) return;
    if (_scrollFlowLoading) return;
    final book = _book;
    if (book == null) return;
    if (_scrollFlow.isEmpty) {
      _scrollFlow.add(
        _ScrollChapterText(chapter: _chapterIndex, text: _chapterText),
      );
    }
    final prev = _scrollFlow.first.chapter - 1;
    if (prev < 0) return;
    _scrollFlowLoading = true;
    try {
      _content ??= createBookContent(book, widget.store);
      var raw = _cache.getRawText(prev);
      raw ??= await _content!.chapterText(prev);
      _cache.putRawText(prev, raw);
      if (!mounted) return;
      final text = _processText(prev, raw);
      if (_scrollFlow.any((c) => c.chapter == prev)) return;
      setState(() {
        _scrollFlow.insert(0, _ScrollChapterText(chapter: prev, text: text));
      });
    } catch (_) {
      // 上一章取不到就停在当前章首，不影响已加载内容
    } finally {
      _scrollFlowLoading = false;
    }
  }

  // ---------- 相邻章节预加载 ----------

  /// 按用户配置预加载上一章及后续 `readerPreloadChapters` 章（1~10 章）。
  Future<void> _preloadNearbyChapters() async {
    final anchor = _chapterIndex;
    final ahead = widget.prefs.readerPreloadChapters.clamp(1, 10);
    await _preloadChapter(anchor + 1);
    unawaited(_preloadChapter(anchor - 1));
    for (var step = 2; step <= ahead; step++) {
      if (!mounted || _chapterIndex != anchor) return;
      await _preloadChapter(anchor + step);
    }
  }

  /// 静默预加载相邻章节（文本 + 分页结果），
  /// 这样翻到章尾继续滑动时可以“秒进”下一章，不再出现“顿一下”的等待。
  Future<void> _preloadChapter(int index) async {
    final book = _book;
    if (book == null || index < 0 || index >= book.chapterCount) return;
    if (widget.prefs.pageMode == PageTurnMode.scroll) return;
    if (_viewport.width <= 0) return;
    // 稍作等待，避免与当前章节的首次渲染/分页抢时间
    await Future<void>.delayed(const Duration(milliseconds: 400));
    if (!mounted) return;
    _content ??= createBookContent(book, widget.store);
    var raw = _cache.getRawText(index);
    if (raw == null) {
      try {
        raw = await _content!.chapterText(index);
      } catch (_) {
        return;
      }
      if (!mounted) return;
      _cache.putRawText(index, raw);
    }
    final text = _processText(index, raw);
    final sig = _layoutSigFor(index, text);
    if (!_cache.tryStartPreload(sig)) return;
    try {
      final session = PaginatorSession(
        style: _textStyle,
        size: _bodySize(),
        align: widget.prefs.textJustify ? TextAlign.justify : TextAlign.left,
        paragraphSpacing: widget.prefs.paragraphSpacing,
        imageSizeResolver: _resolveImageSize,
      );
      final pages = <PageSlice>[];
      var offset = 0;
      while (offset < text.length && mounted) {
        final slice = session.nextPage(text, offset);
        pages.add(slice);
        final end = slice.end <= offset ? offset + 1 : slice.end;
        offset = session.skipLeadingNewlines(text, end);
        // 每页让出一次事件循环，避免预加载造成掉帧
        await Future<void>.delayed(Duration.zero);
      }
      session.dispose();
      if (!mounted) return;
      _cache.putPages(sig, pages);
      // 相邻章就绪：并入连页流（翻越章界可以连续进行）
      if (index == _chapterIndex + 1 || index == _chapterIndex - 1) {
        _requestFlowExtend();
      }
    } finally {
      _cache.finishPreload(sig);
    }
  }

  int _pageForOffset(List<PageSlice> pages, int offset) {
    if (pages.isEmpty) return 0;
    for (var i = 0; i < pages.length; i++) {
      if (offset < pages[i].end) return i;
    }
    return pages.length - 1;
  }

  int get _currentOffset =>
      _pages.isEmpty ? 0 : _pages[_pageIndex.clamp(0, _pages.length - 1)].start;

  void _afterPageChanged() {
    _saveProgressSoon();
    final book = _book;
    if (book == null) return;
    final lastChapter = _chapterIndex >= book.chapterCount - 1;
    final lastPage =
        _paginationComplete &&
        _pageIndex >= _pages.length - 1 &&
        _pages.isNotEmpty;
    if (lastChapter && lastPage && !book.finished) {
      widget.store.updateProgress(book.id, finished: true);
      StatsStore.shared?.addFinishedBook();
    }
  }

  void _saveProgressSoon() {
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(milliseconds: 500), _saveProgress);
  }

  void _saveProgress() {
    final book = _book;
    if (book == null || _loading || _error != null) return;
    if (widget.prefs.pageMode == PageTurnMode.scroll) {
      widget.store.updateProgress(
        book.id,
        chapter: _chapterIndex,
        offset: _scrollOffset,
      );
    } else {
      widget.store.updateProgress(
        book.id,
        chapter: _chapterIndex,
        offset: _currentOffset,
      );
    }
  }

  int _scrollOffset = 0;

  // ---------- 翻页 ----------

  void _nextPage() {
    if (widget.prefs.pageMode == PageTurnMode.scroll) {
      _scrollKey.currentState?.scrollPageDown();
      return;
    }
    if (_flowIndex < _flow.length - 1) {
      _animatePagerNext();
    } else if (!_paginationComplete) {
      // 还在分页，稍等
    } else {
      final book = _book;
      if (book != null && _chapterIndex < book.chapterCount - 1) {
        _goToChapter(_chapterIndex + 1, 0);
      } else {
        _toastLate('已经读完最后一章啦 🎉');
      }
    }
  }

  void _prevPage() {
    if (widget.prefs.pageMode == PageTurnMode.scroll) {
      _scrollKey.currentState?.scrollPageUp();
      return;
    }
    if (_flowIndex > 0) {
      _animatePagerPrev();
    } else if (_chapterIndex > 0) {
      _goToChapter(_chapterIndex - 1, -1);
    }
  }

  void _toastLate(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message),
        duration: const Duration(seconds: 1),
        behavior: SnackBarBehavior.floating,
        width: 220,
      ),
    );
  }

  // ---------- 界面 ----------

  void _toggleBars() {
    setState(() => _barsVisible = !_barsVisible);
    if (_barsVisible) _scheduleHide();
  }

  void _scheduleHide() {
    _hideTimer?.cancel();
    _hideTimer = Timer(const Duration(seconds: 4), () {
      if (mounted && _barsVisible) setState(() => _barsVisible = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    final viewPad = MediaQuery.viewPaddingOf(context);
    _safeTop = viewPad.top;
    _safeBottom = viewPad.bottom;
    final bg = widget.prefs.readerBg;
    return Scaffold(
      resizeToAvoidBottomInset: false,
      backgroundColor: bg.color,
      body: Stack(
        children: [
          Positioned.fill(
            child: LayoutBuilder(
              builder: (context, constraints) {
                _maybeRelayout(constraints);
                return _buildContent(context, bg);
              },
            ),
          ),
          if (widget.prefs.readerBrightnessGesture)
            Positioned(
              left: 0,
              top: 64,
              bottom: 64,
              width: 34,
              child: GestureDetector(
                behavior: HitTestBehavior.translucent,
                onVerticalDragUpdate: (d) {
                  final cur = widget.prefs.readerBrightnessFollowSystem
                      ? 0.5
                      : widget.prefs.readerBrightness;
                  final next = (cur - d.delta.dy / 360.0).clamp(0.05, 1.0);
                  widget.prefs.setReaderBrightness(next);
                  unawaited(NativeBridge.setScreenBrightness(next));
                  _brightnessOsdTimer?.cancel();
                  setState(() => _brightnessOsd = next);
                  _brightnessOsdTimer = Timer(
                    const Duration(milliseconds: 900),
                    () {
                      if (mounted) setState(() => _brightnessOsd = null);
                    },
                  );
                },
              ),
            ),
          if (_brightnessOsd != null)
            Center(
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 18,
                  vertical: 10,
                ),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.72),
                  borderRadius: BorderRadius.circular(14),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(
                      Icons.brightness_6_rounded,
                      color: Colors.white,
                      size: 18,
                    ),
                    const SizedBox(width: 8),
                    Text(
                      '亮度 ${(_brightnessOsd! * 100).round()}%',
                      style: const TextStyle(color: Colors.white, fontSize: 13),
                    ),
                  ],
                ),
              ),
            ),
          if (widget.prefs.customBackgroundPath.isNotEmpty)
            Positioned.fill(
              child: IgnorePointer(
                child: Opacity(
                  opacity: widget.prefs.customBackgroundOpacity.clamp(
                    0.08,
                    0.85,
                  ),
                  child: Image.file(
                    File(widget.prefs.customBackgroundPath),
                    fit: BoxFit.cover,
                    errorBuilder: (_, _, _) => const SizedBox.shrink(),
                  ),
                ),
              ),
            ),
          _buildTopBar(bg),
          _buildBottomBar(bg),
          if (_autoReadActive && !_barsVisible)
            Positioned(
              left: 20,
              right: 20,
              bottom: 24,
              child: SafeArea(
                top: false,
                child: Center(
                  child: Material(
                    color: Theme.of(context).colorScheme.inverseSurface,
                    borderRadius: BorderRadius.circular(24),
                    elevation: 6,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 4,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          IconButton(
                            tooltip: '放慢',
                            icon: Icon(
                              Icons.remove_rounded,
                              color: Theme.of(context)
                                  .colorScheme
                                  .onInverseSurface,
                            ),
                            onPressed: () {
                              widget.prefs.setAutoReadSpeed(
                                widget.prefs.autoReadSpeed + 1,
                              );
                              _restartAutoReadTimer();
                            },
                          ),
                          Text(
                            '自动 ${widget.prefs.autoReadSpeed.round()}s/页',
                            style: TextStyle(
                              color: Theme.of(context)
                                  .colorScheme
                                  .onInverseSurface,
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          IconButton(
                            tooltip: '加快',
                            icon: Icon(
                              Icons.add_rounded,
                              color: Theme.of(context)
                                  .colorScheme
                                  .onInverseSurface,
                            ),
                            onPressed: () {
                              widget.prefs.setAutoReadSpeed(
                                widget.prefs.autoReadSpeed - 1,
                              );
                              _restartAutoReadTimer();
                            },
                          ),
                          TextButton(
                            onPressed: _toggleAutoRead,
                            child: Text(
                              '停止',
                              style: TextStyle(
                                color: Theme.of(context)
                                    .colorScheme
                                    .inversePrimary,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          // 朗读控制条（朗读时悬浮在底部，位于底栏之上）
          if (_ttsActive)
            Positioned(
              left: 12,
              right: 12,
              bottom: _barsVisible ? 168 : 24,
              child: SafeArea(
                top: false,
                child: TtsBar(
                  service: _tts,
                  onPrev: _ttsPrev,
                  onNext: _ttsNext,
                  onToggle: _toggleTts,
                  onStop: _stopTts,
                  onSleepTimer: _showTtsTimerSheet,
                  onOpenSettings: _showTtsSettings,
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildContent(BuildContext context, ReaderBg bg) {
    if (_loading) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            CircularProgressIndicator(
              color: Theme.of(context).colorScheme.primary,
            ),
            const SizedBox(height: 14),
            Text(
              '加载中…',
              style: TextStyle(
                color: bg.textColor.withValues(alpha: .6),
                fontSize: 12,
              ),
            ),
          ],
        ),
      );
    }
    final error = _error;
    if (error != null) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.sentiment_dissatisfied_rounded,
              size: 46,
              color: bg.textColor.withValues(alpha: .5),
            ),
            const SizedBox(height: 12),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 32),
              child: Text(
                error,
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: bg.textColor.withValues(alpha: .7),
                  height: 1.5,
                ),
              ),
            ),
            const SizedBox(height: 18),
            Wrap(
              alignment: WrapAlignment.center,
              spacing: 10,
              runSpacing: 8,
              children: [
                OutlinedButton.icon(
                  onPressed: () => Navigator.of(context).pop(),
                  icon: const Icon(Icons.arrow_back_rounded),
                  label: const Text('返回'),
                ),
                if (_book?.format == BookFormat.online)
                  OutlinedButton.icon(
                    onPressed: _showSourceSwitch,
                    icon: const Icon(Icons.swap_horiz_rounded),
                    label: const Text('换源'),
                  ),
                FilledButton.icon(
                  onPressed: () => _loadChapter(revealBars: true),
                  icon: const Icon(Icons.refresh_rounded),
                  label: const Text('重试'),
                ),
              ],
            ),
          ],
        ),
      );
    }
    if (_chapterText.isEmpty) {
      return Center(
        child: Text(
          '这一章没有内容',
          style: TextStyle(color: bg.textColor.withValues(alpha: .6)),
        ),
      );
    }

    final book = _book;
    if (book != null &&
        (book.mangaMode ||
            book.bookType == 2 ||
            MangaReaderView.isMangaChapter(_chapterText))) {
      final urls = MangaReaderView.extractImageUrls(_chapterText);
      final chapterRef = _chapterIndex < book.chapters.length
          ? book.chapters[_chapterIndex]
          : null;
      final chapterHref = chapterRef?.href ?? '';
      final activeSource = book.sourceUrl == null
          ? null
          : SourceStore.shared?.byUrl(book.sourceUrl!);
      return MangaReaderView(
        images: urls,
        source: activeSource,
        chapterUrl: chapterHref,
        headers: activeSource == null
            ? const {}
            : OnlineBookService.buildSourceImageHeaders(
                activeSource,
                refererUrl: chapterHref,
              ),
        chapterTitle: chapterRef?.title ?? '',
        initialPage: _targetOffset,
        onPageChanged: (page) {
          widget.store.updateProgress(
            book.id,
            chapter: _chapterIndex,
            offset: page,
          );
        },
        onSwitchSource: book.format == BookFormat.online
            ? _showSourceSwitch
            : null,
        onPrevChapter: () => _goToChapter(_chapterIndex - 1, 0),
        onNextChapter: () => _goToChapter(_chapterIndex + 1, 0),
        onShowChapters: _showChapterSheet,
        onExitMangaMode: () => Navigator.of(context).maybePop(),
      );
    }

    final mode = widget.prefs.pageMode;
    final chapter =
        (book != null &&
            _chapterIndex >= 0 &&
            _chapterIndex < book.chapters.length)
        ? book.chapters[_chapterIndex]
        : null;

    final darkPaper =
        ThemeData.estimateBrightnessForColor(bg.color) == Brightness.dark;
    final align = widget.prefs.textJustify ? TextAlign.justify : TextAlign.left;
    final ttsRange = _activeHighlightRange;
    Widget reader;
    if (mode == PageTurnMode.scroll) {
      reader = _ScrollReader(
        key: _scrollKey,
        namePattern: widget.prefs.xrayHighlight ? _xray?.pattern : null,
        nameColor: Theme.of(context).colorScheme.primary,
        ttsRange: ttsRange,
        annotationsForChapter: _annotations.forChapter,
        darkPaper: darkPaper,
        textAlign: align,
        chapters: _scrollChapters,
        style: _textStyle,
        marginLeft: _effectiveMarginLeft,
        marginRight: _effectiveMarginRight,
        topReserve: _topReserve,
        bottomReserve: _bottomReserve,
        initialChapter: _chapterIndex,
        initialOffset: _targetOffset,
        paragraphGap: widget.prefs.paragraphSpacing,
        imageDir: _imageDir,
        onPositionChanged: (chapter, offset) {
          _scrollOffset = offset;
          if (chapter != _chapterIndex) {
            // 滚动已越过章界：同步章节号（页眉 / 目录 / 进度 / 朗读都跟着变），
            // 但**不重建**正文，视觉上完全无缝。
            final crossed = _scrollFlow
                .where((c) => c.chapter == chapter)
                .toList();
            setState(() {
              _chapterIndex = chapter;
              _targetOffset = offset;
              _pages = [];
              if (crossed.isNotEmpty) _chapterText = crossed.first.text;
            });
          }
          _saveProgressSoon();
        },
        onNeedNext: _extendScrollFlow,
        onNeedPrev: _prependScrollFlow,
        onToggleBars: _toggleBars,
        onLongPressParagraph: (ch, offset, text) => _openAnnotationSheet(
          chapterIndex: ch,
          startOffset: offset,
          endOffset: offset + text.length,
          selectedText: text,
        ),
      );
      // 首次进入滚动模式时把下一章先接上，用户滑到底不用等加载。
      if (_scrollFlow.length <= 1) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _extendScrollFlow();
        });
      }
    } else if (!_revealed || _pages.isEmpty) {
      reader = Center(
        child: SizedBox(
          width: 26,
          height: 26,
          child: CircularProgressIndicator(
            strokeWidth: 2.4,
            color: Theme.of(context).colorScheme.primary,
          ),
        ),
      );
    } else if (mode == PageTurnMode.simulation) {
      reader = SimulationTurnView(
        key: _simKey,
        itemCount: _flow.length,
        initialPage: _flowChapterStart + _pageIndex,
        backdrop: bg.color,
        onPageChanged: _onFlowPageChanged,
        onSettled: _onReaderSettled,
        onBeyondNext: () {
          if (_paginationComplete) {
            _nextPage();
          }
        },
        onBeyondPrev: _prevPage,
        onToggleBars: _toggleBars,
        onLongPress: _openAnnotationForCurrentPage,
        onLongPressAt: _openAnnotationAt,
        itemBuilder: (context, index) {
          final fp = _flow[index];
          return _buildFlowPageCanvas(
            fp: fp,
            backdrop: bg.color,
            darkPaper: darkPaper,
            nameColor: Theme.of(context).colorScheme.primary,
          );
        },
      );
    } else {
      // 页面全屏出血（文字左右边距在页面内部实现），翻页动画才能像
      // 阅读 3.0 一样覆盖到屏幕最左 / 最右边缘，两侧不留静止的空白缝。
      reader = _PagedReader(
        key: _pagerKey,
        namePattern: widget.prefs.xrayHighlight ? _xray?.pattern : null,
        nameColor: Theme.of(context).colorScheme.primary,
        ttsRange: ttsRange,
        annotationsForChapter: _annotations.forChapter,
        darkPaper: darkPaper,
        pages: _flow,
        style: _textStyle,
        backdrop: bg.color,
        marginLeft: _effectiveMarginLeft,
        marginRight: _effectiveMarginRight,
        initialPage: _flowChapterStart + _pageIndex,
        mode: mode,
        topReserve: _topReserve,
        bottomReserve: _bottomReserve,
        imageDir: _imageDir,
        textAlign: align,
        onPageChanged: _onFlowPageChanged,
        onSettled: _onReaderSettled,
        onBeyondNext: () {
          if (_paginationComplete) {
            _nextPage();
          }
        },
        onBeyondPrev: _prevPage,
        onToggleBars: _toggleBars,
        onLongPress: _openAnnotationForCurrentPage,
        onLongPressAt: _openAnnotationAt,
        clickActions: widget.prefs.clickActions,
        onPrevChapter: () => _goToChapter(_chapterIndex - 1, 0),
        onNextChapter: () => _goToChapter(_chapterIndex + 1, 0),
      );
    }

    final footColor = bg.textColor.withValues(alpha: .45);
    final footStyle = TextStyle(fontSize: 11, color: footColor);
    return Stack(
      children: [
        Positioned.fill(child: reader),
        // 页眉：章节名（呼出菜单时自动隐藏，避免与菜单叠字；可在设置里关闭）
        if (widget.prefs.readerHeaderVisible)
          Positioned(
            left: _effectiveMarginLeft,
            right: _effectiveMarginRight,
            top: (_topReserve - 22).clamp(
              widget.prefs.readerHideStatusBar ? 2.0 : _safeTop + 2.0,
              200.0,
            ),
            child: AnimatedOpacity(
              opacity: _barsVisible ? 0 : 1,
              duration: const Duration(milliseconds: 180),
              child: Text(
                chapter?.title ?? '',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11,
                  color: bg.textColor.withValues(alpha: .45),
                ),
              ),
            ),
          ),
        // 页脚：页码 / 进度（呼出菜单时自动隐藏；可在设置里关闭）
        if (widget.prefs.readerFooterVisible)
          Positioned(
            left: _effectiveMarginLeft,
            right: _effectiveMarginRight,
            bottom: (_bottomReserve - 24).clamp(_safeBottom + 4.0, 200.0),
            child: AnimatedOpacity(
              opacity: _barsVisible ? 0 : 1,
              duration: const Duration(milliseconds: 180),
              child: Row(
                children: [
                  // 左下：时间
                  Expanded(child: Text(_clock, style: footStyle)),
                  // 中：页码 · 进度
                  Expanded(
                    child: Text(
                      mode == PageTurnMode.scroll || _pages.isEmpty
                          ? '${(progress * 100).toStringAsFixed(1)}%'
                          : '${_pageIndex + 1} / ${_pages.length}  ·  ${(progress * 100).toStringAsFixed(1)}%',
                      textAlign: TextAlign.center,
                      style: footStyle,
                    ),
                  ),
                  // 右下：电量
                  Expanded(
                    child: Align(
                      alignment: Alignment.centerRight,
                      child: BatteryBadge(
                        level: _batteryLevel,
                        charging: _batteryCharging,
                        color: footColor,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }

  /// 当前章节内阅读进度（0~1），用于底部进度条拖动。
  double get _chapterProgress {
    if (widget.prefs.pageMode == PageTurnMode.scroll) {
      if (_chapterText.isEmpty) return 0;
      return (_scrollOffset / _chapterText.length).clamp(0.0, 1.0);
    }
    if (_pages.isEmpty) return 0;
    if (_pages.length <= 1) return 1;
    return (_pageIndex / (_pages.length - 1)).clamp(0.0, 1.0);
  }

  /// 全书进度（0~1）。
  double get progress {
    final book = _book;
    if (book == null ||
        book.chapters.isEmpty ||
        _chapterIndex < 0 ||
        _chapterIndex >= book.chapters.length) {
      return book?.progress ?? 0;
    }
    final chapter = book.chapters[_chapterIndex];
    final chapterChars = chapter.charCount > 0
        ? chapter.charCount
        : _chapterText.length;
    final local = widget.prefs.pageMode == PageTurnMode.scroll
        ? (chapterChars > 0
              ? (_scrollOffset / chapterChars).clamp(0.0, 1.0)
              : 0.0)
        : (chapterChars > 0 && _pages.isNotEmpty
              ? (_currentOffset / chapterChars).clamp(0.0, 1.0)
              : 0.0);
    return ((_chapterIndex + local) / book.chapterCount).clamp(0.0, 1.0);
  }

  /// 当前章节的来源网址（在线书）；无则 null。
  ///
  /// 用途：用户想核对/分享正文出处时，可直接用浏览器打开原始页面。
  String? get _currentChapterUrl {
    final book = _book;
    if (book == null || book.format != BookFormat.online) return null;
    if (_chapterIndex < 0 || _chapterIndex >= book.chapters.length) return null;
    final href = book.chapters[_chapterIndex].href?.trim();
    if (href == null || href.isEmpty) return null;
    return href;
  }

  static String? _sanitizeBrowserUrl(String? raw, {String? base}) {
    if (raw == null) return null;
    var s = raw.trim();
    if (s.isEmpty) return null;
    // 剥离 Legado 书源 URL 尾部的请求配置 JSON（如 `url,{"method":"POST"}`）
    final optIdx = s.indexOf(',{');
    if (optIdx > 0) {
      s = s.substring(0, optIdx).trim();
    }
    if (s.isEmpty) return null;
    Uri? uri = Uri.tryParse(s);
    if (uri != null &&
        !uri.hasScheme &&
        base != null &&
        base.trim().isNotEmpty) {
      final baseUri = Uri.tryParse(base.trim());
      if (baseUri != null && baseUri.hasScheme) {
        uri = baseUri.resolveUri(uri);
      }
    }
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
      return null;
    }
    return uri.toString();
  }

  /// 当前章节适合交给系统浏览器打开的完整原网页地址（依次回落：本章地址 → 书籍详情页 → 书源首页）。
  String? get _browserSourceUrl {
    final book = _book;
    if (book == null || book.format != BookFormat.online) return null;
    final base = book.path.trim().isNotEmpty ? book.path : book.sourceUrl;
    return _sanitizeBrowserUrl(_currentChapterUrl, base: base) ??
        _sanitizeBrowserUrl(book.path, base: book.sourceUrl) ??
        _sanitizeBrowserUrl(book.sourceUrl);
  }

  /// 用系统浏览器打开「本章来源网址」。
  Future<void> _openChapterSource() async {
    final url = _browserSourceUrl;
    if (url == null) {
      _toastLate('该章节暂无可跳转的网页来源地址');
      return;
    }
    final ok = await launchUrlString(url);
    if (!mounted) return;
    if (!ok) {
      // 浏览器不可用时至少让用户能复制链接
      await Clipboard.setData(ClipboardData(text: url));
      if (!mounted) return;
      _toastLate('没有可用的浏览器，链接已复制');
    }
  }

  /// 离线缓存：把整本（在线书）提前抓下来，断网也能读（接入全局缓存管理队列）。
  Future<void> _downloadWholeBook() async {
    final book = _book;
    if (book == null || book.format != BookFormat.online) return;
    if (_downloadManager.isBookRunning(book.id)) {
      // 已在下载：再点一次 = 暂停
      _downloadManager.pauseBook(book.id);
      _toastLate('已暂停缓存，可在「缓存管理」继续或查看详情');
      return;
    }
    final store = widget.store;
    final result = await _downloadManager.startBookDownload(book, store);
    if (!mounted) return;
    final st = _downloadManager.stateFor(book);
    final ok = st.cachedCount;
    _toastLate(
      result.cancelled
          ? '已暂停缓存（已存 $ok/${book.chapterCount} 章，可随时继续）'
          : result.failed == 0
          ? '整本已缓存（$ok 章），断网也能读啦'
          : '已缓存 $ok 章，${result.failed} 章失败（可在缓存管理重试）',
    );
  }

  Widget _buildFlowPageCanvas({
    required _FlowPage fp,
    required Color backdrop,
    required bool darkPaper,
    required Color nameColor,
  }) {
    final align = widget.prefs.textJustify ? TextAlign.justify : TextAlign.left;
    return Container(
      color: backdrop,
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          _effectiveMarginLeft,
          _topReserve,
          _effectiveMarginRight,
          _bottomReserve,
        ),
        child: SizedBox.expand(
          child: _PageContentView(
            page: fp,
            style: _textStyle,
            color: nameColor,
            pattern: widget.prefs.xrayHighlight ? _xray?.pattern : null,
            annotations: _annotations.forChapter(fp.chapter),
            ttsRange:
                _activeHighlightRange is ({int chapter, int start, int end}) &&
                    _activeHighlightRange!.chapter == fp.chapter
                ? (
                    start: _activeHighlightRange!.start,
                    end: _activeHighlightRange!.end,
                  )
                : null,
            darkPaper: darkPaper,
            imageDir: _imageDir,
            textAlign: align,
          ),
        ),
      ),
    );
  }

  /// 根据手指长按的屏幕坐标命中对应段落（修复此前永远只选最上面一段的问题）。
  void _openAnnotationAt(Offset localPos) {
    if (_flow.isEmpty) return;
    final idx = _flowIndex.clamp(0, _flow.length - 1);
    final fp = _flow[idx];
    final contReserve =
        widget.prefs.pageTurnContinuation && fp.continuationHint != null
        ? 18.0
        : 0.0;
    final targetY = localPos.dy - _topReserve - contReserve;
    final width = _contentWidth.clamp(60.0, 4000.0).toDouble();
    final align = widget.prefs.textJustify ? TextAlign.justify : TextAlign.left;

    final paragraphs =
        <({int startOffset, String text, double top, double bottom})>[];
    var y = 0.0;
    final effectiveStyle = fp.adjustedLineHeight != null
        ? _textStyle.copyWith(height: fp.adjustedLineHeight)
        : _textStyle;
    if (fp.blocks.isNotEmpty) {
      for (var i = 0; i < fp.blocks.length; i++) {
        final b = fp.blocks[i];
        switch (b) {
          case PageImageBlock(:final height):
            y += height + 8.0;
          case PageTextBlock(:final start, :final text, :final bottomGap):
            final painter = TextPainter(
              text: TextSpan(text: text, style: effectiveStyle),
              textDirection: TextDirection.ltr,
              textAlign: align,
              textScaler: TextScaler.noScaling,
            )..layout(maxWidth: width);
            final h = painter.height;
            painter.dispose();
            final trimmed = text.trim();
            if (trimmed.isNotEmpty &&
                !trimmed.startsWith(EpubParser.imageMarkerPrefix)) {
              paragraphs.add((
                startOffset: start,
                text: trimmed,
                top: y,
                bottom: y + h,
              ));
            }
            y += h + (i + 1 < fp.blocks.length ? bottomGap : 0.0);
        }
      }
    } else {
      final lines = fp.text.split('\n');
      var rel = 0;
      for (final line in lines) {
        final measureText = line.isEmpty ? ' ' : line;
        final painter = TextPainter(
          text: TextSpan(text: measureText, style: _textStyle),
          textDirection: TextDirection.ltr,
          textAlign: align,
          textScaler: TextScaler.noScaling,
        )..layout(maxWidth: width);
        final h = painter.height;
        painter.dispose();
        final trimmed = line.trim();
        if (trimmed.isNotEmpty &&
            !trimmed.startsWith(EpubParser.imageMarkerPrefix)) {
          paragraphs.add((
            startOffset: fp.startOffset + rel,
            text: trimmed,
            top: y,
            bottom: y + h,
          ));
        }
        rel += line.length + 1;
        y += h;
      }
    }

    if (paragraphs.isEmpty) {
      _openAnnotationForCurrentPage();
      return;
    }

    var best = paragraphs.first;
    var bestDist = double.infinity;
    for (final p in paragraphs) {
      if (targetY >= p.top && targetY <= p.bottom) {
        best = p;
        break;
      }
      final dist = targetY < p.top ? (p.top - targetY) : (targetY - p.bottom);
      if (dist < bestDist) {
        bestDist = dist;
        best = p;
      }
    }

    _openAnnotationSheet(
      chapterIndex: fp.chapter,
      startOffset: best.startOffset,
      endOffset: best.startOffset + best.text.length,
      selectedText: best.text,
    );
  }

  /// 长按当前分页打开划线 / 批注 / 金句卡片 / 问小樱动作面板。
  void _openAnnotationForCurrentPage() {
    if (_flow.isEmpty) return;
    final idx = _flowIndex.clamp(0, _flow.length - 1);
    final fp = _flow[idx];
    final lines = fp.text.split('\n');
    var relStart = 0;
    var chosen = '';
    for (final line in lines) {
      final trimmed = line.trim();
      if (!trimmed.startsWith(EpubParser.imageMarkerPrefix) &&
          trimmed.length >= 6) {
        chosen = trimmed;
        break;
      }
      relStart += line.length + 1;
    }
    if (chosen.isEmpty) {
      chosen = fp.text
          .replaceAll(RegExp('\u0001IMG:[^\u0001]*\u0001'), '［插图］')
          .trim();
      relStart = 0;
    }
    if (chosen.isEmpty) return;
    _openAnnotationSheet(
      chapterIndex: fp.chapter,
      startOffset: fp.startOffset + relStart,
      endOffset: fp.startOffset + relStart + chosen.length,
      selectedText: chosen,
    );
  }

  void _openAnnotationSheet({
    required int chapterIndex,
    required int startOffset,
    required int endOffset,
    required String selectedText,
  }) {
    final book = _book;
    if (book == null || selectedText.trim().isEmpty) return;
    final chTitle = chapterIndex >= 0 && chapterIndex < book.chapters.length
        ? book.chapters[chapterIndex].title
        : '第 ${chapterIndex + 1} 章';
    final askAi = widget.onAskAi ?? ReaderPage.defaultAskAiHandler;
    // 先弹出 Legado 风格文本操作栏（支持自由划选词句、复制、查词典、一键净化、书内搜索、划线批注、从此处朗读）
    var selStart = 0;
    var selEnd = selectedText.length;
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheetState) {
          final isCustomSelection =
              selStart > 0 || selEnd < selectedText.length;
          final rawSlice =
              (selStart >= 0 &&
                  selEnd > selStart &&
                  selEnd <= selectedText.length)
              ? selectedText.substring(selStart, selEnd).trim()
              : '';
          final activeText = rawSlice.isNotEmpty
              ? rawSlice
              : selectedText.trim();
          final activeStart = isCustomSelection && rawSlice.isNotEmpty
              ? startOffset + selStart
              : startOffset;
          final activeEnd = isCustomSelection && rawSlice.isNotEmpty
              ? startOffset + selEnd
              : endOffset;
          final scheme = Theme.of(ctx).colorScheme;

          return SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Text(
                        isCustomSelection
                            ? '已选 ${activeText.length} 字'
                            : '长按或拖动文字可精挑词句',
                        style: TextStyle(
                          fontSize: 12,
                          color: scheme.onSurfaceVariant,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                      const Spacer(),
                      if (isCustomSelection)
                        TextButton(
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                          ),
                          onPressed: () => setSheetState(() {
                            selStart = 0;
                            selEnd = selectedText.length;
                          }),
                          child: const Text('重选整段'),
                        ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Container(
                    width: double.infinity,
                    constraints: const BoxConstraints(maxHeight: 140),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                    decoration: BoxDecoration(
                      color: scheme.surfaceContainerHighest.withValues(
                        alpha: 0.45,
                      ),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: SingleChildScrollView(
                      child: SelectableText(
                        selectedText,
                        style: const TextStyle(fontSize: 14, height: 1.6),
                        onSelectionChanged: (selection, _) {
                          if (selection.isCollapsed) return;
                          final s = selection.start.clamp(
                            0,
                            selectedText.length,
                          );
                          final e = selection.end.clamp(0, selectedText.length);
                          if (e > s && (s != selStart || e != selEnd)) {
                            setSheetState(() {
                              selStart = s;
                              selEnd = e;
                            });
                          }
                        },
                      ),
                    ),
                  ),
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      ActionChip(
                        avatar: const Icon(
                          Icons.auto_awesome_rounded,
                          size: 16,
                        ),
                        label: const Text('问 AI'),
                        onPressed: () {
                          Navigator.pop(ctx);
                          _openBookAskSheet(initialQuote: activeText);
                        },
                      ),
                      ActionChip(
                        avatar: const Icon(Icons.copy_rounded, size: 16),
                        label: const Text('复制'),
                        onPressed: () {
                          Clipboard.setData(ClipboardData(text: activeText));
                          Navigator.pop(ctx);
                          _toastLate('已复制选中内容');
                        },
                      ),
                      ActionChip(
                        avatar: const Icon(
                          Icons.cleaning_services_rounded,
                          size: 16,
                        ),
                        label: const Text('一键净化'),
                        onPressed: () async {
                          Navigator.pop(ctx);
                          await ReplaceRuleStore.shared.upsert(
                            ReplaceRule(
                              id: ReplaceRule.newId(),
                              name:
                                  '净化 ${activeText.substring(0, activeText.length.clamp(0, 10))}',
                              pattern: activeText,
                              replacement: '',
                              isRegex: false,
                              scope: book.title,
                            ),
                          );
                          _toastLate('已加入净化规则并重新加载');
                          unawaited(_loadChapter());
                        },
                      ),
                      ActionChip(
                        avatar: const Icon(Icons.menu_book_rounded, size: 16),
                        label: const Text('查词典'),
                        onPressed: () {
                          Navigator.pop(ctx);
                          final word = activeText.length > 16
                              ? activeText.substring(0, 16)
                              : activeText;
                          showDictLookupSheet(context, word);
                        },
                      ),
                      ActionChip(
                        avatar: const Icon(Icons.edit_note_rounded, size: 16),
                        label: const Text('划线批注'),
                        onPressed: () {
                          Navigator.pop(ctx);
                          showReaderAnnotationActionSheet(
                            context,
                            bookId: book.id,
                            bookTitle: book.title,
                            author: book.author,
                            chapterIndex: chapterIndex,
                            chapterTitle: chTitle,
                            startOffset: activeStart,
                            endOffset: activeEnd,
                            selectedText: activeText,
                            store: _annotations,
                            onAskAi: askAi == null
                                ? null
                                : (excerpt) => askAi(
                                    context,
                                    bookId: book.id,
                                    bookTitle: book.title,
                                    chapterTitle: chTitle,
                                    excerpt: excerpt,
                                  ),
                          );
                        },
                      ),
                      ActionChip(
                        avatar: const Icon(Icons.search_rounded, size: 16),
                        label: const Text('书内搜索'),
                        onPressed: () {
                          Navigator.pop(ctx);
                          unawaited(_openBookSearch());
                        },
                      ),
                      ActionChip(
                        avatar: const Icon(
                          Icons.record_voice_over_rounded,
                          size: 16,
                        ),
                        label: const Text('从此朗读'),
                        onPressed: () {
                          Navigator.pop(ctx);
                          unawaited(_startTts());
                        },
                      ),
                    ],
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  void _showAnnotationsSheet() {
    final book = _book;
    if (book == null) return;
    showBookAnnotationsSheet(
      context,
      book: book,
      store: _annotations,
      onJump: (chapter, offset) => _jumpToWithFlash(chapter, offset),
      onExportImport: () => unawaited(
        showBookNotesPortabilitySheet(
          context,
          book: book,
          annotationStore: _annotations,
        ),
      ),
    );
  }

  Future<void> _openEpubOriginal() async {
    final book = _book;
    if (book == null) return;
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => EpubDocumentPage(
          book: book,
          store: widget.store,
          prefs: widget.prefs,
          chapter: _chapterIndex,
        ),
      ),
    );
    if (mounted) {
      _chapterIndex = book.safeChapterIndex;
      _targetOffset = 0;
      _loadChapter();
    }
  }

  Future<void> _openBookSearch() async {
    final book = _book;
    if (book == null) return;
    final picked = await Navigator.of(context)
        .push<({int chapter, int offset})>(
          MaterialPageRoute(
            builder: (_) => LibrarySearchPage(
              store: widget.store,
              prefs: widget.prefs,
              onlyBook: book,
              returnSelection: true,
            ),
          ),
        );
    if (picked != null && mounted) {
      _jumpToWithFlash(picked.chapter, picked.offset);
    }
  }

  String? _currentSourceDisplayName(Book? book) {
    if (book == null || book.format != BookFormat.online) return null;
    final url = book.sourceUrl?.trim() ?? '';
    if (url.isEmpty) return null;
    final src = SourceStore.shared?.byUrl(url);
    if (src != null && src.bookSourceName.trim().isNotEmpty) {
      return src.bookSourceName.trim();
    }
    final host = Uri.tryParse(url)?.host ?? '';
    return host.isNotEmpty ? host : url;
  }

  Widget _buildTopBar(ReaderBg bg) {
    final book = _book;
    return ReaderTopBar(
      visible: _barsVisible,
      bg: bg,
      frosted: widget.prefs.frostedGlass,
      book: book,
      chapterIndex: _chapterIndex,
      offlineProgress: _offlineProgress,
      currentChapterUrl: _currentChapterUrl,
      annotationCount: _annotations.highlightsAndNotes.length,
      sourceName: _currentSourceDisplayName(book),
      onBack: () => Navigator.of(context).maybePop(),
      onShowXray: _showXraySheet,
      onShowAnnotations: _showAnnotationsSheet,
      onShowChapters: _showChapterSheet,
      onSearchBook: _openBookSearch,
      onOpenEpubOriginal: book?.format == BookFormat.epub
          ? _openEpubOriginal
          : null,
      onDownloadWholeBook: book?.format == BookFormat.online
          ? _downloadWholeBook
          : null,
      onShowSourceSwitch: book?.format == BookFormat.online
          ? _showSourceSwitch
          : null,
      onOpenChapterSource: _browserSourceUrl != null
          ? _openChapterSource
          : null,
      onAskBook: _openBookAskSheet,
      onShowMore: _showMoreOperationsSheet,
    );
  }

  void _openBookAskSheet({String initialQuote = ''}) {
    final book = _book;
    if (book == null) return;
    unawaited(
      showBookAskSheet(
        context,
        store: widget.store,
        book: book,
        prefs: widget.prefs,
        currentChapterIndex: _chapterIndex,
        currentCharOffset: _currentOffset,
        currentChapterText: _chapterText,
        initialQuote: initialQuote,
        annotationStore: _annotations,
        onJumpToChapter: (ch, offset) => _jumpToWithFlash(ch, offset),
      ),
    );
  }

  Widget _buildBottomBar(ReaderBg bg) {
    final book = _book;
    final isScroll = widget.prefs.pageMode == PageTurnMode.scroll;
    return ReaderBottomBar(
      visible: _barsVisible,
      bg: bg,
      frosted: widget.prefs.frostedGlass,
      book: book,
      chapterIndex: _chapterIndex,
      progress: _chapterProgress,
      chapterPageIndex: isScroll ? null : _pageIndex,
      chapterPageCount: isScroll || _pages.isEmpty ? null : _pages.length,
      chapterProgressMode: true,
      ttsActive: _ttsActive,
      autoReadActive: _autoReadActive,
      onPrevChapter: () => _goToChapter(_chapterIndex - 1, 0),
      onNextChapter: () => _goToChapter(_chapterIndex + 1, 0),
      onShowChapters: _showChapterSheet,
      onShowBookmarks: _showBookmarkSheet,
      onStartTts: _startTts,
      onShowSettings: _showSettingsSheet,
      onJumpProgress: _jumpToChapterProgress,
      onToggleNightMode: widget.prefs.toggleReaderNight,
      onToggleAutoRead: _toggleAutoRead,
      onShowSourceSwitch: book?.format == BookFormat.online
          ? _showSourceSwitch
          : null,
    );
  }

  void _syncBrightnessAndOrientation() {
    if (widget.prefs.readerBrightnessFollowSystem) {
      unawaited(NativeBridge.setScreenBrightness(null));
    } else {
      unawaited(
        NativeBridge.setScreenBrightness(widget.prefs.readerBrightness),
      );
    }
    unawaited(
      NativeBridge.setScreenOrientation(widget.prefs.readerOrientation),
    );
  }

  void _toggleAutoRead() {
    if (_autoReadActive) {
      _autoReadTimer?.cancel();
      _autoReadTimer = null;
      setState(() => _autoReadActive = false);
      return;
    }
    setState(() {
      _autoReadActive = true;
      _barsVisible = false;
    });
    _restartAutoReadTimer();
  }

  void _restartAutoReadTimer() {
    _autoReadTimer?.cancel();
    if (!_autoReadActive) return;
    final dur = Duration(
      milliseconds: (widget.prefs.autoReadSpeed * 1000).round().clamp(
        1000,
        30000,
      ),
    );
    _autoReadTimer = Timer.periodic(dur, (_) {
      if (!mounted || !_autoReadActive) return;
      _nextPage();
    });
  }

  Future<void> _showMoreOperationsSheet() async {
    final book = _book;
    if (book == null) return;
    final chTitle = _chapterIndex >= 0 && _chapterIndex < book.chapters.length
        ? book.chapters[_chapterIndex].title
        : '第 ${_chapterIndex + 1} 章';
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheet) => SafeArea(
          child: ListView(
            shrinkWrap: true,
            padding: const EdgeInsets.fromLTRB(8, 0, 8, 16),
            children: [
              ListTile(
                leading: const Icon(Icons.auto_awesome_rounded),
                title: const Text('AI 问书（本书专属对话）'),
                subtitle: const Text('多轮追问 · 防剧透全书检索 · 点击章节跳回原文'),
                onTap: () {
                  Navigator.pop(ctx);
                  _openBookAskSheet();
                },
              ),
              ListTile(
                leading: const Icon(Icons.search_rounded),
                title: const Text('书内搜索'),
                subtitle: const Text('按关键词快速检索全书或已缓存章节'),
                onTap: () {
                  Navigator.pop(ctx);
                  _openBookSearch();
                },
              ),
              ListTile(
                leading: Badge(
                  isLabelVisible: _annotations.highlightsAndNotes.isNotEmpty,
                  label: Text('${_annotations.highlightsAndNotes.length}'),
                  child: const Icon(Icons.edit_note_rounded),
                ),
                title: const Text('划线笔记'),
                subtitle: Text(
                  _annotations.highlightsAndNotes.isEmpty
                      ? '查看与导出本书划线和批注'
                      : '已记录 ${_annotations.highlightsAndNotes.length} 条划线批注',
                ),
                onTap: () {
                  Navigator.pop(ctx);
                  _showAnnotationsSheet();
                },
              ),
              ListTile(
                leading: const Icon(Icons.groups_2_outlined),
                title: const Text('人物 X-Ray'),
                subtitle: const Text('查看本章与已读章节出场人物'),
                onTap: () {
                  Navigator.pop(ctx);
                  _showXraySheet();
                },
              ),
              if (book.format == BookFormat.online) ...[
                ListTile(
                  leading: Icon(
                    _offlineProgress != null
                        ? Icons.cloud_sync_rounded
                        : Icons.cloud_download_outlined,
                  ),
                  title: const Text('离线缓存'),
                  subtitle: Text(
                    _offlineProgress != null
                        ? '正在缓存 ${_offlineProgress!.done}/${_offlineProgress!.total}，点击暂停'
                        : '提前缓存整本，断网也能继续阅读',
                  ),
                  onTap: () {
                    Navigator.pop(ctx);
                    unawaited(_downloadWholeBook());
                  },
                ),
                ListTile(
                  leading: const Icon(Icons.inventory_2_outlined),
                  title: const Text('缓存管理'),
                  subtitle: const Text('查看已缓存书籍、逐章状态与重试失败章节'),
                  onTap: () {
                    Navigator.pop(ctx);
                    Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => CacheManagePage(
                          store: widget.store,
                          initialExpandedBookId: book.id,
                        ),
                      ),
                    );
                  },
                ),
              ],
              if (_currentChapterUrl != null)
                ListTile(
                  leading: const Icon(Icons.open_in_new_rounded),
                  title: const Text('查看本章来源'),
                  subtitle: const Text('用浏览器打开当前章节原始网页'),
                  onTap: () {
                    Navigator.pop(ctx);
                    unawaited(_openChapterSource());
                  },
                ),
              const Divider(height: 1),
              ListTile(
                leading: const Icon(Icons.refresh_rounded),
                title: const Text('刷新本章正文'),
                subtitle: const Text('重新加载/抓取当前章节内容'),
                onTap: () {
                  Navigator.pop(ctx);
                  unawaited(_loadChapter(revealBars: false));
                },
              ),
              if (book.format == BookFormat.online)
                ListTile(
                  leading: const Icon(Icons.sync_rounded),
                  title: const Text('更新目录'),
                  subtitle: const Text('重新从书源抓取最新章节目录'),
                  onTap: () async {
                    Navigator.pop(ctx);
                    await _refreshOnlineToc(book);
                  },
                ),
              SwitchListTile(
                secondary: const Icon(Icons.cleaning_services_outlined),
                title: const Text('启用净化替换规则'),
                value: book.useReplace,
                onChanged: (v) {
                  setSheet(() => book.useReplace = v);
                  unawaited(widget.store.saveBook(book));
                  unawaited(_loadChapter());
                },
              ),
              ListTile(
                leading: const Icon(Icons.rule_rounded),
                title: const Text('查看本章生效的净化规则'),
                onTap: () {
                  Navigator.pop(ctx);
                  _showEffectiveReplacesDialog(book);
                },
              ),
              SwitchListTile(
                secondary: const Icon(Icons.title_rounded),
                title: const Text('去除正文重复标题'),
                value: book.delSameTitle,
                onChanged: (v) {
                  setSheet(() => book.delSameTitle = v);
                  unawaited(widget.store.saveBook(book));
                  unawaited(_loadChapter());
                },
              ),
              SwitchListTile(
                secondary: const Icon(Icons.wrap_text_rounded),
                title: const Text('智能重分段'),
                value: book.reSegment,
                onChanged: (v) {
                  setSheet(() => book.reSegment = v);
                  unawaited(widget.store.saveBook(book));
                  unawaited(_loadChapter());
                },
              ),
              SwitchListTile(
                secondary: const Icon(Icons.flip_rounded),
                title: const Text('反转正文顺序'),
                value: book.reverseContent,
                onChanged: (v) {
                  setSheet(() => book.reverseContent = v);
                  unawaited(widget.store.saveBook(book));
                  unawaited(_loadChapter());
                },
              ),
              ListTile(
                leading: const Icon(Icons.edit_outlined),
                title: const Text('编辑本章正文'),
                onTap: () {
                  Navigator.pop(ctx);
                  _showEditChapterContentDialog();
                },
              ),
              if (book.format == BookFormat.txt) ...[
                ListTile(
                  leading: const Icon(Icons.format_list_numbered_rounded),
                  title: const Text('TXT 目录规则'),
                  subtitle: Text(
                    book.tocRegex.isEmpty ? '自动识别' : '已绑定自定义正则',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  onTap: () {
                    Navigator.pop(ctx);
                    Navigator.of(context).push(
                      MaterialPageRoute(
                        builder: (_) => TxtTocRulesPage(
                          onSelectRule: (rule) async {
                            book.tocRegex = rule.rule;
                            await _reparseLocalTxt(book);
                          },
                        ),
                      ),
                    );
                  },
                ),
                ListTile(
                  leading: const Icon(Icons.translate_rounded),
                  title: const Text('TXT 文件编码'),
                  subtitle: Text(book.charset.isEmpty ? '自动探测' : book.charset),
                  onTap: () {
                    Navigator.pop(ctx);
                    _showCharsetPickerDialog(book);
                  },
                ),
              ],
              SwitchListTile(
                secondary: const Icon(Icons.collections_outlined),
                title: const Text('漫画浏览模式'),
                value: book.mangaMode,
                onChanged: (v) {
                  setSheet(() => book.mangaMode = v);
                  setState(() {});
                  unawaited(widget.store.saveBook(book));
                },
              ),
              ListTile(
                leading: const Icon(Icons.forum_outlined),
                title: const Text('章评与笔记'),
                onTap: () {
                  Navigator.pop(ctx);
                  final src = book.sourceUrl == null
                      ? null
                      : SourceStore.shared?.byUrl(book.sourceUrl!);
                  showChapterReviewSheet(
                    context,
                    bookId: book.id,
                    chapterIndex: _chapterIndex,
                    chapterTitle: chTitle,
                    source: src,
                    chapterUrl: _currentChapterUrl,
                  );
                },
              ),
              ListTile(
                leading: const Icon(Icons.cloud_download_outlined),
                title: const Text('阅读预缓存后续章节'),
                subtitle: Text(
                  '当前提前静默缓存后续 ${widget.prefs.readerPreloadChapters} 章',
                ),
                onTap: () {
                  const options = [1, 2, 3, 5, 10];
                  final cur = options.indexOf(
                    widget.prefs.readerPreloadChapters,
                  );
                  final next = options[(cur + 1) % options.length];
                  setSheet(() => widget.prefs.setReaderPreloadChapters(next));
                  unawaited(_preloadNearbyChapters());
                },
              ),
              ListTile(
                leading: const Icon(Icons.play_circle_outline_rounded),
                title: Text(_autoReadActive ? '停止自动翻页' : '开始自动翻页'),
                onTap: () {
                  Navigator.pop(ctx);
                  _toggleAutoRead();
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _refreshOnlineToc(Book book) async {
    final src = book.sourceUrl == null
        ? null
        : SourceStore.shared?.byUrl(book.sourceUrl!);
    if (src == null) {
      _toastLate('未找到该书对应的书源');
      return;
    }
    _toastLate('正在更新目录…');
    final svc = OnlineBookService();
    try {
      final info = await svc.fetchInfo(src, book.path);
      if (info.chapters.isNotEmpty) {
        final delta = info.chapters.length - book.chapters.length;
        book.chapters
          ..clear()
          ..addAll(info.chapters);
        book.storedChapterCount = info.chapters.length;
        if (info.chapters.isNotEmpty) {
          book.latestChapterTitle = info.chapters.last.title;
        }
        await widget.store.saveBook(book);
        if (mounted) {
          _toastLate(
            delta > 0
                ? '目录已更新，新增 $delta 章'
                : '目录已是最新（共 ${info.chapters.length} 章）',
          );
          setState(() {});
        }
      }
    } catch (e) {
      _toastLate('更新目录失败：$e');
    } finally {
      svc.dispose();
    }
  }

  void _showEffectiveReplacesDialog(Book book) {
    final (_, hits) = ReplaceRule.applyListWithHits(
      ReplaceRuleStore.shared.rules,
      _chapterText,
      bookTitle: book.title,
      sourceUrl: book.sourceUrl,
    );
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('本章生效的净化规则'),
        content: SizedBox(
          width: double.maxFinite,
          child: hits.isEmpty
              ? const Text('当前章节正文未命中任何替换规则。')
              : ListView.builder(
                  shrinkWrap: true,
                  itemCount: hits.length,
                  itemBuilder: (_, i) {
                    final r = hits[i];
                    return ListTile(
                      dense: true,
                      title: Text(r.name),
                      subtitle: Text(
                        r.pattern,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      trailing: TextButton(
                        onPressed: () async {
                          await ReplaceRuleStore.shared.setEnabled(r.id, false);
                          if (ctx.mounted) Navigator.pop(ctx);
                          unawaited(_loadChapter());
                        },
                        child: const Text('停用'),
                      ),
                    );
                  },
                ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  Future<void> _showEditChapterContentDialog() async {
    final ctrl = TextEditingController(text: _chapterText);
    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('编辑本章正文'),
        content: SizedBox(
          width: double.maxFinite,
          height: 320,
          child: TextField(
            controller: ctrl,
            maxLines: null,
            expands: true,
            textAlignVertical: TextAlignVertical.top,
            style: const TextStyle(fontSize: 13.5, height: 1.5),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('应用'),
          ),
        ],
      ),
    );
    if (saved == true && mounted) {
      setState(() => _chapterText = ctrl.text);
      unawaited(_startLayout());
    }
    ctrl.dispose();
  }

  Future<void> _showCharsetPickerDialog(Book book) async {
    const options = ['auto', 'utf-8', 'gbk', 'utf-16le', 'utf-16be'];
    final picked = await showDialog<String>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: const Text('选择 TXT 文件编码'),
        children: [
          for (final cs in options)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(ctx, cs),
              child: Text(cs == 'auto' ? '自动探测' : cs.toUpperCase()),
            ),
        ],
      ),
    );
    if (picked == null) return;
    book.charset = picked == 'auto' ? '' : picked;
    await _reparseLocalTxt(book);
  }

  Future<void> _reparseLocalTxt(Book book) async {
    final file = File(book.path);
    if (!await file.exists()) {
      _toastLate('原 TXT 文件不存在，无法重新解析');
      return;
    }
    final bytes = await file.readAsBytes();
    await TxtTocRuleStore.shared.load();
    final parsed = TxtParser.parseBytes(
      bytes,
      forceCharset: book.charset,
      customRegex: book.tocRegex,
      rules: TxtTocRuleStore.shared.enabledRules,
    );
    book.chapters
      ..clear()
      ..addAll(
        parsed.chapters.map(
          (c) => ChapterRef(
            title: c.title,
            start: c.start,
            end: c.end,
            charCount: c.end - c.start,
          ),
        ),
      );
    book.storedChapterCount = book.chapters.length;
    await widget.store.saveBook(book);
    if (mounted) {
      _toastLate('已重新解析目录（${book.chapters.length} 章 · ${parsed.encoding}）');
      unawaited(_loadChapter());
    }
  }

  void _jumpToChapterProgress(double value) {
    final v = value.clamp(0.0, 1.0);
    if (widget.prefs.pageMode == PageTurnMode.scroll) {
      if (_chapterText.isEmpty) return;
      final targetOffset = (v * _chapterText.length).round().clamp(
        0,
        _chapterText.length,
      );
      setState(() {
        _scrollOffset = targetOffset;
        _targetOffset = targetOffset;
      });
      _scrollKey.currentState?.scrollToOffset(_chapterIndex, targetOffset);
      _saveProgress();
      return;
    }
    if (_pages.isEmpty) return;
    final targetPage = _pages.length <= 1
        ? 0
        : (v * (_pages.length - 1)).round().clamp(0, _pages.length - 1);
    final maxFlow = _flow.isEmpty ? 0 : _flow.length - 1;
    final targetFlow = (_flowChapterStart + targetPage).clamp(0, maxFlow);
    setState(() {
      _pageIndex = targetPage;
      _targetOffset = _pages[targetPage].start;
      _flowIndex = targetFlow;
    });
    if (_flow.isNotEmpty) {
      _jumpPagerTo(targetFlow);
    }
    _afterPageChanged();
  }

  void _showChapterSheet() {
    final initialBook = _book;
    if (initialBook == null) return;
    var reversed = false;
    var refreshing = false;
    final listKey = GlobalKey<_ChapterListState>();

    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (sheetContext) => StatefulBuilder(
        builder: (sheetContext, setSheetState) {
          final book = _book ?? initialBook;
          final mq = MediaQuery.of(sheetContext);
          final kbBottom = mq.viewInsets.bottom;
          final maxSheetHeight = (mq.size.height - kbBottom).clamp(
            240.0,
            mq.size.height * 0.72,
          );
          final canRefreshOnline =
              book.format == BookFormat.online &&
              (book.sourceUrl?.isNotEmpty ?? false);

          Future<void> refreshToc() async {
            if (refreshing || !canRefreshOnline) return;
            final source = SourceStore.shared?.byUrl(book.sourceUrl!);
            if (source == null) {
              _toastLate('当前书源不存在或已被删除');
              return;
            }
            setSheetState(() => refreshing = true);
            final svc = OnlineBookService();
            try {
              final info = await svc.fetchInfo(source, book.path);
              if (info.chapters.isEmpty) {
                _toastLate('刷新目录失败：目录为空');
              } else {
                final prevTitle =
                    book.chapters.isNotEmpty &&
                        _chapterIndex >= 0 &&
                        _chapterIndex < book.chapters.length
                    ? book.chapters[_chapterIndex].title.trim()
                    : '';
                book.chapters
                  ..clear()
                  ..addAll(info.chapters);
                book.storedChapterCount = info.chapters.length;
                if (info.tocUrl != null && info.tocUrl!.isNotEmpty) {
                  book.tocUrl = info.tocUrl!;
                }
                book.latestChapterTitle = info.chapters.last.title;
                if (prevTitle.isNotEmpty) {
                  final matched = filterChapterIndices(
                    info.chapters,
                    prevTitle,
                  );
                  if (matched.isNotEmpty) {
                    _chapterIndex = matched.first;
                    book.chapterIndex = matched.first;
                  } else {
                    _chapterIndex = _chapterIndex
                        .clamp(0, info.chapters.length - 1)
                        .toInt();
                    book.chapterIndex = _chapterIndex;
                  }
                } else {
                  _chapterIndex = _chapterIndex
                      .clamp(0, info.chapters.length - 1)
                      .toInt();
                  book.chapterIndex = _chapterIndex;
                }
                await widget.store.saveBook(book);
                if (mounted) {
                  setState(() {});
                  _toastLate('目录已刷新 · 共 ${info.chapters.length} 章');
                }
              }
            } catch (e) {
              _toastLate('刷新目录失败：$e');
            } finally {
              svc.dispose();
              if (sheetContext.mounted) {
                setSheetState(() => refreshing = false);
              }
            }
          }

          return Padding(
            padding: EdgeInsets.only(bottom: kbBottom),
            child: SafeArea(
              top: false,
              child: SizedBox(
                height: maxSheetHeight,
                child: Column(
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 0, 8, 6),
                      child: Row(
                        children: [
                          const Icon(
                            Icons.format_list_bulleted_rounded,
                            size: 18,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              '目录 · 共 ${book.chapterCount} 章',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                          ),
                          IconButton(
                            tooltip: '定位当前章',
                            visualDensity: VisualDensity.compact,
                            icon: const Icon(
                              Icons.my_location_rounded,
                              size: 19,
                            ),
                            onPressed: () =>
                                listKey.currentState?.scrollToCurrent(),
                          ),
                          IconButton(
                            tooltip: reversed ? '切换正序' : '切换倒序',
                            visualDensity: VisualDensity.compact,
                            icon: Icon(
                              reversed
                                  ? Icons.arrow_upward_rounded
                                  : Icons.arrow_downward_rounded,
                              size: 19,
                            ),
                            onPressed: () =>
                                setSheetState(() => reversed = !reversed),
                          ),
                          if (canRefreshOnline)
                            refreshing
                                ? const Padding(
                                    padding: EdgeInsets.symmetric(
                                      horizontal: 10,
                                    ),
                                    child: SizedBox(
                                      width: 16,
                                      height: 16,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                      ),
                                    ),
                                  )
                                : IconButton(
                                    tooltip: '刷新目录',
                                    visualDensity: VisualDensity.compact,
                                    icon: const Icon(
                                      Icons.refresh_rounded,
                                      size: 20,
                                    ),
                                    onPressed: refreshToc,
                                  ),
                        ],
                      ),
                    ),
                    Expanded(
                      child: _ChapterList(
                        key: listKey,
                        book: book,
                        currentIndex: _chapterIndex,
                        reversed: reversed,
                        onTap: (index) {
                          Navigator.of(sheetContext).pop();
                          _goToChapter(index, 0);
                        },
                      ),
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  // ---------- 人物（X-Ray） ----------

  /// 认出本书里的人名（本地书只扫描一次，结果缓存到 [_xray]）。
  ///
  /// 只处理本地书：在线书逐章都要发请求，扫一遍太慢，也容易触发站点风控。
  Future<void> _ensureXray() async {
    if (_xray != null || _xrayLoading) return;
    final book = _book;
    final content = _content;
    if (book == null || content == null) return;
    if (book.format == BookFormat.online) {
      if (!mounted) return;
      setState(() => _xrayError = '在线书暂不支持人物识别');
      _xrayRev.value++;
      return;
    }
    setState(() {
      _xrayLoading = true;
      _xrayError = null;
    });
    try {
      // 只读前 120 章 / 40 万字：够认出主要人物，又不会卡住打开阅读页
      final maxChapters = book.chapterCount < 120 ? book.chapterCount : 120;
      final texts = <String>[];
      var total = 0;
      for (var i = 0; i < maxChapters; i++) {
        if (total >= 400000) break;
        String raw;
        try {
          raw = _cache.getRawText(i) ?? await content.chapterText(i);
        } catch (_) {
          continue;
        }
        final text = _processText(i, raw);
        texts.add(text);
        total += text.length;
      }
      final index = texts.isEmpty
          ? const XrayIndex(<XrayEntity>[], null)
          : await compute(buildXrayIndex, texts);
      if (!mounted) return;
      setState(() {
        _xray = index;
        _xrayLoading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _xrayLoading = false;
        _xrayError = '人物识别失败：$e';
      });
    }
    _xrayRev.value++;
  }

  void _showXraySheet() {
    if (_xray == null && !_xrayLoading) unawaited(_ensureXray());
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (sheetContext) {
        final scheme = Theme.of(sheetContext).colorScheme;
        return SafeArea(
          child: SizedBox(
            height: MediaQuery.sizeOf(sheetContext).height * .68,
            child: AnimatedBuilder(
              animation: Listenable.merge(<Listenable>[widget.prefs, _xrayRev]),
              builder: (context, _) {
                final entities = _xray?.ranked ?? const <XrayEntity>[];
                return Column(
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(20, 14, 8, 6),
                      child: Row(
                        children: [
                          Icon(
                            Icons.groups_2_outlined,
                            size: 20,
                            color: scheme.primary,
                          ),
                          const SizedBox(width: 8),
                          Text(
                            '人物',
                            style: TextStyle(
                              fontSize: 17,
                              fontWeight: FontWeight.w700,
                              color: scheme.onSurface,
                            ),
                          ),
                          const Spacer(),
                          IconButton(
                            onPressed: () => Navigator.of(sheetContext).pop(),
                            icon: const Icon(Icons.close_rounded, size: 20),
                          ),
                        ],
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(20, 0, 14, 6),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              _xrayLoading
                                  ? '正在从正文里找人名…'
                                  : (_xrayError ??
                                        '在本书里认出 ${entities.length} 个人名'),
                              style: TextStyle(
                                fontSize: 12,
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                          ),
                          Text(
                            '正文高亮',
                            style: TextStyle(
                              fontSize: 12,
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                          const SizedBox(width: 6),
                          SizedBox(
                            height: 30,
                            width: 44,
                            child: FittedBox(
                              fit: BoxFit.contain,
                              child: Switch(
                                value: widget.prefs.xrayHighlight,
                                onChanged: (v) {
                                  widget.prefs.setXrayHighlight(v);
                                  setState(() {});
                                },
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const Divider(height: 1),
                    Expanded(
                      child: _XrayPanelList(
                        entities: entities,
                        loading: _xrayLoading,
                        error: _xrayError,
                        onSelect: (e) {
                          Navigator.of(sheetContext).pop();
                          _openXrayEntity(e);
                        },
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
        );
      },
    );
  }

  /// 人名详情：按章节列出这个人出现过的所有位置（类似 Kindle X-Ray 的聚合视图）。
  void _openXrayEntity(XrayEntity e) {
    final book = _book;
    final content = _content;
    if (book == null || content == null) return;
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (sheetContext) => _XrayEntitySheet(
        entity: e,
        all: _xray?.entities ?? const <XrayEntity>[],
        book: book,
        loadText: (chapter) async =>
            _cache.getRawText(chapter) ?? await content.chapterText(chapter),
        prepare: _processText,
        onJump: (chapter, offset) {
          Navigator.of(sheetContext).pop();
          unawaited(_goToChapter(chapter, offset));
        },
      ),
    );
  }

  // ---------- 朗读（TTS） ----------

  /// 从当前位置开始朗读本章。
  Future<void> _startTts() async {
    if (_chapterText.isEmpty) {
      _toastLate('本章暂时没有可朗读的内容');
      return;
    }
    // 应用用户在设置里选定的朗读引擎（空 = 系统默认）。
    // 用户反馈：一加自带引擎不会被系统选为默认 → 必须先指定再初始化。
    await _tts.setPreferredEngine(widget.prefs.ttsEngine);
    if (!mounted) return;
    // 用「当前阅读位置」作为朗读起点
    final startOffset = _readingOffset;
    _ttsParagraphs = splitForSpeechWithOffsets(_chapterText);
    if (_ttsParagraphs.isEmpty) {
      _toastLate('本章暂时没有可朗读的内容');
      return;
    }
    var from = 0;
    for (var i = 0; i < _ttsParagraphs.length; i++) {
      if (_ttsParagraphs[i].offset <= startOffset) {
        from = i;
      } else {
        break;
      }
    }

    final ok = await _tts.ensureReady();
    if (!mounted) return;
    if (!ok) {
      // 设备没有可用引擎：给出可操作提示
      final engines = await _tts.engines();
      if (!mounted) return;
      _showTtsUnavailable(engines);
      return;
    }

    // 引擎就绪后再套用系统音色（避免原生 tts 对象尚未初始化被静默忽略）
    if (widget.prefs.ttsVoice.isNotEmpty) {
      await _tts.setPreferredVoice(widget.prefs.ttsVoice);
    }

    // 先按设置页选的语音包 / 说话人配置引擎（内置超文或下载的包）
    await _tts.setVoicePack(
      widget.prefs.ttsVoicePack,
      widget.prefs.ttsVoiceSid,
    );

    // 朗读进度回调：自动跟随 + 章节末尾续播 + 定时停播通知
    _tts.onParagraph = _onTtsParagraph;
    _tts.onFinished = _onTtsChapterFinished;
    _tts.onSleepStopped = () {
      if (!mounted) return;
      setState(() => _ttsActive = false);
      _toastLate('已按定时设置停止朗读');
    };
    setState(() => _ttsActive = true);
    if (!await NativeBridge.hasNotificationPermission()) {
      unawaited(NativeBridge.requestNotificationPermission());
    }
    if (!mounted) return;
    _tts.setActiveSession(
      bookId: widget.bookId,
      chapterIndex: _chapterIndex,
      bookTitle: _book?.title ?? '樱读听书',
      chapterTitle: _chapterTitleFor(_chapterIndex),
      paragraphs: _ttsParagraphs,
    );
    unawaited(_tts.setFloatingOverlayEnabled(widget.prefs.ttsFloatingOverlay));
    await _tts.start(
      _ttsParagraphs.map((p) => p.text).toList(),
      from: from,
      rate: widget.prefs.ttsRate,
      pitch: _ttsPitch(),
      pitches: _ttsRolePitches(),
    );
  }

  Future<void> _showTtsTimerSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) {
        final scheme = Theme.of(ctx).colorScheme;
        final rem = _tts.sleepRemaining;
        final afterChapter = _tts.stopAfterChapter;
        Widget option({
          required String title,
          String? subtitle,
          required bool selected,
          required VoidCallback onTap,
        }) {
          return ListTile(
            dense: true,
            title: Text(title),
            subtitle: subtitle == null ? null : Text(subtitle),
            trailing: selected
                ? Icon(Icons.check_rounded, color: scheme.primary)
                : null,
            onTap: () {
              onTap();
              Navigator.pop(ctx);
            },
          );
        }

        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 6),
                child: Row(
                  children: [
                    Icon(Icons.timer_outlined, color: scheme.primary, size: 18),
                    const SizedBox(width: 8),
                    const Text(
                      '朗读定时停止',
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                    const Spacer(),
                    if (rem != null)
                      Text(
                        '剩余 ${(rem.inSeconds / 60).ceil()} 分钟',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          color: scheme.primary,
                        ),
                      ),
                  ],
                ),
              ),
              option(
                title: '不定时',
                selected: !_tts.hasSleepTimer,
                onTap: () => _tts.cancelSleepTimer(),
              ),
              for (final mins in const [15, 30, 45, 60])
                option(
                  title: '$mins 分钟后停止',
                  selected: false,
                  onTap: () {
                    _tts.setSleepTimer(Duration(minutes: mins));
                    _toastLate('将在 $mins 分钟后停止朗读');
                  },
                ),
              option(
                title: '读完本章后停止',
                subtitle: '当前章节播完即停，不自动跳下一章',
                selected: afterChapter,
                onTap: () {
                  _tts.setStopAfterChapter(true);
                  _toastLate('将在本章读完后停止朗读');
                },
              ),
              const SizedBox(height: 8),
            ],
          ),
        );
      },
    );
  }

  /// 朗读进行到某一段：可选自动跟随（翻到对应页 / 滚动到位）。
  void _onTtsParagraph(int index) {
    if (!widget.prefs.ttsAutoFollow) return;
    if (index < 0 || index >= _ttsParagraphs.length) return;
    final offset = _ttsParagraphs[index].offset;
    if (widget.prefs.pageMode == PageTurnMode.scroll) {
      _scrollKey.currentState?.scrollToOffset(_chapterIndex, offset);
    } else if (_pages.isNotEmpty) {
      final page = _pageForOffset(_pages, offset);
      // 只改 _pageIndex 不会动 PageView / PageCurlView（它只在 initialPage 里读一次），
      // 所以这里直接驱动翻页 + 同步页码状态并触发进度保存。
      _jumpPagerTo(_flowChapterStart + page);
      if (page != _pageIndex) {
        setState(() => _pageIndex = page);
        _afterPageChanged();
      }
    }
  }

  /// 本章读完：支持「读完本章后停止」定时，或按设置自动进入下一章继续朗读。
  Future<void> _onTtsChapterFinished() async {
    if (!mounted) return;
    if (_tts.stopAfterChapter) {
      _tts.cancelSleepTimer();
      setState(() => _ttsActive = false);
      _toastLate('已按定时设置在本章结束后停止朗读');
      return;
    }
    final book = _book;
    if (book == null) return;
    if (!widget.prefs.ttsAutoNextChapter) {
      _toastLate('本章读完啦');
      return;
    }
    if (_chapterIndex >= book.chapterCount - 1) {
      _toastLate('整本书都读完啦 🎉');
      setState(() => _ttsActive = false);
      return;
    }
    _toastLate('本章读完，继续下一章');
    await _goToChapter(_chapterIndex + 1, 0);
    if (!mounted) return;
    await _restartTtsForChapter();
  }

  /// 换章后重新装载朗读段落并从开头继续。
  Future<void> _restartTtsForChapter() async {
    if (_chapterText.isEmpty) return;
    _ttsParagraphs = splitForSpeechWithOffsets(_chapterText);
    if (_ttsParagraphs.isEmpty) return;
    _tts.onParagraph = _onTtsParagraph;
    _tts.onFinished = _onTtsChapterFinished;
    _tts.setActiveSession(
      bookId: widget.bookId,
      chapterIndex: _chapterIndex,
      bookTitle: _book?.title ?? '樱读听书',
      chapterTitle: _chapterTitleFor(_chapterIndex),
      paragraphs: _ttsParagraphs,
    );
    unawaited(_tts.setFloatingOverlayEnabled(widget.prefs.ttsFloatingOverlay));
    await _tts.start(
      _ttsParagraphs.map((p) => p.text).toList(),
      rate: widget.prefs.ttsRate,
      pitch: _ttsPitch(),
      pitches: _ttsRolePitches(),
    );
  }

  /// 实际朗读用的基础音调（用户滑杆值）。
  ///
  /// 真正的男女声靠「语音包 / 说话人」实现（见设置页），这里只是微调。
  double _ttsPitch() => widget.prefs.ttsPitch.clamp(0.5, 2.0);

  /// AI 分角色朗读：按「对白 / 旁白 + 说话人」给每段算一个音高。
  ///
  /// 用户反馈「番茄那种自动分角色阅读支持吗」——这里用本地规则（引号、
  /// 「人名：」前缀 + X-Ray 已认出的人名）区分角色，不联网、不花 token。
  /// 内置离线语音不支持音调，所以那种情况下直接返回 null（不启用）。
  List<double>? _ttsRolePitches() {
    if (!widget.prefs.ttsRolePlay) return null;
    if (_ttsParagraphs.isEmpty) return null;
    final names = <String>[
      for (final e in _xray?.entities ?? const <XrayEntity>[]) e.name,
    ];
    if (names.isEmpty) return null;
    return TtsRolePlanner.planPitches(
      _ttsParagraphs.map((p) => p.text).toList(),
      names: names,
      base: _ttsPitch(),
    );
  }

  Future<void> _toggleTts() async {
    if (_tts.speaking) {
      await _tts.pause();
    } else {
      if (_tts.total == 0) {
        await _startTts();
      } else {
        await _tts.resume(
          rate: widget.prefs.ttsRate,
          pitch: _ttsPitch(),
          pitches: _ttsRolePitches(),
        );
      }
    }
  }

  Future<void> _stopTts() async {
    await _tts.stop();
    _tts.onParagraph = null;
    _tts.onFinished = null;
    if (mounted) setState(() => _ttsActive = false);
  }

  Future<void> _ttsPrev() async {
    await _tts.previous(rate: widget.prefs.ttsRate);
  }

  Future<void> _ttsNext() async {
    if (_tts.index >= _tts.total - 1) {
      await _onTtsChapterFinished();
      return;
    }
    await _tts.next(rate: widget.prefs.ttsRate);
  }

  /// 朗读设置弹层（语速 / 音调 / 自动跟随 / 自动下一章）。
  void _showTtsSettings() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (sheetContext) => SafeArea(
        child: AnimatedBuilder(
          animation: widget.prefs,
          builder: (context, _) => SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 24),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                const Row(
                  children: [
                    Icon(Icons.record_voice_over_rounded, size: 20),
                    SizedBox(width: 8),
                    Text(
                      '朗读设置',
                      style: TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 16),
                Row(
                  children: [
                    const SizedBox(
                      width: 52,
                      child: Text('语速', style: TextStyle(fontSize: 12.5)),
                    ),
                    Expanded(
                      child: Slider(
                        value: widget.prefs.ttsRate.clamp(0.5, 3.0),
                        min: 0.5,
                        max: 3.0,
                        divisions: 25,
                        label: '${widget.prefs.ttsRate.toStringAsFixed(1)}x',
                        onChanged: (v) async {
                          widget.prefs.setTtsRate(v);
                          await _tts.setRate(v);
                        },
                      ),
                    ),
                    SizedBox(
                      width: 40,
                      child: Text(
                        '${widget.prefs.ttsRate.toStringAsFixed(1)}x',
                        textAlign: TextAlign.end,
                        style: const TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ],
                ),
                Row(
                  children: [
                    const SizedBox(
                      width: 52,
                      child: Text('音调', style: TextStyle(fontSize: 12.5)),
                    ),
                    Expanded(
                      child: Slider(
                        value: widget.prefs.ttsPitch.clamp(0.5, 2.0),
                        min: 0.5,
                        max: 2.0,
                        divisions: 15,
                        label: widget.prefs.ttsPitch.toStringAsFixed(1),
                        onChanged: (v) {
                          widget.prefs.setTtsPitch(v);
                          _tts.setPitch(v);
                        },
                      ),
                    ),
                    SizedBox(
                      width: 40,
                      child: Text(
                        widget.prefs.ttsPitch.toStringAsFixed(1),
                        textAlign: TextAlign.end,
                        style: const TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Wrap(
                  spacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    const SizedBox(
                      width: 52,
                      child: Text('音色', style: TextStyle(fontSize: 12.5)),
                    ),
                    for (final v in const [
                      ('女声', 1.15),
                      ('原声', 1.0),
                      ('男声', .85),
                    ])
                      ChoiceChip(
                        label: Text(v.$1),
                        visualDensity: VisualDensity.compact,
                        selected: (widget.prefs.ttsPitch - v.$2).abs() < .03,
                        onSelected: (_) {
                          widget.prefs.setTtsPitch(v.$2);
                          _tts.setPitch(v.$2);
                        },
                      ),
                  ],
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  value: widget.prefs.ttsAutoFollow,
                  onChanged: widget.prefs.setTtsAutoFollow,
                  title: const Text(
                    '朗读时自动跟随（翻到正在读的位置）',
                    style: TextStyle(fontSize: 13.5),
                  ),
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  value: widget.prefs.ttsAutoNextChapter,
                  onChanged: widget.prefs.setTtsAutoNextChapter,
                  title: const Text(
                    '读完整章自动下一章',
                    style: TextStyle(fontSize: 13.5),
                  ),
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  value: widget.prefs.ttsContinueOnExitReader,
                  onChanged: widget.prefs.setTtsContinueOnExitReader,
                  title: const Text(
                    '退出阅读页后继续听书',
                    style: TextStyle(fontSize: 13.5),
                  ),
                  subtitle: const Text(
                    '开启后切回书架或用其他应用时仍持续播报',
                    style: TextStyle(fontSize: 11.5),
                  ),
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  value: widget.prefs.ttsFloatingOverlay,
                  onChanged: (next) async {
                    if (!next) {
                      widget.prefs.setTtsFloatingOverlay(false);
                      await _tts.setFloatingOverlayEnabled(false);
                      return;
                    }
                    final granted = await ensureOverlayPermissionWithGuide(
                      sheetContext,
                    );
                    if (!mounted) return;
                    if (granted) {
                      widget.prefs.setTtsFloatingOverlay(true);
                      await _tts.setFloatingOverlayEnabled(true);
                    }
                  },
                  title: const Text(
                    '后台听书悬浮窗',
                    style: TextStyle(fontSize: 13.5),
                  ),
                  subtitle: const Text(
                    '切到其他应用时显示可拖动听书小气泡（需悬浮窗权限）',
                    style: TextStyle(fontSize: 11.5),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 朗读初始化失败时的引导弹窗。
  ///
  /// 用户反馈：「为什么听不了书，是设置的问题吗」——只弹一句不可用太干。
  /// 现在优先引导用户切到**内置离线语音**（装好语音包即可直接出声，
  /// 不依赖手机厂商），其次才提示去系统设置装引擎。
  void _showTtsUnavailable(List<String> engines) {
    final hasEngine = engines.isNotEmpty;
    final reason = _tts.lastError;
    showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(22)),
        title: const Text(
          '朗读暂时不可用',
          style: TextStyle(fontWeight: FontWeight.w800, fontSize: 17),
        ),
        content: Text(
          (hasEngine
                  ? '检测到语音引擎，但没能初始化中文朗读。\n\n'
                        '可以直接换成 App 自带的「内置离线语音」，不用装任何东西；'
                        '也可以到系统设置里补一份中文语音数据。\n\n'
                        '已检测到：${engines.join('、')}'
                  : '这台设备没有可用的系统语音引擎。\n\n'
                        '不过没关系——App 自带一套内置离线语音，'
                        '点下面的「用内置语音」就能直接听，不需要装任何东西。') +
              (reason == null || reason.isEmpty ? '' : '\n\n（原因：$reason）'),
          style: const TextStyle(height: 1.6, fontSize: 13),
        ),
        actions: [
          TextButton(
            onPressed: () async {
              final ok = await NativeBridge.openTtsSettings();
              if (!ok && mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(
                    content: Text('没能打开系统语音设置，请手动到「设置 → 无障碍 → 语音合成」里查看'),
                  ),
                );
              }
            },
            child: const Text('去装系统语音'),
          ),
          FilledButton(
            onPressed: () async {
              Navigator.pop(dialogContext);
              widget.prefs.setTtsEngine(TtsService.builtinEngineId);
              await _tts.setPreferredEngine(TtsService.builtinEngineId);
              if (!mounted) return;
              _toastLate('正在启动内置语音，第一次会稍慢一点…');
              await _startTts();
            },
            child: const Text('用内置语音'),
          ),
        ],
      ),
    );
  }

  void _showSettingsSheet() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (sheetContext) => Padding(
        // 键盘 / 手势条安全边距（紧凑高度由面板自身控制）
        padding: EdgeInsets.only(
          bottom: MediaQuery.paddingOf(sheetContext).bottom,
        ),
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
          child: ReaderSettingsPanel(
            prefs: widget.prefs,
            petStore: PetStore.shared,
            // 紧凑模式：面板限高，调整排版时上方正文保持可见
            compact: true,
          ),
        ),
      ),
    );
  }

  // ---------- 书签 ----------

  /// 当前阅读位置的章内偏移（滚动 / 翻页两种模式取各自值）。
  int get _readingOffset => widget.prefs.pageMode == PageTurnMode.scroll
      ? _scrollOffset
      : _currentOffset;

  /// 当前位置附近的正文摘录（书签预览用）。
  String _excerptAt(int offset) {
    final text = _chapterText;
    if (text.isEmpty) return '';
    final start = offset.clamp(0, text.length).toInt();
    final end = (start + 36).clamp(0, text.length).toInt();
    return text
        .substring(start, end)
        .replaceAll('\n', ' ')
        .replaceAll('　', ' ')
        .trim();
  }

  /// 添加当前位置书签；返回给调用方展示的提示文案。
  String _addBookmarkAtCurrent() {
    final book = _book;
    final store = BookmarkStore.shared;
    if (book == null || store == null) return '书签服务未就绪';
    final existing = store.nearby(widget.bookId, _chapterIndex, _readingOffset);
    if (existing != null) return '这个位置已经收藏过啦～';
    final chapterTitle = book.chapters.isEmpty
        ? ''
        : book.chapters[_chapterIndex].title;
    store.add(
      Bookmark(
        id: Bookmark.newId(),
        bookId: widget.bookId,
        chapterIndex: _chapterIndex,
        charOffset: _readingOffset,
        chapterTitle: chapterTitle,
        excerpt: _excerptAt(_readingOffset),
      ),
    );
    return '书签已添加 🔖';
  }

  void _showBookmarkSheet() {
    final book = _book;
    final store = BookmarkStore.shared;
    if (book == null || store == null) return;
    final hint = ValueNotifier<String?>(null); // 添加结果提示（内联展示）
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (sheetContext) => SafeArea(
        child: SizedBox(
          height: MediaQuery.sizeOf(sheetContext).height * 0.62,
          child: AnimatedBuilder(
            animation: store,
            builder: (context, _) {
              final bookmarks = store.forBook(widget.bookId);
              return Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 4, 12, 8),
                    child: Row(
                      children: [
                        const Icon(Icons.bookmark_border_rounded, size: 18),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            '书签 · 共 ${bookmarks.length} 条',
                            style: const TextStyle(fontWeight: FontWeight.w800),
                          ),
                        ),
                        FilledButton.tonalIcon(
                          onPressed: () => hint.value = _addBookmarkAtCurrent(),
                          icon: const Icon(Icons.add_rounded, size: 18),
                          label: const Text('当前位置'),
                        ),
                      ],
                    ),
                  ),
                  Text(
                    '第 ${_chapterIndex + 1} 章 · 点右侧按钮收藏当前位置',
                    style: TextStyle(
                      fontSize: 11.5,
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                  ),
                  ValueListenableBuilder<String?>(
                    valueListenable: hint,
                    builder: (context, value, _) => value == null
                        ? const SizedBox(height: 6)
                        : Padding(
                            padding: const EdgeInsets.only(top: 6),
                            child: Text(
                              value,
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w700,
                                color: Theme.of(context).colorScheme.primary,
                              ),
                            ),
                          ),
                  ),
                  Expanded(
                    child: bookmarks.isEmpty
                        ? const Center(
                            child: Text(
                              '还没有书签，去收藏一个吧～',
                              style: TextStyle(fontSize: 13),
                            ),
                          )
                        : ListView.separated(
                            padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
                            itemCount: bookmarks.length,
                            separatorBuilder: (_, _) =>
                                const Divider(height: 1),
                            itemBuilder: (context, index) {
                              final b = bookmarks[index];
                              return ListTile(
                                dense: true,
                                leading: const Icon(
                                  Icons.bookmark_rounded,
                                  size: 18,
                                ),
                                title: Text(
                                  b.chapterTitle.isEmpty
                                      ? '第 ${b.chapterIndex + 1} 章'
                                      : b.chapterTitle,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontSize: 13.5,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                                subtitle: b.excerpt.isEmpty
                                    ? null
                                    : Text(
                                        b.excerpt,
                                        maxLines: 2,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(fontSize: 12),
                                      ),
                                trailing: IconButton(
                                  icon: const Icon(
                                    Icons.delete_outline_rounded,
                                    size: 18,
                                  ),
                                  tooltip: '删除',
                                  onPressed: () => store.remove(b.id),
                                ),
                                onTap: () {
                                  Navigator.of(sheetContext).pop();
                                  _goToChapter(b.chapterIndex, b.charOffset);
                                },
                              );
                            },
                          ),
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }

  // ---------- 换源 ----------

  Future<void> _showSourceSwitch() async {
    final book = _book;
    if (book == null || book.format != BookFormat.online) return;
    final sourceStore = SourceStore.shared;
    if (sourceStore == null) {
      _toastLate('书源未就绪');
      return;
    }
    final ok = await showSourceSwitchSheet(
      context,
      bookStore: widget.store,
      sourceStore: sourceStore,
      book: book,
    );
    if (ok && mounted) _afterSourceSwitch();
  }

  /// 换源成功后：清空全部章节缓存并重新加载当前章节。
  void _afterSourceSwitch() {
    final book = _book;
    if (book == null) return;
    _content?.dispose();
    _content = null;
    _cache.clearAll();
    _flow = const <_FlowPage>[];
    _flowIndex = 0;
    _flowChapterStart = 0;
    _pendingCross = false;
    _flowDirty = false;
    _chapterIndex = book.safeChapterIndex;
    _pageIndex = 0;
    _targetOffset = 0;
    _pagerKey = GlobalKey<_PagedReaderState>();
    _simKey = GlobalKey<SimulationTurnViewState>();
    _scrollKey = GlobalKey<_ScrollReaderState>();
    _scrollFlow.clear();
    _toastLate('已换源，正在重新加载本章…');
    _loadChapter(revealBars: true);
  }
}

// ==================== 翻页视图 ====================

/// 某个人的「聚合查询」视图：按章节列出每一次出现，点一行跳到那一处。
/// 人物面板列表。名字多时给一个筛选框，按本名或别名都能搜到。
class _XrayPanelList extends StatefulWidget {
  const _XrayPanelList({
    required this.entities,
    required this.loading,
    required this.error,
    required this.onSelect,
  });

  final List<XrayEntity> entities;
  final bool loading;
  final String? error;
  final ValueChanged<XrayEntity> onSelect;

  @override
  State<_XrayPanelList> createState() => _XrayPanelListState();
}

class _XrayPanelListState extends State<_XrayPanelList> {
  final TextEditingController _query = TextEditingController();
  String _keyword = '';

  @override
  void dispose() {
    _copiedTimer?.cancel();
    _query.dispose();
    super.dispose();
  }

  XraySortOrder _order = XraySortOrder.count;

  /// 刚复制过人物表：按钮临时变成对勾，避免弹窗被底部面板挡住。
  bool _copied = false;
  Timer? _copiedTimer;

  List<XrayEntity> get _filtered =>
      rankXrayEntities(filterXrayEntities(widget.entities, _keyword), _order);

  Future<void> _copyTable() async {
    await Clipboard.setData(ClipboardData(text: formatXrayTable(_filtered)));
    if (!mounted) return;
    setState(() => _copied = true);
    _copiedTimer?.cancel();
    _copiedTimer = Timer(const Duration(milliseconds: 1600), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  Widget _sortChip(String label, XraySortOrder order) {
    final scheme = Theme.of(context).colorScheme;
    return ChoiceChip(
      label: Text(label, style: const TextStyle(fontSize: 11.5)),
      selected: _order == order,
      visualDensity: VisualDensity.compact,
      labelPadding: const EdgeInsets.symmetric(horizontal: 4),
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
      selectedColor: scheme.primary.withValues(alpha: .18),
      onSelected: (_) => setState(() => _order = order),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    if (widget.loading && widget.entities.isEmpty) {
      return const Center(
        child: SizedBox(
          width: 26,
          height: 26,
          child: CircularProgressIndicator(strokeWidth: 2.4),
        ),
      );
    }
    if (widget.entities.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 32),
          child: Text(
            widget.error ?? '还没有认出人名\n对话少或译名格式特殊的书，可能识别不出',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 13, color: scheme.onSurfaceVariant),
          ),
        ),
      );
    }

    final list = _filtered;
    return Column(
      children: [
        if (widget.entities.length > 6)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
            child: TextField(
              controller: _query,
              onChanged: (v) => setState(() => _keyword = v),
              style: const TextStyle(fontSize: 13),
              decoration: InputDecoration(
                isDense: true,
                hintText: '搜索人名 / 别名',
                hintStyle: TextStyle(
                  fontSize: 13,
                  color: scheme.onSurfaceVariant,
                ),
                prefixIcon: const Icon(Icons.search_rounded, size: 18),
                prefixIconConstraints: const BoxConstraints(
                  minWidth: 36,
                  minHeight: 36,
                ),
                contentPadding: const EdgeInsets.symmetric(vertical: 8),
                filled: true,
                fillColor: scheme.surfaceContainerHighest.withValues(
                  alpha: .35,
                ),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                  borderSide: BorderSide.none,
                ),
              ),
            ),
          ),
        if (widget.entities.length > 1)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 8, 0),
            child: Row(
              children: [
                _sortChip('按出场次数', XraySortOrder.count),
                const SizedBox(width: 8),
                _sortChip('按首次出场', XraySortOrder.firstAppear),
                const Spacer(),
                if (_copied)
                  Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: Text(
                      '人物表已复制',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: Theme.of(context).colorScheme.primary,
                      ),
                    ),
                  ),
                IconButton(
                  icon: Icon(
                    _copied
                        ? Icons.check_circle_rounded
                        : Icons.copy_all_rounded,
                    size: 18,
                    color: _copied
                        ? Theme.of(context).colorScheme.primary
                        : null,
                  ),
                  tooltip: '复制人物表',
                  visualDensity: VisualDensity.compact,
                  onPressed: _copyTable,
                ),
              ],
            ),
          ),
        Expanded(
          child: list.isEmpty
              ? Center(
                  child: Text(
                    '没有匹配的人名',
                    style: TextStyle(
                      fontSize: 13,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                )
              : ListView.separated(
                  itemCount: list.length,
                  separatorBuilder: (_, _) =>
                      const Divider(height: 1, indent: 68),
                  itemBuilder: (context, i) {
                    final e = list[i];
                    return ListTile(
                      leading: CircleAvatar(
                        radius: 17,
                        backgroundColor: scheme.primary.withValues(alpha: .12),
                        child: Text(
                          e.name.substring(0, 1),
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            color: scheme.primary,
                          ),
                        ),
                      ),
                      title: Text(e.name, style: const TextStyle(fontSize: 15)),
                      subtitle: Text(
                        '出现 ${e.count} 处 · 跨 ${e.chapterSpread} 章'
                        '${e.aliases.isEmpty ? '' : ' · 别名 ${e.aliases.join('、')}'}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                      trailing: const Icon(
                        Icons.chevron_right_rounded,
                        size: 20,
                      ),
                      onTap: () => widget.onSelect(e),
                    );
                  },
                ),
        ),
      ],
    );
  }
}

class _XrayEntitySheet extends StatefulWidget {
  const _XrayEntitySheet({
    required this.entity,
    required this.all,
    required this.book,
    required this.loadText,
    required this.prepare,
    required this.onJump,
  });

  final XrayEntity entity;

  /// 全书人物（用来算「常同场」的同伴）。
  final List<XrayEntity> all;

  final Book book;

  /// 读取某章原始正文。
  final Future<String> Function(int chapter) loadText;

  /// 原始正文 → 与识别人名时完全一致的文本（清洗 + 排版规则）。
  final String Function(int chapter, String raw) prepare;

  final void Function(int chapter, int offset) onJump;

  @override
  State<_XrayEntitySheet> createState() => _XrayEntitySheetState();
}

class _XrayEntitySheetState extends State<_XrayEntitySheet> {
  /// 每章切好的上下文片段（章节号 → 该章的片段列表）。
  final Map<int, List<_XraySnippet>> _chapters = <int, List<_XraySnippet>>{};
  bool _loading = true;

  /// 当前看的人（点同伴头像可以在同一张面板里切过去）。
  late XrayEntity _entity = widget.entity;

  @override
  void initState() {
    super.initState();
    _load();
  }

  void _switchTo(XrayEntity e) {
    if (e.name == _entity.name) return;
    setState(() {
      _entity = e;
      _chapters.clear();
      _loading = true;
    });
    unawaited(_load());
  }

  Future<void> _load() async {
    final mentions = _entity.mentions;
    // 同一章只读一次正文，避免 100+ 章节反复解码
    final byChapter = <int, List<int>>{};
    for (final m in mentions) {
      byChapter.putIfAbsent(m.chapter, () => <int>[]).add(m.offset);
    }
    for (final entry in byChapter.entries) {
      String text;
      try {
        text = widget.prepare(entry.key, await widget.loadText(entry.key));
      } catch (_) {
        continue;
      }
      // 以「段落」为单位聚合：同一段里出现 5 次也只列 1 条，
      // 这样列表读起来才像 X-Ray，而不是一屏重复句子。
      final paraStarts = <int>[0];
      for (var i = 0; i < text.length; i++) {
        if (text.codeUnitAt(i) == 10) paraStarts.add(i + 1);
      }
      final byPara = <int, List<int>>{};
      for (final offset in entry.value) {
        if (offset < 0 || offset > text.length) continue;
        var index = 0;
        while (index + 1 < paraStarts.length &&
            paraStarts[index + 1] <= offset) {
          index++;
        }
        byPara.putIfAbsent(index, () => <int>[]).add(offset);
      }
      final list = <_XraySnippet>[];
      for (final para in byPara.entries) {
        final start = paraStarts[para.key];
        final stop = para.key + 1 < paraStarts.length
            ? paraStarts[para.key + 1]
            : text.length;
        var snippet = text
            .substring(start, stop)
            .replaceAll(RegExp(r'\s+'), ' ')
            .trim();
        if (snippet.length > 150) {
          // 超长段落截取人名周围的一段
          final offsets = para.value..sort();
          final center = offsets.first - start;
          var from = center - 40;
          if (from < 0) from = 0;
          var to = from + 150;
          if (to > snippet.length) {
            to = snippet.length;
            from = to - 150 < 0 ? 0 : to - 150;
          }
          snippet =
              (from > 0 ? '…' : '') +
              snippet.substring(from, to) +
              (to < snippet.length ? '…' : '');
        }
        list.add(
          _XraySnippet(
            chapter: entry.key,
            offset: para.value.first,
            text: snippet,
          ),
        );
      }
      if (list.isNotEmpty) _chapters[entry.key] = list;
    }
    if (!mounted) return;
    setState(() => _loading = false);
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final chapters = _chapters.keys.toList()..sort();
    final total = _chapters.values.fold<int>(0, (sum, l) => sum + l.length);
    final companions = companionsOf(_entity, widget.all);
    return SafeArea(
      child: SizedBox(
        height: MediaQuery.sizeOf(context).height * .75,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 14, 8, 10),
              child: Row(
                children: [
                  CircleAvatar(
                    radius: 16,
                    backgroundColor: scheme.primary.withValues(alpha: .12),
                    child: Text(
                      _entity.name.substring(0, 1),
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: scheme.primary,
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          _entity.name,
                          style: TextStyle(
                            fontSize: 17,
                            fontWeight: FontWeight.w700,
                            color: scheme.onSurface,
                          ),
                        ),
                        Text(
                          '共 $total 处 · 分布在 ${chapters.length} 章'
                          '${_entity.aliases.isEmpty ? '' : ' · 也称 ${_entity.aliases.join('、')}'}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    onPressed: () => Navigator.of(context).pop(),
                    icon: const Icon(Icons.close_rounded, size: 20),
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            if (!_loading && _entity.mentions.isNotEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 8, 20, 0),
                child: Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    ActionChip(
                      avatar: const Icon(Icons.first_page_rounded, size: 15),
                      label: Text(
                        '首次 · 第 ${_entity.firstChapter + 1} 章',
                        style: const TextStyle(fontSize: 11.5),
                      ),
                      visualDensity: VisualDensity.compact,
                      onPressed: () => widget.onJump(
                        _entity.firstChapter,
                        _entity.firstOffset,
                      ),
                    ),
                    for (final c in companions)
                      ActionChip(
                        avatar: const Icon(Icons.people_alt_rounded, size: 15),
                        label: Text(
                          '常同场 · ${c.entity.name}',
                          style: const TextStyle(fontSize: 11.5),
                        ),
                        visualDensity: VisualDensity.compact,
                        onPressed: () => _switchTo(c.entity),
                      ),
                  ],
                ),
              ),
            Expanded(
              child: _loading
                  ? const Center(
                      child: SizedBox(
                        width: 24,
                        height: 24,
                        child: CircularProgressIndicator(strokeWidth: 2.2),
                      ),
                    )
                  : ListView.builder(
                      itemCount: chapters.length,
                      itemBuilder: (context, index) {
                        final chapter = chapters[index];
                        final snippets = _chapters[chapter]!;
                        final title = chapter < widget.book.chapters.length
                            ? widget.book.chapters[chapter].title
                            : '第 ${chapter + 1} 章';
                        return Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Padding(
                              padding: const EdgeInsets.fromLTRB(20, 14, 20, 4),
                              child: Text(
                                title,
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                  color: scheme.primary,
                                ),
                              ),
                            ),
                            for (final s in snippets)
                              InkWell(
                                onTap: () => widget.onJump(s.chapter, s.offset),
                                child: Padding(
                                  padding: const EdgeInsets.fromLTRB(
                                    20,
                                    6,
                                    20,
                                    6,
                                  ),
                                  child: _XraySnippetText(
                                    text: s.text,
                                    names: _entity.allNames,
                                    color: scheme.primary,
                                    style: TextStyle(
                                      fontSize: 13,
                                      height: 1.5,
                                      color: scheme.onSurface.withValues(
                                        alpha: .86,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 一条出现位置。
class _XraySnippet {
  const _XraySnippet({
    required this.chapter,
    required this.offset,
    required this.text,
  });

  final int chapter;
  final int offset;
  final String text;
}

/// 片段里的名字加粗高亮。
class _XraySnippetText extends StatelessWidget {
  const _XraySnippetText({
    required this.text,
    required this.names,
    required this.color,
    required this.style,
  });

  final String text;

  /// 本名 + 别名：任一种写法都算命中（长名优先，避免「西蒙」抢先吃掉「西蒙先生」）。
  final List<String> names;
  final Color color;
  final TextStyle style;

  @override
  Widget build(BuildContext context) {
    final ordered = names.toList()
      ..sort((a, b) => b.length.compareTo(a.length));
    final spans = <TextSpan>[];
    var from = 0;
    while (from < text.length) {
      var hitAt = -1;
      var hitName = '';
      for (final n in ordered) {
        if (n.isEmpty) continue;
        final at = text.indexOf(n, from);
        if (at < 0) continue;
        if (hitAt < 0 || at < hitAt) {
          hitAt = at;
          hitName = n;
        }
      }
      if (hitAt < 0) {
        spans.add(TextSpan(text: text.substring(from)));
        break;
      }
      if (hitAt > from) {
        spans.add(TextSpan(text: text.substring(from, hitAt)));
      }
      spans.add(
        TextSpan(
          text: hitName,
          style: TextStyle(color: color, fontWeight: FontWeight.w700),
        ),
      );
      from = hitAt + hitName.length;
    }
    return Text.rich(TextSpan(style: style, children: spans));
  }
}

/// 正文富文本渲染：支持四色荧光划线背景与可选的 X-Ray 人名高亮。
class _ReaderRichText extends StatelessWidget {
  const _ReaderRichText({
    required this.text,
    required this.style,
    required this.color,
    this.baseOffset = 0,
    this.pattern,
    this.annotations = const <ReaderAnnotation>[],
    this.ttsRange,
    this.darkPaper = false,
    this.scaler,
    this.textAlign = TextAlign.left,
  });

  final String text;
  final int baseOffset;
  final TextStyle style;
  final Color color;
  final RegExp? pattern;
  final List<ReaderAnnotation> annotations;
  final ({int start, int end})? ttsRange;
  final bool darkPaper;
  final TextScaler? scaler;
  final TextAlign textAlign;

  @override
  Widget build(BuildContext context) {
    final len = text.length;
    final nameMatches =
        pattern?.allMatches(text).toList() ?? const <RegExpMatch>[];
    final localHighlights =
        <({int start, int end, Color fill, Color underline})>[];
    for (final a in annotations) {
      final s = (a.startOffset - baseOffset).clamp(0, len);
      final e = (a.endOffset - baseOffset).clamp(0, len);
      if (e > s) {
        localHighlights.add((
          start: s,
          end: e,
          fill: a.color.highlightFill(dark: darkPaper),
          underline: a.color.swatch,
        ));
      }
    }
    final localTtsStart = ttsRange == null
        ? -1
        : (ttsRange!.start - baseOffset).clamp(0, len);
    final localTtsEnd = ttsRange == null
        ? -1
        : (ttsRange!.end - baseOffset).clamp(0, len);
    final hasTts = ttsRange != null && localTtsEnd > localTtsStart;

    if (nameMatches.isEmpty && localHighlights.isEmpty && !hasTts) {
      return Text(text, style: style, textScaler: scaler, textAlign: textAlign);
    }

    // 收集所有区间边界点，切分出互不重叠的文本片段。
    final cuts = <int>{0, len};
    for (final m in nameMatches) {
      cuts.add(m.start);
      cuts.add(m.end);
    }
    for (final h in localHighlights) {
      cuts.add(h.start);
      cuts.add(h.end);
    }
    if (hasTts) {
      cuts.add(localTtsStart);
      cuts.add(localTtsEnd);
    }
    final points = cuts.toList()..sort();

    final spans = <TextSpan>[];
    for (var i = 0; i < points.length - 1; i++) {
      final a = points[i];
      final b = points[i + 1];
      if (b <= a) continue;
      final isName = nameMatches.any((m) => m.start <= a && m.end >= b);
      final isTts = hasTts && localTtsStart <= a && localTtsEnd >= b;
      Color? bgFill;
      Color? underlineColor;
      for (final h in localHighlights) {
        if (h.start <= a && h.end >= b) {
          bgFill = h.fill;
          underlineColor = h.underline;
        }
      }
      if (!isName && !isTts && bgFill == null) {
        spans.add(TextSpan(text: text.substring(a, b)));
      } else {
        spans.add(
          TextSpan(
            text: text.substring(a, b),
            style: TextStyle(
              color: isTts ? color : null,
              // 人物（X-Ray）高亮改用浅虚线下划线，避免正文中突然出现刺眼粉红文字
              backgroundColor:
                  bgFill ??
                  (isTts
                      ? color.withValues(alpha: darkPaper ? 0.22 : 0.14)
                      : isName
                      ? color.withValues(alpha: darkPaper ? 0.14 : 0.08)
                      : null),
              decoration: (underlineColor != null || isName)
                  ? TextDecoration.underline
                  : null,
              decorationColor: (underlineColor ?? color).withValues(
                alpha: underlineColor != null ? 0.65 : 0.45,
              ),
              decorationStyle: underlineColor != null
                  ? TextDecorationStyle.solid
                  : TextDecorationStyle.dotted,
            ),
          ),
        );
      }
    }
    return Text.rich(
      TextSpan(style: style, children: spans),
      textScaler: scaler,
      textAlign: textAlign,
    );
  }
}

class _PagedReader extends StatefulWidget {
  const _PagedReader({
    super.key,
    required this.pages,
    required this.style,
    this.namePattern,
    required this.nameColor,
    required this.annotationsForChapter,
    this.ttsRange,
    required this.darkPaper,
    required this.backdrop,
    required this.marginLeft,
    required this.marginRight,
    required this.initialPage,
    required this.mode,
    required this.topReserve,
    required this.bottomReserve,
    this.imageDir,
    this.textAlign = TextAlign.left,
    required this.onPageChanged,
    required this.onSettled,
    required this.onBeyondNext,
    required this.onBeyondPrev,
    required this.onToggleBars,
    this.onLongPress,
    this.onLongPressAt,
    this.clickActions,
    this.onPrevChapter,
    this.onNextChapter,
  });

  final List<_FlowPage> pages;
  final TextStyle style;

  /// 人名高亮正则（null = 不高亮）。
  final RegExp? namePattern;

  /// 人名高亮颜色。
  final Color nameColor;

  final List<ReaderAnnotation> Function(int chapter) annotationsForChapter;
  final ({int chapter, int start, int end})? ttsRange;
  final bool darkPaper;

  /// 页面不透明底色（阅读背景色），保证覆盖 / 淡入动画不会透出下页文字。
  final Color backdrop;

  /// 文字左右边距（页面全屏出血，边距在页面内部实现）。
  final double marginLeft;
  final double marginRight;
  final int initialPage;
  final PageTurnMode mode;
  final double topReserve;
  final double bottomReserve;
  final String? imageDir;
  final TextAlign textAlign;
  final ValueChanged<int> onPageChanged;

  /// 滚动 / 动画落稳后回调（用于跨章落章与页流刷新）。
  final VoidCallback onSettled;
  final VoidCallback onBeyondNext;
  final VoidCallback onBeyondPrev;
  final VoidCallback onToggleBars;
  final VoidCallback? onLongPress;
  final ValueChanged<Offset>? onLongPressAt;
  final List<String>? clickActions;
  final VoidCallback? onPrevChapter;
  final VoidCallback? onNextChapter;

  @override
  State<_PagedReader> createState() => _PagedReaderState();
}

class _PagedReaderState extends State<_PagedReader> {
  late final PageController _controller = PageController(
    initialPage: widget.initialPage,
  );

  // ---- 拖过边缘自动翻章：累积超过边缘的拖动距离 ----
  static const double _beyondPullPx = 24;
  double _pullNext = 0;
  double _pullPrev = 0;
  bool _beyondFired = false;

  bool _onScrollNotification(ScrollNotification notification) {
    if (notification is ScrollStartNotification) {
      _pullNext = 0;
      _pullPrev = 0;
      _beyondFired = false;
    } else if (notification is ScrollEndNotification) {
      widget.onSettled();
    } else if (notification is OverscrollNotification &&
        notification.dragDetails != null &&
        !_beyondFired) {
      final metrics = notification.metrics;
      final atEnd = metrics.pixels >= metrics.maxScrollExtent - 0.5;
      final atStart = metrics.pixels <= metrics.minScrollExtent + 0.5;
      final pull = notification.overscroll.abs();
      if (atEnd) {
        // 已在本章最后一页，还在继续拖 → 进下一章
        _pullPrev = 0;
        _pullNext += pull;
        if (_pullNext > _beyondPullPx) {
          _beyondFired = true;
          widget.onBeyondNext();
        }
      } else if (atStart) {
        // 已在本章第一页，还在往回拖 → 上一章
        _pullNext = 0;
        _pullPrev += pull;
        if (_pullPrev > _beyondPullPx) {
          _beyondFired = true;
          widget.onBeyondPrev();
        }
      }
    }
    return false;
  }

  /// 无动画平移若干页（跨章落章时对齐页流用；视觉内容保持不变）。
  /// 注意不要按旧范围裁剪：调用方会在同一帧内换成新页流，
  /// 目标位置对新页流的范围是合法的。
  void shiftPages(double deltaPages) {
    if (!_controller.hasClients) return;
    final pos = _controller.position;
    if (!pos.hasPixels || !pos.hasViewportDimension) return;
    var target = pos.pixels + deltaPages * pos.viewportDimension;
    if (target < 0) target = 0;
    pos.jumpTo(target);
  }

  /// 是否处于静止状态（无拖拽 / 无惯性动画）。
  bool get isIdle =>
      !(_controller.hasClients &&
          _controller.position.isScrollingNotifier.value);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void animateNext() {
    final current = (_controller.page ?? widget.initialPage.toDouble()).round();
    if (current >= widget.pages.length - 1) return;
    _controller.nextPage(
      duration: const Duration(milliseconds: 230),
      curve: Curves.easeOut,
    );
  }

  void animatePrev() {
    final current = (_controller.page ?? widget.initialPage.toDouble()).round();
    if (current <= 0) return;
    _controller.previousPage(
      duration: const Duration(milliseconds: 230),
      curve: Curves.easeOut,
    );
  }

  /// 朗读自动跟随：无动画跳到指定页（页流索引）。
  void jumpToIndex(int index) {
    if (!_controller.hasClients) return;
    final target = index.clamp(0, widget.pages.length - 1);
    final current = (_controller.page ?? widget.initialPage.toDouble()).round();
    if (target == current) return;
    _controller.jumpToPage(target);
  }

  void _onTapUp(TapUpDetails details, Size size) {
    final x = size.width <= 0 ? .5 : details.localPosition.dx / size.width;
    final y = size.height <= 0 ? .5 : details.localPosition.dy / size.height;
    final actions = widget.clickActions;
    if (actions != null && actions.length == 9) {
      final col = x < 1 / 3 ? 0 : (x > 2 / 3 ? 2 : 1);
      final row = y < 1 / 3 ? 0 : (y > 2 / 3 ? 2 : 1);
      switch (actions[row * 3 + col]) {
        case 'prev':
          widget.onBeyondPrev();
          return;
        case 'next':
          widget.onBeyondNext();
          return;
        case 'menu':
          widget.onToggleBars();
          return;
        case 'prevChapter':
          (widget.onPrevChapter ?? widget.onBeyondPrev)();
          return;
        case 'nextChapter':
          (widget.onNextChapter ?? widget.onBeyondNext)();
          return;
        case 'none':
          return;
      }
    }
    if (x < .3) {
      widget.onBeyondPrev();
    } else if (x > .7) {
      widget.onBeyondNext();
    } else {
      widget.onToggleBars();
    }
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final size = Size(constraints.maxWidth, constraints.maxHeight);
        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapUp: (details) => _onTapUp(details, size),
          onLongPressStart:
              (widget.onLongPressAt != null || widget.onLongPress != null)
              ? (details) {
                  if (widget.onLongPressAt != null) {
                    widget.onLongPressAt!(details.localPosition);
                  } else {
                    widget.onLongPress?.call();
                  }
                }
              : null,
          child: NotificationListener<ScrollNotification>(
            onNotification: _onScrollNotification,
            child: PageView.builder(
              controller: _controller,
              // 阅读 3.0 风格吸附：固定速率（约 300ms/页）取代默认弹簧，
              // 消除翻页末段 400~500ms 的“磨蹭尾巴”（跨章落章时尤其明显）。
              physics: const PageSnapPhysics(),
              itemCount: widget.pages.length,
              onPageChanged: widget.onPageChanged,
              itemBuilder: (context, index) {
                final fp = widget.pages[index];
                final content = Container(
                  color: widget.backdrop,
                  child: Padding(
                    padding: EdgeInsets.fromLTRB(
                      widget.marginLeft,
                      widget.topReserve,
                      widget.marginRight,
                      widget.bottomReserve,
                    ),
                    child: SizedBox.expand(
                      child: _PageContentView(
                        page: fp,
                        style: widget.style,
                        color: widget.nameColor,
                        pattern: widget.namePattern,
                        annotations: widget.annotationsForChapter(fp.chapter),
                        ttsRange:
                            widget.ttsRange != null &&
                                widget.ttsRange!.chapter == fp.chapter
                            ? (
                                start: widget.ttsRange!.start,
                                end: widget.ttsRange!.end,
                              )
                            : null,
                        darkPaper: widget.darkPaper,
                        imageDir: widget.imageDir,
                        textAlign: widget.textAlign,
                      ),
                    ),
                  ),
                );
                if (widget.mode == PageTurnMode.slide) return content;
                return AnimatedBuilder(
                  animation: _controller,
                  builder: (context, child) {
                    var delta = 0.0;
                    if (_controller.position.haveDimensions) {
                      delta =
                          index -
                          (_controller.page ??
                              _controller.initialPage.toDouble());
                    } else {
                      delta = index - _controller.initialPage.toDouble();
                    }
                    if (widget.mode == PageTurnMode.cover) {
                      // == 覆盖翻页：对照阅读 3.0 的 CoverPageDelegate 逐行移植 ==
                      // NEXT：当前页跟手向左滑出（cur 以 offsetX 平移），
                      //       下一页固定在底层、从右侧逐渐露出（next 原位 + clipRect）；
                      // PREV：上一页从左侧滑入，盖住原地不动的当前页。
                      // 钉住页渲染细节见 cover_turn.dart（含显式裁剪与像素级回归测试）。
                      return CoverTurnItem(
                        delta: delta,
                        width: size.width,
                        shadowWidth:
                            30 / MediaQuery.devicePixelRatioOf(context),
                        child: child ?? content,
                      );
                    }
                    // 淡入：所有页吸附原地（抵消 PageView 位移），仅上层页切换透明度
                    final opacity = delta > 0
                        ? (1 - delta).clamp(0.0, 1.0).toDouble()
                        : 1.0;
                    return Opacity(
                      opacity: opacity,
                      child: Transform.translate(
                        offset: Offset(-delta * size.width, 0),
                        child: child,
                      ),
                    );
                  },
                  child: content,
                );
              },
            ),
          ),
        );
      },
    );
  }
}

/// 跨章连页中的一页：切好的正文文本 + 所属章节 + 章内起始偏移 + 可选图文块。
class _FlowPage {
  const _FlowPage(
    this.chapter,
    this.text,
    this.startOffset, [
    this.blocks = const [],
    this.continuationHint,
    this.adjustedLineHeight,
  ]);

  final int chapter;
  final String text;
  final int startOffset;
  final List<PageBlock> blocks;
  final String? continuationHint;
  final double? adjustedLineHeight;
}

/// 单页图文混排画布（覆盖 / 滑动 / 淡入 / 仿真共用的纯文本或图文块渲染）。
class _PageContentView extends StatelessWidget {
  const _PageContentView({
    required this.page,
    required this.style,
    required this.color,
    required this.darkPaper,
    this.pattern,
    this.annotations = const <ReaderAnnotation>[],
    this.ttsRange,
    this.imageDir,
    this.textAlign = TextAlign.left,
  });

  final _FlowPage page;
  final TextStyle style;
  final Color color;
  final RegExp? pattern;
  final List<ReaderAnnotation> annotations;
  final ({int start, int end})? ttsRange;
  final bool darkPaper;
  final String? imageDir;
  final TextAlign textAlign;

  @override
  Widget build(BuildContext context) {
    final blocks = page.blocks;
    final effectiveStyle = page.adjustedLineHeight != null
        ? style.copyWith(height: page.adjustedLineHeight)
        : style;
    final Widget body;
    if (blocks.isEmpty) {
      body = _ReaderRichText(
        text: page.text,
        baseOffset: page.startOffset,
        style: effectiveStyle,
        color: color,
        pattern: pattern,
        annotations: annotations,
        ttsRange: ttsRange,
        darkPaper: darkPaper,
        scaler: TextScaler.noScaling,
        textAlign: textAlign,
      );
    } else {
      final onlyImages = blocks.every((b) => b is PageImageBlock);
      body = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisAlignment: onlyImages
            ? MainAxisAlignment.center
            : MainAxisAlignment.start,
        children: [
          for (var i = 0; i < blocks.length; i++)
            switch (blocks[i]) {
              PageTextBlock(:final start, :final text, :final bottomGap) =>
                Padding(
                  padding: EdgeInsets.only(
                    bottom: i + 1 < blocks.length ? bottomGap : 0,
                  ),
                  child: _ReaderRichText(
                    text: text,
                    baseOffset: start,
                    style: effectiveStyle,
                    color: color,
                    pattern: pattern,
                    annotations: annotations,
                    ttsRange: ttsRange,
                    darkPaper: darkPaper,
                    scaler: TextScaler.noScaling,
                    textAlign: textAlign,
                  ),
                ),
              PageImageBlock(:final imageName, :final width, :final height) =>
                Padding(
                  padding: EdgeInsets.symmetric(vertical: onlyImages ? 0 : 4),
                  child: Center(
                    child: BookImage(
                      name: imageName,
                      dir: imageDir,
                      width: width,
                      height: height,
                      darkPaper: darkPaper,
                    ),
                  ),
                ),
            },
        ],
      );
    }
    final hint = page.continuationHint;
    if (hint == null) return body;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.only(bottom: 4),
          child: Text(
            '上页续：$hint',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 11,
              height: 1.25,
              color: style.color?.withValues(alpha: darkPaper ? 0.50 : 0.42),
            ),
          ),
        ),
        Expanded(child: body),
      ],
    );
  }
}

// ==================== 滚动视图 ====================

/// 滚动阅读里的一段章节正文。
///
/// 滚动模式不再是「一章一个 ListView」：相邻章节的正文被拼进同一个列表，
/// 章与章之间没有任何跳转/停顿——这正是用户反馈的要求
/// 「滚动阅读什么时候能支持直接滑到下一章」。
class _ScrollChapterText {
  const _ScrollChapterText({required this.chapter, required this.text});

  final int chapter;
  final String text;
}

class _ScrollReader extends StatefulWidget {
  const _ScrollReader({
    super.key,
    required this.chapters,
    required this.style,
    this.namePattern,
    required this.nameColor,
    required this.annotationsForChapter,
    this.ttsRange,
    required this.darkPaper,
    required this.marginLeft,
    required this.marginRight,
    required this.topReserve,
    required this.bottomReserve,
    required this.initialChapter,
    required this.initialOffset,
    required this.onPositionChanged,
    required this.onNeedNext,
    required this.onToggleBars,
    this.onLongPressParagraph,
    this.onNeedPrev,
    this.imageDir,
    this.paragraphGap = 12,
    this.textAlign = TextAlign.left,
  });

  /// 插图目录（EPUB 图片；空则正文里的图片标记显示为「［插图］」）。
  final String? imageDir;
  final TextAlign textAlign;

  /// 参与的章节（按章节号升序、且连续），首个是本次阅读的起始章。
  final List<_ScrollChapterText> chapters;

  final TextStyle style;

  /// 人名高亮正则（null = 不高亮）。
  final RegExp? namePattern;

  /// 人名高亮颜色。
  final Color nameColor;
  final List<ReaderAnnotation> Function(int chapter) annotationsForChapter;
  final ({int chapter, int start, int end})? ttsRange;
  final bool darkPaper;
  final double marginLeft;
  final double marginRight;
  final double topReserve;
  final double bottomReserve;

  /// 打开时的定位章节与章内偏移。
  final int initialChapter;
  final int initialOffset;

  /// 可见位置变化（滚动停下后回调），用于保存进度与同步目录/页眉。
  final void Function(int chapter, int offset) onPositionChanged;

  /// 滚到已加载章节的末尾时回调，让上层把下一章接进来。
  final VoidCallback onNeedNext;

  /// 滚回已加载章节的最前面时回调，让上层把上一章接进来。
  final VoidCallback? onNeedPrev;

  final VoidCallback onToggleBars;

  /// 长按段落时触发（用于划线 / 批注 / 金句卡片 / 问小樱）。
  final void Function(int chapter, int offset, String paragraph)?
  onLongPressParagraph;

  /// 段间距（px，见 [AppPrefs.paragraphSpacing]）。
  final double paragraphGap;

  @override
  State<_ScrollReader> createState() => _ScrollReaderState();
}

class _ScrollReaderState extends State<_ScrollReader> {
  List<String> _paragraphs = const [];

  /// 每段所属章节号。
  List<int> _paraChapter = const [];

  /// 每段在本章正文里的起始偏移。
  List<int> _paraOffset = const [];
  String _sig = '';

  final Map<int, GlobalKey> _keys = {};
  ScrollController? _scroll;
  Timer? _settleTimer;
  double _viewportHeight = 0;
  int _pendingParagraph = -1;
  int _correctAttempts = 0;

  @override
  void initState() {
    super.initState();
    _rebuildItems();
    _pendingParagraph = _paragraphFor(
      widget.initialChapter,
      widget.initialOffset,
    );
  }

  @override
  void didUpdateWidget(covariant _ScrollReader oldWidget) {
    super.didUpdateWidget(oldWidget);
    final sig = _signatureOf(widget.chapters);
    if (sig == _sig) return;
    final previousFirst = oldWidget.chapters.isEmpty
        ? -1
        : oldWidget.chapters.first.chapter;
    final newFirst = widget.chapters.isEmpty
        ? -1
        : widget.chapters.first.chapter;
    // 往前接章（新的首章号更小）：内容整体下移，必须把滚动位置同步
    // 下移同样高度，否则用户会看到正文「跳一下」。
    final prepended = previousFirst >= 0 && newFirst < previousFirst;
    final double shift = prepended ? _prependedHeight(previousFirst) : 0;
    _rebuildItems();
    if (prepended) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final scroll = _scroll;
        if (!mounted || scroll == null || !scroll.hasClients) return;
        scroll.jumpTo(
          (scroll.offset + shift).clamp(0.0, scroll.position.maxScrollExtent),
        );
      });
      return;
    }
    // 章节列表只在尾部追加：滚动位置天然保持，不需要重算。
    // 首章变了（换书 / 跳章 / 流重排）才重新定位。
    if (previousFirst != newFirst) {
      _keys.clear();
      _pendingParagraph = _paragraphFor(
        widget.initialChapter,
        widget.initialOffset,
      );
      _correctAttempts = 10;
      WidgetsBinding.instance.addPostFrameCallback((_) => _tryCorrect());
    }
  }

  /// 估算「新接进来的前序章节」渲染后的高度（用于滚动位置补偿）。
  ///
  /// 用和正文相同的 [TextStyle] 与可用宽度做一次 TextPainter 测量，
  /// 误差只来自字形舍入，视觉上察觉不到；比“按段数乘行高”准得多。
  double _prependedHeight(int oldFirstChapter) {
    final width =
        (MediaQuery.sizeOf(context).width -
                widget.marginLeft -
                widget.marginRight)
            .clamp(1.0, double.infinity);
    var total = 0.0;
    for (final c in widget.chapters) {
      if (c.chapter >= oldFirstChapter) break;
      for (final line in c.text.split('\n')) {
        if (line.trim().isEmpty) {
          total += widget.style.fontSize ?? 16;
          continue;
        }
        final painter = TextPainter(
          text: TextSpan(text: line, style: widget.style),
          textDirection: TextDirection.ltr,
          textScaler: TextScaler.noScaling,
        )..layout(maxWidth: width);
        total += painter.height + widget.paragraphGap;
        painter.dispose();
      }
    }
    return total;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_scroll == null) {
      _viewportHeight = MediaQuery.sizeOf(context).height;
      final estimate = _viewportHeight * 0.9;
      _scroll = ScrollController(
        initialScrollOffset:
            _pendingParagraph.clamp(0, _paragraphs.length) * estimate,
      );
      if (_pendingParagraph > 0) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          _correctAttempts = 10;
          _tryCorrect();
        });
      }
    }
  }

  @override
  void dispose() {
    _settleTimer?.cancel();
    _scroll?.dispose();
    super.dispose();
  }

  /// 章节列表签名：变化时重建段落 → 章节/偏移映射。
  String _signatureOf(List<_ScrollChapterText> chapters) =>
      chapters.map((c) => '${c.chapter}:${c.text.length}').join(',');

  /// 把连续章节正文切成段落，并记录每段所属章节与章内偏移。
  void _rebuildItems() {
    final paragraphs = <String>[];
    final chaptersOf = <int>[];
    final offsets = <int>[];
    for (final c in widget.chapters) {
      final lines = c.text.split('\n');
      var offset = 0;
      for (final line in lines) {
        paragraphs.add(line);
        chaptersOf.add(c.chapter);
        offsets.add(offset);
        offset += line.length + 1;
      }
    }
    _paragraphs = paragraphs;
    _paraChapter = chaptersOf;
    _paraOffset = offsets;
    _sig = _signatureOf(widget.chapters);
  }

  /// (章节, 章内偏移) → 整个流里的段落下标。
  int _paragraphFor(int chapter, int offset) {
    var lo = 0;
    var hi = _paragraphs.length - 1;
    if (hi < 0) return 0;
    // 先按章节二分，定位该章第一个段落
    var first = -1;
    while (lo <= hi) {
      final mid = (lo + hi) >> 1;
      if (_paraChapter[mid] < chapter) {
        lo = mid + 1;
      } else {
        if (_paraChapter[mid] == chapter) first = mid;
        hi = mid - 1;
      }
    }
    if (first < 0) return lo.clamp(0, _paragraphs.length - 1).toInt();
    // 再在该章内按偏移二分
    var a = first;
    var b = first;
    while (b + 1 < _paragraphs.length && _paraChapter[b + 1] == chapter) {
      b++;
    }
    while (a < b) {
      final mid = (a + b + 1) >> 1;
      if (_paraOffset[mid] <= offset) {
        a = mid;
      } else {
        b = mid - 1;
      }
    }
    return a;
  }

  void _tryCorrect() {
    if (!mounted || _correctAttempts <= 0 || _pendingParagraph < 0) return;
    _correctAttempts--;
    final ctx = _keys[_pendingParagraph]?.currentContext;
    if (ctx != null) {
      Scrollable.ensureVisible(
        ctx,
        alignment: 0,
        duration: const Duration(milliseconds: 160),
        curve: Curves.easeOut,
      );
      return;
    }
    Future.delayed(const Duration(milliseconds: 140), _tryCorrect);
  }

  void scrollPageDown() {
    final scroll = _scroll;
    if (scroll == null || !scroll.hasClients) return;
    final target = (scroll.offset + _viewportHeight * 0.85).clamp(
      0.0,
      scroll.position.maxScrollExtent,
    );
    scroll.animateTo(
      target,
      duration: const Duration(milliseconds: 240),
      curve: Curves.easeOut,
    );
    widget.onNeedNext();
  }

  void scrollPageUp() {
    final scroll = _scroll;
    if (scroll == null || !scroll.hasClients) return;
    final target = (scroll.offset - _viewportHeight * 0.85).clamp(
      0.0,
      scroll.position.maxScrollExtent,
    );
    scroll.animateTo(
      target,
      duration: const Duration(milliseconds: 240),
      curve: Curves.easeOut,
    );
  }

  /// 朗读自动跟随：把指定原文偏移处的段落滚动到视口顶部。
  void scrollToOffset(int chapter, int offset) {
    final index = _paragraphFor(chapter, offset);
    if (index < 0 || index >= _paragraphs.length) return;
    _pendingParagraph = index;
    _correctAttempts = 6;
    _tryCorrect();
  }

  bool _onNotification(ScrollNotification notification) {
    // 快到已加载内容的末尾时，提前把下一章接进来，
    // 这样手指不会先撞到"到底了"再等章节加载。
    if (notification is ScrollUpdateNotification) {
      final pos = notification.metrics;
      if (pos.maxScrollExtent - pos.pixels < _viewportHeight * 1.2) {
        widget.onNeedNext();
      }
      if (pos.pixels < _viewportHeight * 0.6) {
        widget.onNeedPrev?.call();
      }
    }
    if (notification is ScrollEndNotification) {
      _settleTimer?.cancel();
      _settleTimer = Timer(const Duration(milliseconds: 180), _settle);
      if (notification.metrics.extentAfter < 2) widget.onNeedNext();
      if (notification.metrics.extentBefore < 2) widget.onNeedPrev?.call();
    }
    return false;
  }

  void _settle() {
    if (!mounted) return;
    final index = _firstVisibleParagraph();
    if (index < 0 || index >= _paragraphs.length) return;
    widget.onPositionChanged(_paraChapter[index], _paraOffset[index]);
  }

  int _firstVisibleParagraph() {
    final indices = _keys.keys.toList()..sort();
    for (final i in indices) {
      final ctx = _keys[i]?.currentContext;
      if (ctx == null) continue;
      final box = ctx.findRenderObject();
      if (box is! RenderBox || !box.attached) continue;
      final dy = box.localToGlobal(Offset.zero).dy;
      final h = box.size.height;
      if (dy + h > 8) return i;
    }
    return 0;
  }

  @override
  Widget build(BuildContext context) {
    return NotificationListener<ScrollNotification>(
      onNotification: _onNotification,
      child: ListView.builder(
        controller: _scroll,
        padding: EdgeInsets.fromLTRB(
          widget.marginLeft,
          widget.topReserve,
          widget.marginRight,
          widget.bottomReserve + 60,
        ),
        itemCount: _paragraphs.length,
        scrollCacheExtent: const ScrollCacheExtent.pixels(1600),
        itemBuilder: (context, index) {
          final paragraph = _paragraphs[index];
          final key = _keys.putIfAbsent(index, () => GlobalKey());
          if (paragraph.trim().isEmpty) {
            return SizedBox(key: key, height: widget.style.fontSize ?? 16);
          }
          // 插图占位标记 → 渲染成图片（用户反馈：书里的插图不能加载）
          final imgName = _imageNameOf(paragraph);
          if (imgName != null) {
            return GestureDetector(
              key: key,
              behavior: HitTestBehavior.opaque,
              onTap: widget.onToggleBars,
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 10),
                child: BookImage(
                  name: imgName,
                  dir: widget.imageDir,
                  darkPaper: widget.darkPaper,
                ),
              ),
            );
          }
          return GestureDetector(
            key: key,
            behavior: HitTestBehavior.opaque,
            onTap: widget.onToggleBars,
            onLongPress: widget.onLongPressParagraph == null
                ? null
                : () => widget.onLongPressParagraph!(
                    _paraChapter[index],
                    _paraOffset[index],
                    paragraph,
                  ),
            child: Padding(
              // 段间距可调（用户反馈：段与段之间的空隙太大/太小）
              padding: EdgeInsets.only(bottom: widget.paragraphGap),
              child: _ReaderRichText(
                text: paragraph,
                baseOffset: _paraOffset[index],
                style: widget.style,
                color: widget.nameColor,
                pattern: widget.namePattern,
                annotations: widget.annotationsForChapter(_paraChapter[index]),
                ttsRange:
                    widget.ttsRange != null &&
                        widget.ttsRange!.chapter == _paraChapter[index]
                    ? (start: widget.ttsRange!.start, end: widget.ttsRange!.end)
                    : null,
                darkPaper: widget.darkPaper,
                scaler: TextScaler.noScaling,
                textAlign: widget.textAlign,
              ),
            ),
          );
        },
      ),
    );
  }
}

/// 插图占位标记的解析：`\u0001IMG:xxx.png\u0001` → `xxx.png`。
///
/// 与 [EpubParser.imageMarkerPrefix] 保持一致（见其注释：用控制字符是为了
/// 不与正文冲突、也不会被 TTS 朗读出来）。
String? _imageNameOf(String paragraph) {
  const prefix = '\u0001IMG:';
  const suffix = '\u0001';
  final t = paragraph.trim();
  if (!t.startsWith(prefix) || !t.endsWith(suffix)) return null;
  final name = t.substring(prefix.length, t.length - suffix.length);
  return name.isEmpty ? null : name;
}

/// 正文插图（从书籍缓存目录读取）。
///
/// EPUB 导入或按章按需解析时将图片落盘到 `<cacheDir>/img/`，阅读器在所有模式下按
/// `\u0001IMG:<文件名>\u0001` 占位标记加载真图，读不到时再异步降级为「［插图］」。
class BookImage extends StatelessWidget {
  const BookImage({
    super.key,
    required this.name,
    this.dir,
    this.width,
    this.height,
    this.darkPaper = false,
  });

  final String name;

  /// 图片目录（为空则只显示占位）。
  final String? dir;

  /// 分页排版计算出的展示宽/高（滚动模式为 null）。
  final double? width;
  final double? height;
  final bool darkPaper;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final placeholder = Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(
            Icons.image_outlined,
            size: 16,
            color: scheme.onSurfaceVariant.withValues(alpha: .6),
          ),
          const SizedBox(width: 6),
          Text(
            '［插图］',
            style: TextStyle(
              fontSize: 12.5,
              color: scheme.onSurfaceVariant.withValues(alpha: .6),
            ),
          ),
        ],
      ),
    );

    final d = dir;
    if (d == null || d.isEmpty) return placeholder;
    final file = File('$d/$name');
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final logicalW = width ?? MediaQuery.sizeOf(context).width;
    final cacheWidth = (logicalW * dpr).clamp(180.0, 1440.0).round();

    Widget img = ClipRRect(
      borderRadius: BorderRadius.circular(10),
      child: Image.file(
        file,
        width: width,
        height: height,
        fit: BoxFit.contain,
        cacheWidth: cacheWidth,
        gaplessPlayback: true,
        errorBuilder: (_, _, _) => placeholder,
        frameBuilder: (_, child, frame, wasSync) {
          if (wasSync || frame != null) return child;
          if (width != null && height != null) {
            return SizedBox(width: width, height: height);
          }
          return placeholder;
        },
      ),
    );

    if (darkPaper) {
      img = DecoratedBox(
        decoration: BoxDecoration(
          color: const Color(0xFFDAD5CC),
          borderRadius: BorderRadius.circular(10),
        ),
        child: Padding(padding: const EdgeInsets.all(4), child: img),
      );
      if (width != null && height != null) {
        img = SizedBox(width: width, height: height, child: img);
      }
    }

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () {
        Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (_) => ReaderImageViewerPage.file(file, caption: name),
          ),
        );
      },
      child: img,
    );
  }
}

/// 将 1..9999 的正整数转换为常见中文数字（如 11 → 十一，265 → 二百六十五）。
@visibleForTesting
String intToChineseNumeral(int n) {
  if (n <= 0 || n >= 10000) return '$n';
  const digits = ['零', '一', '二', '三', '四', '五', '六', '七', '八', '九'];
  const units = ['', '十', '百', '千'];
  final s = '$n';
  final buf = StringBuffer();
  var zeroPending = false;
  for (var i = 0; i < s.length; i++) {
    final d = s.codeUnitAt(i) - 48;
    final pos = s.length - 1 - i;
    if (d == 0) {
      if (buf.isNotEmpty) zeroPending = true;
    } else {
      if (zeroPending) {
        buf.write('零');
        zeroPending = false;
      }
      if (!(d == 1 && pos == 1 && buf.isEmpty)) {
        buf.write(digits[d]);
      }
      buf.write(units[pos]);
    }
  }
  return buf.toString();
}

/// 过滤并排序目录匹配索引：支持章节名关键词、阿拉伯数字与中文数字章节名（如搜 `11` 命中 `第十一节` 与第 11 章）。
@visibleForTesting
List<int> filterChapterIndices(List<ChapterRef> chapters, String query) {
  final q = query.trim();
  if (q.isEmpty) {
    return [for (var i = 0; i < chapters.length; i++) i];
  }
  final qLower = q.toLowerCase();
  final numVal = int.tryParse(q);
  String? cnNum;
  String? cnNumAlt;
  if (numVal != null && numVal > 0 && numVal < 10000) {
    cnNum = intToChineseNumeral(numVal);
    if (cnNum.startsWith('二百') || cnNum.startsWith('二千')) {
      cnNumAlt = '两${cnNum.substring(1)}';
    }
  }

  final out = <int>[];
  final seen = <int>{};

  // 纯数字搜索时，优先把 1-based 第 N 章放到结果首位
  if (numVal != null && numVal >= 1 && numVal <= chapters.length) {
    final idx = numVal - 1;
    out.add(idx);
    seen.add(idx);
  }

  for (var i = 0; i < chapters.length; i++) {
    if (seen.contains(i)) continue;
    final title = chapters[i].title;
    final lower = title.toLowerCase();
    final hitText = lower.contains(qLower);
    final hitCn =
        (cnNum != null && title.contains(cnNum)) ||
        (cnNumAlt != null && title.contains(cnNumAlt));
    if (hitText || hitCn) {
      out.add(i);
      seen.add(i);
    }
  }
  return out;
}

/// 目录列表：打开时直接定位到「当前阅读的章节」，支持搜索章节名/数字/中文数字与正倒序切换。
class _ChapterList extends StatefulWidget {
  const _ChapterList({
    super.key,
    required this.book,
    required this.currentIndex,
    required this.onTap,
    this.reversed = false,
  });

  final Book book;
  final int currentIndex;
  final ValueChanged<int> onTap;
  final bool reversed;

  @override
  State<_ChapterList> createState() => _ChapterListState();
}

class _ChapterListState extends State<_ChapterList> {
  static const double _rowHeight = 48;
  static const double _sheetRatio = .62;

  final GlobalKey _currentKey = GlobalKey();
  final TextEditingController _jumpCtrl = TextEditingController();
  ScrollController? _controller;
  String _query = '';

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_controller != null) return;
    final viewport = MediaQuery.sizeOf(context).height * _sheetRatio;
    final displayPos = widget.reversed
        ? (widget.book.chapters.length - 1 - widget.currentIndex).clamp(
            0,
            999999,
          )
        : widget.currentIndex;
    final anchor = displayPos * _rowHeight - viewport / 3;
    _controller = ScrollController(
      initialScrollOffset: anchor < 0 ? 0 : anchor,
    );
    WidgetsBinding.instance.addPostFrameCallback((_) => _alignCurrent());
  }

  void _alignCurrent() {
    if (!mounted || _query.trim().isNotEmpty) return;
    final current = _currentKey.currentContext;
    if (current == null) return;
    Scrollable.ensureVisible(current, alignment: .33, duration: Duration.zero);
  }

  void scrollToCurrent() {
    if (!mounted) return;
    if (_query.isNotEmpty) {
      setState(() {
        _query = '';
        _jumpCtrl.clear();
      });
    }
    final ctrl = _controller;
    if (ctrl == null || !ctrl.hasClients) return;
    final len = widget.book.chapters.length;
    if (len == 0) return;
    final displayPos = widget.reversed
        ? (len - 1 - widget.currentIndex).clamp(0, len - 1)
        : widget.currentIndex.clamp(0, len - 1);
    final viewport = MediaQuery.sizeOf(context).height * _sheetRatio;
    final target = (displayPos * _rowHeight - viewport / 3).clamp(
      0.0,
      ctrl.position.maxScrollExtent,
    );
    ctrl.jumpTo(target);
  }

  @override
  void didUpdateWidget(covariant _ChapterList oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.reversed != widget.reversed && _query.trim().isEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) => scrollToCurrent());
    }
  }

  @override
  void dispose() {
    _controller?.dispose();
    _jumpCtrl.dispose();
    super.dispose();
  }

  /// 目录跳转：支持数字章节号或关键词匹配首条直接打开。
  void _jumpTo(String raw) {
    final q = raw.trim();
    if (q.isEmpty) return;
    final matches = filterChapterIndices(widget.book.chapters, q);
    if (matches.isNotEmpty) {
      FocusScope.of(context).unfocus();
      widget.onTap(matches.first);
      return;
    }
    final n = int.tryParse(q);
    if (n != null && n >= 1 && n <= widget.book.chapters.length) {
      FocusScope.of(context).unfocus();
      widget.onTap(n - 1);
    }
  }

  Widget _searchBar() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
      child: Row(
        children: [
          Expanded(
            child: TextField(
              controller: _jumpCtrl,
              keyboardType: TextInputType.text,
              textInputAction: TextInputAction.search,
              onChanged: (v) => setState(() => _query = v),
              onSubmitted: _jumpTo,
              style: const TextStyle(fontSize: 13),
              decoration: InputDecoration(
                isDense: true,
                hintText: '搜索章节名或输入章节号',
                prefixIcon: const Icon(Icons.search_rounded, size: 18),
                suffixIcon: _query.isEmpty
                    ? null
                    : IconButton(
                        tooltip: '清空',
                        icon: const Icon(Icons.close_rounded, size: 16),
                        onPressed: () {
                          _jumpCtrl.clear();
                          setState(() => _query = '');
                        },
                      ),
                border: const OutlineInputBorder(),
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 10,
                ),
              ),
            ),
          ),
          const SizedBox(width: 8),
          FilledButton.tonal(
            onPressed: () => _jumpTo(_jumpCtrl.text),
            style: FilledButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 14),
            ),
            child: const Text('跳转', style: TextStyle(fontSize: 13)),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final book = widget.book;
    final trimmed = _query.trim();
    final isFiltering = trimmed.isNotEmpty;
    final List<int> indices = isFiltering
        ? filterChapterIndices(book.chapters, trimmed)
        : widget.reversed
        ? [for (var i = book.chapters.length - 1; i >= 0; i--) i]
        : [for (var i = 0; i < book.chapters.length; i++) i];

    final list = indices.isEmpty
        ? Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Text(
                '未找到包含「$trimmed」的章节',
                style: TextStyle(
                  fontSize: 13,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          )
        : Scrollbar(
            controller: _controller,
            thumbVisibility: indices.length > 30,
            interactive: true,
            thickness: 8,
            radius: const Radius.circular(4),
            child: ListView.builder(
              controller: _controller,
              itemExtent: _rowHeight,
              itemCount: indices.length,
              itemBuilder: (context, pos) {
                final index = indices[pos];
                final isCurrent = index == widget.currentIndex;
                final chapter = book.chapters[index];
                return ListTile(
                  key: isCurrent && !isFiltering ? _currentKey : null,
                  dense: true,
                  visualDensity: VisualDensity.compact,
                  selected: isCurrent,
                  title: Text(
                    chapter.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: isCurrent ? FontWeight.w900 : FontWeight.w500,
                    ),
                  ),
                  trailing: isFiltering
                      ? Text(
                          '#${index + 1}',
                          style: TextStyle(
                            fontSize: 11,
                            color: Theme.of(context)
                                .colorScheme
                                .onSurfaceVariant,
                          ),
                        )
                      : (chapter.charCount > 0
                            ? Text(
                                '${chapter.charCount} 字',
                                style: const TextStyle(fontSize: 11),
                              )
                            : null),
                  onTap: () => widget.onTap(index),
                );
              },
            ),
          );

    if (book.chapterCount <= 1) return list;
    return Column(
      children: [
        _searchBar(),
        if (isFiltering)
          Padding(
            padding: const EdgeInsets.fromLTRB(18, 0, 18, 4),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(
                '找到 ${indices.length} 条匹配',
                style: TextStyle(
                  fontSize: 11.5,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          ),
        Expanded(child: list),
      ],
    );
  }
}
