import 'package:flutter/material.dart';

import 'rss_models.dart';
import 'rss_reader_page.dart';
import 'rss_service.dart';

class RssArticlesPage extends StatefulWidget {
  const RssArticlesPage({super.key, required this.source});

  final RssSource source;

  @override
  State<RssArticlesPage> createState() => _RssArticlesPageState();
}

class _RssArticlesPageState extends State<RssArticlesPage> {
  final RssService _service = RssService();
  bool _loading = true;
  String? _error;
  List<RssArticle> _articles = const [];

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _service.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final list = await _service.fetchArticles(widget.source);
      if (mounted) setState(() => _articles = list);
    } catch (e) {
      if (mounted) setState(() => _error = '加载失败：$e');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.source.sourceName),
        actions: [
          IconButton(onPressed: _load, icon: const Icon(Icons.refresh_rounded)),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _error != null
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Text(_error!, textAlign: TextAlign.center),
              ),
            )
          : _articles.isEmpty
          ? const Center(child: Text('暂无文章'))
          : RefreshIndicator(
              onRefresh: _load,
              child: ListView.separated(
                padding: const EdgeInsets.all(12),
                itemCount: _articles.length,
                separatorBuilder: (_, _) => const SizedBox(height: 8),
                itemBuilder: (context, i) {
                  final a = _articles[i];
                  return Card(
                    child: ListTile(
                      title: Text(
                        a.title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: Text(
                        a.pubDate.isNotEmpty
                            ? a.pubDate
                            : a.description.replaceAll(RegExp(r'<[^>]+>'), ''),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 12),
                      ),
                      onTap: () => Navigator.of(context).push(
                        MaterialPageRoute(
                          builder: (_) =>
                              RssReaderPage(source: widget.source, article: a),
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
    );
  }
}
