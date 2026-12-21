import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../data/txt_parser.dart';
import '../../platform/native_bridge.dart';
import 'txt_toc_rule.dart';
import 'txt_toc_rule_store.dart';

/// TXT 目录正则规则管理页（兼容 Legado 3.0 `txtTocRule.json`）。
class TxtTocRulesPage extends StatefulWidget {
  const TxtTocRulesPage({super.key, this.onSelectRule});

  /// 若从阅读器内打开，点击规则条目可直接应用到当前书籍。
  final ValueChanged<TxtTocRule>? onSelectRule;

  @override
  State<TxtTocRulesPage> createState() => _TxtTocRulesPageState();
}

class _TxtTocRulesPageState extends State<TxtTocRulesPage> {
  final TxtTocRuleStore _store = TxtTocRuleStore.shared;

  @override
  void initState() {
    super.initState();
    _store.load();
  }

  Future<void> _showEditor([TxtTocRule? existing]) async {
    final nameCtrl = TextEditingController(text: existing?.name ?? '');
    final ruleCtrl = TextEditingController(text: existing?.rule ?? '');
    final exampleCtrl = TextEditingController(text: existing?.example ?? '');
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(existing == null ? '新建 TXT 目录规则' : '编辑目录规则'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: nameCtrl,
                decoration: const InputDecoration(labelText: '规则名称'),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: ruleCtrl,
                maxLines: 4,
                decoration: const InputDecoration(labelText: '正则表达式'),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: exampleCtrl,
                decoration: const InputDecoration(labelText: '示例标题'),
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
              final pattern = ruleCtrl.text.trim();
              if (pattern.isEmpty) return;
              final item = TxtTocRule(
                id:
                    existing?.id ??
                    'toc_${DateTime.now().millisecondsSinceEpoch}',
                name: nameCtrl.text.trim().isEmpty
                    ? '自定义规则'
                    : nameCtrl.text.trim(),
                rule: pattern,
                example: exampleCtrl.text.trim(),
                serialNumber: existing?.serialNumber ?? _store.rules.length,
                enable: existing?.enable ?? true,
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
    ruleCtrl.dispose();
    exampleCtrl.dispose();
  }

  Future<void> _importFromFile() async {
    try {
      final path = await NativeBridge.pickBackupFile();
      if (path == null || path.trim().isEmpty) return;
      final file = File(path);
      if (!await file.exists()) {
        if (mounted) {
          ScaffoldMessenger.of(context)
              .showSnackBar(const SnackBar(content: Text('找不到所选文件')));
        }
        return;
      }
      final bytes = await file.readAsBytes();
      final text = TxtParser.decodeBytes(bytes).text;
      final count = await _store.importFromJsonText(text);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(count > 0 ? '已导入 $count 条 TXT 目录规则' : '文件中未找到有效目录规则'),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('导入失败：$e')));
      }
    }
  }

  Future<void> _importFromClipboard() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text?.trim() ?? '';
    if (text.isEmpty) return;
    try {
      final count = await _store.importFromJsonText(text);
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('已导入 $count 条 TXT 目录规则')));
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('导入失败：$e')));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('TXT 目录规则'),
        actions: [
          PopupMenuButton<String>(
            onSelected: (v) async {
              if (v == 'import_file') {
                await _importFromFile();
              } else if (v == 'import') {
                await _importFromClipboard();
              } else if (v == 'export') {
                await Clipboard.setData(
                  ClipboardData(text: _store.exportJsonText()),
                );
                if (context.mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(content: Text('已复制 txtTocRule.json 到剪贴板')),
                  );
                }
              } else if (v == 'reset') {
                await _store.resetDefaults();
              }
            },
            itemBuilder: (_) => const [
              PopupMenuItem(value: 'import_file', child: Text('从本地文件导入 JSON')),
              PopupMenuItem(value: 'import', child: Text('从剪贴板导入 JSON')),
              PopupMenuItem(value: 'export', child: Text('导出 JSON 到剪贴板')),
              PopupMenuItem(value: 'reset', child: Text('恢复默认规则')),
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
                  title: Text(
                    r.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  subtitle: Text(
                    r.example.isNotEmpty ? r.example : r.rule,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 12),
                  ),
                  leading: Checkbox(
                    value: r.enable,
                    onChanged: (v) => _store.setEnabled(r.id, v ?? false),
                  ),
                  trailing: widget.onSelectRule != null
                      ? FilledButton.tonal(
                          onPressed: () {
                            widget.onSelectRule!(r);
                            Navigator.pop(context);
                          },
                          child: const Text('使用'),
                        )
                      : IconButton(
                          icon: const Icon(Icons.delete_outline_rounded),
                          onPressed: () => _store.remove(r.id),
                        ),
                  onTap: () => widget.onSelectRule != null
                      ? () {
                          widget.onSelectRule!(r);
                          Navigator.pop(context);
                        }()
                      : _showEditor(r),
                ),
              );
            },
          );
        },
      ),
    );
  }
}
