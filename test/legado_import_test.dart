// 「从『阅读』备份导入书架」纯逻辑测试：备份解析容错 + 候选匹配打分。
//
// 不联网：这里只测 parseBackup / matchScore / readBackupFile（本地临时文件），
// 搜索书源和抓目录走网络，放到手测里验证。
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sakura_read/src/data/book_store.dart';
import 'package:sakura_read/src/data/legado_import.dart';
import 'package:sakura_read/src/data/models.dart';
import 'package:sakura_read/src/data/prefs.dart';
import 'package:sakura_read/src/platform/native_bridge.dart';
import 'package:sakura_read/src/source/models.dart';
import 'package:sakura_read/src/source/source_store.dart';
import 'package:sakura_read/src/ui/book_detail_page.dart';
import 'package:sakura_read/src/ui/reader/reader_page.dart';

LegadoBook _target({String name = '诡秘之主', String author = '爱潜水的乌贼'}) =>
    LegadoBook(name: name, author: author);

void main() {
  group('parseBackup 解析容错', () {
    test('正常备份：字段都取到，顺序不变', () {
      final text = jsonEncode({
        'books': [
          {
            'name': '诡秘之主',
            'author': '爱潜水的乌贼',
            'bookUrl': 'https://a.com/book/1',
            'origin': 'https://a.com',
            'originName': '源A',
            'durChapterIndex': 12,
            'durChapterTitle': '第13章',
            'intro': '很长很长的简介',
            'coverUrl': 'https://a.com/1.jpg',
          },
          {'name': '   ', 'author': '空白书名'}, // 名字空白：跳过
          {'author': '没有书名'}, // 没名字：跳过
          {'name': '第二本'},
        ],
      });

      final books = LegadoImporter.parseBackup(text);
      expect(books, hasLength(2));

      final first = books.first;
      expect(first.name, '诡秘之主');
      expect(first.author, '爱潜水的乌贼');
      expect(first.bookUrl, 'https://a.com/book/1');
      expect(first.origin, 'https://a.com');
      expect(first.originName, '源A');
      expect(first.durChapterIndex, 12);
      expect(first.durChapterTitle, '第13章');
      expect(first.intro, '很长很长的简介');
      expect(first.coverUrl, 'https://a.com/1.jpg');
      expect(books.last.name, '第二本');
    });

    test('带 UTF-8 BOM 也能解析', () {
      final text =
          '\uFEFF${jsonEncode({
            'books': [
              {'name': '带 BOM 的书'},
            ],
          })}';
      final books = LegadoImporter.parseBackup(text);
      expect(books.single.name, '带 BOM 的书');
    });

    test('字段缺失 / 类型不对时给安全默认值', () {
      final text = jsonEncode({
        'books': [
          {'name': '缺字段的书'},
          {'name': 123, 'author': 45, 'durChapterIndex': '7', 'intro': null},
          {'name': '小数进度', 'durChapterIndex': 3.9},
        ],
      });

      final books = LegadoImporter.parseBackup(text);
      expect(books, hasLength(3));

      final missing = books[0];
      expect(missing.author, '');
      expect(missing.durChapterIndex, 0);
      expect(missing.intro, '');

      final wrongType = books[1];
      expect(wrongType.name, '123');
      expect(wrongType.author, '45');
      expect(wrongType.durChapterIndex, 7);
      expect(wrongType.intro, '');

      expect(books[2].durChapterIndex, 3);
    });

    test('books 为空 / 顶层不是对象 / 不是 json：都返回空列表', () {
      expect(LegadoImporter.parseBackup('{"books": []}'), isEmpty);
      expect(LegadoImporter.parseBackup('{"bookProgress": []}'), isEmpty);
      expect(LegadoImporter.parseBackup('[]'), isEmpty);
      expect(LegadoImporter.parseBackup('"hello"'), isEmpty);
      expect(LegadoImporter.parseBackup('not json at all'), isEmpty);
      expect(LegadoImporter.parseBackup(''), isEmpty);
      expect(LegadoImporter.parseBackup('  \n\t '), isEmpty);
      expect(LegadoImporter.parseBackup('\uFEFF'), isEmpty);
    });

    test('books 里混入非对象项时跳过，不影响别的书', () {
      final text = jsonEncode({
        'books': [
          1,
          'x',
          null,
          {'name': '能活下来'},
        ],
      });
      final books = LegadoImporter.parseBackup(text);
      expect(books.single.name, '能活下来');
    });
  });

  group('matchScore 候选匹配', () {
    test('书名归一化后完全一致最高，精确 > 包含', () {
      final target = _target();
      final exact = LegadoImporter.matchScore(target, name: '诡秘之主', author: '');
      final partial = LegadoImporter.matchScore(
        target,
        name: '诡秘之主（完本）',
        author: '',
      );
      expect(exact, 100);
      expect(partial, 60);
      expect(exact, greaterThan(partial));
      // 空格 / 大小写不影响判断。
      expect(
        LegadoImporter.matchScore(
          _target(name: 'The Great', author: ''),
          name: 'the great',
          author: '',
        ),
        100,
      );
      expect(LegadoImporter.matchScore(target, name: '诡秘 之主', author: ''), 100);
    });

    test('作者一致再 +30，够得着合格线', () {
      final target = _target();
      expect(
        LegadoImporter.matchScore(target, name: '诡秘之主', author: '爱潜水的乌贼'),
        130,
      );
      expect(
        LegadoImporter.matchScore(target, name: '诡秘之主：番外', author: '爱潜水的乌贼'),
        90,
      );
      // 书名对上、作者对不上：不加分。
      expect(
        LegadoImporter.matchScore(target, name: '诡秘之主', author: '别人'),
        100,
      );
    });

    test('不相关的书分数很低，过不了 60 的合格线', () {
      final target = _target();
      expect(
        LegadoImporter.matchScore(target, name: '斗破苍穹', author: '天蚕土豆'),
        0,
      );
      // 只有作者撞上、书名无关：加成也到不了合格线。
      expect(
        LegadoImporter.matchScore(target, name: '别的书', author: '爱潜水的乌贼'),
        lessThan(LegadoImporter.matchThreshold),
      );
      // 空书名 / 空作者不参与比较（两个都没作者不算「相等」）。
      expect(LegadoImporter.matchScore(target, name: '', author: ''), 0);
      expect(
        LegadoImporter.matchScore(
          _target(author: ''),
          name: '诡秘之主',
          author: '爱潜水的乌贼',
        ),
        100,
      );
    });

    test('合格线是 60', () {
      expect(LegadoImporter.matchThreshold, 60);
      expect(LegadoImporter.maxBackupBytes, 20 * 1024 * 1024);
    });
  });

  group('readBackupFile 文件容错', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('legado_import_test_');
    });

    tearDown(() async {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    test('文件不存在：返回中文提示而不是抛异常', () async {
      final read = await LegadoImporter.readBackupFile(
        '${tempDir.path}/nope.json',
      );
      expect(read.ok, isFalse);
      expect(read.books, isEmpty);
      expect(read.error, contains('没找到'));
    });

    test('空路径 / 非 UTF-8 / 不是备份 json：都给出可读原因', () async {
      expect((await LegadoImporter.readBackupFile('   ')).ok, isFalse);

      final binary = File('${tempDir.path}/binary.json');
      await binary.writeAsBytes([0xFF, 0xFE, 0x00, 0x01]);
      final binaryRead = await LegadoImporter.readBackupFile(binary.path);
      expect(binaryRead.ok, isFalse);
      expect(binaryRead.error, contains('UTF-8'));

      final notBackup = File('${tempDir.path}/other.json');
      await notBackup.writeAsString('{"hello": "world"}');
      final wrongRead = await LegadoImporter.readBackupFile(notBackup.path);
      expect(wrongRead.ok, isFalse);
      expect(wrongRead.error, contains('备份'));
    });

    test('正常备份（带 BOM + 多余引号）：能读出书目', () async {
      final file = File('${tempDir.path}/legado_backup.json');
      await file.writeAsString(
        '\uFEFF${jsonEncode({
          'books': [
            {'name': '诡秘之主', 'author': '爱潜水的乌贼', 'durChapterIndex': 3},
          ],
        })}',
      );

      // 用户从文件管理器复制路径时常带引号，这里模拟一下。
      final read = await LegadoImporter.readBackupFile('"${file.path}"');
      expect(read.ok, isTrue, reason: read.error ?? '');
      expect(read.books.single.name, '诡秘之主');
      expect(read.books.single.durChapterIndex, 3);
    });
  });

  group('秒速空壳书导入与进度保留换源', () {
    late Directory tempDir;
    late AppDirs dirs;
    late BookStore shelf;
    late SourceStore sources;
    late AppPrefs prefs;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('legado_shell_test_');
      dirs = AppDirs(files: tempDir.path, cache: tempDir.path);
      shelf = BookStore(dirsOverride: dirs);
      await shelf.load();
      sources = SourceStore(dirsOverride: dirs);
      await sources.load();
      SourceStore.shared = sources;
      prefs = AppPrefs(dirsOverride: dirs);
      await prefs.load();
    });

    tearDown(() async {
      SourceStore.shared = null;
      shelf.dispose();
      sources.dispose();
      try {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      } catch (_) {}
    });

    test('导入 60 本书零联网秒速完成，保留元数据与进度并自动去重', () async {
      final books = [
        for (var i = 0; i < 60; i++)
          LegadoBook(
            name: '测试小说$i',
            author: '作者$i',
            bookUrl: i.isEven ? 'https://old.example/book/$i' : '',
            origin: 'https://old.example',
            originName: '老书源$i',
            durChapterIndex: i + 2,
            durChapterTitle: '第${i + 3}章 关键转折',
            durChapterPos: 120 + i,
            durChapterTime: 1700000000000 + i,
            intro: '简介$i',
            bookType: i == 5 ? 2 : 0,
          ),
      ];

      final sw = Stopwatch()..start();
      final result = await const LegadoImporter().importBooks(
        books: books,
        shelf: shelf,
        sources: sources,
      );
      sw.stop();

      expect(sw.elapsedMilliseconds, lessThan(1000));
      expect(result.imported, 60);
      expect(result.skipped, 0);
      expect(result.failed, 0);
      expect(shelf.books, hasLength(60));

      final first = shelf.books.first;
      expect(first.isOnlineShell, isTrue);
      expect(first.formatLabel, '待换源');
      expect(first.sourceUrl, isNull);
      expect(first.originName, '老书源0');
      expect(first.chapterIndex, 2);
      expect(first.latestChapterTitle, '第3章 关键转折');
      expect(first.intro, '简介0');

      final noUrl = shelf.books[1];
      expect(noUrl.path, startsWith('shell://'));
      expect(noUrl.isOnlineShell, isTrue);

      final manga = shelf.books[5];
      expect(manga.bookType, 2);
      expect(manga.mangaMode, isTrue);
      expect(manga.formatLabel, '待换源');

      // 重复导入应全部跳过
      final again = await const LegadoImporter().importBooks(
        books: books,
        shelf: shelf,
        sources: sources,
      );
      expect(again.imported, 0);
      expect(again.skipped, 60);
      expect(shelf.books, hasLength(60));
    });

    test('switchOnlineSource 绑定空壳书时按章节标题匹配进度，无匹配时夹取索引', () async {
      final shellByTitle = Book(
        id: 'shell_1',
        title: '诡秘之主',
        author: '爱潜水的乌贼',
        format: BookFormat.online,
        path: 'shell://诡秘之主/爱潜水的乌贼',
        sourceUrl: null,
        chapterIndex: 1,
        latestChapterTitle: '第三章 梅丽莎',
      );
      final shellClamp = Book(
        id: 'shell_2',
        title: '剑来',
        format: BookFormat.online,
        path: 'https://old.example/jianlai',
        sourceUrl: null,
        chapterIndex: 99,
        latestChapterTitle: '不存在的章节名',
      );
      shelf.addOnline(shellByTitle);
      shelf.addOnline(shellClamp);
      expect(shellByTitle.isOnlineShell, isTrue);
      expect(shellByTitle.formatLabel, '待换源');

      await shelf.switchOnlineSource(
        'shell_1',
        path: 'https://new.example/book/1',
        sourceUrl: 'https://new.example',
        originName: '新书源A',
        chapters: [
          ChapterRef(title: '序章', href: 'https://new.example/c/0'),
          ChapterRef(title: '第一章 绯红', href: 'https://new.example/c/1'),
          ChapterRef(title: '第二章 情况', href: 'https://new.example/c/2'),
          ChapterRef(title: '第三章：梅丽莎', href: 'https://new.example/c/3'),
        ],
      );
      expect(shellByTitle.isOnlineShell, isFalse);
      expect(shellByTitle.formatLabel, '在线');
      expect(shellByTitle.storedChapterCount, 4);
      expect(shellByTitle.originName, '新书源A');
      expect(shellByTitle.chapterIndex, 3);
      expect(shellByTitle.charOffset, 0);

      await shelf.switchOnlineSource(
        'shell_2',
        path: 'https://new.example/book/2',
        sourceUrl: 'https://new.example',
        originName: '新书源B',
        chapters: [
          ChapterRef(title: '第1章', href: 'https://new.example/j/1'),
          ChapterRef(title: '第2章', href: 'https://new.example/j/2'),
        ],
      );
      expect(shellClamp.isOnlineShell, isFalse);
      expect(shellClamp.chapterIndex, 1);
      expect(shellClamp.storedChapterCount, 2);
    });

    testWidgets('打开空壳书的 BookDetailPage 自动弹出换源搜索面板', (tester) async {
      sources.addAll([
        BookSource(
          bookSourceUrl: 'https://src.example',
          bookSourceName: '测试书源',
          enabled: true,
        ),
      ]);
      final shell = Book(
        id: 'shell_detail',
        title: '自动换源测试书',
        author: '作者甲',
        format: BookFormat.online,
        path: 'shell://auto_detail',
        chapterIndex: 5,
        latestChapterTitle: '第六章 初入宗门',
      );
      shelf.addOnline(shell);

      await tester.pumpWidget(
        MaterialApp(
          home: BookDetailPage(store: shelf, prefs: prefs, bookId: shell.id),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.text('换源 · 自动换源测试书'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 200));
    });

    testWidgets('打开空壳书的 ReaderPage 自动弹出换源搜索面板', (tester) async {
      sources.addAll([
        BookSource(
          bookSourceUrl: 'https://src.example',
          bookSourceName: '测试书源',
          enabled: true,
        ),
      ]);
      final shell = Book(
        id: 'shell_reader',
        title: '阅读器自动换源',
        author: '作者乙',
        format: BookFormat.online,
        path: 'shell://auto_reader',
        chapterIndex: 4,
        latestChapterTitle: '第五章 风起',
      );
      shelf.addOnline(shell);

      await tester.pumpWidget(
        MaterialApp(
          home: ReaderPage(
            store: shelf,
            prefs: prefs,
            bookId: shell.id,
            chapterIndex: shell.chapterIndex,
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.text('换源 · 阅读器自动换源'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 200));
    });
  });
}
