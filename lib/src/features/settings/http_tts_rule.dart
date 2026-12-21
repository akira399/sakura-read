import 'dart:convert';

/// HTTP TTS 语音规则（兼容 Legado 3.0 `httpTTS.json`）。
class HttpTtsRule {
  const HttpTtsRule({
    required this.id,
    required this.name,
    required this.url,
    this.contentType = 'audio/mpeg',
    this.concurrentRate = '',
    this.header = '',
    this.enabled = true,
  });

  final String id;
  final String name;
  final String url;
  final String contentType;
  final String concurrentRate;
  final String header;
  final bool enabled;

  HttpTtsRule copyWith({
    String? id,
    String? name,
    String? url,
    String? contentType,
    String? concurrentRate,
    String? header,
    bool? enabled,
  }) => HttpTtsRule(
    id: id ?? this.id,
    name: name ?? this.name,
    url: url ?? this.url,
    contentType: contentType ?? this.contentType,
    concurrentRate: concurrentRate ?? this.concurrentRate,
    header: header ?? this.header,
    enabled: enabled ?? this.enabled,
  );

  /// 渲染实际音频请求 URL。
  String buildUrl(String text, {double speed = 1.0}) {
    final encoded = Uri.encodeComponent(text);
    final spd = (speed * 50).round().clamp(1, 100);
    return url
        .replaceAll('{{speakText}}', encoded)
        .replaceAll('{{java.encodeURI(speakText)}}', encoded)
        .replaceAll('{{speakSpeed}}', '$spd');
  }

  factory HttpTtsRule.fromJson(Map<String, dynamic> json) => HttpTtsRule(
    id: (json['id'] ?? '').toString().trim().isEmpty
        ? 'tts_${DateTime.now().microsecondsSinceEpoch}'
        : json['id'].toString(),
    name: (json['name'] ?? 'HTTP 语音').toString(),
    url: (json['url'] ?? '').toString(),
    contentType: (json['contentType'] ?? 'audio/mpeg').toString(),
    concurrentRate: (json['concurrentRate'] ?? '').toString(),
    header: (json['header'] ?? '').toString(),
    enabled: json['enabled'] == null
        ? true
        : (json['enabled'] == true || json['enabled'] == 1),
  );

  Map<String, dynamic> toJson() => {
    'id': int.tryParse(id) ?? id,
    'name': name,
    'url': url,
    'contentType': contentType,
    'concurrentRate': concurrentRate,
    'header': header,
    'enabled': enabled,
  };

  factory HttpTtsRule.fromRow(Map<String, Object?> row) => HttpTtsRule(
    id: (row['id'] ?? '').toString(),
    name: (row['name'] ?? '').toString(),
    url: (row['url'] ?? '').toString(),
    contentType: (row['content_type'] ?? 'audio/mpeg').toString(),
    concurrentRate: (row['concurrent_rate'] ?? '').toString(),
    header: (row['header'] ?? '').toString(),
    enabled: (row['enabled'] as num? ?? 1).toInt() != 0,
  );

  Map<String, Object?> toRow() => {
    'id': id,
    'name': name,
    'url': url,
    'content_type': contentType,
    'concurrent_rate': concurrentRate,
    'header': header,
    'enabled': enabled ? 1 : 0,
  };

  static List<HttpTtsRule> listFromJsonText(String raw) {
    final text = raw.trim().replaceFirst('\uFEFF', '');
    if (text.isEmpty) return const [];
    final decoded = jsonDecode(text);
    final list = decoded is List ? decoded : [decoded];
    return [
      for (final item in list)
        if (item is Map && (item['url']?.toString().isNotEmpty ?? false))
          HttpTtsRule.fromJson(Map<String, dynamic>.from(item)),
    ];
  }
}
