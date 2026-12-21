import 'package:flutter/material.dart';
import 'package:flutter_widget_from_html_core/flutter_widget_from_html_core.dart';

import '../../source/analyze_rule.dart';
import '../../source/analyze_url.dart';
import '../../source/http_client.dart';
import '../../source/legado_native_engine.dart';
import 'dict_rule.dart';
import 'dict_rule_store.dart';

/// 阅读页选词查字典弹窗（支持运行 Legado 3.0 `dictRules.json`）。
Future<void> showDictLookupSheet(BuildContext context, String word) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (_) => FractionallySizedBox(
      heightFactor: 0.72,
      child: DictLookupSheet(word: word),
    ),
  );
}

class DictLookupSheet extends StatefulWidget {
  const DictLookupSheet({super.key, required this.word});

  final String word;

  @override
  State<DictLookupSheet> createState() => _DictLookupSheetState();
}

class _DictLookupSheetState extends State<DictLookupSheet> {
  final DictRuleStore _store = DictRuleStore.shared;
  int _selected = 0;
  bool _loading = false;
  String _resultHtml = '';
  String? _error;

  @override
  void initState() {
    super.initState();
    _initAndQuery();
  }

  Future<void> _initAndQuery() async {
    await _store.load();
    if (!mounted) return;
    setState(() {});
    await _querySelected();
  }

  Future<void> _querySelected() async {
    final enabled = _store.enabledRules;
    if (enabled.isEmpty) {
      setState(() {
        _error = '还没有启用的字典规则，请在「设置 → 字典规则」中添加。';
      });
      return;
    }
    final rule = enabled[_selected.clamp(0, enabled.length - 1)];
    setState(() {
      _loading = true;
      _error = null;
      _resultHtml = '';
    });
    try {
      if (LegadoNativeEngine.isAvailable) {
        final html = await LegadoNativeEngine.evalDictRule(
          rule.toJson(),
          widget.word,
        );
        if (mounted) {
          setState(() {
            _resultHtml = (html == null || html.trim().isEmpty)
                ? '<p>未查到「${widget.word}」相关释义</p>'
                : html;
          });
        }
        return;
      }
      // Dart HTTP/AnalyzeRule fallback
      final built = buildRequest(rule.urlRule, '', {
        'key': widget.word,
        'page': 1,
      });
      final client = SourceHttpClient();
      try {
        final method = (built.options['method']?.toString() ?? 'GET')
            .toUpperCase();
        final resp = method == 'POST'
            ? await client.post(
                built.url,
                body: (built.options['body']?.toString() ?? '').replaceAll(
                  '{{key}}',
                  Uri.encodeComponent(widget.word),
                ),
              )
            : await client.get(built.url);
        final engine = AnalyzeRule(resp.body, baseUrl: built.url);
        final content = rule.showRule.trim().isNotEmpty
            ? (engine.getString(rule.showRule) ?? '')
            : resp.body;
        if (mounted) {
          setState(() {
            _resultHtml = content.trim().isEmpty
                ? '<p>未查到「${widget.word}」相关释义</p>'
                : content;
          });
        }
      } finally {
        client.close();
      }
    } catch (e) {
      if (mounted) {
        setState(() => _error = '查询失败：$e');
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final enabled = _store.enabledRules;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
          child: Row(
            children: [
              const Icon(Icons.menu_book_rounded, size: 20),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '词典查询：${widget.word}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.titleMedium
                      ?.copyWith(fontWeight: FontWeight.w700),
                ),
              ),
              IconButton(
                onPressed: _querySelected,
                icon: const Icon(Icons.refresh_rounded),
                tooltip: '重试',
              ),
            ],
          ),
        ),
        if (enabled.isNotEmpty)
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Row(
              children: [
                for (var i = 0; i < enabled.length; i++)
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: ChoiceChip(
                      label: Text(enabled[i].name),
                      selected: _selected == i,
                      onSelected: (_) {
                        setState(() => _selected = i);
                        _querySelected();
                      },
                    ),
                  ),
              ],
            ),
          ),
        const Divider(height: 16),
        Expanded(
          child: _loading
              ? const Center(child: CircularProgressIndicator())
              : _error != null
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Text(_error!, textAlign: TextAlign.center),
                  ),
                )
              : SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
                  child: HtmlWidget(_resultHtml),
                ),
        ),
      ],
    );
  }
}

/// 兼容导入用 re-export。
typedef DictRuleType = DictRule;
