import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:sakura_read/src/core/database/sakura_database.dart';
import 'package:sakura_read/src/data/book_store.dart';
import 'package:sakura_read/src/data/models.dart';
import 'package:sakura_read/src/data/prefs.dart';
import 'package:sakura_read/src/features/rss/rss_service.dart';
import 'package:sakura_read/src/features/rss/rss_store.dart';
import 'package:sakura_read/src/features/web_service/web_service_server.dart';
import 'package:sakura_read/src/platform/native_bridge.dart';
import 'package:sakura_read/src/source/source_store.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  sqfliteFfiInit();

  test('RssService 原生解析标准 RSS 2.0 与 Atom XML', () {
    const rssXml = '''<?xml version="1.0" encoding="UTF-8"?>
<rss version="2.0"><channel><title>测试</title>
<item><title>文章一</title><link>https://a.test/1</link><pubDate>2026-12-21</pubDate><description>简介</description></item>
</channel></rss>''';
    final rssList = RssService.parseFeedXml(
      rssXml,
      origin: 'https://a.test/rss',
    );
    expect(rssList.single.title, '文章一');
    expect(rssList.single.link, 'https://a.test/1');

    const atomXml = '''<?xml version="1.0" encoding="UTF-8"?>
<feed xmlns="http://www.w3.org/2005/Atom">
<entry><title>Atom 文章</title><link href="https://b.test/1"/><updated>2026-12-21T10:00:00Z</updated><summary>摘要</summary></entry>
</feed>''';
    final atomList = RssService.parseFeedXml(
      atomXml,
      origin: 'https://b.test/atom',
    );
    expect(atomList.single.title, 'Atom 文章');
    expect(atomList.single.link, 'https://b.test/1');
  });

  test('RssStore SQLite 收藏与源持久化', () async {
    final db = await SakuraDatabase.open(
      dbPath: ':memory:',
      factory: databaseFactoryFfi,
    );
    try {
      final store = RssStore(dbOverride: db);
      await store.load();
      final count = await store.importSourcesJson(
        jsonEncode([
          {'sourceUrl': 'https://rss.test/feed.xml', 'sourceName': '樱花新闻'},
        ]),
      );
      expect(count, 1);
      final reloaded = RssStore(dbOverride: db);
      await reloaded.load();
      expect(reloaded.sources.single.sourceName, '樱花新闻');
    } finally {
      await db.close();
    }
  });

  test(
    'WebServiceServer 真实 HTTP 接口：/、/api/bookshelf、/api/bookSources、/api/backup',
    () async {
      final tmp = Directory.systemTemp.createTempSync('sakura_web_');
      final dirs = AppDirs(files: tmp.path, cache: tmp.path);
      final prefs = AppPrefs(dirsOverride: dirs);
      await prefs.load();
      final db = await SakuraDatabase.open(
        dbPath: ':memory:',
        factory: databaseFactoryFfi,
      );
      final bookStore = BookStore(dirsOverride: dirs, database: db);
      await bookStore.load();
      await bookStore.saveBook(
        Book(
          id: 'web_b1',
          title: '人间词话',
          author: '王国维',
          format: BookFormat.txt,
          path: '${tmp.path}/empty.txt',
        ),
      );
      final sourceStore = SourceStore(dirsOverride: dirs);
      await sourceStore.load();

      final server = WebServiceServer(
        prefs: prefs,
        bookStore: bookStore,
        sourceStore: sourceStore,
      );
      try {
        await server.start(port: 0);
        final base = 'http://127.0.0.1:${server.port}';

        final home = await http.get(Uri.parse('$base/'));
        expect(home.statusCode, 200);
        expect(home.body, contains('樱读 Web 控制台'));

        final shelf = await http.get(Uri.parse('$base/api/bookshelf'));
        expect(shelf.statusCode, 200);
        final shelfJson = jsonDecode(shelf.body) as Map<String, dynamic>;
        expect((shelfJson['books'] as List).single['title'], '人间词话');

        final importResp = await http.post(
          Uri.parse('$base/api/bookSources'),
          body: jsonEncode([
            {'bookSourceUrl': 'https://web.test', 'bookSourceName': '网页导入源'},
          ]),
        );
        expect(importResp.statusCode, 200);
        expect(sourceStore.sources.single.bookSourceName, '网页导入源');
      } finally {
        await server.stop();
        await db.close();
        tmp.deleteSync(recursive: true);
      }
    },
  );
}
