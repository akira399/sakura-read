import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

import '../../data/models.dart';

/// Sakura Read 2.0 规范化 SQLite 数据库。
///
/// 替代旧版整库序列化 `library.json`，支持万章级网文毫秒查询、单行进度更新，
/// 以及后续阶段的划线批注、正文净化规则与防剧透 AI 记忆库。
class SakuraDatabase {
  SakuraDatabase._(this._db);

  /// 进程内共享数据库实例（后台水合完成后赋值）。
  static SakuraDatabase? shared;

  final Database _db;

  Database get raw => _db;

  /// 打开数据库（测试可传入 `databaseFactoryFfi` 与 `:memory:` 或临时路径）。
  static Future<SakuraDatabase> open({
    required String dbPath,
    DatabaseFactory? factory,
  }) async {
    final dbFactory = factory ?? databaseFactory;
    if (dbPath != ':memory:') {
      await Directory(p.dirname(dbPath)).create(recursive: true);
    }
    final db = await dbFactory.openDatabase(
      dbPath,
      options: OpenDatabaseOptions(
        version: 3,
        onConfigure: (db) async {
          await db.execute('PRAGMA foreign_keys = ON');
          await db.execute('PRAGMA busy_timeout = 5000');
          if (dbPath != ':memory:') {
            try {
              await db.rawQuery('PRAGMA journal_mode = WAL');
            } catch (_) {
              // 个别文件系统不支持 WAL 时安全回落
            }
          }
        },
        onCreate: (db, version) async {
          await _createSchema(db);
          await _createV2Tables(db);
          await _createV3Tables(db);
        },
        onUpgrade: (db, oldVersion, newVersion) async {
          if (oldVersion < 2) {
            await _upgradeToV2(db);
          }
          if (oldVersion < 3) {
            await _createV3Tables(db);
          }
        },
      ),
    );
    return SakuraDatabase._(db);
  }

  static Future<void> _createSchema(Database db) async {
    await db.execute('''
      CREATE TABLE books (
        id TEXT PRIMARY KEY,
        title TEXT NOT NULL,
        author TEXT NOT NULL DEFAULT '',
        format TEXT NOT NULL,
        path TEXT NOT NULL,
        source_url TEXT,
        cover_path TEXT,
        generated_cover INTEGER NOT NULL DEFAULT 1,
        intro TEXT NOT NULL DEFAULT '',
        total_chars INTEGER NOT NULL DEFAULT 0,
        chapter_index INTEGER NOT NULL DEFAULT 0,
        char_offset INTEGER NOT NULL DEFAULT 0,
        added_at INTEGER NOT NULL,
        last_read_at INTEGER NOT NULL DEFAULT 0,
        finished INTEGER NOT NULL DEFAULT 0,
        book_group TEXT NOT NULL DEFAULT '',
        pinned INTEGER NOT NULL DEFAULT 0,
        origin_name TEXT NOT NULL DEFAULT '',
        toc_url TEXT NOT NULL DEFAULT '',
        latest_chapter_title TEXT NOT NULL DEFAULT '',
        unread_count INTEGER NOT NULL DEFAULT 0,
        book_type INTEGER NOT NULL DEFAULT 0,
        toc_regex TEXT NOT NULL DEFAULT '',
        charset TEXT NOT NULL DEFAULT '',
        use_replace INTEGER NOT NULL DEFAULT 1,
        del_same_title INTEGER NOT NULL DEFAULT 0,
        re_segment INTEGER NOT NULL DEFAULT 0,
        reverse_content INTEGER NOT NULL DEFAULT 0,
        manga_mode INTEGER NOT NULL DEFAULT 0,
        updated_at INTEGER NOT NULL
      )
    ''');

    await db.execute('''
      CREATE TABLE chapters (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        book_id TEXT NOT NULL,
        idx INTEGER NOT NULL,
        title TEXT NOT NULL,
        start_offset INTEGER,
        end_offset INTEGER,
        href TEXT,
        char_count INTEGER NOT NULL DEFAULT 0,
        UNIQUE(book_id, idx),
        FOREIGN KEY(book_id) REFERENCES books(id) ON DELETE CASCADE
      )
    ''');
    await db.execute(
      'CREATE INDEX idx_chapters_book_idx ON chapters(book_id, idx)',
    );

    await db.execute('''
      CREATE TABLE annotations (
        id TEXT PRIMARY KEY,
        book_id TEXT NOT NULL,
        chapter_index INTEGER NOT NULL,
        start_offset INTEGER NOT NULL,
        end_offset INTEGER NOT NULL,
        quote TEXT NOT NULL,
        note TEXT NOT NULL DEFAULT '',
        color_index INTEGER NOT NULL DEFAULT 0,
        kind TEXT NOT NULL DEFAULT 'bookmark',
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL
      )
    ''');
    await db.execute(
      'CREATE INDEX idx_annotations_book ON annotations(book_id, chapter_index)',
    );

    await db.execute('''
      CREATE TABLE replace_rules (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        pattern TEXT NOT NULL,
        replacement TEXT NOT NULL DEFAULT '',
        is_regex INTEGER NOT NULL DEFAULT 1,
        scope TEXT NOT NULL DEFAULT '',
        enabled INTEGER NOT NULL DEFAULT 1,
        sort_order INTEGER NOT NULL DEFAULT 0,
        scope_title INTEGER NOT NULL DEFAULT 0,
        scope_content INTEGER NOT NULL DEFAULT 1,
        exclude_scope TEXT NOT NULL DEFAULT '',
        rule_group TEXT NOT NULL DEFAULT '',
        timeout_ms INTEGER NOT NULL DEFAULT 3000
      )
    ''');

    await db.execute('''
      CREATE TABLE ai_book_memory (
        book_id TEXT NOT NULL,
        max_chapter_index INTEGER NOT NULL,
        kind TEXT NOT NULL,
        content_json TEXT NOT NULL,
        updated_at INTEGER NOT NULL,
        PRIMARY KEY(book_id, kind)
      )
    ''');

    await db.execute('''
      CREATE TABLE meta (
        key TEXT PRIMARY KEY,
        value TEXT NOT NULL
      )
    ''');
  }

  static Future<void> _createV2Tables(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS txt_toc_rules (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        rule TEXT NOT NULL,
        example TEXT NOT NULL DEFAULT '',
        serial_number INTEGER NOT NULL DEFAULT 0,
        enable INTEGER NOT NULL DEFAULT 1
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS dict_rules (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        url_rule TEXT NOT NULL,
        show_rule TEXT NOT NULL DEFAULT '',
        enabled INTEGER NOT NULL DEFAULT 1,
        sort_number INTEGER NOT NULL DEFAULT 0
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS rss_sources (
        source_url TEXT PRIMARY KEY,
        source_name TEXT NOT NULL,
        source_icon TEXT NOT NULL DEFAULT '',
        source_group TEXT NOT NULL DEFAULT '',
        raw_json TEXT NOT NULL,
        enabled INTEGER NOT NULL DEFAULT 1,
        custom_order INTEGER NOT NULL DEFAULT 0
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS rss_stars (
        origin TEXT NOT NULL,
        link TEXT NOT NULL,
        title TEXT NOT NULL,
        pub_date TEXT NOT NULL DEFAULT '',
        image TEXT NOT NULL DEFAULT '',
        group_name TEXT NOT NULL DEFAULT '默认',
        star_time INTEGER NOT NULL,
        PRIMARY KEY(origin, link)
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS http_tts_rules (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        url TEXT NOT NULL,
        content_type TEXT NOT NULL DEFAULT 'audio/mpeg',
        concurrent_rate TEXT NOT NULL DEFAULT '',
        header TEXT NOT NULL DEFAULT '',
        enabled INTEGER NOT NULL DEFAULT 1
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS book_groups (
        group_id INTEGER PRIMARY KEY,
        group_name TEXT NOT NULL,
        order_idx INTEGER NOT NULL DEFAULT 0,
        show_flag INTEGER NOT NULL DEFAULT 1
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS local_chapter_reviews (
        id TEXT PRIMARY KEY,
        book_id TEXT NOT NULL,
        chapter_index INTEGER NOT NULL,
        author TEXT NOT NULL DEFAULT '我',
        content TEXT NOT NULL,
        created_at INTEGER NOT NULL
      )
    ''');
  }

  static Future<void> _createV3Tables(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS book_ai_sessions (
        id TEXT PRIMARY KEY,
        book_id TEXT NOT NULL,
        title TEXT NOT NULL,
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_book_ai_sessions_book ON book_ai_sessions(book_id, updated_at DESC)',
    );
    await db.execute('''
      CREATE TABLE IF NOT EXISTS book_ai_messages (
        id TEXT PRIMARY KEY,
        session_id TEXT NOT NULL,
        role TEXT NOT NULL,
        content TEXT NOT NULL,
        quote TEXT NOT NULL DEFAULT '',
        chapter_index INTEGER NOT NULL DEFAULT 0,
        used_whole_book INTEGER NOT NULL DEFAULT 0,
        citations_json TEXT NOT NULL DEFAULT '[]',
        created_at INTEGER NOT NULL,
        FOREIGN KEY(session_id) REFERENCES book_ai_sessions(id) ON DELETE CASCADE
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_book_ai_messages_session ON book_ai_messages(session_id, created_at ASC)',
    );
  }

  static Future<void> _upgradeToV2(Database db) async {
    Future<void> safeAlter(String sql) async {
      try {
        await db.execute(sql);
      } catch (_) {
        // Column may already exist if upgraded partially
      }
    }

    await safeAlter(
      "ALTER TABLE books ADD COLUMN origin_name TEXT NOT NULL DEFAULT ''",
    );
    await safeAlter(
      "ALTER TABLE books ADD COLUMN toc_url TEXT NOT NULL DEFAULT ''",
    );
    await safeAlter(
      "ALTER TABLE books ADD COLUMN latest_chapter_title TEXT NOT NULL DEFAULT ''",
    );
    await safeAlter(
      "ALTER TABLE books ADD COLUMN unread_count INTEGER NOT NULL DEFAULT 0",
    );
    await safeAlter(
      "ALTER TABLE books ADD COLUMN book_type INTEGER NOT NULL DEFAULT 0",
    );
    await safeAlter(
      "ALTER TABLE books ADD COLUMN toc_regex TEXT NOT NULL DEFAULT ''",
    );
    await safeAlter(
      "ALTER TABLE books ADD COLUMN charset TEXT NOT NULL DEFAULT ''",
    );
    await safeAlter(
      "ALTER TABLE books ADD COLUMN use_replace INTEGER NOT NULL DEFAULT 1",
    );
    await safeAlter(
      "ALTER TABLE books ADD COLUMN del_same_title INTEGER NOT NULL DEFAULT 0",
    );
    await safeAlter(
      "ALTER TABLE books ADD COLUMN re_segment INTEGER NOT NULL DEFAULT 0",
    );
    await safeAlter(
      "ALTER TABLE books ADD COLUMN reverse_content INTEGER NOT NULL DEFAULT 0",
    );
    await safeAlter(
      "ALTER TABLE books ADD COLUMN manga_mode INTEGER NOT NULL DEFAULT 0",
    );

    await safeAlter(
      "ALTER TABLE replace_rules ADD COLUMN scope_title INTEGER NOT NULL DEFAULT 0",
    );
    await safeAlter(
      "ALTER TABLE replace_rules ADD COLUMN scope_content INTEGER NOT NULL DEFAULT 1",
    );
    await safeAlter(
      "ALTER TABLE replace_rules ADD COLUMN exclude_scope TEXT NOT NULL DEFAULT ''",
    );
    await safeAlter(
      "ALTER TABLE replace_rules ADD COLUMN rule_group TEXT NOT NULL DEFAULT ''",
    );
    await safeAlter(
      "ALTER TABLE replace_rules ADD COLUMN timeout_ms INTEGER NOT NULL DEFAULT 3000",
    );

    await _createV2Tables(db);
  }

  Future<String?> getMeta(String key) async {
    final rows = await _db.query(
      'meta',
      columns: ['value'],
      where: 'key = ?',
      whereArgs: [key],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return rows.first['value'] as String?;
  }

  Future<void> setMeta(String key, String value) async {
    await _db.insert('meta', {
      'key': key,
      'value': value,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  /// 启动快速读取书籍摘要（含章节计数，但不一次性把整张 `chapters` 表塞爆 CursorWindow）。
  Future<List<Book>> loadBookSummaries() async {
    final bookRows = await _db.query(
      'books',
      orderBy: 'pinned DESC, last_read_at DESC, added_at DESC',
    );
    if (bookRows.isEmpty) return [];

    final countRows = await _db.rawQuery(
      'SELECT book_id, COUNT(*) AS cnt FROM chapters GROUP BY book_id',
    );
    final counts = <String, int>{
      for (final r in countRows)
        if (r['book_id'] is String)
          r['book_id'] as String: (r['cnt'] as num?)?.toInt() ?? 0,
    };

    return [
      for (final row in bookRows)
        _bookFromRow(
          row,
          chapters: <ChapterRef>[],
          storedChapterCount: counts[row['id'] as String] ?? 0,
        ),
    ];
  }

  /// 分批读取单本书的完整章节目录，避免万章网文触发 SQLite CursorWindow 溢出。
  Future<List<ChapterRef>> loadChaptersForBook(String bookId) async {
    const pageSize = 4000;
    var offset = 0;
    final chapters = <ChapterRef>[];
    while (true) {
      final rows = await _db.query(
        'chapters',
        where: 'book_id = ?',
        whereArgs: [bookId],
        orderBy: 'idx ASC',
        limit: pageSize,
        offset: offset,
      );
      for (final row in rows) {
        chapters.add(
          ChapterRef(
            title: row['title'] as String? ?? '',
            start: row['start_offset'] as int?,
            end: row['end_offset'] as int?,
            href: row['href'] as String?,
            charCount: row['char_count'] as int? ?? 0,
          ),
        );
      }
      if (rows.length < pageSize) break;
      offset += pageSize;
    }
    return chapters;
  }

  /// 读取全部书籍及对应章节目录（按章节 idx 升序，内部自动分批查询）。
  Future<List<Book>> loadAllBooks() async {
    final bookRows = await _db.query(
      'books',
      orderBy: 'pinned DESC, last_read_at DESC, added_at DESC',
    );
    if (bookRows.isEmpty) return [];

    const pageSize = 4000;
    var offset = 0;
    final chaptersByBook = <String, List<ChapterRef>>{};
    while (true) {
      final chapterRows = await _db.query(
        'chapters',
        orderBy: 'book_id ASC, idx ASC',
        limit: pageSize,
        offset: offset,
      );
      for (final row in chapterRows) {
        final bookId = row['book_id'] as String;
        (chaptersByBook[bookId] ??= []).add(
          ChapterRef(
            title: row['title'] as String? ?? '',
            start: row['start_offset'] as int?,
            end: row['end_offset'] as int?,
            href: row['href'] as String?,
            charCount: row['char_count'] as int? ?? 0,
          ),
        );
      }
      if (chapterRows.length < pageSize) break;
      offset += pageSize;
    }

    return [
      for (final row in bookRows)
        _bookFromRow(row, chapters: chaptersByBook[row['id'] as String] ?? []),
    ];
  }

  Book _bookFromRow(
    Map<String, Object?> row, {
    required List<ChapterRef> chapters,
    int storedChapterCount = 0,
  }) => Book(
    id: row['id'] as String,
    title: row['title'] as String? ?? '未命名',
    author: row['author'] as String? ?? '',
    format: _parseFormat(row['format'] as String?),
    path: row['path'] as String? ?? '',
    sourceUrl: row['source_url'] as String?,
    coverPath: row['cover_path'] as String?,
    generatedCover: (row['generated_cover'] as int? ?? 1) != 0,
    intro: row['intro'] as String? ?? '',
    chapters: chapters,
    storedChapterCount: chapters.isNotEmpty
        ? chapters.length
        : storedChapterCount,
    totalChars: row['total_chars'] as int? ?? 0,
    chapterIndex: row['chapter_index'] as int? ?? 0,
    charOffset: row['char_offset'] as int? ?? 0,
    addedAt: row['added_at'] as int?,
    lastReadAt: row['last_read_at'] as int? ?? 0,
    finished: (row['finished'] as int? ?? 0) != 0,
    group: row['book_group'] as String? ?? '',
    pinned: (row['pinned'] as int? ?? 0) != 0,
    originName: row['origin_name'] as String? ?? '',
    tocUrl: row['toc_url'] as String? ?? '',
    latestChapterTitle: row['latest_chapter_title'] as String? ?? '',
    unreadCount: row['unread_count'] as int? ?? 0,
    bookType: row['book_type'] as int? ?? 0,
    tocRegex: row['toc_regex'] as String? ?? '',
    charset: row['charset'] as String? ?? '',
    useReplace: (row['use_replace'] as int? ?? 1) != 0,
    delSameTitle: (row['del_same_title'] as int? ?? 0) != 0,
    reSegment: (row['re_segment'] as int? ?? 0) != 0,
    reverseContent: (row['reverse_content'] as int? ?? 0) != 0,
    mangaMode: (row['manga_mode'] as int? ?? 0) != 0,
  );

  /// 插入或更新书籍；使用 ON CONFLICT DO UPDATE 避免触发 ON DELETE CASCADE 误删章节。
  Future<void> upsertBook(Book book, {bool replaceChapters = true}) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    await _db.transaction((txn) async {
      await txn.rawInsert(
        '''
        INSERT INTO books (
          id, title, author, format, path, source_url, cover_path,
          generated_cover, intro, total_chars, chapter_index, char_offset,
          added_at, last_read_at, finished, book_group, pinned,
          origin_name, toc_url, latest_chapter_title, unread_count, book_type,
          toc_regex, charset, use_replace, del_same_title, re_segment,
          reverse_content, manga_mode, updated_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET
          title = excluded.title,
          author = excluded.author,
          format = excluded.format,
          path = excluded.path,
          source_url = excluded.source_url,
          cover_path = excluded.cover_path,
          generated_cover = excluded.generated_cover,
          intro = excluded.intro,
          total_chars = excluded.total_chars,
          chapter_index = excluded.chapter_index,
          char_offset = excluded.char_offset,
          added_at = excluded.added_at,
          last_read_at = excluded.last_read_at,
          finished = excluded.finished,
          book_group = excluded.book_group,
          pinned = excluded.pinned,
          origin_name = excluded.origin_name,
          toc_url = excluded.toc_url,
          latest_chapter_title = excluded.latest_chapter_title,
          unread_count = excluded.unread_count,
          book_type = excluded.book_type,
          toc_regex = excluded.toc_regex,
          charset = excluded.charset,
          use_replace = excluded.use_replace,
          del_same_title = excluded.del_same_title,
          re_segment = excluded.re_segment,
          reverse_content = excluded.reverse_content,
          manga_mode = excluded.manga_mode,
          updated_at = excluded.updated_at
        ''',
        [
          book.id,
          book.title,
          book.author,
          book.format.name,
          book.path,
          book.sourceUrl,
          book.coverPath,
          book.generatedCover ? 1 : 0,
          book.intro,
          book.totalChars,
          book.chapterIndex,
          book.charOffset,
          book.addedAt,
          book.lastReadAt,
          book.finished ? 1 : 0,
          book.group,
          book.pinned ? 1 : 0,
          book.originName,
          book.tocUrl,
          book.latestChapterTitle,
          book.unreadCount,
          book.bookType,
          book.tocRegex,
          book.charset,
          book.useReplace ? 1 : 0,
          book.delSameTitle ? 1 : 0,
          book.reSegment ? 1 : 0,
          book.reverseContent ? 1 : 0,
          book.mangaMode ? 1 : 0,
          now,
        ],
      );

      if (replaceChapters && book.chapters.isNotEmpty) {
        await txn.delete(
          'chapters',
          where: 'book_id = ?',
          whereArgs: [book.id],
        );
        if (book.chapters.isNotEmpty) {
          final batch = txn.batch();
          for (var i = 0; i < book.chapters.length; i++) {
            final ch = book.chapters[i];
            batch.insert('chapters', {
              'book_id': book.id,
              'idx': i,
              'title': ch.title,
              'start_offset': ch.start,
              'end_offset': ch.end,
              'href': ch.href,
              'char_count': ch.charCount,
            });
          }
          await batch.commit(noResult: true);
        }
      }
    });
  }

  /// 批量插入或更新书籍（单事务提交），适合备份极速导入空壳书。
  Future<void> upsertBooksBatch(
    List<Book> books, {
    bool replaceChapters = false,
  }) async {
    if (books.isEmpty) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    const sql = '''
        INSERT INTO books (
          id, title, author, format, path, source_url, cover_path,
          generated_cover, intro, total_chars, chapter_index, char_offset,
          added_at, last_read_at, finished, book_group, pinned,
          origin_name, toc_url, latest_chapter_title, unread_count, book_type,
          toc_regex, charset, use_replace, del_same_title, re_segment,
          reverse_content, manga_mode, updated_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET
          title = excluded.title,
          author = excluded.author,
          format = excluded.format,
          path = excluded.path,
          source_url = excluded.source_url,
          cover_path = excluded.cover_path,
          generated_cover = excluded.generated_cover,
          intro = excluded.intro,
          total_chars = excluded.total_chars,
          chapter_index = excluded.chapter_index,
          char_offset = excluded.char_offset,
          added_at = excluded.added_at,
          last_read_at = excluded.last_read_at,
          finished = excluded.finished,
          book_group = excluded.book_group,
          pinned = excluded.pinned,
          origin_name = excluded.origin_name,
          toc_url = excluded.toc_url,
          latest_chapter_title = excluded.latest_chapter_title,
          unread_count = excluded.unread_count,
          book_type = excluded.book_type,
          toc_regex = excluded.toc_regex,
          charset = excluded.charset,
          use_replace = excluded.use_replace,
          del_same_title = excluded.del_same_title,
          re_segment = excluded.re_segment,
          reverse_content = excluded.reverse_content,
          manga_mode = excluded.manga_mode,
          updated_at = excluded.updated_at
        ''';
    await _db.transaction((txn) async {
      final batch = txn.batch();
      for (final book in books) {
        batch.rawInsert(sql, [
          book.id,
          book.title,
          book.author,
          book.format.name,
          book.path,
          book.sourceUrl,
          book.coverPath,
          book.generatedCover ? 1 : 0,
          book.intro,
          book.totalChars,
          book.chapterIndex,
          book.charOffset,
          book.addedAt,
          book.lastReadAt,
          book.finished ? 1 : 0,
          book.group,
          book.pinned ? 1 : 0,
          book.originName,
          book.tocUrl,
          book.latestChapterTitle,
          book.unreadCount,
          book.bookType,
          book.tocRegex,
          book.charset,
          book.useReplace ? 1 : 0,
          book.delSameTitle ? 1 : 0,
          book.reSegment ? 1 : 0,
          book.reverseContent ? 1 : 0,
          book.mangaMode ? 1 : 0,
          now,
        ]);
      }
      if (replaceChapters) {
        for (final book in books) {
          if (book.chapters.isEmpty) continue;
          batch.delete('chapters', where: 'book_id = ?', whereArgs: [book.id]);
          for (var i = 0; i < book.chapters.length; i++) {
            final ch = book.chapters[i];
            batch.insert('chapters', {
              'book_id': book.id,
              'idx': i,
              'title': ch.title,
              'start_offset': ch.start,
              'end_offset': ch.end,
              'href': ch.href,
              'char_count': ch.charCount,
            });
          }
        }
      }
      await batch.commit(noResult: true);
    });
  }

  /// 仅更新单本书的阅读进度，不重写章节目录。
  Future<void> updateBookProgress({
    required String id,
    required int chapterIndex,
    required int charOffset,
    required int lastReadAt,
    required bool finished,
  }) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    await _db.update(
      'books',
      {
        'chapter_index': chapterIndex,
        'char_offset': charOffset,
        'last_read_at': lastReadAt,
        'finished': finished ? 1 : 0,
        'updated_at': now,
      },
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  /// 更新书架元信息（标题、分组、置顶、最近阅读时间）。
  Future<void> updateBookMeta({
    required String id,
    String? title,
    String? group,
    bool? pinned,
    int? lastReadAt,
  }) async {
    final values = <String, Object?>{
      'updated_at': DateTime.now().millisecondsSinceEpoch,
    };
    if (title != null) values['title'] = title;
    if (group != null) values['book_group'] = group;
    if (pinned != null) values['pinned'] = pinned ? 1 : 0;
    if (lastReadAt != null) values['last_read_at'] = lastReadAt;
    await _db.update('books', values, where: 'id = ?', whereArgs: [id]);
  }

  /// 更新书籍封面路径与生成状态，确保在线/手动更换封面重启后仍保留。
  Future<void> updateBookCover({
    required String id,
    required String? coverPath,
    required bool generatedCover,
  }) async {
    await _db.update(
      'books',
      {
        'cover_path': coverPath,
        'generated_cover': generatedCover ? 1 : 0,
        'updated_at': DateTime.now().millisecondsSinceEpoch,
      },
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  /// 删除书籍并级联清理章节与批注。
  Future<void> deleteBook(String id) async {
    await _db.transaction((txn) async {
      await txn.delete('annotations', where: 'book_id = ?', whereArgs: [id]);
      await txn.delete('ai_book_memory', where: 'book_id = ?', whereArgs: [id]);
      await txn.delete('books', where: 'id = ?', whereArgs: [id]);
    });
  }

  /// 插入批注或书签（存在同 id 时忽略，供迁移与增量同步用）。
  Future<bool> insertAnnotationIfAbsent({
    required String id,
    required String bookId,
    required int chapterIndex,
    required int startOffset,
    required int endOffset,
    required String quote,
    String note = '',
    int colorIndex = 0,
    String kind = 'bookmark',
    required int createdAt,
    int? updatedAt,
  }) async {
    final rowId = await _db.insert('annotations', {
      'id': id,
      'book_id': bookId,
      'chapter_index': chapterIndex,
      'start_offset': startOffset,
      'end_offset': endOffset,
      'quote': quote,
      'note': note,
      'color_index': colorIndex,
      'kind': kind,
      'created_at': createdAt,
      'updated_at': updatedAt ?? createdAt,
    }, conflictAlgorithm: ConflictAlgorithm.ignore);
    return rowId != 0;
  }

  Future<int> countAnnotations({String? bookId}) async {
    final rows = bookId == null
        ? await _db.rawQuery('SELECT COUNT(*) AS c FROM annotations')
        : await _db.rawQuery(
            'SELECT COUNT(*) AS c FROM annotations WHERE book_id = ?',
            [bookId],
          );
    return (rows.first['c'] as num?)?.toInt() ?? 0;
  }

  /// 读取全部正文净化/替换规则（按 `sort_order` 升序）。
  Future<List<Map<String, Object?>>> loadReplaceRules() async {
    final rows = await _db.query(
      'replace_rules',
      orderBy: 'sort_order ASC, id ASC',
    );
    return [for (final row in rows) Map<String, Object?>.of(row)];
  }

  /// 插入或替换一条正文净化/替换规则。
  Future<void> upsertReplaceRule(Map<String, Object?> row) async {
    await _db.insert(
      'replace_rules',
      Map<String, Object?>.of(row),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  /// 删除指定 id 的正文净化/替换规则。
  Future<void> deleteReplaceRule(String id) async {
    await _db.delete('replace_rules', where: 'id = ?', whereArgs: [id]);
  }

  /// 切换指定正文净化/替换规则的启用状态。
  Future<void> setReplaceRuleEnabled(String id, bool enabled) async {
    await _db.update(
      'replace_rules',
      {'enabled': enabled ? 1 : 0},
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  /// 按书籍（及可选章节索引）读取划线/批注/书签记录。
  Future<List<Map<String, Object?>>> loadAnnotationsForBook(
    String bookId, {
    int? chapterIndex,
  }) async {
    final rows = chapterIndex == null
        ? await _db.query(
            'annotations',
            where: 'book_id = ?',
            whereArgs: [bookId],
            orderBy: 'chapter_index ASC, start_offset ASC, created_at ASC',
          )
        : await _db.query(
            'annotations',
            where: 'book_id = ? AND chapter_index = ?',
            whereArgs: [bookId, chapterIndex],
            orderBy: 'start_offset ASC, created_at ASC',
          );
    return [for (final row in rows) Map<String, Object?>.of(row)];
  }

  /// 插入或更新一条划线/批注/书签记录。
  Future<void> upsertAnnotation(Map<String, Object?> row) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final values = Map<String, Object?>.of(row);
    values.putIfAbsent('created_at', () => now);
    values.putIfAbsent('updated_at', () => now);
    await _db.insert(
      'annotations',
      values,
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  /// 删除指定 id 的划线/批注/书签记录。
  Future<void> deleteAnnotation(String id) async {
    await _db.delete('annotations', where: 'id = ?', whereArgs: [id]);
  }

  /// 读取指定书籍和类型的防剧透 AI 记忆记录（不存在时返回 null）。
  Future<Map<String, Object?>?> getAiMemory(String bookId, String kind) async {
    final rows = await _db.query(
      'ai_book_memory',
      where: 'book_id = ? AND kind = ?',
      whereArgs: [bookId, kind],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return Map<String, Object?>.of(rows.first);
  }

  /// 插入或更新指定书籍的防剧透 AI 记忆记录。
  Future<void> upsertAiMemory({
    required String bookId,
    required int maxChapterIndex,
    required String kind,
    required String contentJson,
  }) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    await _db.insert('ai_book_memory', {
      'book_id': bookId,
      'max_chapter_index': maxChapterIndex,
      'kind': kind,
      'content_json': contentJson,
      'updated_at': now,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  /// 删除指定书籍的全部 AI 记忆记录。
  Future<void> deleteAiMemoryForBook(String bookId) async {
    await _db.delete(
      'ai_book_memory',
      where: 'book_id = ?',
      whereArgs: [bookId],
    );
  }

  /// 读取全部划线/批注/书签（供完整备份导出）。
  Future<List<Map<String, Object?>>> loadAllAnnotations() async {
    final rows = await _db.query(
      'annotations',
      orderBy: 'book_id ASC, chapter_index ASC, start_offset ASC',
    );
    return [for (final r in rows) Map<String, Object?>.of(r)];
  }

  // ---- Generic v2 table CRUD helpers (TXT TOC / Dict / RSS / HTTP TTS / Groups / Reviews) ----

  Future<List<Map<String, Object?>>> loadTableRows(
    String table, {
    String? orderBy,
  }) async {
    final rows = await _db.query(table, orderBy: orderBy);
    return [for (final r in rows) Map<String, Object?>.of(r)];
  }

  Future<void> upsertTableRow(String table, Map<String, Object?> row) async {
    await _db.insert(
      table,
      Map<String, Object?>.of(row),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<void> deleteTableRow(
    String table,
    String where,
    List<Object?> args,
  ) async {
    await _db.delete(table, where: where, whereArgs: args);
  }

  Future<void> replaceTableRows(
    String table,
    List<Map<String, Object?>> rows,
  ) async {
    await _db.transaction((txn) async {
      await txn.delete(table);
      final batch = txn.batch();
      for (final row in rows) {
        batch.insert(
          table,
          Map<String, Object?>.of(row),
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
      await batch.commit(noResult: true);
    });
  }

  // ---- 本书 AI 问书会话与历史消息（v3） ----

  Future<List<Map<String, Object?>>> loadBookAiSessions(String bookId) async {
    return _db.query(
      'book_ai_sessions',
      where: 'book_id = ?',
      whereArgs: [bookId],
      orderBy: 'updated_at DESC',
    );
  }

  Future<void> upsertBookAiSession(Map<String, Object?> row) async {
    final map = Map<String, Object?>.of(row);
    final id = map['id']?.toString() ?? '';
    final updated = await _db.update(
      'book_ai_sessions',
      {'title': map['title'], 'updated_at': map['updated_at']},
      where: 'id = ?',
      whereArgs: [id],
    );
    if (updated == 0) {
      await _db.insert('book_ai_sessions', map);
    }
  }

  Future<void> deleteBookAiSession(String sessionId) async {
    await _db.delete(
      'book_ai_sessions',
      where: 'id = ?',
      whereArgs: [sessionId],
    );
  }

  Future<List<Map<String, Object?>>> loadBookAiMessages(
    String sessionId,
  ) async {
    return _db.query(
      'book_ai_messages',
      where: 'session_id = ?',
      whereArgs: [sessionId],
      orderBy: 'created_at ASC',
    );
  }

  Future<void> insertBookAiMessage(Map<String, Object?> row) async {
    await _db.insert(
      'book_ai_messages',
      Map<String, Object?>.of(row),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<void> close() => _db.close();

  static BookFormat _parseFormat(String? raw) => switch (raw) {
    'epub' => BookFormat.epub,
    'online' => BookFormat.online,
    'ebook' => BookFormat.ebook,
    'pdf' => BookFormat.pdf,
    _ => BookFormat.txt,
  };
}
