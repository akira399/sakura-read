import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../../core/database/sakura_database.dart';
import 'txt_toc_rule.dart';

class TxtTocRuleStore extends ChangeNotifier {
  TxtTocRuleStore({this.dbOverride});

  static final TxtTocRuleStore shared = TxtTocRuleStore();

  final SakuraDatabase? dbOverride;
  SakuraDatabase? get _db => dbOverride ?? SakuraDatabase.shared;

  final List<TxtTocRule> _rules = List<TxtTocRule>.from(TxtTocRule.defaults);
  bool _loaded = false;

  List<TxtTocRule> get rules => List.unmodifiable(_rules);
  List<TxtTocRule> get enabledRules =>
      _rules.where((r) => r.enable).toList(growable: false);

  Future<void> load({bool force = false}) async {
    if (_loaded && !force) return;
    final db = _db;
    if (db == null) {
      _loaded = true;
      return;
    }
    try {
      final rows = await db.loadTableRows(
        'txt_toc_rules',
        orderBy: 'serial_number ASC, id ASC',
      );
      if (rows.isEmpty) {
        _rules
          ..clear()
          ..addAll(TxtTocRule.defaults);
        await db.replaceTableRows(
          'txt_toc_rules',
          _rules.map((r) => r.toRow()).toList(),
        );
      } else {
        _rules
          ..clear()
          ..addAll(rows.map(TxtTocRule.fromRow));
      }
    } catch (_) {
      // Keep defaults on transient error
    }
    _loaded = true;
    notifyListeners();
  }

  Future<void> upsert(TxtTocRule rule) async {
    final idx = _rules.indexWhere((r) => r.id == rule.id);
    if (idx >= 0) {
      _rules[idx] = rule;
    } else {
      _rules.add(rule);
    }
    _rules.sort((a, b) => a.serialNumber.compareTo(b.serialNumber));
    notifyListeners();
    await _db?.upsertTableRow('txt_toc_rules', rule.toRow());
  }

  Future<void> setEnabled(String id, bool enabled) async {
    final idx = _rules.indexWhere((r) => r.id == id);
    if (idx < 0) return;
    final updated = _rules[idx].copyWith(enable: enabled);
    _rules[idx] = updated;
    notifyListeners();
    await _db?.upsertTableRow('txt_toc_rules', updated.toRow());
  }

  Future<void> remove(String id) async {
    _rules.removeWhere((r) => r.id == id);
    notifyListeners();
    await _db?.deleteTableRow('txt_toc_rules', 'id = ?', [id]);
  }

  Future<void> resetDefaults() async {
    _rules
      ..clear()
      ..addAll(TxtTocRule.defaults);
    notifyListeners();
    await _db?.replaceTableRows(
      'txt_toc_rules',
      _rules.map((r) => r.toRow()).toList(),
    );
  }

  Future<int> importFromJsonText(String raw) async {
    final incoming = TxtTocRule.listFromJsonText(raw);
    if (incoming.isEmpty) return 0;
    for (final rule in incoming) {
      final idx = _rules.indexWhere((r) => r.id == rule.id);
      if (idx >= 0) {
        _rules[idx] = rule;
      } else {
        _rules.add(rule);
      }
      await _db?.upsertTableRow('txt_toc_rules', rule.toRow());
    }
    _rules.sort((a, b) => a.serialNumber.compareTo(b.serialNumber));
    notifyListeners();
    return incoming.length;
  }

  String exportJsonText() =>
      const JsonEncoder.withIndent('  ')
          .convert(_rules.map((r) => r.toJson()).toList());
}
