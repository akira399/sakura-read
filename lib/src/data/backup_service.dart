import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';

import '../core/database/sakura_database.dart';
import '../features/book_source/replace_rule.dart';
import '../features/book_source/replace_rule_store.dart';
import '../features/reader/dict_rule.dart';
import '../features/reader/dict_rule_store.dart';
import '../features/reader/txt_toc_rule.dart';
import '../features/reader/txt_toc_rule_store.dart';
import '../features/rss/rss_store.dart';
import '../features/settings/http_tts_store.dart';
import '../platform/native_bridge.dart';
import '../source/models.dart';
import '../source/source_store.dart';
import 'book_store.dart';
import 'models.dart';
import 'persistence.dart';
import 'pet_store.dart';
import 'prefs.dart';

/// 会被写进备份包的数据文件（兼容 SakuraRead 原生 JSON 与 Legado 3.0 全套 JSON 文件名）。
const List<String> kBackupFiles = <String>[
  // SakuraRead 扩展文件
  'settings.json',
  'library.json',
  'pet.json',
  'bookmarks.json',
  'reading_stats.json',
  'book_sources.json',
  'annotations.json',
  'sakura_books_meta.json',
  // Legado 3.0 标准备份文件
  'bookshelf.json',
  'bookSource.json',
  'replaceRule.json',
  'txtTocRule.json',
  'dictRule.json',
  'rssSources.json',
  'rssStar.json',
  'httpTTS.json',
  'bookGroup.json',
  'bookmark.json',
  'readRecord.json',
];

/// 判断文件名是否为可识别的备份包（支持樱读 `sakura-backup-*.zip` 与阅读 3.0 `backup*.zip`）。
bool isRecognizedBackupFileName(String name) {
  final lower = name.toLowerCase();
  return lower.endsWith('.zip') &&
      (lower.startsWith('sakura-backup-') ||
          lower.startsWith('backup') ||
          lower.contains('legado'));
}

/// 备份 / 恢复过程中可以直接展示给用户的中文错误。
class BackupException implements Exception {
  const BackupException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// 恢复结果摘要。
class BackupRestoreResult {
  const BackupRestoreResult({
    required this.restored,
    required this.failed,
    required this.ignoredCount,
    required this.bakDir,
    this.importedSources = 0,
    this.importedBooks = 0,
    this.importedRules = 0,
    this.isLegadoFormat = false,
    this.settingsHotReloaded = false,
    this.petHotReloaded = false,
  });

  final List<String> restored;
  final List<String> failed;
  final int ignoredCount;
  final String bakDir;
  final int importedSources;
  final int importedBooks;
  final int importedRules;
  final bool isLegadoFormat;
  final bool settingsHotReloaded;
  final bool petHotReloaded;

  bool get hasRestored =>
      restored.isNotEmpty ||
      importedSources > 0 ||
      importedBooks > 0 ||
      importedRules > 0;

  bool get needsRestart =>
      (restored.contains('settings.json') && !settingsHotReloaded) ||
      (restored.contains('pet.json') && !petHotReloaded) ||
      restored.contains('reading_stats.json') ||
      restored.contains('library.json');

  String get summary {
    if (!hasRestored) {
      if (failed.isEmpty) return '这个文件里没有能识别的备份内容，请确认是否选对了樱读或阅读 3.0 备份文件。';
      return '恢复失败（${failed.join('、')}）';
    }
    final buf = StringBuffer();
    if (isLegadoFormat) {
      buf.write('已识别并导入阅读 3.0 备份：');
    } else {
      buf.write('已恢复 ${restored.length} 项数据：');
    }
    final parts = <String>[];
    if (importedBooks > 0) parts.add('书架 $importedBooks 本');
    if (importedSources > 0) parts.add('书源 $importedSources 个');
    if (importedRules > 0) parts.add('规则 $importedRules 条');
    if (restored.isNotEmpty) parts.add(restored.join('、'));
    buf.write(parts.join('，'));
    if (failed.isNotEmpty) {
      buf.write('；${failed.length} 项失败（${failed.join('、')}）');
    }
    if (ignoredCount > 0) {
      buf.write('；跳过 $ignoredCount 个无关条目');
    }
    if (needsRestart) {
      buf.write('。设置与统计重启 App 后完全生效（书架/书源/规则已即时写入）。');
    } else {
      buf.write('。已即时生效，无需重启！');
    }
    return buf.toString();
  }
}

/// 统一备份 / 恢复引擎（完整备份 SQLite + 书源 + 规则 + 设置，双向兼容 Legado 3.0）。
class BackupService {
  BackupService({
    required this.prefs,
    this.downloadDirOverride,
    this.filesDirOverride,
    this.dbOverride,
    this.bookStoreOverride,
    this.sourceStoreOverride,
    this.now,
  });

  final AppPrefs prefs;
  final String? downloadDirOverride;
  final String? filesDirOverride;
  final SakuraDatabase? dbOverride;
  final BookStore? bookStoreOverride;
  final SourceStore? sourceStoreOverride;
  final DateTime Function()? now;

  SakuraDatabase? get _db => dbOverride ?? SakuraDatabase.shared;
  DateTime _now() => now?.call() ?? DateTime.now();

  /// 生成完整备份包 ZIP（同时包含 SakuraRead 扩展 JSON 与 Legado 3.0 标准文件）。
  Future<File> createBackup() async {
    await flushPersistentStores();
    final filesPath = await _filesDirPath();
    final archive = Archive();
    final added = <String>{};

    void addJsonBytes(String name, List<int> bytes) {
      if (added.contains(name)) return;
      archive.addFile(ArchiveFile.bytes(name, bytes));
      added.add(name);
    }

    // 1. 导出私有目录下的 JSON 文件（settings.json 脱敏敏感凭证）
    for (final name in const [
      'settings.json',
      'library.json',
      'pet.json',
      'bookmarks.json',
      'reading_stats.json',
      'book_sources.json',
    ]) {
      final file = File('$filesPath/$name');
      try {
        if (!await file.exists()) continue;
        var bytes = await file.readAsBytes();
        if (name == 'settings.json') {
          final decoded = jsonDecode(utf8.decode(bytes));
          if (decoded is Map) {
            final settings = Map<String, dynamic>.from(decoded)
              ..remove('aiApiKey')
              ..remove('webdavPass');
            bytes = utf8.encode(jsonEncode(settings));
          }
        }
        addJsonBytes(name, bytes);
        if (name == 'book_sources.json') {
          try {
            final dec = jsonDecode(utf8.decode(bytes));
            final arr = dec is Map && dec['sources'] is List
                ? dec['sources']
                : dec;
            addJsonBytes('bookSource.json', utf8.encode(jsonEncode(arr)));
          } catch (_) {
            addJsonBytes('bookSource.json', bytes);
          }
        }
      } catch (_) {
        // 单文件异常不阻断整次备份
      }
    }

    // 2. 导出 SQLite 完整数据（Legado 3.0 互通格式 + 樱读完整元数据）
    final db = _db;
    if (db != null) {
      try {
        final books = await db.loadAllBooks();
        if (books.isNotEmpty) {
          addJsonBytes(
            'sakura_books_meta.json',
            utf8.encode(jsonEncode(books.map((b) => b.toJson()).toList())),
          );
          final legadoBooks = books.map(_bookToLegadoJson).toList();
          addJsonBytes('bookshelf.json', utf8.encode(jsonEncode(legadoBooks)));
          final readRecord = books
              .where((b) => b.lastReadAt > 0)
              .map(
                (b) => {
                  'bookName': b.title,
                  'readTime': b.totalChars,
                  'lastRead': b.lastReadAt,
                },
              )
              .toList();
          if (readRecord.isNotEmpty) {
            addJsonBytes(
              'readRecord.json',
              utf8.encode(jsonEncode(readRecord)),
            );
          }
        }
      } catch (_) {}

      try {
        final annotations = await db.loadAllAnnotations();
        if (annotations.isNotEmpty) {
          addJsonBytes(
            'annotations.json',
            utf8.encode(jsonEncode(annotations)),
          );
          final legadoBookmarks = annotations
              .where(
                (a) =>
                    a['kind'] == 'bookmark' ||
                    (a['note']?.toString().isNotEmpty ?? false),
              )
              .map(
                (a) => {
                  'time': a['created_at'] ?? 0,
                  'bookName': a['book_id'] ?? '',
                  'chapterIndex': a['chapter_index'] ?? 0,
                  'chapterPos': a['start_offset'] ?? 0,
                  'bookText': a['quote'] ?? '',
                  'content': a['note'] ?? '',
                },
              )
              .toList();
          if (legadoBookmarks.isNotEmpty) {
            addJsonBytes(
              'bookmark.json',
              utf8.encode(jsonEncode(legadoBookmarks)),
            );
          }
        }
      } catch (_) {}

      try {
        final rrRows = await db.loadReplaceRules();
        final rrList = rrRows
            .map((r) => ReplaceRule.fromRow(r).toJson())
            .toList();
        addJsonBytes('replaceRule.json', utf8.encode(jsonEncode(rrList)));
      } catch (_) {}

      try {
        final tocRows = await db.loadTableRows(
          'txt_toc_rules',
          orderBy: 'serial_number ASC',
        );
        if (tocRows.isNotEmpty) {
          addJsonBytes(
            'txtTocRule.json',
            utf8.encode(
              jsonEncode(
                tocRows.map((r) => TxtTocRule.fromRow(r).toJson()).toList(),
              ),
            ),
          );
        }
      } catch (_) {}

      try {
        final dictRows = await db.loadTableRows(
          'dict_rules',
          orderBy: 'sort_number ASC',
        );
        if (dictRows.isNotEmpty) {
          addJsonBytes(
            'dictRule.json',
            utf8.encode(
              jsonEncode(
                dictRows.map((r) => DictRule.fromRow(r).toJson()).toList(),
              ),
            ),
          );
        }
      } catch (_) {}

      try {
        final rssRows = await db.loadTableRows('rss_sources');
        if (rssRows.isNotEmpty) {
          final list = rssRows.map((r) {
            try {
              return jsonDecode((r['raw_json'] ?? '{}').toString());
            } catch (_) {
              return {
                'sourceUrl': r['source_url'],
                'sourceName': r['source_name'],
              };
            }
          }).toList();
          addJsonBytes('rssSources.json', utf8.encode(jsonEncode(list)));
        }
      } catch (_) {}

      try {
        final starRows = await db.loadTableRows('rss_stars');
        if (starRows.isNotEmpty) {
          addJsonBytes('rssStar.json', utf8.encode(jsonEncode(starRows)));
        }
      } catch (_) {}

      try {
        final httpTtsRows = await db.loadTableRows('http_tts_rules');
        if (httpTtsRows.isNotEmpty) {
          addJsonBytes(
            'httpTTS.json',
            utf8.encode(
              jsonEncode(
                httpTtsRows
                    .map(
                      (r) => {
                        'id': r['id'],
                        'name': r['name'],
                        'url': r['url'],
                        'contentType': r['content_type'],
                        'concurrentRate': r['concurrent_rate'],
                        'header': r['header'],
                      },
                    )
                    .toList(),
              ),
            ),
          );
        }
      } catch (_) {}

      try {
        final groupRows = await db.loadTableRows('book_groups');
        if (groupRows.isNotEmpty) {
          addJsonBytes(
            'bookGroup.json',
            utf8.encode(
              jsonEncode(
                groupRows
                    .map(
                      (r) => {
                        'groupId': r['group_id'],
                        'groupName': r['group_name'],
                        'order': r['order_idx'],
                        'show': (r['show_flag'] as num? ?? 1) != 0,
                      },
                    )
                    .toList(),
              ),
            ),
          );
        }
      } catch (_) {}
    }

    // 3. 若内存里有 bookStore 但 DB 尚空，仍兜底导出书架
    if (!added.contains('bookshelf.json') && bookStoreOverride != null) {
      final books = bookStoreOverride!.books;
      if (books.isNotEmpty) {
        addJsonBytes(
          'sakura_books_meta.json',
          utf8.encode(jsonEncode(books.map((b) => b.toJson()).toList())),
        );
        addJsonBytes(
          'bookshelf.json',
          utf8.encode(jsonEncode(books.map(_bookToLegadoJson).toList())),
        );
      }
    }

    if (added.isEmpty) {
      throw const BackupException('还没有可备份的数据（书架和设置都是空的）');
    }

    final stamp = _now();
    final bytes = ZipEncoder().encodeBytes(archive);
    final dir = await _targetDir();
    final file = await _writeUnique(
      dir,
      'sakura-backup-${_stamp(stamp)}.zip',
      bytes,
    );
    prefs.setLastBackupAt(stamp.toIso8601String());
    return file;
  }

  /// 恢复备份：自动支持樱读 ZIP、阅读 3.0 备份 ZIP（含子目录）及单独导出的 `.json`。
  Future<BackupRestoreResult> restore(File file) async {
    if (!await file.exists()) {
      throw const BackupException('找不到这个备份文件，检查一下路径有没有选对。');
    }
    final List<int> bytes;
    try {
      bytes = await file.readAsBytes();
    } catch (e) {
      throw BackupException('读取备份文件失败（$e）');
    }

    final lowerPath = file.path.toLowerCase();
    final isZip =
        lowerPath.endsWith('.zip') ||
        (bytes.length >= 2 && bytes[0] == 0x50 && bytes[1] == 0x4b);

    final entries = <String, List<int>>{};
    var ignored = 0;

    if (isZip) {
      final Archive archive;
      try {
        archive = ZipDecoder().decodeBytes(bytes, verify: false);
      } catch (_) {
        throw const BackupException('解压失败，这个文件不是有效的 ZIP 备份包。');
      }
      for (final entry in archive.files) {
        if (!entry.isFile || entry.isSymbolicLink) {
          ignored++;
          continue;
        }
        final normalized = entry.name.replaceAll('\\', '/');
        if (normalized.contains('..')) {
          ignored++;
          continue;
        }
        final baseName = normalized.split('/').last;
        if (!kBackupFiles.contains(baseName)) {
          ignored++;
          continue;
        }
        entries[baseName] = List<int>.from(entry.content as List<int>);
      }
    } else if (lowerPath.endsWith('.json')) {
      final baseName = _baseName(file.path);
      if (kBackupFiles.contains(baseName)) {
        entries[baseName] = bytes;
      } else {
        // 根据 JSON 内容特征自动识别单独导出的文件类型
        final text = _stripBom(utf8.decode(bytes, allowMalformed: true));
        final guessed = _guessJsonBackupType(text);
        if (guessed == null) {
          throw const BackupException('未能识别此 JSON 文件的备份格式。');
        }
        entries[guessed] = bytes;
      }
    } else {
      throw const BackupException('仅支持恢复 .zip 备份包或阅读 3.0 导出的 .json 文件。');
    }

    final filesDir = Directory(await _filesDirPath());
    if (!await filesDir.exists()) {
      await filesDir.create(recursive: true);
    }
    await flushPersistentStores();

    final restored = <String>[];
    final failed = <String>[];
    var importedSources = 0;
    var importedBooks = 0;
    var importedRules = 0;

    final isLegadoFormat =
        !entries.containsKey('settings.json') &&
        (entries.containsKey('bookshelf.json') ||
            entries.containsKey('bookSource.json') ||
            entries.containsKey('replaceRule.json') ||
            entries.containsKey('txtTocRule.json') ||
            entries.containsKey('dictRule.json') ||
            entries.containsKey('rssSources.json') ||
            entries.containsKey('httpTTS.json'));

    String decodeText(List<int> raw) => _stripBom(utf8.decode(raw));

    Future<void> writePrivateJson(String name, String encodedJson) async {
      final target = File('${filesDir.path}/$name');
      restoredFilePaths.add(target.path);
      if (await target.exists()) {
        final bak = File('${target.path}.bak');
        await bak.writeAsBytes(await target.readAsBytes(), flush: true);
      }
      final tmp = File('${target.path}.restore');
      await tmp.writeAsString(encodedJson, flush: true);
      await tmp.rename(target.path);
    }

    // Step 1: 书源优先导入（支持 List 或 {"sources": [...]} Map）
    for (final srcKey in const ['bookSource.json', 'book_sources.json']) {
      if (!entries.containsKey(srcKey)) continue;
      try {
        final decoded = jsonDecode(decodeText(entries[srcKey]!));
        final rawSources = decoded is Map && decoded['sources'] is List
            ? decoded['sources']
            : decoded;
        final parsed = BookSource.listFromJson(rawSources);
        if (parsed.isNotEmpty) {
          final wrappedJson = jsonEncode({
            'version': 1,
            'sources': parsed.map((s) => s.toJson()).toList(),
          });
          await writePrivateJson('book_sources.json', wrappedJson);
          final store = sourceStoreOverride ?? SourceStore.shared;
          if (store != null) {
            store.addAll(parsed);
          }
          importedSources = parsed.length;
          restored.add(srcKey);
        } else if (decoded is List || decoded is Map) {
          final wrappedJson = decoded is List
              ? jsonEncode({'version': 1, 'sources': decoded})
              : jsonEncode(decoded);
          await writePrivateJson('book_sources.json', wrappedJson);
          restored.add(srcKey);
        }
        break; // 两个名字只恢复一份，避免重复覆写
      } catch (_) {
        failed.add(srcKey);
      }
    }

    // Step 2: 规则类与 RSS（直接写入 SQLite + 热更新内存仓库）
    if (entries.containsKey('replaceRule.json')) {
      try {
        final rules = ReplaceRule.listFromJsonText(
          decodeText(entries['replaceRule.json']!),
        );
        final db = _db;
        if (db != null) {
          for (final r in rules) {
            await db.upsertReplaceRule(r.toRow());
          }
        }
        if (rules.isNotEmpty) {
          await ReplaceRuleStore.shared.load(force: true);
          importedRules += rules.length;
          restored.add('replaceRule.json');
        }
      } catch (_) {
        failed.add('replaceRule.json');
      }
    }

    if (entries.containsKey('txtTocRule.json')) {
      try {
        final count = await TxtTocRuleStore.shared.importFromJsonText(
          decodeText(entries['txtTocRule.json']!),
        );
        if (count > 0) {
          importedRules += count;
          restored.add('txtTocRule.json');
        }
      } catch (_) {
        failed.add('txtTocRule.json');
      }
    }

    if (entries.containsKey('dictRule.json')) {
      try {
        final count = await DictRuleStore.shared.importFromJsonText(
          decodeText(entries['dictRule.json']!),
        );
        if (count > 0) {
          importedRules += count;
          restored.add('dictRule.json');
        }
      } catch (_) {
        failed.add('dictRule.json');
      }
    }

    if (entries.containsKey('httpTTS.json')) {
      try {
        final count = await HttpTtsStore.shared.importFromJsonText(
          decodeText(entries['httpTTS.json']!),
        );
        if (count > 0) {
          importedRules += count;
          restored.add('httpTTS.json');
        }
      } catch (_) {
        failed.add('httpTTS.json');
      }
    }

    if (entries.containsKey('rssSources.json')) {
      try {
        final count = await RssStore.shared.importSourcesJson(
          decodeText(entries['rssSources.json']!),
        );
        if (count > 0) {
          importedRules += count;
          restored.add('rssSources.json');
        }
      } catch (_) {
        failed.add('rssSources.json');
      }
    }

    if (entries.containsKey('rssStar.json')) {
      try {
        final count = await RssStore.shared.importStarsJson(
          decodeText(entries['rssStar.json']!),
        );
        if (count > 0) restored.add('rssStar.json');
      } catch (_) {
        failed.add('rssStar.json');
      }
    }

    // Step 3: 书架恢复（优先 sakura_books_meta.json 完整结构，其次 Legado bookshelf.json 直接绑定 origin+bookUrl）
    if (entries.containsKey('sakura_books_meta.json')) {
      try {
        final decoded = jsonDecode(
          decodeText(entries['sakura_books_meta.json']!),
        );
        if (decoded is List) {
          final db = _db;
          var count = 0;
          for (final item in decoded) {
            if (item is! Map) continue;
            final book = Book.fromJson(Map<String, dynamic>.from(item));
            if (db != null) await db.upsertBook(book);
            (bookStoreOverride ?? BookStore.shared)?.addOnline(book);
            count++;
          }
          importedBooks = count;
          restored.add('sakura_books_meta.json');
        }
      } catch (_) {
        failed.add('sakura_books_meta.json');
      }
    } else if (entries.containsKey('bookshelf.json')) {
      try {
        final decoded = jsonDecode(decodeText(entries['bookshelf.json']!));
        final list = decoded is List
            ? decoded
            : decoded is Map
            ? decoded['books']
            : null;
        if (list is List) {
          final db = _db;
          var count = 0;
          for (final raw in list) {
            if (raw is! Map) continue;
            final map = Map<String, dynamic>.from(raw);
            final book = _legadoJsonToBook(map);
            if (book == null) continue;
            if (db != null) await db.upsertBook(book);
            (bookStoreOverride ?? BookStore.shared)?.addOnline(book);
            count++;
          }
          importedBooks = count;
          restored.add('bookshelf.json');
        }
      } catch (_) {
        failed.add('bookshelf.json');
      }
    }

    // Step 4: 批注 / 书签 / 分组
    if (entries.containsKey('annotations.json')) {
      try {
        final decoded = jsonDecode(decodeText(entries['annotations.json']!));
        final db = _db;
        if (decoded is List && db != null) {
          for (final item in decoded) {
            if (item is! Map) continue;
            await db.upsertAnnotation(Map<String, Object?>.from(item));
          }
          restored.add('annotations.json');
        }
      } catch (_) {
        failed.add('annotations.json');
      }
    }

    if (entries.containsKey('bookGroup.json')) {
      try {
        final decoded = jsonDecode(decodeText(entries['bookGroup.json']!));
        final db = _db;
        if (decoded is List && db != null) {
          for (final item in decoded) {
            if (item is! Map) continue;
            final gid = (item['groupId'] as num?)?.toInt();
            final name = item['groupName']?.toString().trim() ?? '';
            if (gid == null || name.isEmpty) continue;
            await db.upsertTableRow('book_groups', {
              'group_id': gid,
              'group_name': name,
              'order_idx': (item['order'] as num?)?.toInt() ?? 0,
              'show_flag': (item['show'] == false || item['show'] == 0) ? 0 : 1,
            });
          }
          restored.add('bookGroup.json');
        }
      } catch (_) {
        failed.add('bookGroup.json');
      }
    }

    // Step 5: 私有 JSON 文件（支持 Map 或 List，不再强制 as Map）
    for (final name in const [
      'settings.json',
      'library.json',
      'pet.json',
      'bookmarks.json',
      'reading_stats.json',
    ]) {
      if (!entries.containsKey(name)) continue;
      try {
        final decoded = jsonDecode(decodeText(entries[name]!));
        dynamic payload = decoded;
        if (name == 'settings.json' && decoded is Map) {
          payload = Map<String, dynamic>.from(decoded)
            ..remove('aiApiKey')
            ..remove('webdavPass');
        }
        await writePrivateJson(name, jsonEncode(payload));
        restored.add(name);
      } catch (_) {
        failed.add(name);
      }
    }

    var settingsHotReloaded = false;
    var petHotReloaded = false;
    if (restored.contains('settings.json')) {
      try {
        await prefs.load(
          dirs: AppDirs(files: filesDir.path, cache: filesDir.path),
          deferHeavyInit: true,
        );
        restoredFilePaths.remove('${filesDir.path}/settings.json');
        settingsHotReloaded = true;
      } catch (_) {}
    }
    if (restored.contains('pet.json') && PetStore.shared != null) {
      try {
        await PetStore.shared!.load(
          dirs: AppDirs(files: filesDir.path, cache: filesDir.path),
        );
        restoredFilePaths.remove('${filesDir.path}/pet.json');
        petHotReloaded = true;
      } catch (_) {}
    }

    if ((restored.contains('settings.json') && !settingsHotReloaded) ||
        (restored.contains('pet.json') && !petHotReloaded) ||
        restored.contains('reading_stats.json') ||
        restored.contains('library.json')) {
      restoredDataAwaitingRestart.value = true;
    }

    return BackupRestoreResult(
      restored: restored,
      failed: failed,
      ignoredCount: ignored,
      bakDir: filesDir.path,
      importedSources: importedSources,
      importedBooks: importedBooks,
      importedRules: importedRules,
      isLegadoFormat: isLegadoFormat,
      settingsHotReloaded: settingsHotReloaded,
      petHotReloaded: petHotReloaded,
    );
  }

  /// 列出 Download 与 `<files>/backups/` 下的备份（含阅读 3.0 `backup*.zip`），按时间从新到旧。
  Future<List<File>> listLocalBackups() async {
    final dirPaths = <String>[
      await _downloadDirPath(),
      '${await _filesDirPath()}/backups',
    ];
    final found = <File>[];
    for (final path in dirPaths) {
      final dir = Directory(path);
      try {
        if (!await dir.exists()) continue;
        await for (final entity in dir.list(followLinks: false)) {
          if (entity is! File) continue;
          final name = _baseName(entity.path);
          if (!isRecognizedBackupFileName(name)) continue;
          found.add(entity);
        }
      } catch (_) {}
    }
    found.sort((a, b) => _modified(b).compareTo(_modified(a)));
    return found;
  }

  static Map<String, dynamic> _bookToLegadoJson(Book b) => {
    'bookUrl': b.path,
    'tocUrl': b.tocUrl.isNotEmpty ? b.tocUrl : b.path,
    'origin': b.format == BookFormat.online ? (b.sourceUrl ?? '') : 'loc_book',
    'originName': b.originName,
    'name': b.title,
    'author': b.author,
    'coverUrl': b.coverPath ?? '',
    'intro': b.intro,
    'durChapterIndex': b.chapterIndex,
    'durChapterPos': b.charOffset,
    'durChapterTitle': b.chapter?.title ?? '',
    'durChapterTime': b.lastReadAt,
    'totalChapterNum': b.chapterCount,
    'latestChapterTitle': b.latestChapterTitle,
    'type': b.bookType,
    'group': b.group.isEmpty ? 0 : b.group.hashCode.abs(),
    'canUpdate': b.format == BookFormat.online,
  };

  static Book? _legadoJsonToBook(Map<String, dynamic> m) {
    final name = (m['name'] ?? '').toString().trim();
    if (name.isEmpty) return null;
    final origin = (m['origin'] ?? '').toString().trim();
    final bookUrl = (m['bookUrl'] ?? '').toString().trim();
    final isLocal = origin.isEmpty || origin == 'loc_book';
    final format = isLocal
        ? (bookUrl.toLowerCase().endsWith('.epub')
              ? BookFormat.epub
              : bookUrl.toLowerCase().endsWith('.pdf')
              ? BookFormat.pdf
              : BookFormat.txt)
        : BookFormat.online;
    final durTitle = (m['durChapterTitle'] ?? '').toString().trim();
    final latestTitle = (m['latestChapterTitle'] ?? '').toString().trim();
    return Book(
      id: Book.newId(),
      title: name,
      author: (m['author'] ?? '').toString().trim(),
      format: format,
      path: bookUrl,
      sourceUrl: isLocal ? null : origin,
      originName: (m['originName'] ?? '').toString().trim(),
      tocUrl: (m['tocUrl'] ?? '').toString().trim(),
      intro: (m['intro'] ?? '').toString().trim(),
      chapterIndex: (m['durChapterIndex'] as num?)?.toInt() ?? 0,
      charOffset: (m['durChapterPos'] as num?)?.toInt() ?? 0,
      lastReadAt: (m['durChapterTime'] as num?)?.toInt() ?? 0,
      storedChapterCount: 0,
      latestChapterTitle: latestTitle.isNotEmpty ? latestTitle : durTitle,
      bookType: (m['type'] as num?)?.toInt() ?? 0,
      mangaMode: ((m['type'] as num?)?.toInt() ?? 0) == 2,
    );
  }

  static String? _guessJsonBackupType(String text) {
    try {
      final decoded = jsonDecode(text);
      final sample = decoded is List && decoded.isNotEmpty
          ? decoded.first
          : decoded;
      if (sample is Map) {
        if (sample.containsKey('bookSourceUrl')) return 'bookSource.json';
        if (sample.containsKey('bookUrl') && sample.containsKey('origin')) {
          return 'bookshelf.json';
        }
        if (sample.containsKey('pattern') &&
            sample.containsKey('replacement')) {
          return 'replaceRule.json';
        }
        if (sample.containsKey('rule') && sample.containsKey('serialNumber')) {
          return 'txtTocRule.json';
        }
        if (sample.containsKey('urlRule') && sample.containsKey('showRule')) {
          return 'dictRule.json';
        }
        if (sample.containsKey('sourceUrl') &&
            sample.containsKey('sourceName')) {
          return 'rssSources.json';
        }
        if (sample.containsKey('url') && sample.containsKey('contentType')) {
          return 'httpTTS.json';
        }
      }
    } catch (_) {}
    return null;
  }

  static String _stripBom(String s) {
    var text = s.trim();
    while (text.startsWith('\uFEFF')) {
      text = text.substring(1).trimLeft();
    }
    return text;
  }

  Future<String> _downloadDirPath() async {
    final override = downloadDirOverride;
    if (override != null) return override;
    final root = await NativeBridge.storageRoot();
    return '$root/Download';
  }

  Future<String> _filesDirPath() async {
    final override = filesDirOverride;
    if (override != null) return override;
    final dirs = await NativeBridge.appDirs();
    return dirs.files;
  }

  Future<Directory> _targetDir() async {
    final candidates = <String>[
      await _downloadDirPath(),
      '${await _filesDirPath()}/backups',
    ];
    Object? lastError;
    for (final path in candidates) {
      try {
        final dir = Directory(path);
        if (!await dir.exists()) await dir.create(recursive: true);
        final probe = File('${dir.path}/.sakura-write-check');
        await probe.writeAsBytes(const <int>[0], flush: true);
        try {
          await probe.delete();
        } catch (_) {}
        return dir;
      } catch (e) {
        lastError = e;
      }
    }
    throw BackupException('找不到能写备份的目录（$lastError）');
  }

  Future<File> _writeUnique(Directory dir, String name, List<int> bytes) async {
    final base = name.substring(0, name.length - '.zip'.length);
    var file = File('${dir.path}/$name');
    var index = 2;
    while (await file.exists()) {
      file = File('${dir.path}/$base-$index.zip');
      index++;
    }
    return file.writeAsBytes(bytes, flush: true);
  }
}

String _stamp(DateTime t) {
  String two(int v) => v.toString().padLeft(2, '0');
  return '${t.year}${two(t.month)}${two(t.day)}-${two(t.hour)}${two(t.minute)}';
}

String _baseName(String path) {
  final i = path.lastIndexOf(RegExp(r'[/\\]'));
  return i < 0 ? path : path.substring(i + 1);
}

DateTime _modified(File file) {
  try {
    return file.lastModifiedSync();
  } catch (_) {
    return DateTime.fromMillisecondsSinceEpoch(0);
  }
}
