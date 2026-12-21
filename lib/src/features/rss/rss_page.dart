import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'rss_articles_page.dart';
import 'rss_models.dart';
import 'rss_reader_page.dart';
import 'rss_store.dart';

/// RSS 订阅源管理与列表页（可嵌入发现页 Tab 或单独推入）。
class RssPage extends StatefulWidget {
  const RssPage({super.key, this.embedded = false});

  final bool embedded;

  @override
  State<RssPage> createState() => _RssPageState();
}

class _RssPageState extends State<RssPage> {
  final RssStore _store = RssStore.shared;

  @override
  void initState() {
    super.initState();
    _store.load();
  }

  Future<void> _showAddDialog() async {
    final nameCtrl = TextEditingController();
    final urlCtrl = TextEditingController();
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('添加 RSS 订阅'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: nameCtrl,
              decoration: const InputDecoration(labelText: '订阅名称'),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: urlCtrl,
              decoration: const InputDecoration(
                labelText: 'RSS / Atom 地址',
                hintText: 'https://example.com/feed.xml',
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () async {
              final url = urlCtrl.text.trim();
              if (url.isEmpty) return;
              await _store.upsertSource(
                RssSource(
                  sourceUrl: url,
                  sourceName: nameCtrl.text.trim().isEmpty
                      ? Uri.tryParse(url)?.host ?? '订阅源'
                      : nameCtrl.text.trim(),
                ),
              );
              if (ctx.mounted) Navigator.pop(ctx);
            },
            child: const Text('添加'),
          ),
        ],
      ),
    );
    nameCtrl.dispose();
    urlCtrl.dispose();
  }

  Future<void> _importFromClipboard() async {
    final clip = await Clipboard.getData(Clipboard.kTextPlain);
    final raw = clip?.text?.trim() ?? '';
    if (raw.isEmpty) return;
    try {
      final n = await _store.importSourcesJson(raw);
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('已导入 $n 个 RSS 订阅源')));
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('导入失败：$e')));
      }
    }
  }

  Widget _buildBody() {
    return AnimatedBuilder(
      animation: _store,
      builder: (context, _) {
        final sources = _store.sources;
        final stars = _store.stars;
        return ListView(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 96),
          children: [
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton.icon(
                  onPressed: _showAddDialog,
                  icon: const Icon(Icons.add_rounded, size: 18),
                  label: const Text('添加订阅'),
                ),
                OutlinedButton.icon(
                  onPressed: _importFromClipboard,
                  icon: const Icon(Icons.content_paste_rounded, size: 18),
                  label: const Text('导入 rssSources.json'),
                ),
                if (stars.isNotEmpty)
                  ActionChip(
                    avatar: const Icon(Icons.star_rounded, size: 16),
                    label: Text('我的收藏 (${stars.length})'),
                    onPressed: () {
                      Navigator.of(context).push(
                        MaterialPageRoute(
                          builder: (_) => Scaffold(
                            appBar: AppBar(title: const Text('RSS 收藏')),
                            body: ListView.builder(
                              padding: const EdgeInsets.all(12),
                              itemCount: stars.length,
                              itemBuilder: (_, i) {
                                final s = stars[i];
                                return Card(
                                  child: ListTile(
                                    title: Text(s.title),
                                    subtitle: Text(
                                      s.pubDate.isEmpty ? s.link : s.pubDate,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                    onTap: () => Navigator.of(context).push(
                                      MaterialPageRoute(
                                        builder: (_) => RssReaderPage(
                                          source: RssSource(
                                            sourceUrl: s.origin,
                                            sourceName: '收藏',
                                          ),
                                          article: RssArticle(
                                            origin: s.origin,
                                            link: s.link,
                                            title: s.title,
                                            pubDate: s.pubDate,
                                            image: s.image,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                );
                              },
                            ),
                          ),
                        ),
                      );
                    },
                  ),
              ],
            ),
            const SizedBox(height: 12),
            if (sources.isEmpty)
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(20),
                  child: Column(
                    children: [
                      const Icon(Icons.rss_feed_rounded, size: 36),
                      const SizedBox(height: 8),
                      const Text(
                        '还没有 RSS 订阅源',
                        style: TextStyle(fontWeight: FontWeight.w700),
                      ),
                      const SizedBox(height: 4),
                      const Text(
                        '支持标准 RSS 2.0 / Atom 与阅读 3.0 rssSources.json',
                        textAlign: TextAlign.center,
                        style: TextStyle(fontSize: 12.5),
                      ),
                    ],
                  ),
                ),
              )
            else
              for (final src in sources)
                Card(
                  margin: const EdgeInsets.only(bottom: 8),
                  child: ListTile(
                    leading: const CircleAvatar(
                      child: Icon(Icons.rss_feed_rounded, size: 20),
                    ),
                    title: Text(src.sourceName),
                    subtitle: Text(
                      src.sourceUrl,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 12),
                    ),
                    trailing: IconButton(
                      icon: const Icon(Icons.delete_outline_rounded),
                      onPressed: () => _store.removeSource(src.sourceUrl),
                    ),
                    onTap: () => Navigator.of(context).push(
                      MaterialPageRoute(
                        builder: (_) => RssArticlesPage(source: src),
                      ),
                    ),
                  ),
                ),
          ],
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    if (widget.embedded) return _buildBody();
    return Scaffold(
      appBar: AppBar(title: const Text('RSS 订阅')),
      body: _buildBody(),
    );
  }
}
