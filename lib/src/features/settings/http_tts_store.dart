import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../../core/database/sakura_database.dart';
import 'http_tts_rule.dart';

class HttpTtsStore extends ChangeNotifier {
  HttpTtsStore({this.dbOverride});

  static final HttpTtsStore shared = HttpTtsStore();

  final SakuraDatabase? dbOverride;
  SakuraDatabase? get _db => dbOverride ?? SakuraDatabase.shared;

  final List<HttpTtsRule> _rules = <HttpTtsRule>[];
  bool _loaded = false;

  List<HttpTtsRule> get rules => List.unmodifiable(_rules);
  List<HttpTtsRule> get enabledRules =>
      _rules.where((r) => r.enabled).toList(growable: false);

  Future<void> load({bool force = false}) async {
    if (_loaded && !force) return;
    final db = _db;
    if (db == null) {
      _loaded = true;
      return;
    }
    try {
      final rows = await db.loadTableRows('http_tts_rules', orderBy: 'id ASC');
      _rules
        ..clear()
        ..addAll(rows.map(HttpTtsRule.fromRow));
    } catch (_) {}
    _loaded = true;
    notifyListeners();
  }

  Future<void> upsert(HttpTtsRule rule) async {
    final idx = _rules.indexWhere((r) => r.id == rule.id);
    if (idx >= 0) {
      _rules[idx] = rule;
    } else {
      _rules.add(rule);
    }
    notifyListeners();
    await _db?.upsertTableRow('http_tts_rules', rule.toRow());
  }

  Future<void> remove(String id) async {
    _rules.removeWhere((r) => r.id == id);
    notifyListeners();
    await _db?.deleteTableRow('http_tts_rules', 'id = ?', [id]);
  }

  Future<int> importFromJsonText(String raw) async {
    final incoming = HttpTtsRule.listFromJsonText(raw);
    if (incoming.isEmpty) return 0;
    for (final rule in incoming) {
      final idx = _rules.indexWhere((r) => r.id == rule.id);
      if (idx >= 0) {
        _rules[idx] = rule;
      } else {
        _rules.add(rule);
      }
      await _db?.upsertTableRow('http_tts_rules', rule.toRow());
    }
    notifyListeners();
    return incoming.length;
  }

  String exportJsonText() =>
      const JsonEncoder.withIndent('  ')
          .convert(_rules.map((r) => r.toJson()).toList());
}
