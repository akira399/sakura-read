import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sakura_read/src/core/motion/sakura_motion.dart';
import 'package:sakura_read/src/core/theme/sakura_layout.dart';
import 'package:sakura_read/src/core/theme/sakura_tokens.dart';
import 'package:sakura_read/src/data/book_store.dart';
import 'package:sakura_read/src/data/prefs.dart';
import 'package:sakura_read/src/data/stats_store.dart';
import 'package:sakura_read/src/platform/native_bridge.dart';
import 'package:sakura_read/src/source/source_store.dart';
import 'package:sakura_read/src/theme/app_theme.dart';
import 'package:sakura_read/src/ui/home_page.dart';

double _contrastRatio(Color a, Color b) {
  final la = a.computeLuminance();
  final lb = b.computeLuminance();
  final lighter = math.max(la, lb);
  final darker = math.min(la, lb);
  return (lighter + 0.05) / (darker + 0.05);
}

bool _isNearNeutral(Color c, {double tolerance = 0.04}) {
  final maxCh = math.max(c.r, math.max(c.g, c.b));
  final minCh = math.min(c.r, math.min(c.g, c.b));
  return (maxCh - minCh) <= tolerance;
}

void main() {
  group('MD3 Theme & Tokens Conformance', () {
    test('所有预设与明暗模式启用 Material 3 并提供完整 5 级 Surface Container', () {
      for (final preset in VisualStylePreset.values) {
        for (final brightness in Brightness.values) {
          final theme = SakuraTheme.build(
            SakuraAccents.sakura,
            brightness,
            visualStyle: preset,
          );
          expect(theme.useMaterial3, isTrue);

          final cs = theme.colorScheme;
          expect(cs.surfaceContainerLowest, isNotNull);
          expect(cs.surfaceContainerLow, isNotNull);
          expect(cs.surfaceContainer, isNotNull);
          expect(cs.surfaceContainerHigh, isNotNull);
          expect(cs.surfaceContainerHighest, isNotNull);
          expect(cs.outlineVariant, isNotNull);

          if (preset == VisualStylePreset.pureMinimal) {
            expect(_isNearNeutral(cs.surface), isTrue);
            expect(_isNearNeutral(cs.surfaceContainerLowest), isTrue);
            expect(_isNearNeutral(cs.surfaceContainerLow), isTrue);
            expect(_isNearNeutral(cs.surfaceContainer), isTrue);
            expect(_isNearNeutral(cs.surfaceContainerHigh), isTrue);
            expect(_isNearNeutral(cs.surfaceContainerHighest), isTrue);
          }
        }
      }
    });

    test('深色模式深色强调色（水墨黑）保持 WCAG >= 4.5 对比度，避免黑底黑字', () {
      final darkInk = SakuraTheme.build(SakuraAccents.ink, Brightness.dark);
      final cs = darkInk.colorScheme;
      expect(
        _contrastRatio(cs.primary, cs.onPrimary),
        greaterThanOrEqualTo(4.5),
      );
      expect(_contrastRatio(cs.primary, cs.surface), greaterThanOrEqualTo(4.5));
    });

    test('组件圆角严格对齐 MD3 Shape Scale (8 / 12 / 16 / 28dp)', () {
      final theme = SakuraTheme.build(SakuraAccents.sakura, Brightness.light);

      final cardShape = theme.cardTheme.shape! as RoundedRectangleBorder;
      expect(cardShape.borderRadius, BorderRadius.circular(16));

      final fabShape =
          theme.floatingActionButtonTheme.shape! as RoundedRectangleBorder;
      expect(fabShape.borderRadius, BorderRadius.circular(16));

      final dialogShape = theme.dialogTheme.shape! as RoundedRectangleBorder;
      expect(dialogShape.borderRadius, BorderRadius.circular(28));

      final sheetShape =
          theme.bottomSheetTheme.shape! as RoundedRectangleBorder;
      expect(
        sheetShape.borderRadius,
        const BorderRadius.vertical(top: Radius.circular(28)),
      );
      expect(theme.bottomSheetTheme.showDragHandle, isTrue);

      final chipShape = theme.chipTheme.shape! as RoundedRectangleBorder;
      expect(chipShape.borderRadius, BorderRadius.circular(8));

      final inputBorder =
          theme.inputDecorationTheme.border! as OutlineInputBorder;
      expect(inputBorder.borderRadius, BorderRadius.circular(12));

      final snackShape = theme.snackBarTheme.shape! as RoundedRectangleBorder;
      expect(snackShape.borderRadius, BorderRadius.circular(12));
    });

    test('Typography 与 Motion 曲线遵循 MD3 标尺', () {
      final theme = SakuraTheme.build(SakuraAccents.sakura, Brightness.light);
      final tt = theme.textTheme;
      expect(tt.headlineSmall?.fontSize, 24);
      expect(tt.titleLarge?.fontSize, 22);
      expect(tt.titleMedium?.fontSize, 16);
      expect(tt.bodyMedium?.fontSize, 14);
      expect(tt.labelMedium?.fontSize, 12);
      expect(tt.labelSmall?.fontSize, 11);

      expect(SakuraCurves.standard, const Cubic(0.2, 0.0, 0.0, 1.0));
      expect(SakuraCurves.emphasized, const Cubic(0.05, 0.7, 0.1, 1.0));
    });

    test('SakuraLayout 正确划分 MD3 WindowSizeClass 断点', () {
      expect(
        SakuraLayout.windowSizeClassForWidth(390),
        WindowSizeClass.compact,
      );
      expect(SakuraLayout.windowSizeClassForWidth(600), WindowSizeClass.medium);
      expect(SakuraLayout.windowSizeClassForWidth(700), WindowSizeClass.medium);
      expect(
        SakuraLayout.windowSizeClassForWidth(840),
        WindowSizeClass.expanded,
      );
      expect(
        SakuraLayout.windowSizeClassForWidth(960),
        WindowSizeClass.expanded,
      );
    });
  });

  group('MD3 Adaptive Navigation (Compact vs Medium/Expanded)', () {
    late Directory tmpDir;
    late AppPrefs prefs;
    late BookStore store;
    late SourceStore sourceStore;
    late StatsStore statsStore;

    setUp(() async {
      tmpDir = Directory.systemTemp.createTempSync('sakura_md3_nav_');
      final dirs = AppDirs(files: tmpDir.path, cache: tmpDir.path);
      prefs = AppPrefs(dirsOverride: dirs);
      await prefs.load();
      prefs.setAgreementAccepted(true);
      store = BookStore(dirsOverride: dirs);
      await store.load();
      sourceStore = SourceStore(dirsOverride: dirs);
      await sourceStore.load();
      statsStore = StatsStore(dirsOverride: dirs);
      await statsStore.load();
    });

    tearDown(() {
      if (tmpDir.existsSync()) {
        tmpDir.deleteSync(recursive: true);
      }
    });

    testWidgets('Compact 屏宽（390dp）使用底部导航栏而不显示 NavigationRail', (tester) async {
      tester.view.physicalSize = const Size(390 * 2, 844 * 2);
      tester.view.devicePixelRatio = 2.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        MaterialApp(
          theme: SakuraTheme.build(prefs.accent, Brightness.light),
          home: MediaQuery(
            data: const MediaQueryData(
              size: Size(390, 844),
              disableAnimations: true,
            ),
            child: HomePage(
              store: store,
              prefs: prefs,
              sourceStore: sourceStore,
              statsStore: statsStore,
              initialStorageGranted: true,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byType(ErrorWidget), findsNothing);
      expect(find.byType(NavigationRail), findsNothing);
      expect(find.text('书架'), findsOneWidget);
      expect(find.text('发现'), findsOneWidget);
      expect(find.text('最近'), findsOneWidget);
      expect(find.text('设置'), findsOneWidget);
    });

    testWidgets('Expanded 屏宽（900dp）切换为左侧展开式 MD3 NavigationRail 并支持切换页签', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(900 * 2, 700 * 2);
      tester.view.devicePixelRatio = 2.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        MaterialApp(
          theme: SakuraTheme.build(prefs.accent, Brightness.light),
          home: MediaQuery(
            data: const MediaQueryData(
              size: Size(900, 700),
              disableAnimations: true,
            ),
            child: HomePage(
              store: store,
              prefs: prefs,
              sourceStore: sourceStore,
              statsStore: statsStore,
              initialStorageGranted: true,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byType(ErrorWidget), findsNothing);
      final railFinder = find.byType(NavigationRail);
      expect(railFinder, findsOneWidget);
      final rail = tester.widget<NavigationRail>(railFinder);
      expect(rail.extended, isTrue);

      await tester.tap(find.text('设置'));
      await tester.pumpAndSettle();

      expect(find.byType(ErrorWidget), findsNothing);
      expect(tester.widget<NavigationRail>(railFinder).selectedIndex, 3);
    });
  });
}
