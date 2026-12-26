import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:fast_gbk/fast_gbk.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:sakura_read/src/data/file_scan.dart';
import 'package:sakura_read/src/source/models.dart';
import 'package:sakura_read/src/source/source_store.dart';
import 'package:sakura_read/src/ui/source/source_login_page.dart';

void main() {
  group('v2.5.7 full Legado 3.0 book source compatibility', () {
    test('kSourceFileExtensions includes json, txt, and zip', () {
      expect(kSourceFileExtensions, containsAll(['json', 'txt', 'zip']));
    });

    test('decodeSourceBytes decodes GBK-encoded book source JSON', () async {
      const jsonStr =
          '[{"bookSourceUrl":"https://gbk.test","bookSourceName":"笔趣阁中文源"}]';
      final gbkBytes = Uint8List.fromList(gbk.encode(jsonStr));
      final decoded = decodeSourceBytes(gbkBytes);
      final preview = await SourceStore.parseTextAsync(decoded);
      expect(preview.ok, isTrue);
      expect(preview.items.single.bookSourceName, '笔趣阁中文源');
      expect(preview.items.single.bookSourceUrl, 'https://gbk.test');
    });

    test(
      'decodeSourceBytes extracts valid sources from ZIP and skips __MACOSX',
      () async {
        final s1 = utf8.encode(
          '[{"bookSourceUrl":"https://z1.test","bookSourceName":"压缩源一"}]',
        );
        final s2 = gbk.encode(
          '[{"bookSourceUrl":"https://z2.test","bookSourceName":"压缩源二"}]',
        );
        final junk = utf8.encode('[{"bookSourceUrl":"https://mac.test"}]');
        final archive = Archive()
          ..addFile(ArchiveFile('pack/a.json', s1.length, s1))
          ..addFile(ArchiveFile('pack/b.txt', s2.length, s2))
          ..addFile(ArchiveFile('__MACOSX/._a.json', junk.length, junk));
        final zipBytes = Uint8List.fromList(ZipEncoder().encode(archive));
        final decoded = decodeSourceBytes(zipBytes);
        final preview = await SourceStore.parseTextAsync(decoded);
        expect(preview.ok, isTrue);
        expect(
          preview.items.map((e) => e.bookSourceUrl).toList(),
          containsAll(['https://z1.test', 'https://z2.test']),
        );
        expect(
          preview.items.any((e) => e.bookSourceUrl == 'https://mac.test'),
          isFalse,
        );
      },
    );

    test(
      'SourceStore parses lenient JSON with comments and trailing commas',
      () async {
        const lenient = '''
      // 社区整理书源
      [
        {
          /* 块注释 */
          "bookSourceUrl": "https://comment.test//path",
          "bookSourceName": "注释源",
        },
      ]
      ''';
        final preview = await SourceStore.parseTextAsync(lenient);
        expect(preview.ok, isTrue);
        expect(
          preview.items.single.bookSourceUrl,
          'https://comment.test//path',
        );
        expect(preview.items.single.bookSourceName, '注释源');

        final store = SourceStore();
        final report = store.importFromText(lenient);
        expect(report.added, 1);
        expect(report.invalid, 0);
        store.dispose();
      },
    );

    test(
      'looksLikeBookSourceText distinguishes source JSON from novel txt',
      () {
        expect(
          SourceStore.looksLikeBookSourceText(
            '\uFEFF  [{"bookSourceUrl":"https://a.test","bookSourceName":"A"}]',
          ),
          isTrue,
        );
        expect(
          SourceStore.looksLikeBookSourceText('第一章 初入江湖\n\n夜色如墨，风雪交加。'),
          isFalse,
        );
      },
    );

    test('parseLoginUiItems parses text, password, and button entries', () {
      const raw = '''
      [
        {"name": "账号", "type": "text"},
        {"name": "密码", "type": "password"},
        {"name": "登录", "type": "button", "action": "login()"}
      ]
      ''';
      final items = parseLoginUiItems(raw);
      expect(items, hasLength(3));
      expect(items[0].name, '账号');
      expect(items[0].type, 'text');
      expect(items[1].type, 'password');
      expect(items[2].type, 'button');
      expect(items[2].action, 'login()');
    });

    test('BookSource keeps loginUi and loginCheckJs intact', () {
      final src = BookSource.fromJson({
        'bookSourceUrl': 'https://auth.test',
        'bookSourceName': '登录源',
        'loginUrl': '@js:function login(){}',
        'loginUi': '[{"name":"Token","type":"text"}]',
        'loginCheckJs': 'result',
      });
      expect(src.loginUi, isNotEmpty);
      expect(src.loginCheckJs, 'result');
      final json = src.toJson();
      expect(json['loginUi'], '[{"name":"Token","type":"text"}]');
      expect(json['loginCheckJs'], 'result');
    });
  });
}
