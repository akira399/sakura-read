import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:sakura_read/src/data/book_store.dart';
import 'package:sakura_read/src/data/models.dart';
import 'package:sakura_read/src/data/paginator.dart';
import 'package:sakura_read/src/data/prefs.dart';
import 'package:sakura_read/src/platform/native_bridge.dart';
import 'package:sakura_read/src/source/models.dart';
import 'package:sakura_read/src/source/source_store.dart';
import 'package:sakura_read/src/theme/app_theme.dart';
import 'package:sakura_read/src/ui/source/source_import_preview_sheet.dart';
import 'package:sakura_read/src/ui/source/source_search_page.dart';

void main() {
  group('v2.5.5 core experience upgrades & 1000+ source scale', () {
    test('SourceStore.parseTextAsync handles 1200 sources, deduplicates, '
        'extracts groups, and persists subscriptions', () async {
      final dir = Directory.systemTemp.createTempSync('sakura_1200_sources');
      addTearDown(() => dir.deleteSync(recursive: true));
      final dirs = AppDirs(files: dir.path, cache: dir.path);

      final raw = [
        for (var i = 0; i < 1200; i++)
          {
            'bookSourceUrl': 'https://src$i.test',
            'bookSourceName': '书源$i',
            'bookSourceGroup': i % 3 == 0
                ? '精选,玄幻'
                : (i % 3 == 1 ? '轻小说' : '完本'),
            'enabled': true,
          },
        // Duplicate URL should be deduped.
        {
          'bookSourceUrl': 'https://src0.test',
          'bookSourceName': '重复源',
          'bookSourceGroup': '精选',
        },
        // Invalid entry missing name.
        {'bookSourceUrl': 'https://bad.test'},
      ];

      final preview = await SourceStore.parseTextAsync(jsonEncode(raw));
      expect(preview.ok, isTrue);
      expect(preview.items.length, 1200);
      expect(preview.invalidCount, 1);

      final store = SourceStore(dirsOverride: dirs);
      await store.load();
      final res = store.addAll(preview.items);
      expect(res.added, 1200);
      expect(res.updated, 0);
      expect(store.distinctGroups.take(4).toList(), ['完本', '玄幻', '精选', '轻小说']);

      store.saveSubscription(
        SourceSubscription(
          url: 'https://example.test/sources.json',
          name: 'example.test',
          lastCount: 1200,
          lastUpdated: DateTime(2026, 12, 26),
        ),
      );
      await store.flush();

      final reloaded = SourceStore(dirsOverride: dirs);
      await reloaded.load();
      expect(reloaded.sources.length, 1200);
      expect(reloaded.subscriptions.length, 1);
      expect(reloaded.subscriptions.single.lastCount, 1200);
      store.dispose();
      reloaded.dispose();
    });

    testWidgets('showSourceImportPreviewSheet supports selecting only new '
        'sources and preserving existing enabled state', (tester) async {
      final dir = Directory.systemTemp.createTempSync('sakura_import_preview');
      addTearDown(() => dir.deleteSync(recursive: true));
      final dirs = AppDirs(files: dir.path, cache: dir.path);
      final store = SourceStore(
        dirsOverride: dirs,
        initial: [
          BookSource(
            bookSourceUrl: 'https://exist.test',
            bookSourceName: '已有源',
            bookSourceGroup: '精品',
            enabled: false,
          ),
        ],
      );

      final preview = SourceParsePreview(
        items: [
          BookSource(
            bookSourceUrl: 'https://exist.test',
            bookSourceName: '已有源新名',
            bookSourceGroup: '综合',
            enabled: true,
          ),
          BookSource(
            bookSourceUrl: 'https://new1.test',
            bookSourceName: '新源一',
            bookSourceGroup: '玄幻',
            enabled: true,
          ),
        ],
      );

      SourceImportReport? report;
      await tester.pumpWidget(
        MaterialApp(
          theme: SakuraTheme.build(const Color(0xFFE86A92), Brightness.light),
          home: Scaffold(
            body: Builder(
              builder: (context) => ElevatedButton(
                onPressed: () async {
                  report = await showSourceImportPreviewSheet(
                    context,
                    store: store,
                    preview: preview,
                  );
                },
                child: const Text('预览导入'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('预览导入'));
      await tester.pumpAndSettle();

      expect(find.textContaining('新增 1 · 更新 1'), findsOneWidget);
      await tester.tap(find.text('仅选新增'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('导入已选 (1)'));
      await tester.pumpAndSettle();

      expect(report?.added, 1);
      expect(report?.updated, 0);
      expect(store.byUrl('https://exist.test')?.bookSourceName, '已有源');
      expect(store.byUrl('https://exist.test')?.enabled, isFalse);
      expect(store.byUrl('https://new1.test')?.bookSourceName, '新源一');
      store.dispose();
    });

    test('Paginator applies Chinese kinsoku so pages do not start with '
        'isolated period or comma', () {
      final text = List.generate(
        40,
        (i) => '这是用于测试避头点排版效果的一句话，确保句号不会掉到下一页开头。',
      ).join();
      final pages = Paginator.paginate(
        text: text,
        style: const TextStyle(fontSize: 22, height: 1.7),
        size: const Size(260, 320),
        align: TextAlign.left,
      );
      expect(pages.length, greaterThanOrEqualTo(3));
      const forbidden = '。，、；：？！…—·》」』】）〕〉’”.,!?;:)]}';
      for (var i = 1; i < pages.length; i++) {
        final pageText = text.substring(pages[i].start, pages[i].end);
        expect(
          forbidden.contains(pageText[0]),
          isFalse,
          reason: 'Page $i started with forbidden punctuation: $pageText',
        );
      }
    });

    test('AppPrefs persists searchHistory (MRU capped at 15) and '
        'readerPreloadChapters', () async {
      final dir = Directory.systemTemp.createTempSync('sakura_prefs_v255');
      addTearDown(() => dir.deleteSync(recursive: true));
      final dirs = AppDirs(files: dir.path, cache: dir.path);
      final prefs = AppPrefs(dirsOverride: dirs);
      await prefs.load();

      for (var i = 0; i < 18; i++) {
        prefs.addSearchHistory('书名$i');
      }
      prefs.addSearchHistory('书名5');
      prefs.setReaderPreloadChapters(5);
      await prefs.flush();

      final reloaded = AppPrefs(dirsOverride: dirs);
      await reloaded.load();
      expect(reloaded.searchHistory.length, 15);
      expect(reloaded.searchHistory.first, '书名5');
      expect(reloaded.readerPreloadChapters, 5);
      prefs.dispose();
      reloaded.dispose();
    });

    testWidgets(
      'SourceSearchPage displays search history chips and scope bar',
      (tester) async {
        final dir = Directory.systemTemp.createTempSync('sakura_search_hist');
        addTearDown(() => dir.deleteSync(recursive: true));
        final dirs = AppDirs(files: dir.path, cache: dir.path);
        final prefs = AppPrefs(dirsOverride: dirs)..addSearchHistory('剑来');
        final store = SourceStore(
          dirsOverride: dirs,
          initial: [
            BookSource(
              bookSourceUrl: 'https://a.test',
              bookSourceName: 'A源',
              bookSourceGroup: '精品',
            ),
          ],
        );
        final bookStore = BookStore(dirsOverride: dirs)
          ..addOnline(
            Book(
              id: 'b1',
              title: '剑来',
              author: '烽火戏诸侯',
              format: BookFormat.online,
              path: 'https://a.test/book/1',
              sourceUrl: 'https://a.test',
            ),
          );

        await tester.pumpWidget(
          MaterialApp(
            theme: SakuraTheme.build(const Color(0xFFE86A92), Brightness.light),
            home: SourceSearchPage(
              store: store,
              bookStore: bookStore,
              prefs: prefs,
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('搜索历史'), findsOneWidget);
        expect(find.text('剑来'), findsOneWidget);
        expect(find.text('范围：全部书源'), findsOneWidget);
        expect(find.text('精准搜索'), findsOneWidget);

        prefs.dispose();
        store.dispose();
        bookStore.dispose();
      },
    );
  });
}
