// 发现页解析回归测试（issue #3）。
//
// 真实书源「得奇」的 ruleExplore 用裸标签选择器：
//   bookList: ".item", name: "h3@text", bookUrl: "tag.a.0@href"
// 旧实现把 `h3` 当成属性名（因为 h3 符合「字母开头的单词」），
// 于是每本书的 name 都是空 → 整页解析出 0 本，用户看到「发现页出不了书」。
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sakura_read/src/data/book_store.dart';
import 'package:sakura_read/src/data/prefs.dart';
import 'package:sakura_read/src/platform/native_bridge.dart';
import 'package:sakura_read/src/source/models.dart';
import 'package:sakura_read/src/source/online_repo.dart';
import 'package:sakura_read/src/source/source_store.dart';
import 'package:sakura_read/src/ui/source/discover_page.dart';

const _html = '''
<html><body>
<div class="wrap">
  <div class="item">
    <a href="/2677/"><img src="/files/2677s.jpg" alt="书一" /></a>
    <div class="itemtxt">
      <h3><b class="rank1"></b><a href="/2677/">说好的纨绔</a></h3>
      <span>连载</span>
      <p>作者：甲</p>
    </div>
  </div>
  <div class="item">
    <a href="/715/"><img src="/files/715s.jpg" alt="书二" /></a>
    <div class="itemtxt">
      <h3><a href="/715/">武逆九千界</a></h3>
      <span>完结</span>
      <p>作者：乙</p>
    </div>
  </div>
</div>
</body></html>
''';

BookSource _source() => BookSource.fromJson(
  jsonDecode('''
{
  "bookSourceName": "得奇",
  "bookSourceUrl": "https://www.deqixs.org",
  "enabled": true,
  "enabledExplore": true,
  "exploreUrl": "玄幻小说::/sort/1/{{page}}.html\\n都市小说::/sort/3/{{page}}.html",
  "ruleExplore": {
    "bookList": ".item",
    "name": "h3@text",
    "author": "p@text",
    "bookUrl": "tag.a.0@href",
    "coverUrl": "img@src",
    "kind": "span@text"
  },
  "ruleSearch": {"bookList": ".item", "name": "h3@text"}
}
'''),
);

void main() {
  test('exploreUrl 行格式解析出分类', () {
    final cats = OnlineRepo.parseExploreCategories(_source());
    expect(cats.map((c) => c.title), ['玄幻小说', '都市小说']);
    expect(cats.first.url, '/sort/1/{{page}}.html');
  });

  test('裸标签选择器 h3@text 能取到书名（issue #3 根因）', () {
    final source = _source();
    final repo = OnlineRepo(store: SourceStore(initial: [source]));
    final books = repo.parseExplorePage(source, _html);
    expect(books, hasLength(2));
    expect(books[0].name, '说好的纨绔');
    expect(books[0].author, '作者：甲');
    expect(books[0].kind, '连载');
    expect(books[0].bookUrl, 'https://www.deqixs.org/2677/');
    expect(books[0].coverUrl, 'https://www.deqixs.org/files/2677s.jpg');
    expect(books[1].name, '武逆九千界');
  });

  test('裸标签 span@text / a@href 同样可用', () {
    final source = _source();
    final repo = OnlineRepo(store: SourceStore(initial: [source]));
    final books = repo.parseExplorePage(source, _html);
    expect(books[1].kind, '完结');
  });

  test('exploreUrl 支持 && 分隔且不截断 URL 内单 & 查询参数', () {
    final s = BookSource.fromJson({
      'bookSourceName': '参数源',
      'bookSourceUrl': 'https://q.example',
      'exploreUrl': '玄幻::https://q.example/list?cat=1&page={{page}}&sort=hot&&都市::https://q.example/list?cat=2&page={{page}}',
    });
    final cats = OnlineRepo.parseExploreCategories(s);
    expect(cats, hasLength(2));
    expect(cats[0].title, '玄幻');
    expect(cats[0].url, 'https://q.example/list?cat=1&page={{page}}&sort=hot');
    expect(cats[1].title, '都市');
    expect(cats[1].url, 'https://q.example/list?cat=2&page={{page}}');
  });

  test('exploreUrl 中 POST 选项 JSON 的逗号不会被误拆', () {
    final s = BookSource.fromJson({
      'bookSourceName': 'POST源',
      'bookSourceUrl': 'https://post.example',
      'exploreUrl': '热榜::https://post.example/api,{"method":"POST","body":"p={{page}}"}\n新书,https://post.example/new',
    });
    final cats = OnlineRepo.parseExploreCategories(s);
    expect(cats, hasLength(2));
    expect(cats[0].title, '热榜');
    expect(
      cats[0].url,
      'https://post.example/api,{"method":"POST","body":"p={{page}}"}',
    );
    expect(cats[1].title, '新书');
    expect(cats[1].url, 'https://post.example/new');
  });

  test('enabledExplore 缺省为 true，显式 false 时排除出发现页', () {
    final omitted = BookSource.fromJson({
      'bookSourceName': '默认开启',
      'bookSourceUrl': 'https://a.example',
      'exploreUrl': '全部::https://a.example/all',
    });
    final disabled = BookSource.fromJson({
      'bookSourceName': '显式关闭',
      'bookSourceUrl': 'https://b.example',
      'enabledExplore': false,
      'exploreUrl': '全部::https://b.example/all',
    });
    expect(omitted.enabledExplore, isTrue);
    expect(disabled.enabledExplore, isFalse);

    final store = SourceStore(initial: [omitted, disabled]);
    final repo = OnlineRepo(store: store);
    final list = repo.exploreCapableSources();
    expect(list.map((s) => s.bookSourceUrl), ['https://a.example']);
  });

  test('exploreCapableSources 智能排序：已验证可用 > 置顶 > 权重高 > 未失效', () {
    final sLow = BookSource(
      bookSourceUrl: 'https://low.example',
      bookSourceName: 'AAA低权重',
      weight: 0,
      exploreUrl: '热榜::https://low.example/hot',
    );
    final sFailed = BookSource(
      bookSourceUrl: 'https://fail.example',
      bookSourceName: 'BBB失效源',
      weight: 100,
      exploreUrl: '热榜::https://fail.example/hot',
    );
    final sHigh = BookSource(
      bookSourceUrl: 'https://high.example',
      bookSourceName: 'CCC高权重',
      weight: 50,
      exploreUrl: '热榜::https://high.example/hot',
    );
    final sPinned = BookSource(
      bookSourceUrl: 'https://pin.example',
      bookSourceName: 'DDD置顶',
      weight: 1,
      exploreUrl: '热榜::https://pin.example/hot',
    );
    final sWorking = BookSource(
      bookSourceUrl: 'https://ok.example',
      bookSourceName: 'EEE可用',
      weight: 0,
      exploreUrl: '热榜::https://ok.example/hot',
    );
    final store = SourceStore(
      initial: [sLow, sFailed, sHigh, sPinned, sWorking],
    );
    store.togglePinned(sPinned.bookSourceUrl);
    final repo = OnlineRepo(store: store);
    final sorted = repo.exploreCapableSources(
      workingUrls: {sWorking.bookSourceUrl},
      failedUrls: {sFailed.bookSourceUrl},
    );
    expect(sorted.map((s) => s.bookSourceUrl).toList(), [
      'https://ok.example',
      'https://pin.example',
      'https://high.example',
      'https://low.example',
      'https://fail.example',
    ]);
  });

  test('部分 ruleExplore 规则会自动继承 ruleSearch 缺失字段', () {
    final s = BookSource.fromJson({
      'bookSourceName': '部分发现规则源',
      'bookSourceUrl': 'https://www.deqixs.org',
      'exploreUrl': '玄幻::/sort/1/{{page}}.html',
      'ruleExplore': {'bookList': '.item', 'name': 'h3@text'},
      'ruleSearch': {
        'bookList': '.other',
        'name': '.wrong@text',
        'author': 'p@text',
        'bookUrl': 'tag.a.0@href',
        'coverUrl': 'img@src',
      },
    });
    final repo = OnlineRepo(store: SourceStore(initial: [s]));
    final books = repo.parseExplorePage(s, _html);
    expect(books, hasLength(2));
    expect(books[0].name, '说好的纨绔');
    expect(books[0].author, '作者：甲');
    expect(books[0].bookUrl, 'https://www.deqixs.org/2677/');
    expect(books[0].coverUrl, 'https://www.deqixs.org/files/2677s.jpg');
  });

  test('SourceStore.setExploreEnabledAll 仅关闭发现不影响搜书 enabled', () {
    final s = BookSource(
      bookSourceUrl: 'https://only-search.example',
      bookSourceName: '保留搜书',
      enabled: true,
      enabledExplore: true,
      exploreUrl: '热榜::https://only-search.example/hot',
    );
    final store = SourceStore(initial: [s]);
    expect(store.setExploreEnabledAll([s.bookSourceUrl], false), 1);
    expect(store.sources.single.enabled, isTrue);
    expect(store.sources.single.enabledExplore, isFalse);
  });

  testWidgets('DiscoverPage 渲染新选择器栏、筛选可用按钮与 AI 写源入口无溢出', (tester) async {
    tester.view.physicalSize = const Size(360 * 3, 780 * 3);
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.reset);

    final prefs = AppPrefs(
      dirsOverride: const AppDirs(files: '.', cache: '.'),
    );
    final store = SourceStore(initial: [_source()]);
    final bookStore = BookStore();

    await tester.pumpWidget(
      MaterialApp(
        home: DiscoverPage(
          bookStore: bookStore,
          prefs: prefs,
          sourceStore: store,
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    expect(find.text('AI 写源'), findsOneWidget);
    expect(find.text('筛选可用'), findsOneWidget);
    expect(find.text('得奇'), findsOneWidget);
    expect(find.byTooltip('换下一个源'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
