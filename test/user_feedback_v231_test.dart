import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fast_gbk/fast_gbk.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sakura_read/src/core/database/sakura_database.dart';
import 'package:sakura_read/src/data/book_store.dart';
import 'package:sakura_read/src/data/ebook_parser.dart';
import 'package:sakura_read/src/data/models.dart';
import 'package:sakura_read/src/data/txt_parser.dart';
import 'package:sakura_read/src/source/source_store.dart';
import 'package:sakura_read/src/ui/source/source_health_page.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Uint8List _buildSyntheticMobi(String htmlBody, {String title = '合成测试书'}) {
  final htmlBytes = utf8.encode(htmlBody);
  final titleBytes = utf8.encode(title);
  final rec0 = BytesBuilder();
  final docHeader = ByteData(16)
    ..setUint16(0, 1, Endian.big) // uncompressed
    ..setUint32(4, htmlBytes.length, Endian.big)
    ..setUint16(8, 1, Endian.big) // 1 text record
    ..setUint16(10, 4096, Endian.big)
    ..setUint16(12, 0, Endian.big); // unencrypted
  rec0.add(docHeader.buffer.asUint8List());
  // MOBI header (92+ bytes minimal)
  final mobi = ByteData(92);
  rec0.add(utf8.encode('MOBI'));
  mobi.setUint32(4, 92, Endian.big); // header len (at offset 20 in rec0)
  mobi.setUint32(12, 65001, Endian.big); // UTF-8 encoding (offset 28)
  const fullNameOff = 16 + 92;
  mobi.setUint32(68, fullNameOff, Endian.big); // offset 84
  mobi.setUint32(72, titleBytes.length, Endian.big); // offset 88
  rec0.add(mobi.buffer.asUint8List().sublist(4));
  rec0.add(titleBytes);
  final rec0Bytes = rec0.toBytes();

  const numRecords = 2;
  final headerSize = 78 + numRecords * 8;
  final rec0Offset = headerSize;
  final rec1Offset = rec0Offset + rec0Bytes.length;

  final out = BytesBuilder();
  final pdbHeader = Uint8List(78);
  ByteData.view(pdbHeader.buffer).setUint16(76, numRecords, Endian.big);
  out.add(pdbHeader);

  final recTable = ByteData(numRecords * 8);
  recTable.setUint32(0, rec0Offset, Endian.big);
  recTable.setUint32(8, rec1Offset, Endian.big);
  out.add(recTable.buffer.asUint8List());
  out.add(rec0Bytes);
  out.add(htmlBytes);
  return out.toBytes();
}

void main() {
  sqfliteFfiInit();

  test('TxtParser.decodeBytes 对含个别坏字节的 GBK 仍选择 GBK 而非全篇乱码', () {
    final gbkClean = gbk.encode('第一章 樱花飘落\n这是一本正常的中文小说正文内容，包含大量汉字。');
    // 插入 1 个无效字节，过去 contains('\uFFFD') 会导致整本跌回 utf-8 乱码
    final bytes = Uint8List.fromList([...gbkClean, 0xFF]);
    final decoded = TxtParser.decodeBytes(bytes);
    expect(decoded.encoding, 'gbk');
    expect(decoded.text, contains('第一章 樱花飘落'));
    expect(decoded.text, contains('正常的中文小说正文内容'));
  });

  test('TxtParser.splitChapters 能兜底切分全部带段首缩进的章节标题', () {
    final text = [
      '　　第一章 初遇',
      '　　微风吹过樱花树下。',
      '　　第二章 相知',
      '　　他们一起读完了同一本书。',
      '　　第三章 告别',
      '　　故事翻开了新的一页。',
    ].join('\n');
    final parsed = TxtParser.parseText(text);
    expect(parsed.chapters.map((c) => c.title).toList(), [
      '第一章 初遇',
      '第二章 相知',
      '第三章 告别',
    ]);
  });

  test('EbookParser 支持解析 .md / .html / .fb2 / .mobi', () {
    final md = EbookParser.parseBytes(
      Uint8List.fromList(
        utf8.encode('# 测试书\n\n## 第一章 开篇\n正文一\n\n## 第二章 转折\n正文二'),
      ),
      extension: 'md',
    );
    expect(md.title, '测试书');
    expect(md.chapters.length, 2);

    final html = EbookParser.parseBytes(
      Uint8List.fromList(
        utf8.encode(
          '<html><head><title>HTML书</title></head><body>'
          '<h1>第1章 起步</h1><p>第一段内容。</p>'
          '<h1>第2章 前行</h1><p>第二段内容。</p></body></html>',
        ),
      ),
      extension: 'html',
    );
    expect(html.title, 'HTML书');
    expect(html.chapters.length, 2);

    final fb2 = EbookParser.parseBytes(
      Uint8List.fromList(
        utf8.encode(
          '<?xml version="1.0" encoding="utf-8"?>'
          '<FictionBook>'
          '<description><title-info><book-title>FB2测试</book-title>'
          '<author><first-name>雪</first-name></author></title-info></description>'
          '<body>'
          '<section><title><p>序章</p></title><p>序言正文。</p></section>'
          '<section><title><p>第一章</p></title><p>正文内容。</p></section>'
          '</body></FictionBook>',
        ),
      ),
      extension: 'fb2',
    );
    expect(fb2.title, 'FB2测试');
    expect(fb2.author, '雪');
    expect(fb2.chapters.length, 2);

    final mobiBytes = _buildSyntheticMobi(
      '<html><body><p>第一章 启程</p><p>你好世界</p><p>第二章 到达</p><p>终点到了</p></body></html>',
    );
    final mobi = EbookParser.parseBytes(mobiBytes, extension: 'mobi');
    expect(mobi.title, '合成测试书');
    expect(mobi.chapters.length, 2);
  });

  test('BookStore.updateCover 将在线/自定义封面直接写入 SQLite，重开仍保留', () async {
    final tmpDir = Directory.systemTemp.createTempSync('sakura_cover_test_');
    final dbPath = p.join(tmpDir.path, 'cover.db');
    try {
      final db1 = await SakuraDatabase.open(
        dbPath: dbPath,
        factory: databaseFactoryFfi,
      );
      final store1 = BookStore(database: db1);
      final book = Book(
        id: 'online-1',
        title: '剑来',
        format: BookFormat.online,
        path: 'https://example.com/book/1',
        sourceUrl: 'https://example.com',
        generatedCover: true,
        chapters: [ChapterRef(title: '第一章', href: '/1')],
      );
      store1.addOnline(book);
      await store1.flush();

      await store1.updateCover(
        'online-1',
        coverPath: '/data/covers/online-1.jpg',
        generatedCover: false,
      );
      await db1.close();

      // 模拟杀进程重启重新打开数据库
      final db2 = await SakuraDatabase.open(
        dbPath: dbPath,
        factory: databaseFactoryFfi,
      );
      final reloaded = await db2.loadAllBooks();
      await db2.close();

      expect(reloaded, hasLength(1));
      expect(reloaded.first.coverPath, '/data/covers/online-1.jpg');
      expect(reloaded.first.generatedCover, isFalse);
    } finally {
      if (tmpDir.existsSync()) {
        tmpDir.deleteSync(recursive: true);
      }
    }
  });

  testWidgets('SourceHealthPage 展示「检测失效后自动停用」开关', (tester) async {
    final store = SourceStore();
    await tester.pumpWidget(MaterialApp(home: SourceHealthPage(store: store)));
    expect(find.text('检测失效后自动停用'), findsOneWidget);
    final sw = tester.widget<SwitchListTile>(find.byType(SwitchListTile));
    expect(sw.value, isTrue);
  });
}
