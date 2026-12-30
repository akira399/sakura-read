import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fast_gbk/fast_gbk.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:sakura_read/src/core/database/sakura_database.dart';
import 'package:sakura_read/src/core/theme/sakura_tokens.dart';
import 'package:sakura_read/src/data/chinese_converter.dart';
import 'package:sakura_read/src/data/ebook_parser.dart';
import 'package:sakura_read/src/data/epub_document.dart';
import 'package:sakura_read/src/data/models.dart';
import 'package:sakura_read/src/data/paginator.dart';
import 'package:sakura_read/src/data/prefs.dart';
import 'package:sakura_read/src/data/webdav_client.dart';
import 'package:sakura_read/src/source/http_client.dart';
import 'package:sakura_read/src/source/models.dart';
import 'package:sakura_read/src/theme/app_theme.dart';
import 'package:sakura_read/src/ui/reader/epub_document_page.dart';
import 'package:sakura_read/src/ui/source/source_login_page.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  sqfliteFfiInit();
  TestWidgetsFlutterBinding.ensureInitialized();

  group('700+ 书懒加载与元数据安全', () {
    late Directory tmpDir;
    late SakuraDatabase db;

    setUp(() async {
      tmpDir = Directory.systemTemp.createTempSync('sakura_v240_db_');
      db = await SakuraDatabase.open(
        dbPath: p.join(tmpDir.path, 'test.db'),
        factory: databaseFactoryFfi,
      );
    });

    tearDown(() async {
      await db.close();
      if (tmpDir.existsSync()) {
        tmpDir.deleteSync(recursive: true);
      }
    });

    test('loadBookSummaries 延迟加载章节并保留进度计算，空 chapters 保存不会清空已有目录', () async {
      final book = Book(
        id: 'lazy_1',
        title: '长篇测试',
        author: '作者',
        format: BookFormat.txt,
        path: '/books/lazy.txt',
        totalChars: 2000,
        chapterIndex: 1,
        charOffset: 250,
        chapters: [
          ChapterRef(title: '第1章', start: 0, end: 1000, charCount: 1000),
          ChapterRef(title: '第2章', start: 1000, end: 2000, charCount: 1000),
        ],
      );
      await db.upsertBook(book);

      final summaries = await db.loadBookSummaries();
      expect(summaries, hasLength(1));
      final summary = summaries.first;
      expect(summary.chapters, isEmpty);
      expect(summary.chapterCount, 2);
      expect(summary.safeChapterIndex, 1);
      expect(summary.progress, closeTo(0.5, 0.01));

      // 未水合章节列表时用 replaceChapters: true 更新进度，不能误删 chapters 表目录
      summary.charOffset = 400;
      await db.upsertBook(summary, replaceChapters: true);

      final hydratedChapters = await db.loadChaptersForBook('lazy_1');
      expect(hydratedChapters, hasLength(2));
      expect(hydratedChapters[0].title, '第1章');
      expect(hydratedChapters[1].title, '第2章');

      final reloadedSummaries = await db.loadBookSummaries();
      expect(reloadedSummaries.first.charOffset, 400);
      expect(reloadedSummaries.first.chapterCount, 2);
    });
  });

  group('段落粘连、生僻字配图、GBK 容错与繁简转换', () {
    test('EbookParser 保留未闭合 <p> 与 <mbp:pagebreak> 的段落换行', () {
      const html = '''
<html><body>
<h1>第一章 六角铃铛</h1>
<p>秦岭神树篇 第二章 六角铃铛
<p>我凑过去一看，眼睛就再也移不开了，一把揪住他的耳朵。
<div>第二段也应当独立成段。<mbp:pagebreak/>第三段从新页开始。</div>
</body></html>
''';
      final result = EbookParser.parseBytes(
        Uint8List.fromList(utf8.encode(html)),
        extension: 'html',
      );
      expect(result.chapters, isNotEmpty);
      final combined = result.chapters
          .map((c) => '${c.title}\n${c.text}')
          .join('\n');
      expect(combined, contains('我凑过去一看'));
      expect(combined, contains('\n第二段也应当独立成段。'));
      expect(combined, contains('\n第三段从新页开始。'));
    });

    test('SourceHttpClient 对含个别坏字节的 GBK 在线页面正确选用 GBK 解码', () async {
      final validGbk = gbk.encode(
        '<html><body><p>第一章 风起青萍之末，少年踏入仙途。</p></body></html>',
      );
      final bytesWithBad = Uint8List.fromList([...validGbk, 0xFF]);
      final client = SourceHttpClient(
        client: MockClient(
          (_) async => http.Response.bytes(
            bytesWithBad,
            200,
            headers: {'content-type': 'text/html'},
          ),
        ),
      );
      final resp = await client.get('https://example.com/ch1.html');
      expect(resp.body, contains('风起青萍之末'));
      expect(resp.body, contains('少年踏入仙途'));
    });

    test('Paginator 对 180x180 方形生僻字小图限制为内联字号尺寸而非全屏放大', () {
      const chapter = '正文开始。\n\u0001IMG:rare_char.png\u0001\n后续文字继续。';
      final pages = Paginator.paginate(
        text: chapter,
        style: const TextStyle(fontSize: 18, height: 1.6),
        size: const Size(360, 680),
        imageSizeResolver: (_) => const Size(180, 180),
      );
      expect(pages, isNotEmpty);
      final imgBlocks = pages
          .expand((p) => p.blocks)
          .whereType<PageImageBlock>()
          .toList();
      expect(imgBlocks, hasLength(1));
      expect(imgBlocks.first.width, lessThanOrEqualTo(50));
      expect(imgBlocks.first.height, lessThanOrEqualTo(50));
    });

    test('ChineseConverter 支持 off / t2s / s2t 与标点保留', () {
      const trad = '「國破山河在，城春草木深。」這是一段繁體小說。';
      const simp = '「国破山河在，城春草木深。」这是一段繁体小说。';
      expect(ChineseConverter.convert(trad, 'off'), trad);
      expect(ChineseConverter.convert(trad, 't2s'), simp);
      expect(ChineseConverter.convert(simp, 's2t'), trad);
    });
  });

  group('纯白极简主题、WebDAV 自签名与书源登录地址解析', () {
    test('VisualStylePreset.pureMinimal 应用墨韵强调色并关闭粉色与动效装饰', () {
      expect(
        visualStylePresetFrom('pureMinimal'),
        VisualStylePreset.pureMinimal,
      );

      final prefs = AppPrefs();
      expect(prefs.gyroHaloEnabled, isTrue);
      prefs.applyVisualStylePreset(VisualStylePreset.pureMinimal);
      expect(prefs.visualStyle, VisualStylePreset.pureMinimal);
      expect(prefs.accent, SakuraAccents.ink);
      expect(prefs.ambientCoverAura, isFalse);
      expect(prefs.floatingGlassDock, isFalse);
      expect(prefs.shelfSakuraPetals, isFalse);
      expect(prefs.silkBookmarkAndStamp, isFalse);
      expect(prefs.gyroHaloEnabled, isFalse);

      prefs.applyVisualStylePreset(VisualStylePreset.sakuraAtelier);
      expect(prefs.gyroHaloEnabled, isTrue);

      final light = SakuraTheme.build(
        prefs.accent,
        Brightness.light,
        visualStyle: VisualStylePreset.pureMinimal,
      );
      expect(light.extension<SakuraColors>()?.canvas, const Color(0xFFFFFFFF));

      final dark = SakuraTheme.build(
        prefs.accent,
        Brightness.dark,
        visualStyle: VisualStylePreset.pureMinimal,
      );
      expect(dark.extension<SakuraColors>()?.canvas, const Color(0xFF121212));
    });

    test('WebdavClient 支持 allowInsecureCert 参数并正常释放', () {
      final client = WebdavClient(
        baseUrl: 'https://nas.local:5006/dav',
        user: 'admin',
        pass: 'secret',
        allowInsecureCert: true,
      );
      expect(client.allowInsecureCert, isTrue);
      client.close();
    });

    test('resolveSourceLoginUrl 正确处理绝对、相对、JS 与空登录地址', () {
      BookSource makeSource(String? loginUrl) => BookSource(
        bookSourceUrl: 'https://book.example.com',
        bookSourceName: '测试书源',
        loginUrl: loginUrl,
      );

      expect(
        resolveSourceLoginUrl(makeSource('https://auth.example.com/login')),
        'https://auth.example.com/login',
      );
      expect(
        resolveSourceLoginUrl(makeSource('/user/login.php')),
        'https://book.example.com/user/login.php',
      );
      expect(
        resolveSourceLoginUrl(makeSource('@js:java.login()')),
        'https://book.example.com',
      );
      expect(
        resolveSourceLoginUrl(
          makeSource('''// 登录及登录检查
function login_(e) {
  java.startBrowserAwait("https://fanqienovel.com/", "登录")
}'''),
        ),
        'https://fanqienovel.com/',
      );
      expect(
        resolveSourceLoginUrl(
          makeSource('''function login() {}
function zc() { java.toast("need cookie"); }'''),
        ),
        'https://book.example.com',
      );
      expect(
        resolveSourceLoginUrl(makeSource(null)),
        'https://book.example.com',
      );
    });

    test('buildEpubLocalUri 保留章节锚点不将 # 编码为 %23，并支持 W3C 脚注提取', () {
      final enUri = buildEpubLocalUri(
        port: 33923,
        token: 'tok123',
        href: 'EPUB/wasteland-content.xhtml#ch2',
      );
      expect(enUri.path, '/tok123/EPUB/wasteland-content.xhtml');
      expect(enUri.toString(), isNot(contains('%23')));
      expect(enUri.fragment, 'ch2');

      final cnUri = buildEpubLocalUri(
        port: 33923,
        token: 'tok123',
        href: 'EPUB/text/ch001.xhtml#提示词链模式概述',
      );
      expect(cnUri.path, '/tok123/EPUB/text/ch001.xhtml');
      expect(cnUri.toString(), isNot(contains('%23')));
      expect(Uri.decodeComponent(cnUri.fragment), '提示词链模式概述');

      const sampleHtml = '''
<html><body>
  <div epub:type="rearnote" id="note-1">
    <p><a href="#ln20">Line 20.</a> Cf. Ezekiel 2:1.</p>
  </div>
</body></html>''';
      expect(epubNote(sampleHtml, 'note-1'), 'Line 20. Cf. Ezekiel 2:1.');
    });
  });
}
