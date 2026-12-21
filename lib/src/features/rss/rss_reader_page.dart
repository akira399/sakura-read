import 'package:flutter/material.dart';
import 'package:flutter_widget_from_html_core/flutter_widget_from_html_core.dart';

import '../../platform/url_launcher.dart';
import 'rss_models.dart';
import 'rss_service.dart';
import 'rss_store.dart';

class RssReaderPage extends StatefulWidget {
  const RssReaderPage({super.key, required this.source, required this.article});

  final RssSource source;
  final RssArticle article;

  @override
  State<RssReaderPage> createState() => _RssReaderPageState();
}

class _RssReaderPageState extends State<RssReaderPage> {
  final RssService _service = RssService();
  final RssStore _store = RssStore.shared;
  bool _loading = true;
  String _html = '';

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
    try {
      final html = await _service.fetchContent(widget.source, widget.article);
      if (mounted) {
        setState(() {
          _html = html;
          _loading = false;
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _html = widget.article.description;
          _loading = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(
          widget.article.title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        actions: [
          AnimatedBuilder(
            animation: _store,
            builder: (_, _) {
              final starred = _store.isStarred(
                widget.article.origin,
                widget.article.link,
              );
              return IconButton(
                tooltip: starred ? '取消收藏' : '收藏',
                icon: Icon(
                  starred ? Icons.star_rounded : Icons.star_border_rounded,
                ),
                onPressed: () => _store.toggleStar(widget.article),
              );
            },
          ),
          IconButton(
            tooltip: '在浏览器中打开',
            icon: const Icon(Icons.open_in_new_rounded),
            onPressed: () => launchUrlString(widget.article.link),
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : SingleChildScrollView(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    widget.article.title,
                    style: Theme.of(context).textTheme.headlineSmall
                        ?.copyWith(fontWeight: FontWeight.w700),
                  ),
                  if (widget.article.pubDate.isNotEmpty) ...[
                    const SizedBox(height: 6),
                    Text(
                      widget.article.pubDate,
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ],
                  const Divider(height: 24),
                  HtmlWidget(_html.isEmpty ? '<p>暂无正文内容</p>' : _html),
                ],
              ),
            ),
    );
  }
}
