import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'dict_lookup_sheet.dart';
import 'dict_rule.dart';
import 'dict_rule_store.dart';

/// 字典规则管理页（兼容 Legado 3.0 `dictRules.json`）。
class DictRulesPage extends StatefulWidget {
  const DictRulesPage({super.key});

  @override
  State<DictRulesPage> createState() => _DictRulesPageState();
}

class _DictRulesPageState extends State<DictRulesPage> {
  final DictRuleStore _store = DictRuleStore.shared;

  @override
  void initState() {
    super.initState();
    _store.load();
  }

  Future<void> _showEditor([DictRule? existing]) async {
    final nameCtrl = TextEditingController(text: existing?.name ?? '');
    final urlCtrl = TextEditingController(text: existing?.urlRule ?? '');
    final showCtrl = TextEditingController(text: existing?.showRule ?? '');
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(existing == null ? '新建字典规则' : '编辑字典规则'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: nameCtrl,
                decoration: const InputDecoration(labelText: '名称'),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: urlCtrl,
                maxLines: 3,
                decoration: const InputDecoration(
                  labelText: '请求规则 (urlRule)',
                  hintText: 'https://hanyu.baidu.com/s?wd={{key}}',
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: showCtrl,
                maxLines: 4,
                decoration: const InputDecoration(
                  labelText: '显示规则 (showRule)',
                  hintText: 'CSS / XPath / @js:...',
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () async {
              if (urlCtrl.text.trim().isEmpty) return;
              final item = DictRule(
                id:
                    existing?.id ??
                    'dict_${DateTime.now().millisecondsSinceEpoch}',
                name: nameCtrl.text.trim().isEmpty
                    ? '自定义字典'
                    : nameCtrl.text.trim(),
                urlRule: urlCtrl.text.trim(),
                showRule: showCtrl.text.trim(),
                enabled: existing?.enabled ?? true,
                sortNumber: existing?.sortNumber ?? _store.rules.length,
              );
              await _store.upsert(item);
              if (ctx.mounted) Navigator.pop(ctx);
            },
            child: const Text('保存'),
          ),
        ],
      ),
    );
    nameCtrl.dispose();
    urlCtrl.dispose();
    showCtrl.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('字典规则'),
        actions: [
          IconButton(
            tooltip: '测试查词',
            icon: const Icon(Icons.search_rounded),
            onPressed: () => showDictLookupSheet(context, '樱花'),
          ),
          PopupMenuButton<String>(
            onSelected: (v) async {
              if (v == 'import') {
                final clip = await Clipboard.getData(Clipboard.kTextPlain);
                final text = clip?.text?.trim() ?? '';
                if (text.isEmpty) return;
                try {
                  final n = await _store.importFromJsonText(text);
                  if (context.mounted) {
                    ScaffoldMessenger.of(context)
                        .showSnackBar(SnackBar(content: Text('已导入 $n 条字典规则')));
                  }
                } catch (e) {
                  if (context.mounted) {
                    ScaffoldMessenger.of(context)
                        .showSnackBar(SnackBar(content: Text('导入失败：$e')));
                  }
                }
              } else if (v == 'export') {
                await Clipboard.setData(
                  ClipboardData(text: _store.exportJsonText()),
                );
                if (context.mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(content: Text('已复制 dictRule.json 到剪贴板')),
                  );
                }
              } else if (v == 'reset') {
                await _store.resetDefaults();
              }
            },
            itemBuilder: (_) => const [
              PopupMenuItem(value: 'import', child: Text('从剪贴板导入 JSON')),
              PopupMenuItem(value: 'export', child: Text('导出 JSON 到剪贴板')),
              PopupMenuItem(value: 'reset', child: Text('恢复默认字典')),
            ],
          ),
        ],
      ),
      floatingActionButton: FloatingActionButton(
        onPressed: () => _showEditor(),
        child: const Icon(Icons.add_rounded),
      ),
      body: AnimatedBuilder(
        animation: _store,
        builder: (context, _) {
          final rules = _store.rules;
          return ListView.separated(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 90),
            itemCount: rules.length,
            separatorBuilder: (_, _) => const SizedBox(height: 6),
            itemBuilder: (context, i) {
              final r = rules[i];
              return Card(
                child: ListTile(
                  leading: Checkbox(
                    value: r.enabled,
                    onChanged: (v) => _store.setEnabled(r.id, v ?? false),
                  ),
                  title: Text(r.name),
                  subtitle: Text(
                    r.urlRule,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 12),
                  ),
                  trailing: IconButton(
                    icon: const Icon(Icons.delete_outline_rounded),
                    onPressed: () => _store.remove(r.id),
                  ),
                  onTap: () => _showEditor(r),
                ),
              );
            },
          );
        },
      ),
    );
  }
}
