import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sakura_read/src/core/database/sakura_database.dart';
import 'package:sakura_read/src/data/backup_service.dart';
import 'package:sakura_read/src/data/book_store.dart';
import 'package:sakura_read/src/data/models.dart';
import 'package:sakura_read/src/data/prefs.dart';
import 'package:sakura_read/src/platform/native_bridge.dart';
import 'package:sakura_read/src/source/source_store.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  sqfliteFfiInit();

  late Directory tmpDir;
  late Directory downloadDir;
  late AppPrefs prefs;
  late SakuraDatabase db;
  late BookStore bookStore;
  late SourceStore sourceStore;

  setUp(() async {
    tmpDir = Directory.systemTemp.createTempSync('sakura_legado_bak_');
    downloadDir = Directory('${tmpDir.path}/Download')..createSync();
    final dirs = AppDirs(files: tmpDir.path, cache: tmpDir.path);
    prefs = AppPrefs(dirsOverride: dirs);
    await prefs.load();
    db = await SakuraDatabase.open(
      dbPath: ':memory:',
      factory: databaseFactoryFfi,
    );
    SakuraDatabase.shared = db;
    bookStore = BookStore(dirsOverride: dirs, database: db);
    await bookStore.load();
    sourceStore = SourceStore(dirsOverride: dirs);
    await sourceStore.load();
  });

  tearDown(() async {
    await db.close();
    SakuraDatabase.shared = null;
    if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
  });

  test(
    'BackupService 导出同时包含 SakuraRead 与 Legado 3.0 标准 JSON 并可无损往返恢复',
    () async {
      final book = Book(
        id: 'b_legado_1',
        title: '诡秘之主',
        author: '爱潜水的乌贼',
        format: BookFormat.online,
        path: 'https://example.com/book/1',
        sourceUrl: 'https://example.com',
        originName: '示例书源',
        tocUrl: 'https://example.com/book/1/toc',
        chapterIndex: 5,
        charOffset: 120,
        chapters: [
          ChapterRef(title: '第一章 绯红', href: 'https://example.com/c/1'),
          ChapterRef(title: '第二章 情况', href: 'https://example.com/c/2'),
        ],
      );
      await bookStore.saveBook(book);

      // 写入 book_sources.json（SourceStore 包装格式 {"version":1,"sources":[...]}）
      await File('${tmpDir.path}/book_sources.json').writeAsString(
        jsonEncode({
          'version': 1,
          'sources': [
            {
              'bookSourceUrl': 'https://example.com',
              'bookSourceName': '示例书源',
              'searchUrl': 'https://example.com/s?q={{key}}',
            },
          ],
        }),
      );

      final svc = BackupService(
        prefs: prefs,
        downloadDirOverride: downloadDir.path,
        filesDirOverride: tmpDir.path,
        dbOverride: db,
        bookStoreOverride: bookStore,
        sourceStoreOverride: sourceStore,
        now: () => DateTime(2026, 12, 21, 17, 30),
      );
      final zip = await svc.createBackup();
      expect(await zip.exists(), isTrue);

      final archive = ZipDecoder().decodeBytes(await zip.readAsBytes());
      final names = archive.files.map((f) => f.name).toSet();
      expect(names, contains('bookshelf.json'));
      expect(names, contains('bookSource.json'));
      expect(names, contains('sakura_books_meta.json'));
      expect(names, contains('replaceRule.json'));

      // bookSource.json 必须是 Legado 标准数组格式
      final srcEntry = archive.files.firstWhere(
        (f) => f.name == 'bookSource.json',
      );
      final srcDecoded = jsonDecode(utf8.decode(srcEntry.content as List<int>));
      expect(srcDecoded, isA<List>());

      // 恢复到新的空 DB 与仓库
      final db2 = await SakuraDatabase.open(
        dbPath: ':memory:',
        factory: databaseFactoryFfi,
      );
      try {
        final tmp2 = Directory.systemTemp.createTempSync('sakura_restore_');
        try {
          final store2 = SourceStore(
            dirsOverride: AppDirs(files: tmp2.path, cache: tmp2.path),
          );
          final svc2 = BackupService(
            prefs: prefs,
            downloadDirOverride: downloadDir.path,
            filesDirOverride: tmp2.path,
            dbOverride: db2,
            sourceStoreOverride: store2,
          );
          final res = await svc2.restore(zip);
          expect(res.hasRestored, isTrue);
          expect(res.failed, isEmpty);
          expect(res.importedSources, 1);
          expect(res.importedBooks, 1);
          expect(store2.sources.single.bookSourceUrl, 'https://example.com');
          final restoredBooks = await db2.loadAllBooks();
          expect(restoredBooks.single.title, '诡秘之主');
          expect(restoredBooks.single.chapterIndex, 5);
          expect(restoredBooks.single.originName, '示例书源');
        } finally {
          tmp2.deleteSync(recursive: true);
        }
      } finally {
        await db2.close();
      }
    },
  );

  test(
    '直接导入标准 Legado 3.0 backupYYYY-MM-DD.zip（含子目录）与单独 bookSource.json',
    () async {
      final archive = Archive();
      archive.addFile(
        ArchiveFile.bytes(
          'backup/bookshelf.json',
          utf8.encode(
            jsonEncode([
              {
                'name': '雪国',
                'author': '川端康成',
                'bookUrl': 'https://legado.test/book/snow',
                'origin': 'https://legado.test',
                'originName': '测试源',
                'durChapterIndex': 3,
                'durChapterPos': 45,
                'totalChapterNum': 12,
              },
            ]),
          ),
        ),
      );
      archive.addFile(
        ArchiveFile.bytes(
          'backup/bookSource.json',
          utf8.encode(
            jsonEncode([
              {
                'bookSourceUrl': 'https://legado.test',
                'bookSourceName': '测试源',
                'searchUrl': 'https://legado.test/s?k={{key}}',
              },
            ]),
          ),
        ),
      );
      archive.addFile(
        ArchiveFile.bytes(
          'backup/replaceRule.json',
          utf8.encode(
            jsonEncode([
              {
                'id': 1001,
                'name': '去广告',
                'pattern': '点击下一页',
                'replacement': '',
                'isRegex': false,
                'scopeTitle': false,
                'scopeContent': true,
                'group': '广告',
                'isEnabled': true,
              },
            ]),
          ),
        ),
      );
      archive.addFile(
        ArchiveFile.bytes(
          'backup/txtTocRule.json',
          utf8.encode(
            jsonEncode([
              {
                'id': 99,
                'name': '测试目录规则',
                'rule': r'^第\d+节',
                'serialNumber': 20,
                'enable': true,
              },
            ]),
          ),
        ),
      );
      archive.addFile(
        ArchiveFile.bytes(
          'backup/rssSources.json',
          utf8.encode(
            jsonEncode([
              {
                'sourceUrl': 'https://rss.test/feed.xml',
                'sourceName': '测试 RSS',
              },
            ]),
          ),
        ),
      );
      final legadoZip = File('${downloadDir.path}/backup2026-12-21.zip');
      await legadoZip.writeAsBytes(ZipEncoder().encodeBytes(archive));

      expect(isRecognizedBackupFileName('backup2026-12-21.zip'), isTrue);
      expect(
        isRecognizedBackupFileName('sakura-backup-20261221-1730.zip'),
        isTrue,
      );

      final svc = BackupService(
        prefs: prefs,
        downloadDirOverride: downloadDir.path,
        filesDirOverride: tmpDir.path,
        dbOverride: db,
        sourceStoreOverride: sourceStore,
      );
      final res = await svc.restore(legadoZip);
      expect(res.isLegadoFormat, isTrue);
      expect(res.importedSources, 1);
      expect(res.importedBooks, 1);
      expect(res.importedRules, greaterThanOrEqualTo(3));
      expect(res.failed, isEmpty);

      final books = await db.loadAllBooks();
      expect(books.single.title, '雪国');
      expect(books.single.sourceUrl, 'https://legado.test');
      expect(books.single.chapterIndex, 3);
      expect(books.single.charOffset, 45);
    },
  );
}
