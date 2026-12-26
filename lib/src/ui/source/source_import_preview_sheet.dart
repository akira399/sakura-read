// 书源导入预览与勾选弹窗：
// - 支持千源级别虚拟滚动，避免一次性无脑覆盖用户现有书源；
// - 展示新增 / 更新 / 无效数量，支持关键词筛选、按状态（新增/已存在）及分组筛选；
// - 提供「全选可见 / 仅选新增 / 反选」与「保留已有启用状态 / 保留已有分组」选项。
import 'package:flutter/material.dart';

import '../../source/models.dart';
import '../../source/source_store.dart';

enum _PreviewFilterMode { all, onlyNew, onlyExisting }

Future<SourceImportReport?> showSourceImportPreviewSheet(
  BuildContext context, {
  required SourceStore store,
  required SourceParsePreview preview,
  String title = '导入书源预览',
}) {
  return showModalBottomSheet<SourceImportReport>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder: (_) =>
        _SourceImportPreviewSheet(store: store, preview: preview, title: title),
  );
}

class _SourceImportPreviewSheet extends StatefulWidget {
  const _SourceImportPreviewSheet({
    required this.store,
    required this.preview,
    required this.title,
  });

  final SourceStore store;
  final SourceParsePreview preview;
  final String title;

  @override
  State<_SourceImportPreviewSheet> createState() =>
      _SourceImportPreviewSheetState();
}

class _SourceImportPreviewSheetState extends State<_SourceImportPreviewSheet> {
  final TextEditingController _queryCtrl = TextEditingController();
  late final Set<String> _existingUrls;
  late final Map<String, List<String>> _groupsByUrl;
  late final List<String> _topGroups;
  late final Set<String> _selectedUrls;
  late final int _newCount;
  late final int _existingCount;

  _PreviewFilterMode _mode = _PreviewFilterMode.all;
  String? _groupFilter;
  bool _keepExistingEnabled = true;
  bool _keepExistingGroup = false;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _existingUrls = widget.store.sources.map((s) => s.bookSourceUrl).toSet();
    _groupsByUrl = {};
    final groupCounts = <String, int>{};
    var nNew = 0;
    var nExist = 0;
    for (final s in widget.preview.items) {
      if (_existingUrls.contains(s.bookSourceUrl)) {
        nExist++;
      } else {
        nNew++;
      }
      final gs = SourceStore.splitGroups(s.bookSourceGroup);
      _groupsByUrl[s.bookSourceUrl] = gs;
      for (final g in gs) {
        groupCounts[g] = (groupCounts[g] ?? 0) + 1;
      }
    }
    _newCount = nNew;
    _existingCount = nExist;
    final sortedGroups = groupCounts.keys.toList()
      ..sort((a, b) => groupCounts[b]!.compareTo(groupCounts[a]!));
    _topGroups = sortedGroups.take(12).toList();
    // 默认全选解析出的有效书源（用户可一键切「仅选新增」或取消个别源）。
    _selectedUrls = widget.preview.items.map((s) => s.bookSourceUrl).toSet();
  }

  @override
  void dispose() {
    _queryCtrl.dispose();
    super.dispose();
  }

  List<BookSource> _filteredItems() {
    final q = _queryCtrl.text.trim().toLowerCase();
    return [
      for (final s in widget.preview.items)
        if (_matches(s, q)) s,
    ];
  }

  bool _matches(BookSource s, String q) {
    final exists = _existingUrls.contains(s.bookSourceUrl);
    if (_mode == _PreviewFilterMode.onlyNew && exists) return false;
    if (_mode == _PreviewFilterMode.onlyExisting && !exists) return false;
    if (_groupFilter != null) {
      final gs = _groupsByUrl[s.bookSourceUrl] ?? const [];
      if (!gs.contains(_groupFilter)) return false;
    }
    if (q.isNotEmpty) {
      final name = s.bookSourceName.toLowerCase();
      final url = s.bookSourceUrl.toLowerCase();
      final grp = (s.bookSourceGroup ?? '').toLowerCase();
      if (!name.contains(q) && !url.contains(q) && !grp.contains(q)) {
        return false;
      }
    }
    return true;
  }

  String _hostOf(String url) {
    try {
      final h = Uri.parse(url).host;
      return h.isEmpty ? url : h;
    } catch (_) {
      return url;
    }
  }

  Future<void> _confirmImport() async {
    if (_saving || _selectedUrls.isEmpty) return;
    setState(() => _saving = true);
    final chosen = [
      for (final s in widget.preview.items)
        if (_selectedUrls.contains(s.bookSourceUrl)) s,
    ];
    final res = widget.store.addAll(
      chosen,
      keepExistingEnabled: _keepExistingEnabled,
      keepExistingGroup: _keepExistingGroup,
    );
    await widget.store.flush();
    if (!mounted) return;
    Navigator.of(context).pop(
      SourceImportReport(
        added: res.added,
        updated: res.updated,
        invalid: widget.preview.invalidCount,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final visible = _filteredItems();
    return SafeArea(
      child: SizedBox(
        height: MediaQuery.sizeOf(context).height * 0.84,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 0, 18, 6),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          widget.title,
                          style: const TextStyle(
                            fontSize: 16.5,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '共 ${widget.preview.items.length} 个 · '
                          '新增 $_newCount · 更新 $_existingCount'
                          '${widget.preview.invalidCount > 0 ? ' · 跳过无效 ${widget.preview.invalidCount}' : ''}',
                          style: TextStyle(
                            fontSize: 12,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  Text(
                    '已选 ${_selectedUrls.length}',
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w700,
                      color: scheme.primary,
                    ),
                  ),
                ],
              ),
            ),
            // 关键词筛选
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 0, 14, 6),
              child: TextField(
                controller: _queryCtrl,
                onChanged: (_) => setState(() {}),
                decoration: InputDecoration(
                  hintText: '筛选书源名 / 域名 / 分组…',
                  isDense: true,
                  prefixIcon: const Icon(Icons.search_rounded, size: 18),
                  suffixIcon: _queryCtrl.text.isEmpty
                      ? null
                      : IconButton(
                          tooltip: '清空',
                          icon: const Icon(Icons.close_rounded, size: 16),
                          onPressed: () {
                            _queryCtrl.clear();
                            setState(() {});
                          },
                        ),
                  filled: true,
                  fillColor: scheme.surfaceContainerHighest.withValues(
                    alpha: .5,
                  ),
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(14),
                    borderSide: BorderSide.none,
                  ),
                ),
              ),
            ),
            // 状态 & 分组芯片
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 14),
              child: Row(
                children: [
                  ChoiceChip(
                    label: Text(
                      '全部 (${widget.preview.items.length})',
                      style: const TextStyle(fontSize: 11.5),
                    ),
                    selected:
                        _mode == _PreviewFilterMode.all && _groupFilter == null,
                    visualDensity: VisualDensity.compact,
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    onSelected: (_) => setState(() {
                      _mode = _PreviewFilterMode.all;
                      _groupFilter = null;
                    }),
                  ),
                  const SizedBox(width: 6),
                  ChoiceChip(
                    label: Text(
                      '仅新增 ($_newCount)',
                      style: const TextStyle(fontSize: 11.5),
                    ),
                    selected: _mode == _PreviewFilterMode.onlyNew,
                    visualDensity: VisualDensity.compact,
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    onSelected: (_) => setState(() {
                      _mode = _mode == _PreviewFilterMode.onlyNew
                          ? _PreviewFilterMode.all
                          : _PreviewFilterMode.onlyNew;
                    }),
                  ),
                  const SizedBox(width: 6),
                  ChoiceChip(
                    label: Text(
                      '已存在 ($_existingCount)',
                      style: const TextStyle(fontSize: 11.5),
                    ),
                    selected: _mode == _PreviewFilterMode.onlyExisting,
                    visualDensity: VisualDensity.compact,
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    onSelected: (_) => setState(() {
                      _mode = _mode == _PreviewFilterMode.onlyExisting
                          ? _PreviewFilterMode.all
                          : _PreviewFilterMode.onlyExisting;
                    }),
                  ),
                  for (final g in _topGroups) ...[
                    const SizedBox(width: 6),
                    ChoiceChip(
                      label: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 112),
                        child: Text(
                          g,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 11.5),
                        ),
                      ),
                      selected: _groupFilter == g,
                      visualDensity: VisualDensity.compact,
                      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      onSelected: (_) => setState(() {
                        _groupFilter = _groupFilter == g ? null : g;
                      }),
                    ),
                  ],
                ],
              ),
            ),
            // 批量选择 & 合并策略
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.fromLTRB(12, 6, 12, 4),
              child: Row(
                children: [
                  TextButton(
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                    ),
                    onPressed: () => setState(() {
                      _selectedUrls.addAll(visible.map((s) => s.bookSourceUrl));
                    }),
                    child: const Text('全选可见', style: TextStyle(fontSize: 12)),
                  ),
                  TextButton(
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                    ),
                    onPressed: () => setState(() {
                      _selectedUrls
                        ..clear()
                        ..addAll(
                          widget.preview.items
                              .where(
                                (s) => !_existingUrls.contains(s.bookSourceUrl),
                              )
                              .map((s) => s.bookSourceUrl),
                        );
                    }),
                    child: const Text('仅选新增', style: TextStyle(fontSize: 12)),
                  ),
                  TextButton(
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                    ),
                    onPressed: () => setState(() {
                      for (final s in visible) {
                        if (!_selectedUrls.add(s.bookSourceUrl)) {
                          _selectedUrls.remove(s.bookSourceUrl);
                        }
                      }
                    }),
                    child: const Text('反选', style: TextStyle(fontSize: 12)),
                  ),
                  const SizedBox(width: 6),
                  FilterChip(
                    selected: _keepExistingEnabled,
                    label: const Text(
                      '保留启用状态',
                      style: TextStyle(fontSize: 11.5),
                    ),
                    visualDensity: VisualDensity.compact,
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    onSelected: (v) => setState(() => _keepExistingEnabled = v),
                  ),
                  const SizedBox(width: 6),
                  FilterChip(
                    selected: _keepExistingGroup,
                    label: const Text(
                      '保留原分组',
                      style: TextStyle(fontSize: 11.5),
                    ),
                    visualDensity: VisualDensity.compact,
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    onSelected: (v) => setState(() => _keepExistingGroup = v),
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            Expanded(
              child: visible.isEmpty
                  ? Center(
                      child: Text(
                        '当前筛选条件下没有书源',
                        style: TextStyle(
                          fontSize: 13,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    )
                  : ListView.builder(
                      itemExtent: 58,
                      itemCount: visible.length,
                      itemBuilder: (context, i) {
                        final s = visible[i];
                        final checked = _selectedUrls.contains(s.bookSourceUrl);
                        final exists = _existingUrls.contains(s.bookSourceUrl);
                        return CheckboxListTile(
                          dense: true,
                          controlAffinity: ListTileControlAffinity.leading,
                          value: checked,
                          onChanged: (_) => setState(() {
                            if (!_selectedUrls.add(s.bookSourceUrl)) {
                              _selectedUrls.remove(s.bookSourceUrl);
                            }
                          }),
                          title: Row(
                            children: [
                              Flexible(
                                child: Text(
                                  s.bookSourceName,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontSize: 13.5,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 6),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 5,
                                  vertical: 1,
                                ),
                                decoration: BoxDecoration(
                                  color: exists
                                      ? scheme.secondaryContainer
                                      : scheme.primaryContainer,
                                  borderRadius: BorderRadius.circular(5),
                                ),
                                child: Text(
                                  exists ? '更新' : '新增',
                                  style: TextStyle(
                                    fontSize: 9.5,
                                    fontWeight: FontWeight.w700,
                                    color: exists
                                        ? scheme.onSecondaryContainer
                                        : scheme.onPrimaryContainer,
                                  ),
                                ),
                              ),
                            ],
                          ),
                          subtitle: Text(
                            [
                              _hostOf(s.bookSourceUrl),
                              if ((s.bookSourceGroup ?? '').trim().isNotEmpty)
                                s.bookSourceGroup!.trim(),
                            ].join(' · '),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11.5,
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                        );
                      },
                    ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
              child: Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      onPressed: _saving ? null : () => Navigator.pop(context),
                      child: const Text('取消'),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    flex: 2,
                    child: FilledButton.icon(
                      onPressed: _saving || _selectedUrls.isEmpty
                          ? null
                          : _confirmImport,
                      icon: _saving
                          ? const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.download_done_rounded, size: 18),
                      label: Text('导入已选 (${_selectedUrls.length})'),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
