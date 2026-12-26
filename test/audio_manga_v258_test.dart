import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:sakura_read/src/data/book_store.dart';
import 'package:sakura_read/src/data/models.dart';
import 'package:sakura_read/src/data/prefs.dart';
import 'package:sakura_read/src/platform/audio_book_player.dart';
import 'package:sakura_read/src/platform/native_bridge.dart';
import 'package:sakura_read/src/source/legado_native_engine.dart';
import 'package:sakura_read/src/source/models.dart';
import 'package:sakura_read/src/source/online_book_service.dart';
import 'package:sakura_read/src/source/source_store.dart';
import 'package:sakura_read/src/theme/app_theme.dart';
import 'package:sakura_read/src/ui/reader/audio_book_player_page.dart';
import 'package:sakura_read/src/ui/reader/manga_reader_view.dart';

// Valid 1x1 transparent PNG.
final Uint8List _kTinyPng = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
);

void main() {
  group('v2.5.8 audiobook & manga compatibility', () {
    test('OnlineBookService.extractAudioTrackFromRaw parses URL, HTML tags, '
        'and Legado options headers', () {
      final direct = OnlineBookService.extractAudioTrackFromRaw(
        'https://cdn.test/ep1.mp3,{"headers":{"Referer":"https://src.test/"}}',
        baseUrl: 'https://src.test/page',
      );
      expect(direct, isNotNull);
      expect(direct!.url, 'https://cdn.test/ep1.mp3');
      expect(direct.headers['Referer'], 'https://src.test/');

      final fromAudioTag = OnlineBookService.extractAudioTrackFromRaw(
        '<div><audio id="a" src="/stream/01.m4a"></audio></div>',
        baseUrl: 'https://audio.test/book/1',
      );
      expect(fromAudioTag, isNotNull);
      expect(fromAudioTag!.url, 'https://audio.test/stream/01.m4a');

      final fromSourceTag = OnlineBookService.extractAudioTrackFromRaw(
        '<audio><source data-src="https://cdn.test/live.m3u8?token=abc"></audio>',
      );
      expect(fromSourceTag, isNotNull);
      expect(fromSourceTag!.url, 'https://cdn.test/live.m3u8?token=abc');
    });

    test('MangaReaderView.extractImageUrls & isMangaChapter handle markers, '
        'lazy HTML imgs, plain URL lines, and dedup', () {
      const markerText =
          '[img:https://img.test/1.jpg]\n[img:https://img.test/1.jpg]\n[img:https://img.test/2.webp]';
      expect(MangaReaderView.extractImageUrls(markerText), [
        'https://img.test/1.jpg',
        'https://img.test/2.webp',
      ]);
      expect(MangaReaderView.isMangaChapter(markerText), isTrue);

      const htmlText =
          '<img data-original="https://img.test/a.png"><img data-lazy-src="https://img.test/b.avif">';
      expect(MangaReaderView.extractImageUrls(htmlText), [
        'https://img.test/a.png',
        'https://img.test/b.avif',
      ]);

      const urlLines = 'https://img.test/p1.jpg\nhttps://img.test/p2.jpg';
      expect(MangaReaderView.extractImageUrls(urlLines), [
        'https://img.test/p1.jpg',
        'https://img.test/p2.jpg',
      ]);
      expect(MangaReaderView.isMangaChapter(urlLines), isTrue);
    });

    test(
      'BookStore.switchOnlineSource updates bookType and mangaMode',
      () async {
        final dir = Directory.systemTemp.createTempSync('sakura_switch_type');
        addTearDown(() => dir.deleteSync(recursive: true));
        final dirs = AppDirs(files: dir.path, cache: dir.path);
        final store = BookStore(dirsOverride: dirs);
        final book = Book(
          id: 'bk1',
          title: '测试书',
          format: BookFormat.online,
          path: 'https://t.test/book',
          sourceUrl: 'https://t.test',
          chapters: [ChapterRef(title: '第1章', href: 'https://t.test/1')],
        );
        store.addOnline(book);
        expect(book.formatLabel, '在线');

        await store.switchOnlineSource(
          'bk1',
          path: 'https://manga.test/book',
          sourceUrl: 'https://manga.test',
          chapters: [ChapterRef(title: '第1话', href: 'https://manga.test/1')],
          bookType: 2,
        );
        expect(book.bookType, 2);
        expect(book.mangaMode, isTrue);
        expect(book.formatLabel, '漫画');

        await store.switchOnlineSource(
          'bk1',
          path: 'https://audio.test/book',
          sourceUrl: 'https://audio.test',
          chapters: [ChapterRef(title: '第1集', href: 'https://audio.test/1')],
          bookType: 1,
        );
        expect(book.bookType, 1);
        expect(book.mangaMode, isFalse);
        expect(book.formatLabel, '有声');
        store.dispose();
      },
    );

    testWidgets(
      'MangaReaderView renders custom bytes, cycles read mode, and triggers next chapter',
      (tester) async {
        var nextCalled = false;
        await tester.pumpWidget(
          MaterialApp(
            theme: SakuraTheme.build(const Color(0xFFE86A92), Brightness.dark),
            home: Scaffold(
              body: MangaReaderView(
                images: const [
                  'https://m.test/1.png',
                  'https://m.test/2.png',
                  'https://m.test/3.png',
                ],
                chapterTitle: '第一话',
                imageFetcher: (_) async => _kTinyPng,
                onNextChapter: () => nextCalled = true,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('第一话'), findsOneWidget);
        expect(find.text('1/3'), findsOneWidget);
        expect(find.text('条漫'), findsOneWidget);
        expect(find.byType(Slider), findsOneWidget);

        await tester.tap(find.text('条漫'));
        await tester.pumpAndSettle();
        expect(find.text('日漫'), findsOneWidget);

        await tester.tap(find.text('日漫'));
        await tester.pumpAndSettle();
        expect(find.text('左→右'), findsOneWidget);

        await tester.tap(find.byTooltip('下一话'));
        expect(nextCalled, isTrue);
      },
    );

    testWidgets(
      'AudioBookPlayerPage loads track, switches speed, sets sleep timer, and opens TOC',
      (tester) async {
        final dir = Directory.systemTemp.createTempSync('sakura_audio_page');
        addTearDown(() => dir.deleteSync(recursive: true));
        final dirs = AppDirs(files: dir.path, cache: dir.path);
        final prefs = AppPrefs(dirsOverride: dirs);
        final sourceStore = SourceStore(
          dirsOverride: dirs,
          initial: [
            BookSource(
              bookSourceUrl: 'https://audio.test',
              bookSourceName: '听书源',
              bookSourceType: 1,
            ),
          ],
        );
        final book = Book(
          id: 'ab1',
          title: '三体广播剧',
          author: '刘慈欣',
          format: BookFormat.online,
          path: 'https://audio.test/book/1',
          sourceUrl: 'https://audio.test',
          originName: '听书源',
          bookType: 1,
          chapters: [
            ChapterRef(title: '第01集 科学边界', href: 'https://audio.test/ep1'),
            ChapterRef(title: '第02集 台球', href: 'https://audio.test/ep2'),
          ],
        );
        final bookStore = BookStore(dirsOverride: dirs)..addOnline(book);
        final player = AudioBookPlayer.forTest();

        await tester.pumpWidget(
          MaterialApp(
            theme: SakuraTheme.build(const Color(0xFFE86A92), Brightness.dark),
            home: AudioBookPlayerPage(
              book: book,
              store: bookStore,
              prefs: prefs,
              playerOverride: player,
              sourceStoreOverride: sourceStore,
              trackLoaderOverride: (_, ch, _) async =>
                  ResolvedAudioTrack(url: '${ch.href}.mp3'),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('三体广播剧'), findsOneWidget);
        expect(find.text('第01集 科学边界'), findsOneWidget);
        expect(find.text('第 1 / 2 集 · 刘慈欣'), findsOneWidget);

        await tester.tap(find.text('1.0x'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('1.5x'));
        await tester.pumpAndSettle();
        expect(player.speed, 1.5);
        expect(find.text('1.5x'), findsOneWidget);

        await tester.tap(find.text('定时'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('播完本集后暂停'));
        await tester.pumpAndSettle();
        expect(player.sleepAfterChapter, isTrue);

        await tester.tap(find.text('目录'));
        await tester.pumpAndSettle();
        expect(find.text('第02集 台球'), findsOneWidget);

        await tester.pumpWidget(const SizedBox());
        player.dispose();
        prefs.dispose();
        sourceStore.dispose();
        bookStore.dispose();
      },
    );
  });
}
