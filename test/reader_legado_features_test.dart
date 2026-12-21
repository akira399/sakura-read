import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sakura_read/src/data/ai_service.dart';
import 'package:sakura_read/src/data/backup_service.dart';
import 'package:sakura_read/src/data/prefs.dart';
import 'package:sakura_read/src/data/txt_parser.dart';
import 'package:sakura_read/src/features/book_source/replace_rule.dart';
import 'package:sakura_read/src/features/reader/dict_rule.dart';
import 'package:sakura_read/src/features/reader/txt_toc_rule.dart';
import 'package:sakura_read/src/features/settings/http_tts_rule.dart';
import 'package:sakura_read/src/platform/native_bridge.dart';
import 'package:sakura_read/src/ui/reader/manga_reader_view.dart';

void main() {
  test('AppPrefs 持久化亮度、字重、屏幕方向、9 宫格点击动作与自动翻页速度', () async {
    final tmp = Directory.systemTemp.createTempSync('sakura_prefs_legado_');
    try {
      final dirs = AppDirs(files: tmp.path, cache: tmp.path);
      final prefs = AppPrefs(dirsOverride: dirs);
      await prefs.load();
      prefs.setReaderBrightness(0.35);
      prefs.setReaderFontWeightIndex(3);
      prefs.setReaderOrientation('landscape');
      prefs.setAutoReadSpeed(9.0);
      prefs.setClickActions([
        'next',
        'next',
        'next',
        'prev',
        'menu',
        'next',
        'next',
        'next',
        'next',
      ]);
      await prefs.flush();

      final loaded = AppPrefs(dirsOverride: dirs);
      await loaded.load();
      expect(loaded.readerBrightnessFollowSystem, isFalse);
      expect(loaded.readerBrightness, closeTo(0.35, 0.001));
      expect(loaded.readerFontWeightIndex, 3);
      expect(loaded.readerOrientation, 'landscape');
      expect(loaded.autoReadSpeed, 9.0);
      expect(loaded.clickActions.first, 'next');
    } finally {
      tmp.deleteSync(recursive: true);
    }
  });

  test('TxtParser 支持自定义正则切分章节与强制指定编码', () {
    const sample = '=== 序幕 ===\n内容A\n=== 第一幕 ===\n内容B\n=== 第二幕 ===\n内容C';
    final chapters = TxtParser.splitChapters(
      sample,
      customRegex: r'^===\s*.+?\s*===$',
    );
    expect(chapters.length, 3);
    expect(chapters[1].title, '=== 第一幕 ===');

    final utf8Bytes = Uint8List.fromList(utf8.encode('樱读测试'));
    final decoded = TxtParser.decodeBytes(utf8Bytes, forceCharset: 'utf-8');
    expect(decoded.encoding, 'utf-8');
    expect(decoded.text, '樱读测试');
  });

  test('ReplaceRule 完整支持 scopeTitle / scopeContent / excludeScope 与命中追踪', () {
    final rules = [
      const ReplaceRule(
        id: '1',
        name: '正文去广告',
        pattern: '广告词',
        replacement: '',
        isRegex: false,
        scopeTitle: false,
        scopeContent: true,
        excludeScope: '排除书名',
        group: '广告',
      ),
      const ReplaceRule(
        id: '2',
        name: '标题简化',
        pattern: '【VIP】',
        replacement: '',
        isRegex: false,
        scopeTitle: true,
        scopeContent: false,
      ),
    ];

    final (cleaned, hits) = ReplaceRule.applyListWithHits(
      rules,
      '正文包含广告词和内容',
      bookTitle: '普通书',
    );
    expect(cleaned, '正文包含和内容');
    expect(hits.map((r) => r.id), ['1']);

    final (excludedText, excludedHits) = ReplaceRule.applyListWithHits(
      rules,
      '正文包含广告词',
      bookTitle: '排除书名',
    );
    expect(excludedText, '正文包含广告词');
    expect(excludedHits, isEmpty);

    final (titleClean, titleHits) = ReplaceRule.applyListWithHits(
      rules,
      '【VIP】第一章',
      bookTitle: '普通书',
      isTitle: true,
    );
    expect(titleClean, '第一章');
    expect(titleHits.map((r) => r.id), ['2']);
  });

  test('TxtTocRule / DictRule / HttpTtsRule JSON 解析与 Manga 图片提取', () {
    expect(TxtTocRule.defaults.length, greaterThanOrEqualTo(15));
    expect(DictRule.defaults.length, greaterThanOrEqualTo(4));

    final tts = HttpTtsRule.fromJson({
      'id': 1,
      'name': '在线语音',
      'url': 'https://tts.test?t={{speakText}}&s={{speakSpeed}}',
    });
    expect(tts.buildUrl('你好', speed: 1.0), contains('s=50'));

    const mangaRaw =
        '[img:https://img.test/1.jpg]\n[img:https://img.test/2.jpg]';
    expect(MangaReaderView.isMangaChapter(mangaRaw), isTrue);
    expect(MangaReaderView.extractImageUrls(mangaRaw).length, 2);
  });

  test('AppPrefs 左右边距支持独立持久化、联动同步与旧版迁移', () async {
    final tmp = Directory.systemTemp.createTempSync('sakura_prefs_margins_');
    try {
      final dirs = AppDirs(files: tmp.path, cache: tmp.path);
      final prefs = AppPrefs(dirsOverride: dirs);
      await prefs.load();

      prefs.setReaderMarginLeft(12);
      prefs.setReaderMarginRight(36);
      expect(prefs.readerMarginLeft, 12);
      expect(prefs.readerMarginRight, 36);
      expect(prefs.readerMarginH, 24);
      await prefs.flush();

      final loaded = AppPrefs(dirsOverride: dirs);
      await loaded.load();
      expect(loaded.readerMarginLeft, 12);
      expect(loaded.readerMarginRight, 36);
      expect(loaded.readerMarginLinked, isFalse);

      loaded.setReaderMarginLinked(true);
      loaded.setReaderMarginLeft(22);
      expect(loaded.readerMarginLeft, 22);
      expect(loaded.readerMarginRight, 22);
      loaded.setReaderMarginRight(18);
      expect(loaded.readerMarginLeft, 18);
      expect(loaded.readerMarginRight, 18);
      await loaded.flush();

      final reloadedLinked = AppPrefs(dirsOverride: dirs);
      await reloadedLinked.load();
      expect(reloadedLinked.readerMarginLinked, isTrue);
      expect(reloadedLinked.readerMarginLeft, 18);
      expect(reloadedLinked.readerMarginRight, 18);

      // Legacy migration: only readerMarginH exists
      final settingsFile = File('${tmp.path}/settings.json');
      settingsFile.writeAsStringSync(jsonEncode({'readerMarginH': 28}));
      final migrated = AppPrefs(dirsOverride: dirs);
      await migrated.load();
      expect(migrated.readerMarginLeft, 28);
      expect(migrated.readerMarginRight, 28);
      expect(migrated.readerMarginH, 28);
    } finally {
      tmp.deleteSync(recursive: true);
    }
  });

  test(
    'BackupService.restore 恢复 settings.json 后立即热重载到 AppPrefs 无需重启',
    () async {
      final tmp = Directory.systemTemp.createTempSync('sakura_backup_hot_');
      try {
        final dirs = AppDirs(files: tmp.path, cache: tmp.path);
        final prefs = AppPrefs(dirsOverride: dirs);
        await prefs.load();
        expect(prefs.fontSize, 18);

        final archive = Archive()
          ..addFile(
            ArchiveFile.bytes(
              'settings.json',
              utf8.encode(
                jsonEncode({
                  'fontSize': 22.0,
                  'readerMarginLeft': 14.0,
                  'readerMarginRight': 30.0,
                }),
              ),
            ),
          );
        final zip = File('${tmp.path}/settings_restore.zip');
        await zip.writeAsBytes(ZipEncoder().encodeBytes(archive));

        final service = BackupService(
          prefs: prefs,
          filesDirOverride: tmp.path,
          downloadDirOverride: tmp.path,
        );
        final result = await service.restore(zip);

        expect(result.settingsHotReloaded, isTrue);
        expect(result.needsRestart, isFalse);
        expect(prefs.fontSize, 22.0);
        expect(prefs.readerMarginLeft, 14.0);
        expect(prefs.readerMarginRight, 30.0);
        expect(result.summary, contains('无需重启'));
      } finally {
        tmp.deleteSync(recursive: true);
      }
    },
  );

  test('AppPrefs 持久化 readerHideStatusBar 隐藏状态栏开关', () async {
    final tmp = Directory.systemTemp.createTempSync('sakura_prefs_sb_');
    try {
      final dirs = AppDirs(files: tmp.path, cache: tmp.path);
      final prefs = AppPrefs(dirsOverride: dirs);
      await prefs.load();
      expect(prefs.readerHideStatusBar, isTrue);

      prefs.setReaderHideStatusBar(false);
      await prefs.flush();

      final loaded = AppPrefs(dirsOverride: dirs);
      await loaded.load();
      expect(loaded.readerHideStatusBar, isFalse);
    } finally {
      tmp.deleteSync(recursive: true);
    }
  });

  test('AiService.fetchModels 解析 /v1/models 且 404 错误提示真实模型原因', () async {
    expect(
      AiService.modelsEndpointFor('https://api.moonshot.cn/v1'),
      'https://api.moonshot.cn/v1/models',
    );
    expect(
      AiService.modelsEndpointFor(
        'https://api.moonshot.cn/v1/chat/completions',
      ),
      'https://api.moonshot.cn/v1/models',
    );

    final okClient = MockClient((req) async {
      expect(req.url.toString(), 'https://api.moonshot.cn/v1/models');
      return http.Response(
        jsonEncode({
          'data': [
            {'id': 'kimi-k2-turbo-preview'},
            {'id': 'kimi-k2.5'},
          ],
        }),
        200,
        headers: {'content-type': 'application/json'},
      );
    });
    final okAi = AiService(client: okClient);
    final models = await okAi.fetchModels(
      baseUrl: 'https://api.moonshot.cn/v1',
      apiKey: 'sk-test',
    );
    expect(models, ['kimi-k2-turbo-preview', 'kimi-k2.5']);
    okAi.dispose();

    final errClient = MockClient(
      (_) async => http.Response(
        jsonEncode({
          'error': {'message': 'Not found the model moonshot-v1-8k'},
        }),
        404,
      ),
    );
    final errAi = AiService(client: errClient);
    await expectLater(
      () => errAi.fetchModels(
        baseUrl: 'https://api.moonshot.cn/v1',
        apiKey: 'sk-test',
      ),
      throwsA(
        predicate<AiException>(
          (e) =>
              e.message.contains('模型名不存在') &&
              e.message.contains('moonshot-v1-8k') &&
              e.message.contains('拉取模型'),
        ),
      ),
    );
    errAi.dispose();
  });
}
