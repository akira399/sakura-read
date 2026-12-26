// 合规回归测试：自 v2.6.0 起樱读不再内置任何书源。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sakura_read/src/platform/native_bridge.dart';
import 'package:sakura_read/src/source/source_store.dart';

void main() {
  test('仓库已彻底移除 builtin_sources.json', () {
    expect(File('assets/sources/builtin_sources.json').existsSync(), isFalse);
  });

  test('SourceStore.ensureBuiltinSources 返回 0 且保持书源库为空', () async {
    final dir = Directory.systemTemp.createTempSync('sakura_zero_builtin_');
    addTearDown(() {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });
    final store = SourceStore(
      dirsOverride: AppDirs(files: dir.path, cache: dir.path),
    );
    await store.load();
    final changed = await store.ensureBuiltinSources();
    expect(changed, 0);
    expect(store.isEmpty, isTrue);
    expect(File('${dir.path}/book_sources.json').existsSync(), isFalse);
    store.dispose();
  });
}
