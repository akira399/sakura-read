import 'package:xml/xml.dart';

import '../../source/http_client.dart';
import '../../source/legado_native_engine.dart';
import 'rss_models.dart';

/// RSS 订阅抓取与解析服务（原生 XML 解析 RSS 2.0 / Atom + Legado 自定义规则回退原生引擎）。
class RssService {
  RssService({SourceHttpClient? client})
    : _client = client ?? SourceHttpClient();

  final SourceHttpClient _client;

  void dispose() => _client.close();

  Future<List<RssArticle>> fetchArticles(
    RssSource source, {
    String sortUrl = '',
    int page = 1,
  }) async {
    if (source.hasCustomRules && LegadoNativeEngine.isAvailable) {
      final list = await LegadoNativeEngine.fetchRssArticles(
        source.toJson(),
        sortUrl: sortUrl,
        page: page,
      );
      if (list != null) {
        return [
          for (final m in list)
            RssArticle(
              origin: (m['origin'] ?? source.sourceUrl).toString(),
              title: (m['title'] ?? '').toString(),
              link: (m['link'] ?? '').toString(),
              pubDate: (m['pubDate'] ?? '').toString(),
              description: (m['description'] ?? '').toString(),
              image: (m['image'] ?? '').toString(),
            ),
        ];
      }
    }

    final url = sortUrl.trim().isNotEmpty ? sortUrl.trim() : source.sourceUrl;
    final resp = await _client.get(url);
    if (!resp.ok) throw SourceHttpException('HTTP ${resp.statusCode}');
    return parseFeedXml(resp.body, origin: source.sourceUrl);
  }

  Future<String> fetchContent(RssSource source, RssArticle article) async {
    if (article.content.trim().isNotEmpty) return article.content;
    if (source.ruleContent.trim().isNotEmpty &&
        LegadoNativeEngine.isAvailable) {
      final html = await LegadoNativeEngine.fetchRssContent(
        source.toJson(),
        article.link,
      );
      if (html != null && html.trim().isNotEmpty) return html;
    }
    if (article.description.trim().isNotEmpty) return article.description;
    final resp = await _client.get(article.link);
    return resp.ok ? resp.body : article.description;
  }

  /// 纯函数 XML 解析：支持标准 RSS 2.0 (`<item>`) 与 Atom (`<entry>`)。
  static List<RssArticle> parseFeedXml(
    String xmlText, {
    required String origin,
  }) {
    final doc = XmlDocument.parse(xmlText.trim().replaceFirst('\uFEFF', ''));
    final items = doc.findAllElements('item').toList();
    if (items.isNotEmpty) {
      return [
        for (final item in items)
          RssArticle(
            origin: origin,
            title: _childText(item, 'title'),
            link: _childText(item, 'link'),
            pubDate: _childText(item, 'pubDate'),
            description: _childText(item, 'description'),
            content: _childText(item, 'encoded'),
            image: _firstImage(item),
          ),
      ].where((a) => a.title.isNotEmpty && a.link.isNotEmpty).toList();
    }

    final entries = doc.findAllElements('entry').toList();
    return [
      for (final entry in entries)
        RssArticle(
          origin: origin,
          title: _childText(entry, 'title'),
          link: _atomLink(entry),
          pubDate: _childText(entry, 'updated').isNotEmpty
              ? _childText(entry, 'updated')
              : _childText(entry, 'published'),
          description: _childText(entry, 'summary'),
          content: _childText(entry, 'content'),
        ),
    ].where((a) => a.title.isNotEmpty && a.link.isNotEmpty).toList();
  }

  static String _childText(XmlElement el, String localName) {
    for (final child in el.childElements) {
      if (child.name.local == localName) {
        return child.innerText.trim();
      }
    }
    return '';
  }

  static String _atomLink(XmlElement entry) {
    for (final child in entry.childElements) {
      if (child.name.local == 'link') {
        final href = child.getAttribute('href')?.trim() ?? '';
        if (href.isNotEmpty) return href;
        final txt = child.innerText.trim();
        if (txt.isNotEmpty) return txt;
      }
    }
    return '';
  }

  static String _firstImage(XmlElement item) {
    for (final child in item.childElements) {
      if (child.name.local == 'enclosure') {
        final url = child.getAttribute('url')?.trim() ?? '';
        final type = child.getAttribute('type')?.toLowerCase() ?? '';
        if (url.isNotEmpty && (type.isEmpty || type.startsWith('image/'))) {
          return url;
        }
      }
    }
    final desc = _childText(item, 'description');
    final m = RegExp(
      r'''<img[^>]+src=["']([^"']+)["']''',
      caseSensitive: false,
    ).firstMatch(desc);
    return m?.group(1)?.trim() ?? '';
  }
}
