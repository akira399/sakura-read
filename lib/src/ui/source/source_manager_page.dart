// 书源管理：列表 / 启用开关 / 批量管理 / 详情（访问・复制・删除）/ 导入导出。
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../data/prefs.dart';
import '../../features/book_source/replace_rules_page.dart';
import '../../features/book_source/source_debugger_page.dart';
import '../../source/http_client.dart';
import 'source_health_page.dart';
import 'source_import_preview_sheet.dart';
import 'source_login_page.dart';
import '../../source/subscription_link.dart';
import '../../source/models.dart';
import '../../source/source_export.dart';
import '../../source/source_store.dart';
import '../../util/format.dart';
import '../folder_picker_page.dart';
import '../widgets/cute.dart';
import '../../platform/url_launcher.dart';

class SourceManagerPage extends StatefulWidget {
  const SourceManagerPage({super.key, required this.store, this.prefs});

  final SourceStore store;
  final AppPrefs? prefs;

  @override
  State<SourceManagerPage> createState() => _SourceManagerPageState();
}

class _SourceManagerPageState extends State<SourceManagerPage> {
  SourceStore get store => widget.store;

  /// 批量管理模式：非空表示正在多选（值为已选书源 URL）。
  final Set<String> _selected = {};
  bool _bulkMode = false;

  /// 书源搜索框与筛选标签（`all` / `enabled` / `disabled` / `pinned` / `group:<name>`）。
  final TextEditingController _searchCtrl = TextEditingController();
  Timer? _searchDebounce;
  String _filterTag = 'all';

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _searchCtrl.dispose();
    super.dispose();
  }

  /// 按关键词 + 当前状态/分组标签过滤书源。
  List<BookSource> _visibleSources() {
    final q = _searchCtrl.text.trim().toLowerCase();
    return store.sources.where((s) {
      if (_filterTag == 'enabled' && !s.enabled) return false;
      if (_filterTag == 'disabled' && s.enabled) return false;
      if (_filterTag == 'pinned' && !store.isPinned(s.bookSourceUrl)) {
        return false;
      }
      if (_filterTag.startsWith('group:')) {
        final target = _filterTag.substring(6);
        if (!SourceStore.splitGroups(s.bookSourceGroup).contains(target)) {
          return false;
        }
      }
      if (q.isEmpty) return true;
      return s.bookSourceName.toLowerCase().contains(q) ||
          _hostOf(s.bookSourceUrl).toLowerCase().contains(q) ||
          (s.bookSourceGroup ?? '').toLowerCase().contains(q);
    }).toList();
  }

  /// 输入停顿后才过滤，免得每敲一个字重建整页。
  void _onQueryChanged(String _) {
    _searchDebounce?.cancel();
    _searchDebounce = Timer(const Duration(milliseconds: 150), () {
      if (mounted) setState(() {});
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: _appBar(context),
      body: AnimatedBuilder(
        animation: store,
        builder: (context, _) {
          if (store.sources.isEmpty) {
            return _EmptyView(
              onImport: () => _showImportSheet(context),
              onAiStudio: () => _openAiStudio(context),
            );
          }
          final sources = _visibleSources();
          return Column(
            children: [
              _buildSearchBar(context),
              _buildFilterChips(context),
              Expanded(
                child: sources.isEmpty
                    ? _buildNoMatch(context)
                    : ListView.separated(
                        padding: EdgeInsets.fromLTRB(
                          12,
                          8,
                          12,
                          _bulkMode ? 100 : 40,
                        ),
                        itemCount: sources.length + (_bulkMode ? 0 : 1),
                        separatorBuilder: (_, _) => const SizedBox(height: 2),
                        itemBuilder: (context, i) {
                          if (!_bulkMode && i == 0) {
                            return _buildAiHeroBanner(context);
                          }
                          final idx = _bulkMode ? i : i - 1;
                          return _buildTile(context, sources[idx]);
                        },
                      ),
              ),
            ],
          );
        },
      ),
      bottomNavigationBar: _bulkMode ? _bulkBar(context) : null,
    );
  }

  Widget _buildSearchBar(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
      child: TextField(
        controller: _searchCtrl,
        onChanged: _onQueryChanged,
        onSubmitted: (_) => FocusScope.of(context).unfocus(),
        textInputAction: TextInputAction.search,
        decoration: InputDecoration(
          hintText: '搜索书名 / 域名',
          isDense: true,
          prefixIcon: const Icon(Icons.search_rounded, size: 20),
          suffixIcon: _searchCtrl.text.isEmpty
              ? null
              : IconButton(
                  tooltip: '清除搜索',
                  icon: const Icon(Icons.close_rounded, size: 18),
                  onPressed: () {
                    _searchDebounce?.cancel();
                    _searchCtrl.clear();
                    setState(() {});
                  },
                ),
          filled: true,
          fillColor: scheme.surfaceContainerHighest.withValues(alpha: .45),
          contentPadding: const EdgeInsets.symmetric(vertical: 10),
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(14),
            borderSide: BorderSide.none,
          ),
        ),
      ),
    );
  }

  Widget _buildFilterChips(BuildContext context) {
    final groups = store.distinctGroups.take(15).toList();
    final pinnedCount = store.pinnedUrls
        .where((u) => store.byUrl(u) != null)
        .length;
    Widget chip(String tag, String label) => Padding(
      padding: const EdgeInsets.only(right: 6),
      child: ChoiceChip(
        selected: _filterTag == tag,
        label: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 112),
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 11.5),
          ),
        ),
        visualDensity: VisualDensity.compact,
        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
        onSelected: (_) => setState(() => _filterTag = tag),
      ),
    );
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.fromLTRB(12, 2, 12, 6),
      child: Row(
        children: [
          chip('all', '全部 (${store.sources.length})'),
          chip('enabled', '已启用 (${store.enabledCount})'),
          chip(
            'disabled',
            '已停用 (${store.sources.length - store.enabledCount})',
          ),
          if (pinnedCount > 0) chip('pinned', '置顶 ($pinnedCount)'),
          for (final g in groups) chip('group:$g', g),
        ],
      ),
    );
  }

  Widget _buildNoMatch(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.search_off_rounded,
              size: 40,
              color: scheme.onSurfaceVariant,
            ),
            const SizedBox(height: 10),
            Text(
              '没有匹配「${_searchCtrl.text.trim()}」的书源',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13, color: scheme.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }

  PreferredSizeWidget _appBar(BuildContext context) {
    if (_bulkMode) {
      // 全选只管当前可见的书源；换成别的关键词后，之前的选中项保留。
      final visible = _visibleSources();
      final allSelected =
          visible.isNotEmpty &&
          visible.every((s) => _selected.contains(s.bookSourceUrl));
      return AppBar(
        leading: IconButton(
          icon: const Icon(Icons.close_rounded),
          tooltip: '退出批量管理',
          onPressed: () => setState(() {
            _bulkMode = false;
            _selected.clear();
          }),
        ),
        title: Text(
          visible.length == store.sources.length
              ? '已选 ${_selected.length} / ${store.sources.length}'
              : '已选 ${_selected.length} · 可见 ${visible.length} / '
                    '${store.sources.length}',
        ),
        actions: [
          TextButton(
            onPressed: () => setState(() {
              if (allSelected) {
                _selected.clear();
              } else {
                _selected
                  ..clear()
                  ..addAll(visible.map((s) => s.bookSourceUrl));
              }
            }),
            child: Text(allSelected ? '取消全选' : '全选'),
          ),
        ],
      );
    }
    const compactConstraints = BoxConstraints(minWidth: 34, minHeight: 34);
    const compactPadding = EdgeInsets.symmetric(horizontal: 5);
    return AppBar(
      titleSpacing: 0,
      title: const Text('书源管理', maxLines: 1),
      actions: [
        IconButton(
          tooltip: '正文净化规则',
          visualDensity: VisualDensity.compact,
          padding: compactPadding,
          constraints: compactConstraints,
          icon: const Icon(Icons.auto_fix_high_rounded, size: 21),
          onPressed: () => Navigator.of(
            context,
          ).push(MaterialPageRoute(builder: (_) => const ReplaceRulesPage())),
        ),
        IconButton(
          tooltip: '书源调试 / AI 写源',
          visualDensity: VisualDensity.compact,
          padding: compactPadding,
          constraints: compactConstraints,
          icon: const Icon(Icons.bug_report_outlined, size: 21),
          onPressed: () => Navigator.of(context).push(
            MaterialPageRoute(
              builder: (_) =>
                  SourceDebuggerPage(store: store, prefs: widget.prefs),
            ),
          ),
        ),
        IconButton(
          tooltip: '书源体检',
          visualDensity: VisualDensity.compact,
          padding: compactPadding,
          constraints: compactConstraints,
          icon: const Icon(Icons.health_and_safety_outlined, size: 21),
          onPressed: () => Navigator.of(context).push(
            MaterialPageRoute(builder: (_) => SourceHealthPage(store: store)),
          ),
        ),
        IconButton(
          tooltip: '批量管理',
          visualDensity: VisualDensity.compact,
          padding: compactPadding,
          constraints: compactConstraints,
          onPressed: () => setState(() {
            _bulkMode = true;
            _selected.clear();
          }),
          icon: const Icon(Icons.checklist_rounded, size: 21),
        ),
        IconButton(
          tooltip: '导出书源',
          visualDensity: VisualDensity.compact,
          padding: compactPadding,
          constraints: compactConstraints,
          onPressed: () => _export(context),
          icon: const Icon(Icons.ios_share_rounded, size: 21),
        ),
        IconButton(
          tooltip: '导入书源',
          visualDensity: VisualDensity.compact,
          padding: compactPadding,
          constraints: compactConstraints,
          onPressed: () => _showImportSheet(context),
          icon: const Icon(Icons.add_rounded, size: 22),
        ),
        const SizedBox(width: 4),
      ],
    );
  }

  Widget _buildTile(BuildContext context, BookSource s) {
    final scheme = Theme.of(context).colorScheme;
    final chosen = _selected.contains(s.bookSourceUrl);
    return Card(
      elevation: 0,
      color: chosen
          ? scheme.primary.withValues(alpha: .12)
          : scheme.surfaceContainerHighest.withValues(alpha: .45),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      child: ListTile(
        leading: _bulkMode
            ? Icon(
                chosen
                    ? Icons.check_circle_rounded
                    : Icons.radio_button_unchecked_rounded,
                color: chosen ? scheme.primary : scheme.onSurfaceVariant,
              )
            : CircleAvatar(
                backgroundColor: scheme.primary.withValues(alpha: .18),
                child: Text(
                  s.bookSourceName.characters.first,
                  style: TextStyle(
                    color: scheme.primary,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
        title: Row(
          children: [
            if (store.isPinned(s.bookSourceUrl)) ...[
              Icon(Icons.push_pin_rounded, size: 14, color: scheme.primary),
              const SizedBox(width: 4),
            ],
            Flexible(
              child: Text(
                s.bookSourceName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
        subtitle: Text(
          [
            _hostOf(s.bookSourceUrl),
            if ((s.bookSourceGroup ?? '').isNotEmpty) s.bookSourceGroup!,
            if (s.searchUrl == null) '（未配置搜索）',
          ].join(' · '),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 12),
        ),
        trailing: _bulkMode
            ? null
            : Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if ((s.loginUrl ?? '').trim().isNotEmpty)
                    IconButton(
                      tooltip: '登录书源',
                      icon: const Icon(Icons.login_rounded, size: 20),
                      onPressed: () {
                        Navigator.of(context).push(
                          MaterialPageRoute(
                            builder: (_) => SourceLoginPage(source: s),
                          ),
                        );
                      },
                    ),
                  Switch(
                    value: s.enabled,
                    onChanged: (v) => store.setEnabled(s.bookSourceUrl, v),
                  ),
                  IconButton(
                    tooltip: '删除',
                    icon: const Icon(Icons.delete_outline_rounded, size: 20),
                    onPressed: () => _confirmDelete(
                      context,
                      s.bookSourceUrl,
                      s.bookSourceName,
                    ),
                  ),
                ],
              ),
        onTap: () {
          if (_bulkMode) {
            setState(() {
              if (chosen) {
                _selected.remove(s.bookSourceUrl);
              } else {
                _selected.add(s.bookSourceUrl);
              }
            });
          } else {
            _showDetail(context, s.bookSourceUrl);
          }
        },
        onLongPress: () {
          if (!_bulkMode) {
            setState(() {
              _bulkMode = true;
              _selected
                ..clear()
                ..add(s.bookSourceUrl);
            });
          }
        },
      ),
    );
  }

  /// 底部批量操作栏：启用 / 停用 / 删除（作用于已选条目）。
  Widget _bulkBar(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final enabled = _selected.isNotEmpty;
    return SafeArea(
      child: Container(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
        decoration: BoxDecoration(
          color: scheme.surface,
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: .08),
              blurRadius: 12,
              offset: const Offset(0, -3),
            ),
          ],
        ),
        child: Row(
          children: [
            Expanded(
              child: OutlinedButton.icon(
                onPressed: enabled ? () => _bulkSetEnabled(true) : null,
                icon: const Icon(Icons.toggle_on_rounded, size: 20),
                label: const Text('启用'),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: OutlinedButton.icon(
                onPressed: enabled ? () => _bulkSetEnabled(false) : null,
                icon: const Icon(Icons.toggle_off_rounded, size: 20),
                label: const Text('停用'),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: FilledButton.icon(
                onPressed: enabled ? () => _bulkDelete() : null,
                icon: const Icon(Icons.delete_sweep_rounded, size: 20),
                label: const Text('删除'),
              ),
            ),
          ],
        ),
      ),
    );
  }

  void _bulkSetEnabled(bool value) {
    final n = store.setEnabledAll(_selected, value);
    _snack(value ? '已启用 $n 个书源' : '已停用 $n 个书源');
    setState(_selected.clear);
  }

  Future<void> _bulkDelete() async {
    final count = _selected.length;
    final visibleUrls = {for (final s in _visibleSources()) s.bookSourceUrl};
    final hidden = _selected.where((u) => !visibleUrls.contains(u)).length;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('批量删除'),
        content: Text(
          hidden == 0
              ? '确定删除已选的 $count 个书源吗？此操作不可撤销。'
              : '确定删除已选的 $count 个书源吗？其中 $hidden 个不在当前搜索结果里，'
                    '删除后同样不可恢复。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    final n = store.removeMany(_selected);
    setState(() {
      _selected.clear();
      // 删空后自动退出批量模式
      if (store.sources.isEmpty) _bulkMode = false;
    });
    _snack('已删除 $n 个书源');
  }

  void _snack(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  static String _hostOf(String url) {
    try {
      return Uri.parse(url).host;
    } catch (_) {
      return url;
    }
  }

  /// 书源详情（底部弹层）：完整信息 + 单源操作（访问 / 复制 / 删除）。
  void _showDetail(BuildContext context, String url) {
    final s = store.byUrl(url);
    if (s == null) return;
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (ctx) => SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                s.bookSourceName,
                style: const TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.w800,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                s.enabled ? '已启用' : '已停用',
                style: TextStyle(
                  fontSize: 12,
                  color: s.enabled
                      ? Theme.of(ctx).colorScheme.primary
                      : Theme.of(ctx).colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 10),
              _kv(ctx, '地址', s.bookSourceUrl),
              if ((s.bookSourceGroup ?? '').isNotEmpty)
                _kv(ctx, '分组', s.bookSourceGroup!),
              if ((s.loginUrl ?? '').trim().isNotEmpty)
                _kv(ctx, '登录地址', s.loginUrl!),
              _kv(ctx, '搜索', s.searchUrl ?? '（未配置）'),
              _kv(ctx, '并发率', s.concurrentRate ?? '不限'),
              _kv(ctx, '评论', s.bookSourceComment ?? '（无）'),
              const SizedBox(height: 12),
              // ---- 单源操作 ----
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  FilledButton.icon(
                    onPressed: () async {
                      final ok = await launchUrlString(s.bookSourceUrl);
                      if (!ctx.mounted || ok) return;
                      ScaffoldMessenger.of(ctx).showSnackBar(
                        const SnackBar(content: Text('没有找到可用的浏览器')),
                      );
                    },
                    icon: const Icon(Icons.public_rounded, size: 18),
                    label: const Text('访问网站'),
                  ),
                  OutlinedButton.icon(
                    onPressed: () {
                      Navigator.pop(ctx);
                      Navigator.of(context).push(
                        MaterialPageRoute(
                          builder: (_) => SourceLoginPage(source: s),
                        ),
                      );
                    },
                    icon: const Icon(Icons.login_rounded, size: 18),
                    label: const Text('登录 / Cookie'),
                  ),
                  OutlinedButton.icon(
                    onPressed: () {
                      Navigator.pop(ctx);
                      Navigator.of(context).push(
                        MaterialPageRoute(
                          builder: (_) => SourceDebuggerPage(
                            store: store,
                            initialSource: s,
                            prefs: widget.prefs,
                          ),
                        ),
                      );
                    },
                    icon: const Icon(Icons.bug_report_outlined, size: 18),
                    label: const Text('调试此源'),
                  ),
                  OutlinedButton.icon(
                    onPressed: () {
                      Clipboard.setData(ClipboardData(text: s.bookSourceUrl));
                      ScaffoldMessenger.of(ctx)
                          .showSnackBar(const SnackBar(content: Text('地址已复制')));
                    },
                    icon: const Icon(Icons.copy_rounded, size: 18),
                    label: const Text('复制地址'),
                  ),
                  OutlinedButton.icon(
                    onPressed: () {
                      store.setEnabled(s.bookSourceUrl, !s.enabled);
                      Navigator.pop(ctx);
                    },
                    icon: Icon(
                      s.enabled
                          ? Icons.toggle_off_rounded
                          : Icons.toggle_on_rounded,
                      size: 18,
                    ),
                    label: Text(s.enabled ? '停用' : '启用'),
                  ),
                  OutlinedButton.icon(
                    onPressed: () {
                      Navigator.pop(ctx);
                      _confirmDelete(ctx, s.bookSourceUrl, s.bookSourceName);
                    },
                    icon: const Icon(Icons.delete_outline_rounded, size: 18),
                    label: const Text('删除'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _kv(BuildContext ctx, String k, String v) => Padding(
    padding: const EdgeInsets.only(bottom: 6),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 64,
          child: Text(
            k,
            style: TextStyle(
              fontSize: 12.5,
              color: Theme.of(ctx).colorScheme.onSurfaceVariant,
            ),
          ),
        ),
        Expanded(
          child: SelectableText(v, style: const TextStyle(fontSize: 12.5)),
        ),
      ],
    ),
  );

  Future<void> _confirmDelete(
    BuildContext context,
    String url,
    String name,
  ) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除书源'),
        content: Text('确定删除「$name」吗？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok == true) store.remove(url);
  }

  // ---------- 导入 / 导出 ----------

  /// 导出全部书源。
  ///
  /// 小数据（≤ 200KB）复制到剪贴板；更大的数据（书源很多时 JSON 可达数 MB，
  /// 超出 Android 剪贴板 ~1MB 上限）自动保存为文件。无论成败都有明确提示
  /// （旧实现把大 JSON 塞剪贴板抛异常、且无捕获 → 点击"没反应"）。
  Future<void> _export(BuildContext context) async {
    final messenger = ScaffoldMessenger.of(context);
    if (store.sources.isEmpty) {
      messenger.showSnackBar(const SnackBar(content: Text('还没有书源可导出')));
      return;
    }
    final json = store.exportJson();
    try {
      final result = await exportSourcesJson(
        json,
        copyToClipboard: (text) => Clipboard.setData(ClipboardData(text: text)),
      );
      final text = result.savedToFile
          ? '书源较多（${formatBytes(result.byteLength)}），'
                '已保存到文件：\n${result.path}'
          : '已复制全部书源 JSON 到剪贴板';
      messenger.showSnackBar(
        SnackBar(content: Text(text), duration: const Duration(seconds: 4)),
      );
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('导出失败：$e')));
    }
  }

  void _showImportSheet(BuildContext context) {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      constraints: BoxConstraints(
        maxHeight: MediaQuery.sizeOf(context).height * 0.85,
      ),
      builder: (sheetCtx) => SafeArea(
        top: false,
        child: SingleChildScrollView(
          padding: const EdgeInsets.only(bottom: 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Padding(
                padding: EdgeInsets.only(bottom: 6),
                child: Text(
                  '导入书源',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800),
                ),
              ),
              ListTile(
                leading: Icon(
                  Icons.assignment_returned_outlined,
                  color: Theme.of(context).colorScheme.primary,
                ),
                title: const Text('剪贴板一键识别导入'),
                subtitle: const Text('直接读取剪贴板中的 JSON 或订阅链接（支持千源大包不卡顿）'),
                onTap: () {
                  Navigator.pop(sheetCtx);
                  _importFromClipboard(context);
                },
              ),
              ListTile(
                leading: Icon(
                  Icons.auto_awesome_rounded,
                  color: Theme.of(context).colorScheme.primary,
                ),
                title: const Text('AI 从网址一键写源'),
                subtitle: const Text('贴入小说网站链接，AI 自动解析验证并导入'),
                onTap: () {
                  Navigator.pop(sheetCtx);
                  _openAiStudio(context);
                },
              ),
              ListTile(
                leading: const Icon(Icons.content_paste_rounded),
                title: const Text('粘贴导入'),
                subtitle: const Text('支持阅读 3.0 格式的书源 JSON（数组或单个对象）'),
                onTap: () {
                  Navigator.pop(sheetCtx);
                  _importFromPaste(context);
                },
              ),
              ListTile(
                leading: const Icon(Icons.upload_file_rounded),
                title: const Text('从文件导入'),
                subtitle: const Text('选择 .json / .txt / .zip 文件'),
                onTap: () {
                  Navigator.pop(sheetCtx);
                  _importFromFile(context);
                },
              ),
              ListTile(
                leading: const Icon(Icons.link_rounded),
                title: const Text('从订阅链接导入'),
                subtitle: const Text('从网络地址获取书源 JSON'),
                onTap: () {
                  Navigator.pop(sheetCtx);
                  _importFromUrl(context);
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _report(BuildContext context, SourceImportReport r) {
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(r.summary)));
  }

  Future<void> _previewAndImport(
    BuildContext context,
    String rawText, {
    String title = '导入书源预览',
    String? subscriptionUrlToSave,
  }) async {
    final messenger = ScaffoldMessenger.of(context);
    messenger.showSnackBar(
      const SnackBar(content: Text('正在解析书源…'), duration: Duration(seconds: 1)),
    );
    final preview = await SourceStore.parseTextAsync(rawText);
    if (!context.mounted) return;
    if (!preview.ok) {
      _report(
        context,
        SourceImportReport(
          invalid: preview.invalidCount,
          error: preview.error ?? '未解析到有效书源',
        ),
      );
      return;
    }
    final report = await showSourceImportPreviewSheet(
      context,
      store: store,
      preview: preview,
      title: title,
    );
    if (!context.mounted || report == null) return;
    if (subscriptionUrlToSave != null && subscriptionUrlToSave.isNotEmpty) {
      final host = _hostOf(subscriptionUrlToSave);
      store.saveSubscription(
        SourceSubscription(
          url: subscriptionUrlToSave,
          name: host,
          lastCount: preview.items.length,
          lastUpdated: DateTime.now(),
        ),
      );
    }
    _report(context, report);
  }

  Future<void> _importFromClipboard(BuildContext context) async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = (data?.text ?? '').trim();
    if (!context.mounted) return;
    if (text.isEmpty) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('剪贴板为空，请先复制书源 JSON 或订阅链接')));
      return;
    }
    if (looksLikeSubscriptionLink(text)) {
      await _fetchAndPreviewUrl(context, subscriptionUrl(text));
      return;
    }
    await _previewAndImport(context, text, title: '剪贴板书源预览');
  }

  Future<void> _importFromPaste(BuildContext context) async {
    final controller = TextEditingController();
    final text = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('粘贴书源 JSON'),
        content: TextField(
          controller: controller,
          maxLines: 8,
          decoration: const InputDecoration(
            hintText: '在此粘贴书源 JSON…（大包建议直接用「剪贴板一键识别」）',
            border: OutlineInputBorder(),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, controller.text),
            child: const Text('下一步'),
          ),
        ],
      ),
    );
    if (text == null || text.trim().isEmpty || !context.mounted) return;
    await _previewAndImport(context, text, title: '粘贴书源预览');
  }

  Future<void> _importFromFile(BuildContext context) async {
    final picked = await Navigator.of(context).push<List<String>>(
      MaterialPageRoute(
        // 用「书源文件」模式：书源是 .json（该模式同时允许 .txt）
        builder: (_) => const FolderPickerPage(mode: PickerMode.sourceFiles),
      ),
    );
    if (picked == null || picked.isEmpty || !context.mounted) return;
    if (picked.length == 1) {
      try {
        final raw = await SourceStore.readSourceFileText(picked.single);
        if (!context.mounted) return;
        await _previewAndImport(
          context,
          raw,
          title: picked.single.split(RegExp(r'[/\\]')).last,
        );
      } catch (e) {
        if (!context.mounted) return;
        _report(context, SourceImportReport(error: '读取文件失败：$e'));
      }
      return;
    }
    var added = 0, updated = 0, invalid = 0;
    String? error;
    for (final path in picked) {
      try {
        final raw = await SourceStore.readSourceFileText(path);
        final preview = await SourceStore.parseTextAsync(raw);
        invalid += preview.invalidCount;
        if (!preview.ok) {
          error ??= preview.error;
          continue;
        }
        final res = store.addAll(preview.items);
        added += res.added;
        updated += res.updated;
      } catch (e) {
        error ??= '读取文件失败：$e';
      }
    }
    if (!context.mounted) return;
    _report(
      context,
      SourceImportReport(
        added: added,
        updated: updated,
        invalid: invalid,
        error: added + updated > 0 ? null : error,
      ),
    );
  }

  void _openAiStudio(BuildContext context) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => SourceDebuggerPage(
          store: store,
          prefs: widget.prefs,
          initialTab: 1,
        ),
      ),
    );
  }

  Widget _buildAiHeroBanner(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Card(
      elevation: 0,
      margin: const EdgeInsets.only(bottom: 8),
      color: scheme.primaryContainer.withValues(alpha: 0.42),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(18),
        side: BorderSide(color: scheme.primary.withValues(alpha: 0.25)),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(18),
        onTap: () => _openAiStudio(context),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 12, 12, 12),
          child: Row(
            children: [
              CircleAvatar(
                backgroundColor: scheme.primary.withValues(alpha: 0.16),
                child: Icon(Icons.auto_awesome_rounded, color: scheme.primary),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'AI 一键写源',
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '放入小说网站链接，自动取证、4 阶段实测并导入',
                      style: TextStyle(
                        fontSize: 12,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              FilledButton.tonal(
                onPressed: () => _openAiStudio(context),
                child: const Text('立即写源'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _fetchAndPreviewUrl(BuildContext context, String url) async {
    final messenger = ScaffoldMessenger.of(context);
    messenger.showSnackBar(const SnackBar(content: Text('正在获取订阅…')));
    final client = SourceHttpClient(allowBadCertificates: true);
    try {
      final resolvedUrl = subscriptionUrl(url);
      final resp = await client.get(
        resolvedUrl,
        timeout: const Duration(seconds: 25),
        retries: 1,
      );
      if (!resp.ok) throw SourceHttpException('HTTP ${resp.statusCode}');
      if (!context.mounted) return;
      await _previewAndImport(
        context,
        resp.body,
        title: '订阅源预览 · ${_hostOf(resolvedUrl)}',
        subscriptionUrlToSave: resolvedUrl,
      );
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('获取失败：$e')));
    } finally {
      client.close();
    }
  }

  Future<void> _importFromUrl(BuildContext context) async {
    final controller = TextEditingController();
    final url = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('从订阅链接导入'),
        content: SizedBox(
          width: double.maxFinite,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextField(
                controller: controller,
                keyboardType: TextInputType.url,
                decoration: const InputDecoration(
                  hintText: 'https://…（书源 JSON 的直链）',
                  border: OutlineInputBorder(),
                ),
              ),
              if (store.subscriptions.isNotEmpty) ...[
                const SizedBox(height: 12),
                const Text(
                  '已保存的订阅（点击直接刷新）',
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 4),
                Flexible(
                  child: ListView.builder(
                    shrinkWrap: true,
                    itemCount: store.subscriptions.length,
                    itemBuilder: (_, i) {
                      final sub = store.subscriptions[i];
                      return ListTile(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        title: Text(
                          sub.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 13),
                        ),
                        subtitle: Text(
                          '${sub.lastCount} 个源 · ${sub.url}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 11),
                        ),
                        trailing: IconButton(
                          tooltip: '移除订阅',
                          icon: const Icon(Icons.close_rounded, size: 17),
                          onPressed: () {
                            store.removeSubscription(sub.url);
                            Navigator.pop(ctx);
                          },
                        ),
                        onTap: () => Navigator.pop(ctx, sub.url),
                      );
                    },
                  ),
                ),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, controller.text.trim()),
            child: const Text('获取'),
          ),
        ],
      ),
    );
    if (url == null || url.isEmpty || !context.mounted) return;
    await _fetchAndPreviewUrl(context, url);
  }
}

class _EmptyView extends StatelessWidget {
  const _EmptyView({required this.onImport, required this.onAiStudio});

  final VoidCallback onImport;
  final VoidCallback onAiStudio;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const PetalLogo(size: 64),
            const SizedBox(height: 18),
            const Text(
              '还没有书源',
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.w900),
            ),
            const SizedBox(height: 8),
            Text(
              '导入「阅读 3.0」格式的书源，或使用 AI 工坊一键生成\n就能在这里搜索网络上的小说',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 13,
                height: 1.6,
                color: scheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 20),
            Wrap(
              spacing: 10,
              runSpacing: 10,
              alignment: WrapAlignment.center,
              children: [
                FilledButton.icon(
                  onPressed: onImport,
                  icon: const Icon(Icons.add_rounded),
                  label: const Text('导入书源'),
                ),
                OutlinedButton.icon(
                  onPressed: onAiStudio,
                  icon: const Icon(Icons.auto_awesome_outlined),
                  label: const Text('AI 智能写源'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
