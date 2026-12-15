import 'dart:async';

import 'ui/widgets/pet_egg.dart';
import 'ui/widgets/tts_mini_player.dart';
import 'data/persistence.dart';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'core/database/sakura_database.dart';
import 'core/providers/app_providers.dart';
import 'data/book_source.dart';
import 'data/book_store.dart';
import 'data/chinese_converter.dart';
import 'data/pet_guide.dart';
import 'data/pet_store.dart';
import 'data/prefs.dart';
import 'data/stats_store.dart';
import 'platform/tts_service.dart';
import 'source/source_store.dart';
import 'source/webview_engine.dart';
import 'theme/app_theme.dart';
import 'ui/agreement_gate.dart';
import 'ui/ai_chat_page.dart' show kAiChatActive;
import 'ui/home_page.dart';
import 'ui/reader/reader_page.dart';
import 'ui/splash_gate.dart';
import 'ui/widgets/gyro_halo_overlay.dart';
import 'ui/widgets/pet_guide_overlay.dart';
import 'ui/widgets/pet_overlay.dart';

class SakuraApp extends StatefulWidget {
  const SakuraApp({
    super.key,
    required this.prefs,
    required this.store,
    required this.sourceStore,
    required this.statsStore,
    required this.petStore,
    this.database,
    this.initialStorageGranted,
    this.storagePermissionFuture,
  });

  final AppPrefs prefs;
  final BookStore store;
  final SourceStore sourceStore;
  final StatsStore statsStore;
  final PetStore petStore;
  final SakuraDatabase? database;
  final bool? initialStorageGranted;
  final Future<bool>? storagePermissionFuture;

  @override
  State<SakuraApp> createState() => _SakuraAppState();
}

class _SakuraAppState extends State<SakuraApp> {
  @override
  void initState() {
    super.initState();
    _bindBackgroundTts();
  }

  @override
  void didUpdateWidget(covariant SakuraApp oldWidget) {
    super.didUpdateWidget(oldWidget);
    _bindBackgroundTts();
  }

  void _bindBackgroundTts() {
    final tts = TtsService.instance;
    unawaited(tts.setFloatingOverlayEnabled(widget.prefs.ttsFloatingOverlay));
    tts.onBackgroundProgress = (bookId, chapter, offset) {
      widget.store.updateProgress(bookId, chapter: chapter, offset: offset);
    };
    tts.onOpenReaderRequested = () {
      final bookId = tts.activeBookId;
      if (bookId == null || widget.petStore.readerActive) return;
      final nav = kRootNavigatorKey.currentState;
      if (nav == null) return;
      nav.push(
        MaterialPageRoute(
          builder: (_) => ReaderPage(
            store: widget.store,
            prefs: widget.prefs,
            bookId: bookId,
            chapterIndex: tts.activeChapterIndex,
          ),
        ),
      );
    };
    tts.onBackgroundNextChapter = (bookId, nextChapterIndex) async {
      if (!widget.prefs.ttsAutoNextChapter) return false;
      final book = widget.store.byId(bookId);
      if (book == null) return false;
      await widget.store.ensureChaptersLoaded(bookId);
      if (nextChapterIndex < 0 || nextChapterIndex >= book.chapterCount) {
        return false;
      }
      final content = createBookContent(book, widget.store);
      try {
        final raw = await content.chapterText(nextChapterIndex);
        var text = raw
            .replaceAll('\uFEFF', '')
            .replaceAll('\r\n', '\n')
            .replaceAll('\r', '\n');
        final purifier = ReaderPage.defaultTextPurifier;
        if (purifier != null) {
          text = purifier(
            text,
            bookTitle: book.title,
            sourceUrl: book.sourceUrl,
          );
        }
        text = ChineseConverter.convert(text, widget.prefs.chineseConvert);
        final paragraphs = splitForSpeechWithOffsets(text);
        if (paragraphs.isEmpty) return false;
        widget.store.updateProgress(
          bookId,
          chapter: nextChapterIndex,
          offset: 0,
        );
        final chapterTitle = book.chapters[nextChapterIndex].title.trim();
        tts.setActiveSession(
          bookId: bookId,
          chapterIndex: nextChapterIndex,
          bookTitle: book.title,
          chapterTitle: chapterTitle.isEmpty
              ? '第 ${nextChapterIndex + 1} 章'
              : chapterTitle,
          paragraphs: paragraphs,
        );
        await tts.start(
          paragraphs.map((p) => p.text).toList(),
          rate: widget.prefs.ttsRate,
          pitch: widget.prefs.ttsPitch.clamp(0.5, 2.0),
        );
        return tts.speaking;
      } catch (_) {
        return false;
      } finally {
        content.dispose();
      }
    };
  }

  @override
  Widget build(BuildContext context) {
    return ProviderScope(
      overrides: [
        if (widget.database != null)
          sakuraDatabaseProvider.overrideWithValue(widget.database),
        bookStoreProvider.overrideWith((_) => widget.store),
        prefsProvider.overrideWith((_) => widget.prefs),
        sourceStoreProvider.overrideWith((_) => widget.sourceStore),
        statsStoreProvider.overrideWith((_) => widget.statsStore),
        petStoreProvider.overrideWith((_) => widget.petStore),
      ],
      child: AnimatedBuilder(
        animation: widget.prefs,
        builder: (context, _) {
          return MaterialApp(
            title: '樱读',
            debugShowCheckedModeBanner: false,
            // 帧率浮层：设置页「性能」卡片可开，用来当场看真实帧率
            showPerformanceOverlay: widget.prefs.showPerformanceOverlay,
            // 根导航键：全局覆盖层（桌宠）用它打开面板（覆盖层 context 无 Navigator）
            navigatorKey: kRootNavigatorKey,
            // 路由观察者：引导锚点靠它感知「被其它页面盖住 / 重新露出」，
            // 从而支持跨页引导（放大镜 → 搜索页 → 返回 → 书架「＋」）
            navigatorObservers: [guideRouteObserver],
            theme: SakuraTheme.build(
              widget.prefs.accent,
              Brightness.light,
              visualStyle: widget.prefs.visualStyle,
            ),
            darkTheme: SakuraTheme.build(
              widget.prefs.accent,
              Brightness.dark,
              visualStyle: widget.prefs.visualStyle,
            ),
            themeMode: widget.prefs.themeMode,
            // 隐藏 WebView 宿主：在线书正文渲染用（1×1 像素，仅被使用时构建）；
            // 全局悬浮桌宠叠加在所有页面之上（开屏 / 权限页隐藏，阅读器内自动隐藏）；
            // 彩蛋层（全黑锁定）在最顶层；激活时拦截返回键，只有重启才能恢复
            builder: (context, child) => WebViewEngineHost(
              child: ValueListenableBuilder<bool>(
                valueListenable: kPetEggActive,
                builder: (context, eggOn, _) => PopScope(
                  // 彩蛋激活时禁止返回 / 手势退出 → 真正的"锁定"
                  canPop: !eggOn,
                  child: Stack(
                    children: [
                      child ?? const SizedBox.shrink(),
                      Positioned.fill(
                        child: GyroHaloOverlay(
                          prefs: widget.prefs,
                          petStore: widget.petStore,
                        ),
                      ),
                      // 新手引导 / AI 对话进行中时隐藏常规桌宠
                      // （引导由引导层自己摆位；对话时避免挡住气泡和输入框）
                      ValueListenableBuilder<bool>(
                        valueListenable: kPetGuideActive,
                        builder: (context, guiding, _) {
                          if (guiding) return const SizedBox.shrink();
                          return ValueListenableBuilder<bool>(
                            valueListenable: kAiChatActive,
                            builder: (context, chatting, _) => chatting
                                ? const SizedBox.shrink()
                                : AnimatedBuilder(
                                    animation: widget.petStore,
                                    builder: (_, _) => widget.petStore.petHidden
                                        ? const SizedBox.shrink()
                                        : PetOverlay(
                                            pet: widget.petStore,
                                            hostReady: kPetHostReady,
                                          ),
                                  ),
                          );
                        },
                      ),
                      // 新手引导（首次启动）：自我介绍 + 指引点击。
                      // 需要先同意首启条款（enabled）才会开始。
                      PetGuideHost(
                        pet: widget.petStore,
                        hostReady: kPetHostReady,
                        seen: widget.prefs.guideSeen,
                        enabled: widget.prefs.agreementAccepted,
                        autoStart: false,
                        onSeen: () => widget.prefs.setGuideSeen(true),
                      ),
                      TtsMiniPlayer(
                        store: widget.store,
                        prefs: widget.prefs,
                        petStore: widget.petStore,
                        navigatorKey: kRootNavigatorKey,
                      ),
                      PetEggOverlay(active: kPetEggActive),
                      AnimatedBuilder(
                        animation: Listenable.merge([
                          persistenceFailures,
                          restoredDataAwaitingRestart,
                        ]),
                        builder: (context, _) =>
                            persistenceFailures.value.isEmpty &&
                                !restoredDataAwaitingRestart.value
                            ? const SizedBox.shrink()
                            : Positioned(
                                top: 0,
                                left: 0,
                                right: 0,
                                child: SafeArea(
                                  child: Material(
                                    color: Color(0xFFFFE0B2),
                                    child: Padding(
                                      padding: EdgeInsets.all(10),
                                      child: Text(
                                        restoredDataAwaitingRestart.value
                                            ? '备份已恢复，请关闭并重新打开应用后继续使用。'
                                            : '部分数据尚未保存，请检查存储空间后重试。读取失败的原文件已保留。',
                                        style: TextStyle(
                                          color: Color(0xFF3E2723),
                                          fontSize: 13,
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            // 首启条款：开屏之后、进入书架之前弹出（同意后写入设置，仅首启一次）
            home: AgreementGate(
              prefs: widget.prefs,
              child: SplashGate(
                enabled: widget.prefs.showSplashAnimation,
                duration: const Duration(milliseconds: 2400),
                customImagePath: widget.prefs.customSplashPath,
                child: HomePage(
                  store: widget.store,
                  prefs: widget.prefs,
                  sourceStore: widget.sourceStore,
                  statsStore: widget.statsStore,
                  initialStorageGranted: widget.initialStorageGranted,
                  storagePermissionFuture: widget.storagePermissionFuture,
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}
