import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sakura_read/src/core/theme/sakura_tokens.dart';
import 'package:sakura_read/src/data/book_source.dart';
import 'package:sakura_read/src/data/book_store.dart';
import 'package:sakura_read/src/data/models.dart';
import 'package:sakura_read/src/data/offline_download_manager.dart';
import 'package:sakura_read/src/data/prefs.dart';
import 'package:sakura_read/src/features/ai_companion/book_ask_engine.dart';
import 'package:sakura_read/src/features/ai_companion/book_ask_sheet.dart';
import 'package:sakura_read/src/features/reader/reader_chrome.dart';
import 'package:sakura_read/src/platform/native_bridge.dart';
import 'package:sakura_read/src/source/http_client.dart';
import 'package:sakura_read/src/source/models.dart';
import 'package:sakura_read/src/source/online_book_service.dart';
import 'package:sakura_read/src/source/online_repo.dart';
import 'package:sakura_read/src/source/source_store.dart';
import 'package:sakura_read/src/ui/cache_manage_page.dart';
import 'package:sakura_read/src/ui/source/source_search_page.dart';
import 'package:sakura_read/src/ui/source/source_switch_sheet.dart';

class _TrackingHttpClient extends SourceHttpClient {
  int inFlight = 0;
  int peakInFlight = 0;

  @override
  Future<SourceResponse> get(
    String url, {
    Map<String, String>? headers,
    String? charset,
    Duration? timeout,
    int retries = 1,
  }) async {
    inFlight++;
    if (inFlight > peakInFlight) peakInFlight = inFlight;
    await Future<void>.delayed(const Duration(milliseconds: 30));
    inFlight--;
    return SourceResponse(
      statusCode: 200,
      body: '<html></html>',
      bytes: Uint8List(0),
      headers: const {},
      finalUrl: url,
    );
  }
}

class _SlowOnlineBookService extends OnlineBookService {
  _SlowOnlineBookService(this.delay);

  final Duration delay;

  @override
  Future<OnlineBookInfo> fetchInfo(
    BookSource source,
    String bookUrl, {
    SearchBook? seed,
    Duration? timeout,
    int maxTocPages = 30,
    String cancelGroup = '',
  }) async {
    await Future<void>.delayed(delay);
    return const OnlineBookInfo(chapters: []);
  }
}

class _FakeBookContent implements BookContent {
  _FakeBookContent(this.book, this.store, {Set<int>? failIndices})
    : _failIndices = failIndices ?? <int>{};

  final Book book;
  final BookStore store;
  final Set<int> _failIndices;

  @override
  Future<String> chapterText(int index) async {
    if (_failIndices.contains(index)) {
      throw StateError('模拟抓取失败 #$index');
    }
    final file = store.chapterCacheFile(book.id, index);
    await file.parent.create(recursive: true);
    final text = '第 ${index + 1} 章测试正文内容';
    await file.writeAsString(text, flush: true);
    return text;
  }

  @override
  Future<void> dispose() async {}
}

ThemeData _testTheme() => ThemeData(
  useMaterial3: true,
  extensions: [SakuraColors.light(SakuraAccents.sakura)],
);

void main() {
  group('v2.6.1 用户反馈回归测试', () {
    test('OnlineRepo 高并发不再在 >80 书源时被硬锁到 10，且 1 vs 32 有真实并发差异', () async {
      final dir = Directory.systemTemp.createTempSync('sakura_conc_test_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final dirs = AppDirs(files: dir.path, cache: dir.path);

      final sourceStore = SourceStore(dirsOverride: dirs);
      final sources = List<BookSource>.generate(
        90,
        (i) => BookSource(
          bookSourceUrl: 'https://s$i.example.com',
          bookSourceName: '测试源 $i',
          searchUrl: 'https://s$i.example.com/search?q={{key}}',
          searchRule: const SearchRule(
            bookList: '.item',
            name: '.title',
            bookUrl: 'a@href',
          ),
        ),
      );

      final clientLow = _TrackingHttpClient();
      final repoLow = OnlineRepo(
        store: sourceStore,
        client: clientLow,
        concurrency: 1,
      );
      await repoLow.searchAll('蛊真人', sourcesOverride: sources.take(6).toList());
      expect(clientLow.peakInFlight, 1);

      final clientHigh = _TrackingHttpClient();
      final repoHigh = OnlineRepo(
        store: sourceStore,
        client: clientHigh,
        concurrency: 32,
      );
      await repoHigh.searchAll('蛊真人', sourcesOverride: sources);
      // 必须真正突破旧版 10 并发硬上限
      expect(clientHigh.peakInFlight, greaterThanOrEqualTo(24));
    });

    test('AppPrefs.load() 启动时自动同步 OnlineRepo.defaultConcurrency', () async {
      final dir = Directory.systemTemp.createTempSync('sakura_prefs_conc_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final dirs = AppDirs(files: dir.path, cache: dir.path);

      final prefs1 = AppPrefs(dirsOverride: dirs);
      await prefs1.load();
      prefs1.setSearchConcurrency(64);
      await prefs1.flush();

      // 模拟重启后静态变量恢复默认
      OnlineRepo.defaultConcurrency = 8;
      final prefs2 = AppPrefs(dirsOverride: dirs);
      await prefs2.load();
      expect(prefs2.searchConcurrency, 64);
      expect(OnlineRepo.defaultConcurrency, 64);
    });

    testWidgets('搜索设置弹窗在 searchConcurrency=999 时不再因 Slider 越界崩溃', (
      tester,
    ) async {
      final dir = Directory.systemTemp.createTempSync('sakura_search_ui_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final dirs = AppDirs(files: dir.path, cache: dir.path);

      final prefs = AppPrefs(dirsOverride: dirs)..setSearchConcurrency(999);
      final sourceStore = SourceStore(dirsOverride: dirs);
      final bookStore = BookStore(dirsOverride: dirs);
      addTearDown(() {
        prefs.dispose();
        sourceStore.dispose();
        bookStore.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: _testTheme(),
          home: SourceSearchPage(
            store: sourceStore,
            bookStore: bookStore,
            prefs: prefs,
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 200));

      await tester.tap(find.byTooltip('搜索设置'));
      await tester.pumpAndSettle();

      expect(find.textContaining('并发书源数：999'), findsOneWidget);
      expect(find.text('自定义'), findsOneWidget);
      await tester.tap(find.text('完成'));
      await tester.pumpAndSettle();
      await tester.runAsync(() => prefs.flush());
    });

    testWidgets('换源弹窗「加载章节数」芯片不再使用破损的 # 圆点 avatar', (tester) async {
      final dir = Directory.systemTemp.createTempSync('sakura_switch_chip_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final dirs = AppDirs(files: dir.path, cache: dir.path);

      final sourceStore = SourceStore(dirsOverride: dirs);
      final bookStore = BookStore(dirsOverride: dirs);
      addTearDown(() {
        sourceStore.dispose();
        bookStore.dispose();
      });
      final book = Book(
        id: 'online-switch-1',
        title: '蛊真人',
        author: '蛊真人',
        format: BookFormat.online,
        path: 'https://s1.example.com/book/1',
        sourceUrl: 'https://s1.example.com',
        chapters: [ChapterRef(title: '第一节', href: 'https://s1.example.com/c1')],
      );
      bookStore.addOnline(book);

      await tester.pumpWidget(
        MaterialApp(
          theme: _testTheme(),
          home: Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: ElevatedButton(
                  onPressed: () {
                    unawaited(
                      showSourceSwitchSheet(
                        context,
                        bookStore: bookStore,
                        sourceStore: sourceStore,
                        book: book,
                      ),
                    );
                  },
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      expect(find.text('加载章节数'), findsOneWidget);
      expect(find.byIcon(Icons.numbers_rounded), findsNothing);
      await tester.runAsync(() => bookStore.flush());
    });

    test('书架下拉刷新遇到挂起书源时在超时预算内快速返回，不再卡死 30~60 秒', () async {
      final dir = Directory.systemTemp.createTempSync('sakura_refresh_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final dirs = AppDirs(files: dir.path, cache: dir.path);

      const srcUrl = 'https://slow.example.com';
      final sourceStore = SourceStore(
        dirsOverride: dirs,
        initial: [BookSource(bookSourceUrl: srcUrl, bookSourceName: '慢源')],
      );
      await sourceStore.load();
      final bookStore = BookStore(dirsOverride: dirs);
      await bookStore.load();
      bookStore.addOnline(
        Book(
          id: 'online-slow-1',
          title: '蛊真人',
          author: '蛊真人',
          format: BookFormat.online,
          path: 'https://slow.example.com/book/1',
          sourceUrl: srcUrl,
          chapters: [
            ChapterRef(title: '第一节', href: 'https://slow.example.com/c/1'),
          ],
        ),
      );

      final sw = Stopwatch()..start();
      final res = await bookStore.checkAllOnlineUpdatesDetailed(
        sourceStore,
        perBookTimeout: const Duration(milliseconds: 120),
        overallTimeout: const Duration(milliseconds: 220),
        serviceFactory: () =>
            _SlowOnlineBookService(const Duration(seconds: 10)),
      );
      sw.stop();

      expect(sw.elapsedMilliseconds, lessThan(1200));
      expect(res.updated, 0);
      expect(res.failed > 0 || res.timedOut, isTrue);
    });

    testWidgets('阅读器顶栏在在线书模式下展示当前书源名，并支持点击一键跳转原网页', (tester) async {
      var openedSourceUrl = false;
      final book = Book(
        id: 'online-reader-1',
        title: '蛊真人',
        author: '蛊真人',
        format: BookFormat.online,
        path: 'https://ys.example.com/book/1',
        sourceUrl: 'https://ys.example.com',
        chapters: [
          ChapterRef(title: '第一百八十二节：血湖基地', href: 'https://ys.example.com/182'),
        ],
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: _testTheme(),
          home: Scaffold(
            body: Stack(
              children: [
                ReaderTopBar(
                  visible: true,
                  bg: kReaderBgs.first,
                  frosted: false,
                  book: book,
                  chapterIndex: 0,
                  offlineProgress: null,
                  currentChapterUrl: 'https://ys.example.com/182',
                  annotationCount: 0,
                  sourceName: '影书文学（优++）',
                  onBack: () {},
                  onShowXray: () {},
                  onShowAnnotations: () {},
                  onShowChapters: () {},
                  onOpenChapterSource: () => openedSourceUrl = true,
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('第一百八十二节：血湖基地'), findsOneWidget);
      final sourceFinder = find.byKey(const ValueKey('reader-top-source-name'));
      expect(sourceFinder, findsOneWidget);
      expect(find.text('影书文学（优++）'), findsOneWidget);

      await tester.tap(sourceFinder);
      await tester.pump();
      expect(openedSourceUrl, isTrue);
    });

    testWidgets('缓存管理页展示逐书与逐章状态、失败重试与单章删除', (tester) async {
      final dir = Directory.systemTemp.createTempSync('sakura_cache_mgr_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final dirs = AppDirs(files: dir.path, cache: dir.path);

      final bookStore = BookStore(dirsOverride: dirs);
      addTearDown(bookStore.dispose);
      final book = Book(
        id: 'online-gu-1',
        title: '蛊真人',
        author: '蛊真人',
        format: BookFormat.online,
        path: 'https://gu.example.com/1',
        sourceUrl: 'https://gu.example.com',
        chapters: [
          ChapterRef(title: '第一节：纵身亡魔心仍不悔', href: 'https://gu.example.com/c1'),
          ChapterRef(title: '第二节：逆光阴五百年觉悟', href: 'https://gu.example.com/c2'),
          ChapterRef(title: '第三节：古月方源！', href: 'https://gu.example.com/c3'),
        ],
      );
      bookStore.addOnline(book);

      final failSet = <int>{1};
      final manager = OfflineDownloadManager(
        concurrency: 2,
        contentFactory: (b, s) => _FakeBookContent(b, s, failIndices: failSet),
      );

      final firstRun = (await tester.runAsync(
        () => manager.startBookDownload(book, bookStore),
      ))!;
      expect(firstRun.done, 2);
      expect(firstRun.failed, 1);
      expect(manager.totalCached, 2);
      expect(manager.totalFailed, 1);

      await tester.pumpWidget(
        MaterialApp(
          theme: _testTheme(),
          home: CacheManagePage(
            store: bookStore,
            manager: manager,
            initialExpandedBookId: book.id,
          ),
        ),
      );
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 120)),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.text('缓存管理'), findsOneWidget);
      expect(find.text('2/3'), findsOneWidget);
      expect(find.text('第一节：纵身亡魔心仍不悔'), findsOneWidget);
      expect(find.text('下载完成'), findsNWidgets(2));
      expect(find.text('下载失败'), findsOneWidget);
      expect(find.byTooltip('重试本章'), findsOneWidget);
      expect(find.byTooltip('删除本章缓存'), findsNWidgets(2));

      // 修复故障后重试失败章，应变为 3/3 全部下载完成
      failSet.clear();
      await tester.runAsync(
        () => manager.retryFailed(book, bookStore, singleChapter: 1),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.text('3/3'), findsOneWidget);
      expect(find.text('下载完成'), findsNWidgets(3));
      expect(manager.totalFailed, 0);

      // 删除第一章缓存，进度回到 2/3
      await tester.runAsync(
        () => manager.deleteChapterCache(book, bookStore, 0),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text('2/3'), findsOneWidget);
      expect(find.text('未缓存'), findsOneWidget);
      await tester.runAsync(() => bookStore.flush());
    });

    test('问书引擎防剧透开关：默认只检索 <= 当前章，关闭防剧透后可检索后续章节且提示词允许剧透', () async {
      final dir = Directory.systemTemp.createTempSync('sakura_ask_spoiler_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final dirs = AppDirs(files: dir.path, cache: dir.path);
      final store = BookStore(dirsOverride: dirs);
      addTearDown(store.dispose);

      final book = Book(
        id: 'online-ask-1',
        title: '让仙门再次伟大',
        author: '鹤守月满池',
        format: BookFormat.online,
        path: 'https://x.example.com/1',
        sourceUrl: 'https://x.example.com',
        chapters: [
          ChapterRef(title: '第1章', href: 'https://x.example.com/c1'),
          ChapterRef(title: '第2章', href: 'https://x.example.com/c2'),
        ],
      );
      store.addOnline(book);
      final f1 = store.chapterCacheFile(book.id, 0);
      final f2 = store.chapterCacheFile(book.id, 1);
      await f1.parent.create(recursive: true);
      await f1.writeAsString('第一章传旨太监高喊吴道玄速来接旨。', flush: true);
      await f2.writeAsString('第二章揭晓吴道玄乃是三清观老祖，暗中守护主角。', flush: true);

      // 开启防剧透（默认）：只扫第 1 章
      final safe = await BookAskEngine.retrieveSafeEvidence(
        store: store,
        book: book,
        currentChapterIndex: 0,
        question: '吴道玄是谁',
        useWholeBook: true,
        spoilerFree: true,
      );
      expect(safe.maxChapterIndex, 0);
      expect(safe.wholeBookSnippets.every((c) => c.chapterIndex == 0), isTrue);

      final safeMsgs = BookAskEngine.buildMessages(
        book: book,
        currentChapterIndex: 0,
        evidence: safe,
        history: const [],
        question: '吴道玄是谁',
        spoilerFree: true,
      );
      expect(safeMsgs.first['content'], contains('严格防剧透'));

      // 关闭防剧透：可扫到第 2 章
      final full = await BookAskEngine.retrieveSafeEvidence(
        store: store,
        book: book,
        currentChapterIndex: 0,
        question: '吴道玄是谁',
        useWholeBook: true,
        spoilerFree: false,
      );
      expect(full.maxChapterIndex, 1);
      expect(full.wholeBookSnippets.any((c) => c.chapterIndex == 1), isTrue);

      final fullMsgs = BookAskEngine.buildMessages(
        book: book,
        currentChapterIndex: 0,
        evidence: full,
        history: const [],
        question: '吴道玄是谁',
        spoilerFree: false,
      );
      expect(fullMsgs.first['content'], contains('已关闭防剧透'));
    });

    testWidgets('问书页面默认开启防剧透开关，点击按钮可切换为允许剧透并持久化', (tester) async {
      final dir = Directory.systemTemp.createTempSync('sakura_ask_ui_');
      addTearDown(() {
        try {
          dir.deleteSync(recursive: true);
        } catch (_) {}
      });
      final dirs = AppDirs(files: dir.path, cache: dir.path);
      final prefs = AppPrefs(dirsOverride: dirs);
      final store = BookStore(dirsOverride: dirs);
      addTearDown(() {
        prefs.dispose();
        store.dispose();
      });

      final book = Book(
        id: 'online-ask-ui-1',
        title: '让仙门再次伟大',
        author: '鹤守月满池',
        format: BookFormat.online,
        path: 'https://x.example.com/1',
        sourceUrl: 'https://x.example.com',
        chapters: [ChapterRef(title: '第1章', href: 'https://x.example.com/c1')],
      );
      store.addOnline(book);

      expect(prefs.aiAskSpoilerFree, isTrue);

      await tester.pumpWidget(
        MaterialApp(
          theme: _testTheme(),
          home: Scaffold(
            body: BookAskSheet(
              store: store,
              book: book,
              prefs: prefs,
              currentChapterIndex: 0,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('≤ 第 1 章 · 防剧透'), findsOneWidget);
      final toggle = find.byKey(const ValueKey('book-ask-spoiler-toggle'));
      expect(toggle, findsOneWidget);

      await tester.tap(toggle);
      await tester.pumpAndSettle();

      expect(prefs.aiAskSpoilerFree, isFalse);
      expect(find.text('第 1 章 · 允许剧透'), findsOneWidget);
      await tester.runAsync(() => prefs.flush());
      await tester.runAsync(() => store.flush());
    });

    test('BookAskWebSearch 自动拼接书名并优先解析必应中国结果（国内直连可用）', () async {
      final requestedUris = <Uri>[];
      final mockClient = MockClient((request) async {
        requestedUris.add(request.url);
        if (request.url.host == 'cn.bing.com') {
          return http.Response(
            '<html><body><ol id="b_results">'
            '<li class="b_algo"><h2><a href="https://baike.baidu.com/item/example">《让仙门再次伟大》王平角色介绍</a></h2>'
            '<div class="b_caption"><p>王平是本书主角，手持书册穿梭诸天。</p></div></li>'
            '</ol></body></html>',
            200,
            headers: {'content-type': 'text/html; charset=utf-8'},
          );
        }
        return http.Response('{}', 200);
      });

      final results = await BookAskWebSearch.search(
        '王平',
        bookTitle: '让仙门再次伟大',
        client: mockClient,
      );

      expect(requestedUris.first.host, 'cn.bing.com');
      expect(requestedUris.first.queryParameters['q'], '让仙门再次伟大 王平');
      expect(results, isNotEmpty);
      expect(results.first.title, contains('让仙门再次伟大'));
      expect(results.first.snippet, contains('王平是本书主角'));
    });
  });
}
