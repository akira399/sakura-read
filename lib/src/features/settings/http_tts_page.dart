import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'http_tts_rule.dart';
import 'http_tts_store.dart';

/// HTTP TTS 在线语音引擎规则管理页（兼容 Legado 3.0 `httpTTS.json`）。
class HttpTtsPage extends StatefulWidget {
  const HttpTtsPage({super.key});

  @override
  State<HttpTtsPage> createState() => _HttpTtsPageState();
}

class _HttpTtsPageState extends State<HttpTtsPage> {
  final HttpTtsStore _store = HttpTtsStore.shared;

  @override
  void initState() {
    super.initState();
    _store.load();
  }

  Future<void> _showEditor([HttpTtsRule? existing]) async {
    final nameCtrl = TextEditingController(text: existing?.name ?? '');
    final urlCtrl = TextEditingController(text: existing?.url ?? '');
    final ctCtrl = TextEditingController(
      text: existing?.contentType ?? 'audio/mpeg',
    );
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(existing == null ? '新建 HTTP TTS 规则' : '编辑 HTTP TTS 规则'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: nameCtrl,
                decoration: const InputDecoration(labelText: '语音名称'),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: urlCtrl,
                maxLines: 3,
                decoration: const InputDecoration(
                  labelText: '请求模板 (URL)',
                  hintText: 'https://tts.example.com?text={{speakText}}&spd={{speakSpeed}}',
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: ctCtrl,
                decoration: const InputDecoration(labelText: 'Content-Type'),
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
              await _store.upsert(
                HttpTtsRule(
                  id:
                      existing?.id ??
                      'tts_${DateTime.now().millisecondsSinceEpoch}',
                  name: nameCtrl.text.trim().isEmpty
                      ? 'HTTP 语音'
                      : nameCtrl.text.trim(),
                  url: urlCtrl.text.trim(),
                  contentType: ctCtrl.text.trim().isEmpty
                      ? 'audio/mpeg'
                      : ctCtrl.text.trim(),
                ),
              );
              if (ctx.mounted) Navigator.pop(ctx);
            },
            child: const Text('保存'),
          ),
        ],
      ),
    );
    nameCtrl.dispose();
    urlCtrl.dispose();
    ctCtrl.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('HTTP TTS 语音规则'),
        actions: [
          PopupMenuButton<String>(
            onSelected: (v) async {
              if (v == 'import') {
                final clip = await Clipboard.getData(Clipboard.kTextPlain);
                final text = clip?.text?.trim() ?? '';
                if (text.isEmpty) return;
                try {
                  final n = await _store.importFromJsonText(text);
                  if (context.mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(content: Text('已导入 $n 条 HTTP TTS 规则')),
                    );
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
                    const SnackBar(content: Text('已复制 httpTTS.json 到剪贴板')),
                  );
                }
              }
            },
            itemBuilder: (_) => const [
              PopupMenuItem(value: 'import', child: Text('从剪贴板导入 JSON')),
              PopupMenuItem(value: 'export', child: Text('导出 JSON 到剪贴板')),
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
          if (rules.isEmpty) {
            return const Center(
              child: Padding(
                padding: EdgeInsets.all(24),
                child: Text(
                  '暂无 HTTP TTS 规则。\n可点击右下角新建，或从右上角导入阅读 3.0 的 httpTTS.json。',
                  textAlign: TextAlign.center,
                ),
              ),
            );
          }
          return ListView.separated(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 90),
            itemCount: rules.length,
            separatorBuilder: (_, _) => const SizedBox(height: 6),
            itemBuilder: (context, i) {
              final r = rules[i];
              return Card(
                child: ListTile(
                  leading: const Icon(Icons.record_voice_over_rounded),
                  title: Text(r.name),
                  subtitle: Text(
                    r.url,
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
