import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sakura_read/src/data/book_store.dart';
import 'package:sakura_read/src/data/file_scan.dart';
import 'package:sakura_read/src/data/models.dart';
import 'package:sakura_read/src/data/prefs.dart';
import 'package:sakura_read/src/platform/native_bridge.dart';
import 'package:sakura_read/src/platform/pdf_engine.dart';
import 'package:sakura_read/src/ui/reader/pdf_reader_page.dart';

// Valid 1x1 transparent PNG bytes so Image.memory decodes cleanly in widget tests.
final Uint8List _kSampleImageBytes = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
);

void main() {
  test('BookFormat.pdf 识别、标签与序列化完整支持', () {
    expect(kNovelExtensions.contains('pdf'), isTrue);
    expect(isNovelFile('/sdcard/Download/游戏设计艺术.pdf'), isTrue);

    final book = Book(
      id: 'pdf_1',
      title: '游戏设计艺术（第3版）',
      format: BookFormat.pdf,
      path: '/sdcard/Download/game_design.pdf',
      chapters: [
        ChapterRef(title: '第 1 页', start: 0, end: 1),
        ChapterRef(title: '第 2 页', start: 1, end: 2),
      ],
      storedChapterCount: 2,
    );
    expect(book.formatLabel, 'PDF');

    final restored = Book.fromJson(book.toJson());
    expect(restored.format, BookFormat.pdf);
    expect(restored.formatLabel, 'PDF');
    expect(restored.chapters.length, 2);
  });

  testWidgets('PdfReaderPage 支持翻页、视觉模式、滚动模式切换及进度保存', (tester) async {
    late Directory tmp;
    late AppPrefs prefs;
    late BookStore store;
    await tester.runAsync(() async {
      tmp = await Directory.systemTemp.createTemp('sakura_pdf_test_');
      final dirs = AppDirs(files: tmp.path, cache: tmp.path);
      prefs = AppPrefs(dirsOverride: dirs);
      await prefs.load();
      store = BookStore(dirsOverride: dirs);
      await store.load();
    });
    addTearDown(() {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });

    final book = Book(
      id: 'pdf_widget_1',
      title: '游戏设计艺术（第3版）',
      format: BookFormat.pdf,
      path: '/mock/game_design.pdf',
      chapters: List.generate(
        5,
        (i) => ChapterRef(title: '第 ${i + 1} 页', start: i, end: i + 1),
      ),
      storedChapterCount: 5,
    );
    store.addOnline(book);

    await tester.pumpWidget(
      MaterialApp(
        home: PdfReaderPage(
          book: book,
          store: store,
          prefs: prefs,
          initialPageCount: 5,
          pageLoader:
              (pageIndex, {required targetWidth, required quality}) async {
                return PdfRenderedPage(
                  bytes: _kSampleImageBytes,
                  width: 100,
                  height: 140,
                  pageWidthPt: 595,
                  pageHeightPt: 842,
                );
              },
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('游戏设计艺术（第3版）'), findsOneWidget);
    expect(find.text('第 1 / 5 页 · 20%'), findsOneWidget);

    await tester.tap(find.byTooltip('下一页'));
    await tester.pumpAndSettle();
    expect(find.text('第 2 / 5 页 · 40%'), findsOneWidget);
    expect(store.byId('pdf_widget_1')?.chapterIndex, 1);

    // 切换视觉模式：原色 -> 护眼 -> 夜间
    expect(find.text('原色'), findsOneWidget);
    await tester.tap(find.text('原色'));
    await tester.pumpAndSettle();
    expect(find.text('护眼'), findsOneWidget);
    await tester.tap(find.text('护眼'));
    await tester.pumpAndSettle();
    expect(find.text('夜间'), findsOneWidget);

    // 切换滚动模式
    expect(find.text('滚动'), findsOneWidget);
    await tester.tap(find.text('滚动'));
    await tester.pumpAndSettle();
    expect(find.text('翻页'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });
}
