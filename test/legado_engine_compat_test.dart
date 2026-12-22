import 'package:flutter_test/flutter_test.dart';
import 'package:sakura_read/src/source/js_engine.dart';
import 'package:sakura_read/src/source/legado_native_engine.dart';
import 'package:sakura_read/src/source/models.dart';

void main() {
  test('BookSource 完整保留 jsLib 与 ruleReview 字段并支持往返序列化', () {
    final json = {
      'bookSourceUrl': 'https://source.test',
      'bookSourceName': 'JS测试源',
      'bookSourceType': 2,
      'jsLib': 'function helper(x){ return x + "_ok"; }',
      'ruleReview': {
        'reviewUrl': 'https://source.test/review',
        'reviewList': '.review-item',
        'authorRule': '.author@text',
        'contentRule': '.body@text',
      },
    };
    final src = BookSource.fromJson(json);
    expect(src.bookSourceType, 2);
    expect(src.jsLib, contains('helper'));
    expect(src.reviewRule?.reviewList, '.review-item');

    final out = src.toJson();
    expect(out['jsLib'], src.jsLib);
    expect((out['ruleReview'] as Map)['contentRule'], '.body@text');
  });

  test('Dart fallback JS 引擎支持 cache.* / java.hexEncodeToString / htmlFormat / timeFormat', () {
    final engine = LegadoJsEngine.shared;
    final ctx = JsEvalContext(baseUrl: 'https://example.com');
    expect(
      engine.eval('cache.put("k1","v1"); cache.get("k1")', context: ctx).value,
      'v1',
    );
    expect(
      engine.eval('java.hexEncodeToString("ab")', context: ctx).value,
      '6162',
    );
    expect(
      engine.eval('java.htmlFormat("<p>你好<br/>世界</p>")', context: ctx).value,
      '你好\n世界',
    );
    expect(
      engine.eval('java.decodeURI("%E6%A8%B1%E8%AF%BB")', context: ctx).value,
      '樱读',
    );
  });

  test('桌面/测试环境下 LegadoNativeEngine 安全降级不抛异常', () async {
    expect(LegadoNativeEngine.isAvailable, isFalse);
    expect(await LegadoNativeEngine.ping(), isFalse);
  });

  test('LegadoNativeEngine.runWithToastsSuppressed 支持嵌套与异常恢复', () async {
    expect(LegadoNativeEngine.toastsSuppressed, isFalse);
    final result = await LegadoNativeEngine.runWithToastsSuppressed(() async {
      expect(LegadoNativeEngine.toastsSuppressed, isTrue);
      final inner = await LegadoNativeEngine.runWithToastsSuppressed(() async {
        expect(LegadoNativeEngine.toastsSuppressed, isTrue);
        return 'ok';
      });
      expect(inner, 'ok');
      expect(LegadoNativeEngine.toastsSuppressed, isTrue);
      return 42;
    });
    expect(result, 42);
    expect(LegadoNativeEngine.toastsSuppressed, isFalse);

    await expectLater(
      LegadoNativeEngine.runWithToastsSuppressed(() async {
        expect(LegadoNativeEngine.toastsSuppressed, isTrue);
        throw StateError('boom');
      }),
      throwsA(isA<StateError>()),
    );
    expect(LegadoNativeEngine.toastsSuppressed, isFalse);
  });
}
