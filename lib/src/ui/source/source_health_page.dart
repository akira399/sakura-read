import 'package:flutter/material.dart';

import '../../source/legado_native_engine.dart';
import '../../source/online_repo.dart';
import '../../source/source_store.dart';

class SourceHealthPage extends StatefulWidget {
  const SourceHealthPage({super.key, required this.store});
  final SourceStore store;
  @override
  State<SourceHealthPage> createState() => _SourceHealthPageState();
}

class _SourceHealthPageState extends State<SourceHealthPage> {
  late final _repo = OnlineRepo(
    store: widget.store,
    concurrency: 4,
    perSourceTimeout: const Duration(seconds: 10),
  );
  final _query = TextEditingController(text: '西游记');
  final _results = <SourceSearchResult>[];
  bool _running = false;
  bool _autoDisableInvalid = true;
  int _disabledCount = 0;

  @override
  void dispose() {
    _repo.dispose();
    _query.dispose();
    super.dispose();
  }

  List<SourceSearchResult> get _okResults =>
      _results.where((r) => r.ok).toList();

  List<SourceSearchResult> get _failedResults =>
      _results.where((r) => !r.ok).toList();

  Future<void> _disableFailedSources({bool fromAuto = false}) async {
    final failedUrls = _failedResults
        .map((r) => r.source.bookSourceUrl)
        .toList();
    if (failedUrls.isEmpty) return;
    final count = widget.store.setEnabledAll(failedUrls, false);
    await widget.store.flush();
    if (!mounted) return;
    setState(() => _disabledCount += count);
    if (!fromAuto) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已停用 $count 个失效书源（总失效 ${failedUrls.length} 个）')),
      );
    }
  }

  Future<void> _run() async {
    if (_running || _query.text.trim().isEmpty) return;
    setState(() {
      _running = true;
      _results.clear();
      _disabledCount = 0;
    });
    await LegadoNativeEngine.runWithToastsSuppressed(
      () => _repo.searchAll(
        _query.text.trim(),
        onSourceDone: (result) {
          if (mounted) setState(() => _results.add(result));
        },
      ),
    );
    if (!mounted) return;
    if (_autoDisableInvalid) {
      await _disableFailedSources(fromAuto: true);
    }
    if (!mounted) return;
    final okCount = _okResults.length;
    final failCount = _failedResults.length;
    setState(() => _running = false);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          _autoDisableInvalid && _disabledCount > 0
              ? '体检完成：正常 $okCount，失效 $failCount，已自动停用 $_disabledCount 个书源'
              : '体检完成：正常 $okCount，失效 $failCount',
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final okCount = _okResults.length;
    final failCount = _failedResults.length;

    return Scaffold(
      appBar: AppBar(title: const Text('书源体检')),
      body: Column(
        children: [
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 12, 16, 4),
            child: Text(
              '按关键词测试已启用书源。空结果不等于失效；仅请求报错或超时的书源会被判定为失效。',
              style: TextStyle(fontSize: 13),
            ),
          ),
          SwitchListTile(
            value: _autoDisableInvalid,
            onChanged: _running
                ? null
                : (v) => setState(() => _autoDisableInvalid = v),
            title: const Text('检测失效后自动停用'),
            subtitle: const Text('仅停用报错或超时的失效书源，空结果不视为失效'),
            dense: true,
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: TextField(
              controller: _query,
              decoration: const InputDecoration(labelText: '测试书名 / 作者'),
            ),
          ),
          const SizedBox(height: 8),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Wrap(
              spacing: 8,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                FilledButton(
                  onPressed: _running ? null : _run,
                  child: const Text('开始体检'),
                ),
                TextButton(
                  onPressed: _running ? _repo.cancel : null,
                  child: const Text('停止'),
                ),
                if (!_running && !_autoDisableInvalid && failCount > 0)
                  OutlinedButton(
                    onPressed: () => _disableFailedSources(),
                    child: Text('停用全部失效源 ($failCount)'),
                  ),
                Text(
                  '已完成 ${_results.length}/${widget.store.enabledCount}',
                  style: const TextStyle(fontSize: 12.5),
                ),
              ],
            ),
          ),
          if (_results.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 6, 16, 6),
              child: Row(
                children: [
                  Chip(
                    avatar: const Icon(
                      Icons.check_circle_outline,
                      size: 16,
                      color: Colors.green,
                    ),
                    label: Text('正常 $okCount'),
                    visualDensity: VisualDensity.compact,
                  ),
                  const SizedBox(width: 8),
                  Chip(
                    avatar: Icon(
                      Icons.error_outline,
                      size: 16,
                      color: scheme.error,
                    ),
                    label: Text('失效 $failCount'),
                    visualDensity: VisualDensity.compact,
                  ),
                  if (_disabledCount > 0) ...[
                    const SizedBox(width: 8),
                    Chip(
                      label: Text('已停用 $_disabledCount'),
                      visualDensity: VisualDensity.compact,
                    ),
                  ],
                ],
              ),
            ),
          if (_running) const LinearProgressIndicator(),
          Expanded(
            child: ListView.builder(
              itemCount: _results.length,
              itemBuilder: (_, i) {
                final result = _results[i];
                return ListTile(
                  leading: Icon(
                    result.ok
                        ? Icons.check_circle_outline
                        : Icons.error_outline,
                    color: result.ok ? Colors.green : scheme.error,
                  ),
                  title: Text(result.source.bookSourceName),
                  subtitle: Text(
                    result.error ??
                        '返回 ${result.books.length} 本 · ${result.elapsedMs} ms',
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}
