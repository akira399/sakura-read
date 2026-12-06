// 书源管理页的搜索框：过滤、空态、批量模式下的选中范围。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sakura_read/src/source/models.dart';
import 'package:sakura_read/src/source/source_store.dart';
import 'package:sakura_read/src/ui/source/source_manager_page.dart';

BookSource _source(String name, String url) => BookSource(
  bookSourceUrl: url,
  bookSourceName: name,
  searchUrl: '/s?q={{key}}',
);

SourceStore _store(List<BookSource> items) => SourceStore(initial: items);

/// 输入关键词并等过防抖窗口。
Future<void> _type(WidgetTester tester, String text) async {
  await tester.enterText(find.byType(TextField).first, text);
  await tester.pump(const Duration(milliseconds: 200));
  await tester.pumpAndSettle();
}

Future<void> _pumpPage(WidgetTester tester, SourceStore store) async {
  await tester.pumpWidget(MaterialApp(home: SourceManagerPage(store: store)));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('按书名过滤，清空后恢复全部', (tester) async {
    final store = _store([
      _source('笔趣阁', 'https://bqgiu.com'),
      _source('维基文库', 'https://zh.wikisource.org'),
    ]);
    await _pumpPage(tester, store);

    expect(find.text('笔趣阁'), findsOneWidget);
    expect(find.text('维基文库'), findsOneWidget);

    await _type(tester, '维基');
    expect(find.text('维基文库'), findsOneWidget);
    expect(find.text('笔趣阁'), findsNothing);

    await _type(tester, '');
    expect(find.text('笔趣阁'), findsOneWidget);
    expect(find.text('维基文库'), findsOneWidget);
  });

  testWidgets('无匹配时给出空态', (tester) async {
    final store = _store([_source('笔趣阁', 'https://bqgiu.com')]);
    await _pumpPage(tester, store);

    await _type(tester, '不存在的书名');
    expect(find.textContaining('没有匹配'), findsOneWidget);
    expect(find.text('笔趣阁'), findsNothing);
  });

  testWidgets('站点域名也参与匹配', (tester) async {
    final store = _store([
      _source('笔趣阁', 'https://bqgiu.com'),
      _source('维基文库', 'https://zh.wikisource.org'),
    ]);
    await _pumpPage(tester, store);

    await _type(tester, 'wikisource');
    expect(find.text('维基文库'), findsOneWidget);
    expect(find.text('笔趣阁'), findsNothing);
  });

  testWidgets('批量全选只作用于搜索结果，标题栏给出可见数量', (tester) async {
    final store = _store([
      _source('笔趣阁', 'https://bqgiu.com'),
      _source('顶点小说', 'https://dingdian.com'),
      _source('维基文库', 'https://zh.wikisource.org'),
    ]);
    await _pumpPage(tester, store);

    await tester.tap(find.byTooltip('批量管理'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('全选'));
    await tester.pumpAndSettle();
    expect(find.text('已选 3 / 3'), findsOneWidget);

    await _type(tester, '笔趣阁');
    expect(find.text('已选 3 · 可见 1 / 3'), findsOneWidget);

    // 过滤后「取消全选」清空的是全部选中项，不只是看得见的那条
    await tester.tap(find.text('取消全选'));
    await tester.pumpAndSettle();
    expect(find.text('已选 0 · 可见 1 / 3'), findsOneWidget);
  });

  testWidgets('删除前提示有多少条不在当前结果里', (tester) async {
    final store = _store([
      _source('笔趣阁', 'https://bqgiu.com'),
      _source('顶点小说', 'https://dingdian.com'),
      _source('维基文库', 'https://zh.wikisource.org'),
    ]);
    await _pumpPage(tester, store);

    await tester.tap(find.byTooltip('批量管理'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('全选'));
    await tester.pumpAndSettle();

    await _type(tester, '笔趣阁');
    await tester.tap(find.widgetWithText(FilledButton, '删除'));
    await tester.pumpAndSettle();

    expect(find.textContaining('其中 2 个不在当前搜索结果里'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(store.sources.length, 3);
  });
}
