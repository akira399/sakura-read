import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../../core/database/sakura_database.dart';
import 'rss_models.dart';

class RssStore extends ChangeNotifier {
  RssStore({this.dbOverride});

  static final RssStore shared = RssStore();

  final SakuraDatabase? dbOverride;
  SakuraDatabase? get _db => dbOverride ?? SakuraDatabase.shared;

  final List<RssSource> _sources = <RssSource>[];
  final List<RssStar> _stars = <RssStar>[];
  bool _loaded = false;

  List<RssSource> get sources => List.unmodifiable(_sources);
  List<RssStar> get stars => List.unmodifiable(_stars);

  Future<void> load({bool force = false}) async {
    if (_loaded && !force) return;
    final db = _db;
    if (db == null) {
      _loaded = true;
      return;
    }
    try {
      final srcRows = await db.loadTableRows(
        'rss_sources',
        orderBy: 'custom_order ASC, source_name ASC',
      );
      _sources
        ..clear()
        ..addAll(srcRows.map(RssSource.fromRow));
      final starRows = await db.loadTableRows(
        'rss_stars',
        orderBy: 'star_time DESC',
      );
      _stars
        ..clear()
        ..addAll(starRows.map(RssStar.fromRow));
    } catch (_) {}
    _loaded = true;
    notifyListeners();
  }

  Future<void> upsertSource(RssSource source) async {
    final idx = _sources.indexWhere((s) => s.sourceUrl == source.sourceUrl);
    if (idx >= 0) {
      _sources[idx] = source;
    } else {
      _sources.add(source);
    }
    notifyListeners();
    await _db?.upsertTableRow('rss_sources', source.toRow());
  }

  Future<void> removeSource(String sourceUrl) async {
    _sources.removeWhere((s) => s.sourceUrl == sourceUrl);
    notifyListeners();
    await _db?.deleteTableRow('rss_sources', 'source_url = ?', [sourceUrl]);
  }

  Future<void> toggleStar(RssArticle article, {String group = '默认'}) async {
    final idx = _stars.indexWhere(
      (s) => s.origin == article.origin && s.link == article.link,
    );
    if (idx >= 0) {
      _stars.removeAt(idx);
      notifyListeners();
      await _db?.deleteTableRow('rss_stars', 'origin = ? AND link = ?', [
        article.origin,
        article.link,
      ]);
    } else {
      final star = RssStar(
        origin: article.origin,
        link: article.link,
        title: article.title,
        pubDate: article.pubDate,
        image: article.image,
        group: group,
        starTime: DateTime.now().millisecondsSinceEpoch,
      );
      _stars.insert(0, star);
      notifyListeners();
      await _db?.upsertTableRow('rss_stars', star.toRow());
    }
  }

  bool isStarred(String origin, String link) =>
      _stars.any((s) => s.origin == origin && s.link == link);

  Future<int> importSourcesJson(String raw) async {
    final incoming = RssSource.listFromJsonText(raw);
    if (incoming.isEmpty) return 0;
    for (final src in incoming) {
      final idx = _sources.indexWhere((s) => s.sourceUrl == src.sourceUrl);
      if (idx >= 0) {
        _sources[idx] = src;
      } else {
        _sources.add(src);
      }
      await _db?.upsertTableRow('rss_sources', src.toRow());
    }
    notifyListeners();
    return incoming.length;
  }

  Future<int> importStarsJson(String raw) async {
    final text = raw.trim().replaceFirst('\uFEFF', '');
    if (text.isEmpty) return 0;
    final decoded = jsonDecode(text);
    final list = decoded is List ? decoded : [decoded];
    var count = 0;
    for (final item in list) {
      if (item is! Map) continue;
      final star = RssStar.fromJson(Map<String, dynamic>.from(item));
      if (star.link.isEmpty) continue;
      _stars.removeWhere((s) => s.origin == star.origin && s.link == star.link);
      _stars.add(star);
      await _db?.upsertTableRow('rss_stars', star.toRow());
      count++;
    }
    notifyListeners();
    return count;
  }

  String exportSourcesJson() =>
      const JsonEncoder.withIndent('  ')
          .convert(_sources.map((s) => s.toJson()).toList());

  String exportStarsJson() =>
      const JsonEncoder.withIndent('  ')
          .convert(_stars.map((s) => s.toJson()).toList());
}
