import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../../core/database/sakura_database.dart';
import 'dict_rule.dart';

class DictRuleStore extends ChangeNotifier {
  DictRuleStore({this.dbOverride});

  static final DictRuleStore shared = DictRuleStore();

  final SakuraDatabase? dbOverride;
  SakuraDatabase? get _db => dbOverride ?? SakuraDatabase.shared;

  final List<DictRule> _rules = List<DictRule>.from(DictRule.defaults);
  bool _loaded = false;

  List<DictRule> get rules => List.unmodifiable(_rules);
  List<DictRule> get enabledRules =>
      _rules.where((r) => r.enabled).toList(growable: false);

  Future<void> load({bool force = false}) async {
    if (_loaded && !force) return;
    final db = _db;
    if (db == null) {
      _loaded = true;
      return;
    }
    try {
      final rows = await db.loadTableRows(
        'dict_rules',
        orderBy: 'sort_number ASC, id ASC',
      );
      if (rows.isEmpty) {
        _rules
          ..clear()
          ..addAll(DictRule.defaults);
        await db.replaceTableRows(
          'dict_rules',
          _rules.map((r) => r.toRow()).toList(),
        );
      } else {
        _rules
          ..clear()
          ..addAll(rows.map(DictRule.fromRow));
      }
    } catch (_) {}
    _loaded = true;
    notifyListeners();
  }

  Future<void> upsert(DictRule rule) async {
    final idx = _rules.indexWhere((r) => r.id == rule.id);
    if (idx >= 0) {
      _rules[idx] = rule;
    } else {
      _rules.add(rule);
    }
    _rules.sort((a, b) => a.sortNumber.compareTo(b.sortNumber));
    notifyListeners();
    await _db?.upsertTableRow('dict_rules', rule.toRow());
  }

  Future<void> setEnabled(String id, bool enabled) async {
    final idx = _rules.indexWhere((r) => r.id == id);
    if (idx < 0) return;
    final updated = _rules[idx].copyWith(enabled: enabled);
    _rules[idx] = updated;
    notifyListeners();
    await _db?.upsertTableRow('dict_rules', updated.toRow());
  }

  Future<void> remove(String id) async {
    _rules.removeWhere((r) => r.id == id);
    notifyListeners();
    await _db?.deleteTableRow('dict_rules', 'id = ?', [id]);
  }

  Future<void> resetDefaults() async {
    _rules
      ..clear()
      ..addAll(DictRule.defaults);
    notifyListeners();
    await _db?.replaceTableRows(
      'dict_rules',
      _rules.map((r) => r.toRow()).toList(),
    );
  }

  Future<int> importFromJsonText(String raw) async {
    final incoming = DictRule.listFromJsonText(raw);
    if (incoming.isEmpty) return 0;
    for (final rule in incoming) {
      final idx = _rules.indexWhere((r) => r.id == rule.id);
      if (idx >= 0) {
        _rules[idx] = rule;
      } else {
        _rules.add(rule);
      }
      await _db?.upsertTableRow('dict_rules', rule.toRow());
    }
    _rules.sort((a, b) => a.sortNumber.compareTo(b.sortNumber));
    notifyListeners();
    return incoming.length;
  }

  String exportJsonText() =>
      const JsonEncoder.withIndent('  ')
          .convert(_rules.map((r) => r.toJson()).toList());
}
