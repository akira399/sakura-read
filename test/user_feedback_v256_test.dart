import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:sakura_read/src/core/motion/sakura_motion.dart';
import 'package:sakura_read/src/data/book_store.dart';
import 'package:sakura_read/src/data/models.dart';
import 'package:sakura_read/src/data/prefs.dart';
import 'package:sakura_read/src/data/stats_store.dart';
import 'package:sakura_read/src/platform/native_bridge.dart';
import 'package:sakura_read/src/source/source_store.dart';
import 'package:sakura_read/src/source/subscription_link.dart';
import 'package:sakura_read/src/theme/app_theme.dart';
import 'package:sakura_read/src/ui/book_detail_page.dart';
import 'package:sakura_read/src/ui/settings_page.dart';

void main() {
  group('v2.5.6 CoolApk feedback fixes (zero visual loss)', () {
    test('subscriptionUrl & looksLikeSubscriptionLink handle legado/yuedu, '
        'mixed Chinese text, and reject file:// or raw JSON', () {
      expect(
        subscriptionUrl(
          'legado://import/bookSource?src=https%3A%2F%2Fexample.test%2Fs.json',
        ),
        'https://example.test/s.json',
      );
      expect(
        subscriptionUrl(
          'legado://import/bookSources?src=https%3A%2F%2Fexample.test%2Fall.json',
        ),
        'https://example.test/all.json',
      );
      expect(
        subscriptionUrl(
          'yuedu://import/bookSource?src=https%3A%2F%2Fyck.test%2Fsrc.json',
        ),
        'https://yck.test/src.json',
      );
      expect(
        subscriptionUrl(
          'yuedu://booksource/importonline?src=https%3A%2F%2Fyck.test%2Fonline.json',
        ),
        'https://yck.test/online.json',
      );
      expect(
        subscriptionUrl('推荐书源仓库：https://yckceo.test/api/json，复制即可导入。'),
        'https://yckceo.test/api/json',
      );
      expect(
        looksLikeSubscriptionLink(
          '一键导入 legado://import/bookSource?src=https%3A%2F%2Fexample.test%2Fa.json！',
        ),
        isTrue,
      );
      expect(
        looksLikeSubscriptionLink(
          '{"bookSourceUrl":"https://example.test","bookSourceName":"A"}',
        ),
        isFalse,
      );
      expect(
        looksLikeSubscriptionLink(
          '[{"bookSourceUrl":"https://example.test","bookSourceName":"A"}]',
        ),
        isFalse,
      );
      expect(
        () => subscriptionUrl('legado://import/bookSource?src=file:///private'),
        throwsFormatException,
      );
      expect(
        () => subscriptionUrl('yuedu://import/bookSource?src=file:///etc/a'),
        throwsFormatException,
      );
    });

    test('SourceStore unwraps wrapped JSON repository payloads', () async {
      final source = {
        'bookSourceUrl': 'https://wrap.test',
        'bookSourceName': '包装源',
      };
      for (final wrapper in ['sources', 'bookSources', 'data']) {
        final payload = jsonEncode({
          wrapper: [source],
        });
        final preview = await SourceStore.parseTextAsync(payload);
        expect(
          preview.ok,
          isTrue,
          reason: 'parseTextAsync failed for $wrapper',
        );
        expect(preview.items.single.bookSourceUrl, 'https://wrap.test');

        final store = SourceStore();
        final report = store.importFromText(payload);
        expect(report.added, 1, reason: 'importFromText failed for $wrapper');
        expect(report.invalid, 0);
        store.dispose();
      }
    });

    testWidgets(
      'SettingsPage theme toggle pill has no blur drop shadow in non-pop mode',
      (tester) async {
        final dir = Directory.systemTemp.createTempSync('sakura_settings_v256');
        addTearDown(() => dir.deleteSync(recursive: true));
        final dirs = AppDirs(files: dir.path, cache: dir.path);
        final prefs = AppPrefs(dirsOverride: dirs);
        final bookStore = BookStore(dirsOverride: dirs);
        final sourceStore = SourceStore(dirsOverride: dirs);
        final statsStore = StatsStore(dirsOverride: dirs);

        await tester.pumpWidget(
          MaterialApp(
            theme: SakuraTheme.build(const Color(0xFFE86A92), Brightness.light),
            home: Scaffold(
              body: SettingsPage(
                store: bookStore,
                prefs: prefs,
                sourceStore: sourceStore,
                statsStore: statsStore,
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 300));

        final pillFinder = find.descendant(
          of: find.byWidgetPredicate(
            (w) => w is Semantics && w.properties.label == '切换夜间模式',
          ),
          matching: find.byType(AnimatedContainer),
        );
        expect(pillFinder, findsOneWidget);
        final container = tester.widget<AnimatedContainer>(pillFinder);
        final decoration = container.decoration as BoxDecoration?;
        expect(decoration, isNotNull);
        expect(decoration!.boxShadow, isNull);

        prefs.dispose();
        bookStore.dispose();
        sourceStore.dispose();
        statsStore.dispose();
      },
    );

    testWidgets(
      'BookDetailPage retains ImageFiltered blur and caches layers with RepaintBoundary',
      (tester) async {
        final dir = Directory.systemTemp.createTempSync('sakura_detail_v256');
        addTearDown(() => dir.deleteSync(recursive: true));
        final dirs = AppDirs(files: dir.path, cache: dir.path);
        final prefs = AppPrefs(dirsOverride: dirs);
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
            home: BookDetailPage(store: bookStore, prefs: prefs, bookId: 'b1'),
          ),
        );
        await tester.pump(const Duration(milliseconds: 200));

        expect(find.byType(ImageFiltered), findsOneWidget);
        expect(
          find.ancestor(
            of: find.byType(ImageFiltered),
            matching: find.byType(RepaintBoundary),
          ),
          findsWidgets,
        );
        expect(
          find.descendant(
            of: find.byType(Hero),
            matching: find.byType(RepaintBoundary),
          ),
          findsWidgets,
        );

        prefs.dispose();
        bookStore.dispose();
      },
    );

    testWidgets(
      'SakuraBookUnfoldRoute uses hardware FadeTransition and keeps 3D Transform',
      (tester) async {
        final navKey = GlobalKey<NavigatorState>();
        await tester.pumpWidget(
          MaterialApp(
            navigatorKey: navKey,
            home: const Scaffold(body: Text('home')),
          ),
        );
        navKey.currentState!.push(
          SakuraBookUnfoldRoute<void>(
            builder: (_) => const Scaffold(body: Text('detail')),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 120));

        expect(
          find.ancestor(
            of: find.text('detail'),
            matching: find.byType(Transform),
          ),
          findsWidgets,
        );
        expect(
          find.ancestor(
            of: find.text('detail'),
            matching: find.byType(FadeTransition),
          ),
          findsWidgets,
        );
        expect(
          find.ancestor(
            of: find.text('detail'),
            matching: find.byType(RepaintBoundary),
          ),
          findsWidgets,
        );
        await tester.pumpAndSettle();
      },
    );
  });
}
