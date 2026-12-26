import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:sakura_read/src/data/local_llm.dart';
import 'package:sakura_read/src/data/models.dart';
import 'package:sakura_read/src/data/paginator.dart';
import 'package:sakura_read/src/data/prefs.dart';
import 'package:sakura_read/src/features/reader/reader_chrome.dart';
import 'package:sakura_read/src/platform/native_bridge.dart';
import 'package:sakura_read/src/theme/app_theme.dart';

void main() {
  group('v2.5.3 user feedback regressions', () {
    test('gemma-4-e2b-it catalog size matches mirror byte length', () {
      final gemma = localModelCatalog.firstWhere(
        (m) => m.id == 'gemma-4-e2b-it',
      );
      expect(gemma.bytes, 2481831936);
      expect(gemma.summary, contains('2.3 GB'));
    });

    test('LocalModelManager accepts server Content-Length slightly under spec '
        'without looping and recognizes file on refresh', () async {
      final dir = Directory.systemTemp.createTempSync('sakura_model_drift');
      addTearDown(() => dir.deleteSync(recursive: true));
      const spec = LocalModelSpec(
        id: 'drift-model',
        name: 'Drift Model',
        params: '2B',
        license: 'Apache-2.0',
        bytes: 1000,
        fileName: 'drift.litertlm',
        summary: '',
        mirrors: [
          'https://mirror1.test/drift.litertlm',
          'https://mirror2.test/drift.litertlm',
        ],
      );
      final actualBytes = List<int>.generate(958, (i) => i % 251);
      final requestedUrls = <String>[];
      final manager = LocalModelManager(
        dirs: AppDirs(files: dir.path, cache: dir.path),
        supportedOverride: true,
        specOverride: spec,
        client: MockClient((request) async {
          requestedUrls.add(request.url.toString());
          return http.Response.bytes(
            actualBytes,
            200,
            headers: {
              'content-length': '${actualBytes.length}',
              'etag': '"v-real"',
            },
          );
        }),
      );
      await manager.download();
      expect(requestedUrls, ['https://mirror1.test/drift.litertlm']);
      expect(manager.isDownloaded, isTrue);
      expect(manager.error, isNull);
      expect(manager.progress, closeTo(1.0, 0.001));
      final savedFile = File('${dir.path}/models/drift.litertlm');
      expect(await savedFile.length(), actualBytes.length);
      expect(await File('${savedFile.path}.part.meta').exists(), isFalse);

      // Simulate restart/refresh: must still recognize downloaded file.
      await manager.refresh();
      expect(manager.phase, LocalModelPhase.downloaded);
      expect(manager.isDownloaded, isTrue);
      manager.dispose();
    });

    test('Paginator equalizes bottom baselines across full paginated pages '
        'with paragraphSpacing > 0', () {
      const style = TextStyle(fontSize: 26, height: 2.0, letterSpacing: 3.0);
      const size = Size(328, 690);
      const pGap = 13.0;
      final buffer = StringBuffer();
      for (var i = 0; i < 18; i++) {
        if (i.isEven) {
          buffer.writeln(
            '陈平安看着小镇的夕阳，沉默了很久，心里琢磨着明天还要去窑厂烧瓷的事情。'
            '少年沿着青石板路慢慢往泥瓶巷走去，风吹过屋檐，发出轻微的响声。'
            '这世间的道理千千万万，他却只想守住眼前的这方小天地，不急不躁，一步步走下去。',
          );
        } else {
          buffer.writeln('二月二，龙抬头。');
          buffer.writeln('暮色沉了下来。');
          buffer.writeln('他点起一盏灯。');
        }
      }
      final pages = Paginator.paginate(
        text: buffer.toString(),
        style: style,
        size: size,
        align: TextAlign.left,
        paragraphSpacing: pGap,
      );
      expect(pages.length, greaterThanOrEqualTo(3));

      double measurePageHeight(PageSlice slice) {
        final effectiveStyle = slice.adjustedLineHeight != null
            ? style.copyWith(height: slice.adjustedLineHeight)
            : style;
        var totalH = 0.0;
        final painter = TextPainter(
          textDirection: TextDirection.ltr,
          textAlign: TextAlign.left,
          textScaler: TextScaler.noScaling,
        );
        for (var i = 0; i < slice.blocks.length; i++) {
          final b = slice.blocks[i];
          if (b is PageTextBlock) {
            painter.text = TextSpan(text: b.text, style: effectiveStyle);
            painter.layout(maxWidth: size.width);
            totalH += painter.height;
            if (i + 1 < slice.blocks.length) {
              totalH += b.bottomGap;
            }
          }
        }
        painter.dispose();
        return totalH;
      }

      // Measure all full (non-final) pages.
      final fullHeights = [
        for (var i = 0; i < pages.length - 1; i++) measurePageHeight(pages[i]),
      ];
      final minH = fullHeights.reduce((a, b) => a < b ? a : b);
      final maxH = fullHeights.reduce((a, b) => a > b ? a : b);
      expect(maxH, lessThanOrEqualTo(size.height + 0.5));
      expect(maxH - minH, lessThanOrEqualTo(2.0));
    });

    testWidgets('ReaderTopBar on 360dp online book stays symmetric without '
        'clipping AI or more buttons and keeps title visible', (tester) async {
      tester.view.physicalSize = const Size(360 * 3, 800 * 3);
      tester.view.devicePixelRatio = 3.0;
      addTearDown(tester.view.reset);

      final onlineBook = Book(
        id: 'online-1',
        title: '雪中悍刀行·典藏版',
        author: '烽火戏诸侯',
        format: BookFormat.online,
        path: 'https://example.test/book/1',
        chapters: List.generate(
          20,
          (i) => ChapterRef(title: '第 ${i + 1} 章', href: 'https://x/$i'),
        ),
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: SakuraTheme.build(const Color(0xFFE86A92), Brightness.light),
          home: Scaffold(
            body: Stack(
              children: [
                ReaderTopBar(
                  visible: true,
                  bg: kReaderBgs[0],
                  frosted: false,
                  book: onlineBook,
                  chapterIndex: 0,
                  offlineProgress: null,
                  currentChapterUrl: 'https://example.test/ch/1',
                  annotationCount: 3,
                  onBack: () {},
                  onShowXray: () {},
                  onShowAnnotations: () {},
                  onShowChapters: () {},
                  onSearchBook: () {},
                  onDownloadWholeBook: () {},
                  onShowSourceSwitch: () {},
                  onOpenChapterSource: () {},
                  onAskBook: () {},
                  onShowMore: () {},
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      final titleRect = tester.getRect(find.text('雪中悍刀行·典藏版'));
      expect(titleRect.width, greaterThan(60));

      final backRect = tester.getRect(find.byTooltip('返回'));
      final cacheRect = tester.getRect(find.byTooltip('离线缓存'));
      final switchRect = tester.getRect(find.byTooltip('换源'));
      final askRect = tester.getRect(find.byTooltip('AI 问书'));
      final moreRect = tester.getRect(find.byTooltip('更多阅读操作'));

      expect(cacheRect.right, lessThanOrEqualTo(360));
      expect(switchRect.right, lessThanOrEqualTo(360));
      expect(askRect.right, lessThanOrEqualTo(360));
      expect(moreRect.right, lessThanOrEqualTo(360));
      final leftInset = backRect.left;
      final rightInset = 360 - moreRect.right;
      expect((leftInset - rightInset).abs(), lessThanOrEqualTo(1.0));
    });

    test(
      'Book.resolveProgressTarget maps online books with totalChars == 0',
      () {
        final onlineBook = Book(
          id: 'online-2',
          title: '雪中悍刀行',
          author: '烽火戏诸侯',
          format: BookFormat.online,
          path: 'https://example.test/book/2',
          chapters: List.generate(
            100,
            (i) => ChapterRef(title: '第 ${i + 1} 章', href: 'https://x/$i'),
          ),
        );
        expect(onlineBook.totalChars, 0);
        expect(onlineBook.resolveProgressTarget(0.0), (
          chapterIndex: 0,
          charOffset: 0,
        ));
        expect(onlineBook.resolveProgressTarget(0.5), (
          chapterIndex: 50,
          charOffset: 0,
        ));
        expect(onlineBook.resolveProgressTarget(0.97), (
          chapterIndex: 97,
          charOffset: 0,
        ));
        expect(onlineBook.resolveProgressTarget(1.0), (
          chapterIndex: 99,
          charOffset: 0,
        ));

        final localBook = Book(
          id: 'local-1',
          title: '测试本地书',
          author: '作者',
          format: BookFormat.txt,
          path: '/tmp/test.txt',
          chapters: [
            ChapterRef(title: '一', charCount: 1000),
            ChapterRef(title: '二', charCount: 2000),
          ],
        );
        expect(localBook.resolveProgressTarget(0.75), (
          chapterIndex: 1,
          charOffset: 1000,
        ));
        expect(localBook.resolveProgressTarget(1.0), (
          chapterIndex: 1,
          charOffset: 2000,
        ));
      },
    );
  });
}
