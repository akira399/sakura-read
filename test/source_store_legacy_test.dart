// 书源仓库导入 / 去重 / 保留启用状态 / 无内置源回归测试。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sakura_read/src/platform/native_bridge.dart';
import 'package:sakura_read/src/source/models.dart';
import 'package:sakura_read/src/source/source_store.dart';

Directory _tmpDir(String tag) {
  final dir = Directory.systemTemp.createTempSync('sakura_src_$tag');
  addTearDown(() {
    try {
      dir.deleteSync(recursive: true);
    } catch (_) {}
  });
  return dir;
}

AppDirs _dirsOf(Directory d) => AppDirs(files: d.path, cache: d.path);

String _sampleSourcesJson() => jsonEncode([
  {
    'bookSourceUrl': 'https://mock-a.example',
    'bookSourceName': '示例源 A',
    'enabled': true,
  },
  {
    'bookSourceUrl': 'https://mock-b.example',
    'bookSourceName': '示例源 B',
    'enabled': true,
  },
]);

void main() {
  test('首次启动无内置书源，手动导入后可落盘读回', () async {
    final dir = _tmpDir('first');
    final store = SourceStore(dirsOverride: _dirsOf(dir));
    await store.load();
    expect(await store.ensureBuiltinSources(), 0);
    expect(store.isEmpty, isTrue);

    final report = store.importFromText(_sampleSourcesJson());
    await store.flush();

    expect(report.added, 2);
    final urls = store.sources.map((s) => s.bookSourceUrl).toList();
    expect(urls, contains('https://mock-a.example'));
    expect(urls, contains('https://mock-b.example'));
    final saved = File('${dir.path}/book_sources.json');
    expect(saved.existsSync(), isTrue);
    final decoded = jsonDecode(await saved.readAsString()) as Map;
    expect((decoded['sources'] as List), hasLength(2));
    store.dispose();
  });

  test('移除指定地址不影响用户自建源', () async {
    final dir = _tmpDir('legacy');
    final old = File('${dir.path}/book_sources.json');
    await old.writeAsString(
      jsonEncode({
        'version': 1,
        'sources': [
          BookSource(
            bookSourceUrl: 'https://legacy-a.example',
            bookSourceName: '退役源 A',
          ).toJson(),
          BookSource(
            bookSourceUrl: 'https://my-own-source.example',
            bookSourceName: '用户自建源',
          ).toJson(),
        ],
      }),
    );

    final store = SourceStore(dirsOverride: _dirsOf(dir));
    await store.load();
    store.remove('https://legacy-a.example');
    store.importFromText(_sampleSourcesJson());
    await store.flush();

    final urls = store.sources.map((s) => s.bookSourceUrl).toList();
    expect(urls, isNot(contains('https://legacy-a.example')));
    expect(urls, contains('https://my-own-source.example'));
    expect(urls, contains('https://mock-a.example'));
    store.dispose();
  });

  test('重复导入是幂等的（不会重复添加同地址书源）', () async {
    final dir = _tmpDir('idem');
    final store = SourceStore(dirsOverride: _dirsOf(dir));
    await store.load();
    final text = _sampleSourcesJson();

    final first = store.importFromText(text);
    final count = store.sources.length;
    final second = store.importFromText(text);

    expect(first.added, count);
    expect(second.added, 0);
    expect(store.sources.length, count);
    store.dispose();
  });

  test('同地址更新会保留用户的启用状态', () async {
    final dir = _tmpDir('keep');
    final store = SourceStore(dirsOverride: _dirsOf(dir));
    await store.load();
    final text = _sampleSourcesJson();
    store.importFromText(text);

    final url = store.sources.first.bookSourceUrl;
    store.setEnabled(url, false);
    expect(store.byUrl(url)!.enabled, isFalse);

    store.importFromText(text);
    expect(store.byUrl(url)!.enabled, isFalse, reason: '应保留用户的停用选择');
    store.dispose();
  });
}
