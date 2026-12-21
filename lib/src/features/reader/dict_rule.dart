import 'dart:convert';

/// 字典规则模型（兼容 Legado 3.0 `dictRules.json`）。
class DictRule {
  const DictRule({
    required this.id,
    required this.name,
    required this.urlRule,
    this.showRule = '',
    this.enabled = true,
    this.sortNumber = 0,
  });

  final String id;
  final String name;
  final String urlRule;
  final String showRule;
  final bool enabled;
  final int sortNumber;

  DictRule copyWith({
    String? id,
    String? name,
    String? urlRule,
    String? showRule,
    bool? enabled,
    int? sortNumber,
  }) => DictRule(
    id: id ?? this.id,
    name: name ?? this.name,
    urlRule: urlRule ?? this.urlRule,
    showRule: showRule ?? this.showRule,
    enabled: enabled ?? this.enabled,
    sortNumber: sortNumber ?? this.sortNumber,
  );

  factory DictRule.fromJson(Map<String, dynamic> json) {
    final name = (json['name'] ?? '字典').toString().trim();
    final rawId = (json['id'] ?? name).toString().trim();
    return DictRule(
      id: rawId.isEmpty
          ? 'dict_${DateTime.now().microsecondsSinceEpoch}'
          : rawId,
      name: name.isEmpty ? '字典' : name,
      urlRule: (json['urlRule'] ?? '').toString(),
      showRule: (json['showRule'] ?? '').toString(),
      enabled: json['enabled'] == null
          ? true
          : (json['enabled'] == true || json['enabled'] == 1),
      sortNumber: (json['sortNumber'] as num?)?.toInt() ?? 0,
    );
  }

  Map<String, dynamic> toJson() => {
    'name': name,
    'urlRule': urlRule,
    'showRule': showRule,
    'enabled': enabled,
    'sortNumber': sortNumber,
  };

  factory DictRule.fromRow(Map<String, Object?> row) => DictRule(
    id: (row['id'] ?? '').toString(),
    name: (row['name'] ?? '').toString(),
    urlRule: (row['url_rule'] ?? '').toString(),
    showRule: (row['show_rule'] ?? '').toString(),
    enabled: (row['enabled'] as num? ?? 1).toInt() != 0,
    sortNumber: (row['sort_number'] as num?)?.toInt() ?? 0,
  );

  Map<String, Object?> toRow() => {
    'id': id,
    'name': name,
    'url_rule': urlRule,
    'show_rule': showRule,
    'enabled': enabled ? 1 : 0,
    'sort_number': sortNumber,
  };

  static List<DictRule> listFromJsonText(String raw) {
    final text = raw.trim().replaceFirst('\uFEFF', '');
    if (text.isEmpty) return const [];
    final decoded = jsonDecode(text);
    final list = decoded is List ? decoded : [decoded];
    return [
      for (final item in list)
        if (item is Map && (item['urlRule']?.toString().isNotEmpty ?? false))
          DictRule.fromJson(Map<String, dynamic>.from(item)),
    ];
  }

  static const List<DictRule> defaults = [
    DictRule(
      id: 'baidu_hanyu',
      name: '百度汉语',
      urlRule: 'https://hanyu.baidu.com/s?wd={{key}}&ptype=zici',
      showRule:
          '#basicmean-wrapper@html||.poem-detail-main-text@html||#content@text',
      sortNumber: 0,
    ),
    DictRule(
      id: 'youdao',
      name: '有道翻译',
      urlRule: 'https://m.youdao.com/translate,{"method":"POST","body":"inputtext={{key}}&type=AUTO"}',
      showRule: '#translateResult@text||#inputText@text',
      sortNumber: 1,
    ),
    DictRule(
      id: 'haici_en',
      name: '海词英文',
      urlRule: 'https://apii.dict.cn/mini.php?q={{key}}',
      showRule: 'tag.body@all',
      sortNumber: 2,
    ),
    DictRule(
      id: 'haici_cn',
      name: '海词中文',
      urlRule: 'https://hanyu.dict.cn/{{key}}',
      showRule: '#cy@html||.detail@html',
      sortNumber: 3,
    ),
  ];
}
