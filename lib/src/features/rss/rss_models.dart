import 'dart:convert';

/// RSS 订阅源模型（兼容 Legado 3.0 `rssSources.json`）。
class RssSource {
  const RssSource({
    required this.sourceUrl,
    required this.sourceName,
    this.sourceIcon = '',
    this.sourceGroup = '',
    this.sortUrl = '',
    this.ruleArticles = '',
    this.ruleTitle = '',
    this.ruleLink = '',
    this.rulePubDate = '',
    this.ruleDescription = '',
    this.ruleImage = '',
    this.ruleContent = '',
    this.enabled = true,
    this.customOrder = 0,
    this.rawJson = const {},
  });

  final String sourceUrl;
  final String sourceName;
  final String sourceIcon;
  final String sourceGroup;
  final String sortUrl;
  final String ruleArticles;
  final String ruleTitle;
  final String ruleLink;
  final String rulePubDate;
  final String ruleDescription;
  final String ruleImage;
  final String ruleContent;
  final bool enabled;
  final int customOrder;
  final Map<String, dynamic> rawJson;

  bool get hasCustomRules => ruleArticles.trim().isNotEmpty;

  RssSource copyWith({bool? enabled}) => RssSource(
    sourceUrl: sourceUrl,
    sourceName: sourceName,
    sourceIcon: sourceIcon,
    sourceGroup: sourceGroup,
    sortUrl: sortUrl,
    ruleArticles: ruleArticles,
    ruleTitle: ruleTitle,
    ruleLink: ruleLink,
    rulePubDate: rulePubDate,
    ruleDescription: ruleDescription,
    ruleImage: ruleImage,
    ruleContent: ruleContent,
    enabled: enabled ?? this.enabled,
    customOrder: customOrder,
    rawJson: rawJson,
  );

  factory RssSource.fromJson(Map<String, dynamic> json) => RssSource(
    sourceUrl: (json['sourceUrl'] ?? '').toString().trim(),
    sourceName: (json['sourceName'] ?? '未命名订阅').toString().trim(),
    sourceIcon: (json['sourceIcon'] ?? '').toString(),
    sourceGroup: (json['sourceGroup'] ?? '').toString(),
    sortUrl: (json['sortUrl'] ?? '').toString(),
    ruleArticles: (json['ruleArticles'] ?? '').toString(),
    ruleTitle: (json['ruleTitle'] ?? '').toString(),
    ruleLink: (json['ruleLink'] ?? '').toString(),
    rulePubDate: (json['rulePubDate'] ?? '').toString(),
    ruleDescription: (json['ruleDescription'] ?? '').toString(),
    ruleImage: (json['ruleImage'] ?? '').toString(),
    ruleContent: (json['ruleContent'] ?? '').toString(),
    enabled: json['enabled'] == null
        ? true
        : (json['enabled'] == true || json['enabled'] == 1),
    customOrder: (json['customOrder'] as num?)?.toInt() ?? 0,
    rawJson: Map<String, dynamic>.from(json),
  );

  Map<String, dynamic> toJson() => {
    ...rawJson,
    'sourceUrl': sourceUrl,
    'sourceName': sourceName,
    'sourceIcon': sourceIcon,
    'sourceGroup': sourceGroup,
    'sortUrl': sortUrl,
    if (ruleArticles.isNotEmpty) 'ruleArticles': ruleArticles,
    if (ruleTitle.isNotEmpty) 'ruleTitle': ruleTitle,
    if (ruleLink.isNotEmpty) 'ruleLink': ruleLink,
    if (rulePubDate.isNotEmpty) 'rulePubDate': rulePubDate,
    if (ruleDescription.isNotEmpty) 'ruleDescription': ruleDescription,
    if (ruleImage.isNotEmpty) 'ruleImage': ruleImage,
    if (ruleContent.isNotEmpty) 'ruleContent': ruleContent,
    'enabled': enabled,
    'customOrder': customOrder,
  };

  factory RssSource.fromRow(Map<String, Object?> row) {
    final raw = (row['raw_json'] ?? '{}').toString();
    Map<String, dynamic> decoded = {};
    try {
      decoded = Map<String, dynamic>.from(jsonDecode(raw) as Map);
    } catch (_) {}
    decoded['sourceUrl'] = row['source_url'] ?? decoded['sourceUrl'];
    decoded['sourceName'] = row['source_name'] ?? decoded['sourceName'];
    decoded['enabled'] = (row['enabled'] as num? ?? 1).toInt() != 0;
    decoded['customOrder'] = (row['custom_order'] as num? ?? 0).toInt();
    return RssSource.fromJson(decoded);
  }

  Map<String, Object?> toRow() => {
    'source_url': sourceUrl,
    'source_name': sourceName,
    'source_icon': sourceIcon,
    'source_group': sourceGroup,
    'raw_json': jsonEncode(toJson()),
    'enabled': enabled ? 1 : 0,
    'custom_order': customOrder,
  };

  static List<RssSource> listFromJsonText(String raw) {
    final text = raw.trim().replaceFirst('\uFEFF', '');
    if (text.isEmpty) return const [];
    final decoded = jsonDecode(text);
    final list = decoded is List ? decoded : [decoded];
    return [
      for (final item in list)
        if (item is Map && (item['sourceUrl']?.toString().isNotEmpty ?? false))
          RssSource.fromJson(Map<String, dynamic>.from(item)),
    ];
  }
}

class RssArticle {
  const RssArticle({
    required this.origin,
    required this.title,
    required this.link,
    this.pubDate = '',
    this.description = '',
    this.content = '',
    this.image = '',
  });

  final String origin;
  final String title;
  final String link;
  final String pubDate;
  final String description;
  final String content;
  final String image;
}

class RssStar {
  const RssStar({
    required this.origin,
    required this.link,
    required this.title,
    this.pubDate = '',
    this.image = '',
    this.group = '默认',
    required this.starTime,
  });

  final String origin;
  final String link;
  final String title;
  final String pubDate;
  final String image;
  final String group;
  final int starTime;

  factory RssStar.fromJson(Map<String, dynamic> json) => RssStar(
    origin: (json['origin'] ?? '').toString(),
    link: (json['link'] ?? '').toString(),
    title: (json['title'] ?? '').toString(),
    pubDate: (json['pubDate'] ?? '').toString(),
    image: (json['image'] ?? '').toString(),
    group: (json['group'] ?? '默认').toString(),
    starTime:
        (json['starTime'] as num?)?.toInt() ??
        DateTime.now().millisecondsSinceEpoch,
  );

  Map<String, dynamic> toJson() => {
    'origin': origin,
    'link': link,
    'title': title,
    'pubDate': pubDate,
    'image': image,
    'group': group,
    'starTime': starTime,
  };

  factory RssStar.fromRow(Map<String, Object?> row) => RssStar(
    origin: (row['origin'] ?? '').toString(),
    link: (row['link'] ?? '').toString(),
    title: (row['title'] ?? '').toString(),
    pubDate: (row['pub_date'] ?? '').toString(),
    image: (row['image'] ?? '').toString(),
    group: (row['group_name'] ?? '默认').toString(),
    starTime: (row['star_time'] as num?)?.toInt() ?? 0,
  );

  Map<String, Object?> toRow() => {
    'origin': origin,
    'link': link,
    'title': title,
    'pub_date': pubDate,
    'image': image,
    'group_name': group,
    'star_time': starTime,
  };
}
