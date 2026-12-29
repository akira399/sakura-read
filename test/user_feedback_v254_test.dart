import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:sakura_read/src/data/book_store.dart';
import 'package:sakura_read/src/data/models.dart';
import 'package:sakura_read/src/data/prefs.dart';
import 'package:sakura_read/src/platform/native_bridge.dart';
import 'package:sakura_read/src/source/http_client.dart';
import 'package:sakura_read/src/source/models.dart';
import 'package:sakura_read/src/source/online_book_service.dart';
import 'package:sakura_read/src/source/online_repo.dart';
import 'package:sakura_read/src/source/source_store.dart';
import 'package:sakura_read/src/theme/app_theme.dart';
import 'package:sakura_read/src/ui/source/online_book_page.dart';
import 'package:sakura_read/src/ui/source/source_switch_sheet.dart';

class _FakeOnlineBookService extends OnlineBookService {
  _FakeOnlineBookService(this.handler);

  final Future<OnlineBookInfo> Function(BookSource source, String bookUrl)
  handler;
  final List<String> calls = [];

  @override
  Future<OnlineBookInfo> fetchInfo(
    BookSource source,
    String bookUrl, {
    SearchBook? seed,
    Duration? timeout,
    int maxTocPages = 30,
    String cancelGroup = '',
  }) {
    calls.add('${source.bookSourceUrl}|$bookUrl');
    return handler(source, bookUrl);
  }

  @override
  void dispose() {}
}

BookSource _src(String url, String name, {int weight = 0}) => BookSource(
  bookSourceUrl: url,
  bookSourceName: name,
  weight: weight,
  bookInfoRule: const BookInfoRule(name: 'h1@text'),
  tocRule: const TocRule(chapterList: 'li', chapterName: 'a@text'),
);

void main() {
  group('v2.5.4 second feedback batch regressions', () {
    test('SearchBook.fromJson maps native lastChapter and updateTime', () {
      final b = SearchBook.fromJson({
        'origin': 'https://s1.test',
        'originName': '三爱小说',
        'name': '剑来',
        'author': '烽火戏诸侯',
        'lastChapter': '第90章 一部流水账',
        'updateTime': '2026/12/14 17:36',
      });
      expect(b.latestChapterTitle, '第90章 一部流水账');
      expect(b.time, '2026/12/14 17:36');
    });

    test('bookMergeKey normalizes author prefixes and isExactSourceMatch '
        'filters spin-off books', () {
      expect(
        bookMergeKey(const SearchBook(name: '剑来', author: '烽火戏诸侯')),
        bookMergeKey(const SearchBook(name: '剑来', author: '作者：烽火戏诸侯')),
      );
      expect(cleanDisplayAuthor('作者：烽火戏诸侯'), '烽火戏诸侯');
      expect(cleanDisplayAuthor('著: 辰东'), '辰东');

      expect(
        isExactSourceMatch(
          const SearchBook(name: '剑来', author: '作者：烽火戏诸侯'),
          bookTitle: '剑来',
          bookAuthor: '烽火戏诸侯',
        ),
        isTrue,
      );
      expect(
        isExactSourceMatch(
          const SearchBook(name: '剑来仙剑', author: '团子的溪苏'),
          bookTitle: '剑来',
          bookAuthor: '烽火戏诸侯',
        ),
        isFalse,
      );
      expect(
        isExactSourceMatch(
          const SearchBook(name: '剑来江湖', author: '烽火戏诸侯'),
          bookTitle: '剑来',
          bookAuthor: '烽火戏诸侯',
        ),
        isFalse,
      );
    });

    test('SourceStore persists pinnedUrls across reload', () async {
      final dir = Directory.systemTemp.createTempSync('sakura_pin_store');
      addTearDown(() => dir.deleteSync(recursive: true));
      final dirs = AppDirs(files: dir.path, cache: dir.path);

      final store = SourceStore(
        dirsOverride: dirs,
        initial: [_src('https://a.test', 'A源'), _src('https://b.test', 'B源')],
      );
      await store.load();
      store.togglePinned('https://b.test');
      expect(store.isPinned('https://b.test'), isTrue);
      await store.flush();

      final reloaded = SourceStore(dirsOverride: dirs);
      await reloaded.load();
      expect(reloaded.isPinned('https://b.test'), isTrue);
      expect(reloaded.isPinned('https://a.test'), isFalse);

      reloaded.togglePinned('https://b.test');
      expect(reloaded.isPinned('https://b.test'), isFalse);
      await reloaded.flush();
      store.dispose();
      reloaded.dispose();
    });

    testWidgets('OnlineBookPage shows seed info immediately, auto-falls back '
        'from 401 first source, and handles 20 sources cleanly on 360dp', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(360 * 3, 800 * 3);
      tester.view.devicePixelRatio = 3.0;
      addTearDown(tester.view.reset);

      final dir = Directory.systemTemp.createTempSync('sakura_online_detail');
      addTearDown(() => dir.deleteSync(recursive: true));
      final dirs = AppDirs(files: dir.path, cache: dir.path);
      final bookStore = BookStore(dirsOverride: dirs);
      final prefs = AppPrefs(dirsOverride: dirs);
      final sourceStore = SourceStore(dirsOverride: dirs);

      final variants = [
        for (var i = 0; i < 20; i++)
          OnlineBookVariant(
            _src('https://s$i.test', '书源$i', weight: 100 - i),
            SearchBook(
              origin: 'https://s$i.test',
              originName: '书源$i',
              name: '剑来',
              author: i == 0 ? '作者：烽火戏诸侯' : '烽火戏诸侯',
              intro: '大千世界，无奇不有。我陈平安，唯有一剑！',
              latestChapterTitle: '第${1200 + i}章 剑光',
              bookUrl: 'https://s$i.test/book/1',
            ),
          ),
      ];

      final fakeService = _FakeOnlineBookService((source, url) async {
        if (source.bookSourceUrl == 'https://s0.test') {
          throw SourceHttpException('HTTP 401');
        }
        return OnlineBookInfo(
          name: '剑来',
          author: '烽火戏诸侯',
          intro: '大千世界，无奇不有。我陈平安，唯有一剑！',
          lastChapter: '第1201章 剑光',
          updateTime: '2026/12/26',
          chapters: [
            ChapterRef(title: '第一章 惊蛰', href: 'https://s1.test/c/1'),
            ChapterRef(title: '第二章 开门', href: 'https://s1.test/c/2'),
          ],
        );
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: SakuraTheme.build(const Color(0xFFE86A92), Brightness.light),
          home: OnlineBookPage(
            bookStore: bookStore,
            prefs: prefs,
            variants: variants,
            serviceOverride: fakeService,
            sourceStoreOverride: sourceStore,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      // 首源 401 自动切换至第 2 个源并成功加载目录
      expect(fakeService.calls.length, 2);
      expect(find.text('第一章 惊蛰'), findsOneWidget);
      expect(find.textContaining('大千世界'), findsOneWidget);
      expect(find.text('共 20 源'), findsOneWidget);
      expect(find.text('换源(20)'), findsOneWidget);
      expect(find.text('开始阅读'), findsOneWidget);
      // 不再渲染 20 个竖排 ChoiceChip
      expect(find.byType(ChoiceChip), findsNothing);
      // 不会变成全屏报错页
      expect(find.textContaining('读取详情失败'), findsNothing);

      bookStore.dispose();
      prefs.dispose();
      sourceStore.dispose();
    });

    testWidgets('SourceSwitchSheet filters spin-offs by default, displays '
        'latest chapter & time, filters query, and pins source to top', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(360 * 3, 800 * 3);
      tester.view.devicePixelRatio = 3.0;
      addTearDown(tester.view.reset);

      final dir = Directory.systemTemp.createTempSync('sakura_switch_sheet');
      addTearDown(() => dir.deleteSync(recursive: true));
      final dirs = AppDirs(files: dir.path, cache: dir.path);
      final sourceStore = SourceStore(
        dirsOverride: dirs,
        initial: [
          _src('https://a.test', '七猫小说', weight: 10),
          _src('https://b.test', '三爱小说', weight: 5),
        ],
      );

      final initialVariants = [
        OnlineBookVariant(
          _src('https://a.test', '七猫小说', weight: 10),
          const SearchBook(
            name: '剑来',
            author: '烽火戏诸侯',
            latestChapterTitle: '第57章 人间土地庙',
            time: '2026/12/01',
            bookUrl: 'https://a.test/book/1',
          ),
        ),
        OnlineBookVariant(
          _src('https://b.test', '三爱小说', weight: 5),
          const SearchBook(
            name: '剑来',
            author: '作者：烽火戏诸侯',
            latestChapterTitle: '第90章 一部流水账',
            time: '2026/12/14 17:36',
            bookUrl: 'https://b.test/book/1',
          ),
        ),
        OnlineBookVariant(
          _src('https://c.test', '杂书源', weight: 20),
          const SearchBook(
            name: '剑来仙剑',
            author: '团子的溪苏',
            latestChapterTitle: '第1章 杂书',
            bookUrl: 'https://c.test/book/1',
          ),
        ),
      ];

      await tester.pumpWidget(
        MaterialApp(
          theme: SakuraTheme.build(const Color(0xFFE86A92), Brightness.light),
          home: Scaffold(
            body: Builder(
              builder: (context) => Center(
                child: ElevatedButton(
                  onPressed: () {
                    showOnlineVariantPickerSheet(
                      context,
                      sourceStore: sourceStore,
                      bookTitle: '剑来',
                      bookAuthor: '烽火戏诸侯',
                      currentUrl: 'https://a.test/book/1',
                      initialVariants: initialVariants,
                    );
                  },
                  child: const Text('打开换源'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('打开换源'));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      // 精准匹配默认开启：过滤掉《剑来仙剑》
      expect(find.text('杂书源'), findsNothing);
      // 显示最新章节与时间
      expect(find.text('第57章 人间土地庙 · 2026/12/01'), findsOneWidget);
      expect(find.text('第90章 一部流水账 · 2026/12/14 17:36'), findsOneWidget);

      // 置顶三爱小说后排到七猫小说前面
      final pinButtons = find.byTooltip('置顶此书源');
      await tester.tap(pinButtons.last);
      await tester.pumpAndSettle();
      final sanAiY = tester.getTopLeft(find.text('三爱小说')).dy;
      final qiMaoY = tester.getTopLeft(find.text('七猫小说')).dy;
      expect(sanAiY, lessThan(qiMaoY));

      // 输入筛选关键字过滤
      await tester.enterText(find.byType(TextField), '流水账');
      await tester.pumpAndSettle();
      expect(find.text('三爱小说'), findsOneWidget);
      expect(find.text('七猫小说'), findsNothing);

      sourceStore.dispose();
    });
  });
}
