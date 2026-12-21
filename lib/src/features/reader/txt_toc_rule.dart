import 'dart:convert';

/// TXT 目录正则规则（完全兼容 Legado 3.0 `txtTocRule.json`）。
class TxtTocRule {
  const TxtTocRule({
    required this.id,
    required this.name,
    required this.rule,
    this.example = '',
    this.serialNumber = 0,
    this.enable = true,
  });

  final String id;
  final String name;
  final String rule;
  final String example;
  final int serialNumber;
  final bool enable;

  TxtTocRule copyWith({
    String? id,
    String? name,
    String? rule,
    String? example,
    int? serialNumber,
    bool? enable,
  }) => TxtTocRule(
    id: id ?? this.id,
    name: name ?? this.name,
    rule: rule ?? this.rule,
    example: example ?? this.example,
    serialNumber: serialNumber ?? this.serialNumber,
    enable: enable ?? this.enable,
  );

  factory TxtTocRule.fromJson(Map<String, dynamic> json) => TxtTocRule(
    id: (json['id'] ?? '').toString().trim().isEmpty
        ? 'toc_${DateTime.now().microsecondsSinceEpoch}'
        : json['id'].toString(),
    name: (json['name'] ?? '未命名规则').toString(),
    rule: (json['rule'] ?? '').toString(),
    example: (json['example'] ?? '').toString(),
    serialNumber: (json['serialNumber'] as num?)?.toInt() ?? 0,
    enable: json['enable'] == null
        ? true
        : (json['enable'] == true || json['enable'] == 1),
  );

  Map<String, dynamic> toJson() => {
    'id': int.tryParse(id) ?? id,
    'name': name,
    'rule': rule,
    'example': example,
    'serialNumber': serialNumber,
    'enable': enable,
  };

  factory TxtTocRule.fromRow(Map<String, Object?> row) => TxtTocRule(
    id: (row['id'] ?? '').toString(),
    name: (row['name'] ?? '').toString(),
    rule: (row['rule'] ?? '').toString(),
    example: (row['example'] ?? '').toString(),
    serialNumber: (row['serial_number'] as num?)?.toInt() ?? 0,
    enable: (row['enable'] as num? ?? 1).toInt() != 0,
  );

  Map<String, Object?> toRow() => {
    'id': id,
    'name': name,
    'rule': rule,
    'example': example,
    'serial_number': serialNumber,
    'enable': enable ? 1 : 0,
  };

  static List<TxtTocRule> listFromJsonText(String raw) {
    final text = raw.trim().replaceFirst('\uFEFF', '');
    if (text.isEmpty) return const [];
    final decoded = jsonDecode(text);
    final list = decoded is List ? decoded : [decoded];
    return [
      for (final item in list)
        if (item is Map && (item['rule']?.toString().isNotEmpty ?? false))
          TxtTocRule.fromJson(Map<String, dynamic>.from(item)),
    ];
  }

  /// 内置阅读 3.0 经典默认 TXT 目录规则集。
  static const List<TxtTocRule> defaults = [
    TxtTocRule(
      id: '-2',
      name: '目录(标准)',
      rule: r'^[ 　\t]{0,4}(?:序章|楔子|正文(?!完|结)|终章|后记|尾声|番外|第\s{0,4}[\d〇零一二两三四五六七八九十百千万壹贰叁肆伍陆柒捌玖拾佰仟]+?\s{0,4}(?:章|节(?!课)|卷|集(?![合和])|部(?![分赛游])|篇(?!张))).{0,30}$',
      example: '第一章 标准的章节标题',
      serialNumber: 0,
    ),
    TxtTocRule(
      id: '-1',
      name: '目录(去空白)',
      rule: r'(?<=[　\s])(?:序章|楔子|正文(?!完|结)|终章|后记|尾声|番外|第\s{0,4}[\d〇零一二两三四五六七八九十百千万壹贰叁肆伍陆柒捌玖拾佰仟]+?\s{0,4}(?:章|节(?!课)|卷|集(?![合和]))).{0,30}$',
      example: '第一章 假装第一章前面有空白',
      serialNumber: 1,
      enable: false,
    ),
    TxtTocRule(
      id: '-3',
      name: '目录(古典/轻小说)',
      rule: r'^[ 　\t]{0,4}(?:序章|楔子|前言|引子|后记|尾声|终章|番外|第\s{0,4}[\d〇零一二两三四五六七八九十百千万]+?\s{0,4}(?:章|回|话|节|卷|幕|篇)).{0,32}$',
      example: '第一回 风起青萍',
      serialNumber: 2,
    ),
    TxtTocRule(
      id: '-4',
      name: '目录(英文 Chapter)',
      rule: r'^[ 　\t]{0,4}(?:Chapter|CHAPTER|Chap\.?|Part|PART)\s*[\dIVXLCivxlc]{1,8}.{0,40}$',
      example: 'Chapter 1 Beginning',
      serialNumber: 3,
    ),
    TxtTocRule(
      id: '-5',
      name: '数字序号标题',
      rule: r'^[ 　\t]{0,4}\d{1,6}[、．.][ 　\t]{0,2}\S.{0,30}$',
      example: '001 重生之夜',
      serialNumber: 4,
      enable: false,
    ),
    TxtTocRule(
      id: '-6',
      name: '纯数字标题',
      rule: r'^[ 　\t]{0,4}\d{1,5}[ 　\t]{0,4}$',
      example: '12',
      serialNumber: 5,
      enable: false,
    ),
    TxtTocRule(
      id: '-7',
      name: '【标题】方括号',
      rule: r'^[ 　\t]{0,4}【[^】\n]{1,36}】[ 　\t]{0,4}$',
      example: '【第一章 序幕】',
      serialNumber: 6,
      enable: false,
    ),
    TxtTocRule(
      id: '-8',
      name: '卷/部 标题',
      rule: r'^[ 　\t]{0,4}(?:第[\d零一二三四五六七八九十百千万]+(?:卷|部)|卷[一二三四五六七八九十百千万\d]+).{0,30}$',
      example: '第一卷 少年游',
      serialNumber: 7,
      enable: false,
    ),
    TxtTocRule(
      id: '-9',
      name: '中文大写数字标题',
      rule: r'^[ 　\t]{0,4}[零一二两三四五六七八九十百千万壹贰叁肆伍陆柒捌玖拾佰仟]{1,10}[ 　\t、.]{1,3}\S.{0,30}$',
      example: '一、初遇',
      serialNumber: 8,
      enable: false,
    ),
    TxtTocRule(
      id: '-10',
      name: '=== 分割线 ===',
      rule: r'^[ 　\t]*={2,}\s*\S.{0,30}\s*={2,}[ 　\t]*$',
      example: '=== 第一章 ===',
      serialNumber: 9,
      enable: false,
    ),
    TxtTocRule(
      id: '-11',
      name: '正文第N章',
      rule: r'^[ 　\t]{0,4}正文\s*第\s*[\d零一二三四五六七八九十百千万]+\s*[章回节].{0,32}$',
      example: '正文 第一章 初临',
      serialNumber: 10,
      enable: false,
    ),
    TxtTocRule(
      id: '-12',
      name: '番外/外传/后记',
      rule: r'^[ 　\t]{0,4}(?:番外|外传|后记|尾声|附录|特别篇).{0,32}$',
      example: '番外一 故人归',
      serialNumber: 11,
    ),
    TxtTocRule(
      id: '-13',
      name: '第N讲/第N课',
      rule: r'^[ 　\t]{0,4}第\s*[\d零一二三四五六七八九十百千万]+\s*[讲课篇节].{0,36}$',
      example: '第一讲 导论',
      serialNumber: 12,
      enable: false,
    ),
    TxtTocRule(
      id: '-14',
      name: '特殊符号开头标题',
      rule: r'^[ 　\t]{0,4}[☆★◆◇■□●○※]\s*\S.{0,30}$',
      example: '★ 第一节',
      serialNumber: 13,
      enable: false,
    ),
    TxtTocRule(
      id: '-15',
      name: '日期标题(日记体)',
      rule: r'^[ 　\t]{0,4}\d{4}[-年/.]\d{1,2}[-月/.]\d{1,2}日?.{0,24}$',
      example: '2026年12月21日 晴',
      serialNumber: 14,
      enable: false,
    ),
  ];
}
