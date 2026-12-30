import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sakura_read/src/data/book_store.dart';
import 'package:sakura_read/src/data/models.dart';
import 'package:sakura_read/src/data/prefs.dart';
import 'package:sakura_read/src/features/reader/reader_chrome.dart';
import 'package:sakura_read/src/platform/native_bridge.dart';
import 'package:sakura_read/src/source/online_book_service.dart';
import 'package:sakura_read/src/ui/reader/reader_page.dart';

void main() {
  group('Legado 3.0 目录末次出现去重', () {
    test('笔趣阁顶部倒序最新章节会被自动剥离，保留正文正序目录', () {
      final raw = [
        ChapterRef(title: '第三百六十七节：三尊齐攻天庭！', href: 'https://s.test/367'),
        ChapterRef(title: '第三百六十六节：天庭觉悟', href: 'https://s.test/366'),
        ChapterRef(title: '第三百六十五节：惨淡幸存', href: 'https://s.test/365'),
        ChapterRef(title: '第一节：纵身亡魔心仍不悔', href: 'https://s.test/1'),
        ChapterRef(title: '第二节：逆光阴五百年觉悟', href: 'https://s.test/2'),
        ChapterRef(title: '第三百六十五节：惨淡幸存', href: 'https://s.test/365'),
        ChapterRef(title: '第三百六十六节：天庭觉悟', href: 'https://s.test/366'),
        ChapterRef(title: '第三百六十七节：三尊齐攻天庭！', href: 'https://s.test/367'),
      ];

      final cleaned = OnlineBookService.dedupeChaptersLegado(raw);
      expect(cleaned.map((c) => c.href).toList(), [
        'https://s.test/1',
        'https://s.test/2',
        'https://s.test/365',
        'https://s.test/366',
        'https://s.test/367',
      ]);
      expect(cleaned.first.title, '第一节：纵身亡魔心仍不悔');
      expect(cleaned.last.title, '第三百六十七节：三尊齐攻天庭！');
    });

    test('reversed == true（ruleToc.chapterList 以 - 开头）正确转为正序并去重', () {
      final raw = [
        ChapterRef(title: '第3章', href: 'https://s.test/3'),
        ChapterRef(title: '第2章', href: 'https://s.test/2'),
        ChapterRef(title: '第1章', href: 'https://s.test/1'),
        ChapterRef(title: '第3章（重复）', href: 'https://s.test/3'),
      ];
      final cleaned = OnlineBookService.dedupeChaptersLegado(
        raw,
        reversed: true,
      );
      expect(cleaned.map((c) => c.href).toList(), [
        'https://s.test/1',
        'https://s.test/2',
        'https://s.test/3',
      ]);
    });
  });

  group('换源目录与 tocUrl 完整替换', () {
    test(
      'switchOnlineSource 替换 chapters/tocUrl/originName 并按当前章节标题对齐进度',
      () async {
        final dir = Directory.systemTemp.createTempSync('sakura_v262_switch_');
        addTearDown(() {
          try {
            dir.deleteSync(recursive: true);
          } catch (_) {}
        });
        final dirs = AppDirs(files: dir.path, cache: dir.path);
        final store = BookStore(dirsOverride: dirs);
        final book = Book(
          id: 'bk_sw',
          title: '蛊真人',
          format: BookFormat.online,
          path: 'https://old.test/book/1',
          sourceUrl: 'https://old.test',
          originName: '老源',
          tocUrl: 'https://old.test/book/1/toc',
          chapterIndex: 2,
          chapters: [
            ChapterRef(title: '第1节', href: 'https://old.test/1'),
            ChapterRef(title: '第2节', href: 'https://old.test/2'),
            ChapterRef(title: '第三节：方源', href: 'https://old.test/3'),
          ],
        );
        store.addOnline(book);

        await store.switchOnlineSource(
          'bk_sw',
          path: 'https://new.test/book/99',
          sourceUrl: 'https://new.test',
          originName: '新源',
          tocUrl: '',
          chapters: [
            ChapterRef(title: '序章', href: 'https://new.test/0'),
            ChapterRef(title: '第1节', href: 'https://new.test/1'),
            ChapterRef(title: '第2节', href: 'https://new.test/2'),
            ChapterRef(title: '第三节 方源', href: 'https://new.test/3'),
            ChapterRef(title: '第4节', href: 'https://new.test/4'),
          ],
        );

        final updated = store.byId('bk_sw')!;
        expect(updated.sourceUrl, 'https://new.test');
        expect(updated.originName, '新源');
        expect(updated.tocUrl, isEmpty);
        expect(updated.chapters, hasLength(5));
        expect(updated.chapters.first.title, '序章');
        expect(updated.chapterIndex, 3);
        store.dispose();
      },
    );
  });

  group('目录搜索与中文数字匹配', () {
    test('intToChineseNumeral 与 filterChapterIndices 命中数字、中文数字与关键词', () {
      expect(intToChineseNumeral(1), '一');
      expect(intToChineseNumeral(11), '十一');
      expect(intToChineseNumeral(20), '二十');
      expect(intToChineseNumeral(105), '一百零五');
      expect(intToChineseNumeral(265), '二百六十五');

      final chapters = [
        for (var i = 1; i <= 10; i++)
          ChapterRef(title: '第${intToChineseNumeral(i)}节：开端$i'),
        ChapterRef(title: '第十一节：宿命之战'),
        ChapterRef(title: '第二百六十五节：方源的坚持！'),
        ChapterRef(title: '第二百六十六节：后续'),
      ];

      final hit11 = filterChapterIndices(chapters, '11');
      expect(hit11, contains(10));
      expect(chapters[hit11.first].title, '第十一节：宿命之战');

      final hitKeyword = filterChapterIndices(chapters, '方源');
      expect(hitKeyword, [11]);

      final hit265 = filterChapterIndices(chapters, '265');
      expect(hit265, [11]);
    });
  });

  group('底部进度条本章模式与阅读器防抖动', () {
    testWidgets('ReaderBottomBar 本章模式显示页码胶囊 3/10', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Stack(
              children: [
                ReaderBottomBar(
                  visible: true,
                  bg: kReaderBgs[0],
                  frosted: false,
                  book: null,
                  chapterIndex: 0,
                  progress: 2 / 9,
                  chapterPageIndex: 2,
                  chapterPageCount: 10,
                  chapterProgressMode: true,
                  ttsActive: false,
                  onPrevChapter: () {},
                  onNextChapter: () {},
                  onShowChapters: () {},
                  onShowBookmarks: () {},
                  onStartTts: () {},
                  onShowSettings: () {},
                  onJumpProgress: (_) {},
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.text('3/10'), findsOneWidget);
      final sliderCenter = tester.getCenter(find.byType(Slider));
      final gesture = await tester.startGesture(sliderCenter);
      await gesture.moveBy(const Offset(40, 0));
      await tester.pump();
      expect(find.textContaining('本章 · 第 '), findsOneWidget);
      await gesture.up();
      await tester.pump();
    });

    testWidgets('ReaderPage 关闭 resizeToAvoidBottomInset 且目录弹窗支持实时搜索中文与数字', (
      tester,
    ) async {
      final dir = Directory.systemTemp.createTempSync('sakura_v262_reader_');
      addTearDown(() {
        try {
          dir.deleteSync(recursive: true);
        } catch (_) {}
      });
      final txtFile = File('${dir.path}/demo.txt');
      txtFile.writeAsStringSync('第一章 内容\n第二章 内容\n第十一节 方源\n');

      final dirs = AppDirs(files: dir.path, cache: dir.path);
      final prefs = AppPrefs(dirsOverride: dirs);
      final store = BookStore(dirsOverride: dirs);
      final book = Book(
        id: 'local_v262',
        title: '测试书',
        format: BookFormat.txt,
        path: txtFile.path,
        chapters: [
          for (var i = 1; i <= 10; i++)
            ChapterRef(
              title: '第${intToChineseNumeral(i)}节：章节$i',
              start: 0,
              end: 5,
            ),
          ChapterRef(title: '第十一节：方源逆袭', start: 0, end: 5),
        ],
      );
      store.addOnline(book);

      await tester.pumpWidget(
        MaterialApp(
          home: ReaderPage(
            store: store,
            prefs: prefs,
            bookId: book.id,
            chapterIndex: 0,
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      final scaffold = tester.widget<Scaffold>(find.byType(Scaffold).first);
      expect(scaffold.resizeToAvoidBottomInset, isFalse);

      // 打开目录弹窗并测试实时搜索
      await tester.tap(find.text('目录'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(find.text('搜索章节名或输入章节号'), findsOneWidget);
      await tester.enterText(find.byType(TextField), '方源');
      await tester.pump();

      expect(find.text('找到 1 条匹配'), findsOneWidget);
      expect(find.text('第十一节：方源逆袭'), findsOneWidget);
      expect(find.text('第一节：章节1'), findsNothing);

      // 切回数字搜索
      await tester.enterText(find.byType(TextField), '11');
      await tester.pump();
      expect(find.text('第十一节：方源逆袭'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 200));
      store.dispose();
    });
  });
}
