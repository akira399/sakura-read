import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sakura_read/src/core/database/sakura_database.dart';
import 'package:sakura_read/src/data/ai_service.dart';
import 'package:sakura_read/src/data/book_store.dart';
import 'package:sakura_read/src/data/models.dart';
import 'package:sakura_read/src/data/prefs.dart';
import 'package:sakura_read/src/features/ai_companion/book_ask_engine.dart';
import 'package:sakura_read/src/features/ai_companion/book_ask_sheet.dart';
import 'package:sakura_read/src/features/ai_companion/book_notes_portability.dart';
import 'package:sakura_read/src/features/reader/annotation_models.dart';
import 'package:sakura_read/src/platform/native_bridge.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
  });

  group('BookAskEngine', () {
    test('detectWholeBookIntent 识别 /全书 与自然语言意图并剥离命令词', () {
      final cmd = BookAskEngine.detectWholeBookIntent('/全书 青铜铃铛第一次出场');
      expect(cmd.wholeBook, isTrue);
      expect(cmd.cleanQuestion, '青铜铃铛第一次出场');

      final natural = BookAskEngine.detectWholeBookIntent('林远这人是谁？前面干了啥');
      expect(natural.wholeBook, isTrue);

      final encyclopedia = BookAskEngine.detectWholeBookIntent('百科全书里的定义是什么');
      expect(encyclopedia.wholeBook, isFalse);

      final forced = BookAskEngine.detectWholeBookIntent(
        '解释一下这句话',
        forceWholeBook: true,
      );
      expect(forced.wholeBook, isTrue);
    });

    test('extractSearchTerms 优先保留短引用并提取关键词', () {
      final terms = BookAskEngine.extractSearchTerms(
        '「青铜铃铛」在前面哪一章出现过？',
        quote: '陆沉舟',
      );
      expect(terms, contains('陆沉舟'));
      expect(terms, contains('青铜铃铛'));
    });

    test('retrieveSafeEvidence 严格防剧透，绝不读取大于当前章节的内容', () async {
      final tmp = Directory.systemTemp.createTempSync('sakura_book_ask_');
      try {
        final dirs = AppDirs(files: tmp.path, cache: tmp.path);
        final store = BookStore(dirsOverride: dirs);
        await store.load();
        final bookFile = File('${tmp.path}/novel.txt');
        const ch0 = '第一章 初入青城山，少年遇见了神秘老道玄机子，获得一枚青铜铃铛。';
        const ch1 = '第二章 下山途中雨夜激战，玄机子传来的青铜铃铛再次响起。';
        const ch2 = '第三章 终局反转！玄机子竟然是幕后大反派，未来秘密剧透。';
        await bookFile.writeAsString('$ch0\n$ch1\n$ch2');

        final book = Book(
          id: 'b_ask_1',
          title: '青城奇闻',
          author: '测试作者',
          format: BookFormat.txt,
          path: bookFile.path,
          chapters: [
            ChapterRef(
              title: '第一章',
              start: 0,
              end: ch0.length,
              charCount: ch0.length,
            ),
            ChapterRef(
              title: '第二章',
              start: ch0.length + 1,
              end: ch0.length + 1 + ch1.length,
              charCount: ch1.length,
            ),
            ChapterRef(
              title: '第三章',
              start: ch0.length + 1 + ch1.length + 1,
              end: ch0.length + 1 + ch1.length + 1 + ch2.length,
              charCount: ch2.length,
            ),
          ],
        );
        store.addOnline(book);

        final evidence = await BookAskEngine.retrieveSafeEvidence(
          store: store,
          book: book,
          currentChapterIndex: 1,
          currentChapterText: ch1,
          question: '玄机子是谁？',
          quote: '玄机子',
          useWholeBook: true,
        );

        expect(evidence.maxChapterIndex, 1);
        expect(evidence.usedWholeBook, isTrue);
        expect(evidence.wholeBookSnippets, isNotEmpty);
        expect(
          evidence.wholeBookSnippets.every((s) => s.chapterIndex <= 1),
          isTrue,
        );
        final joined = evidence.wholeBookSnippets
            .map((s) => s.snippet)
            .join('\n');
        expect(joined, contains('青铜铃铛'));
        expect(joined, isNot(contains('幕后大反派')));
        expect(joined, isNot(contains('未来秘密剧透')));

        final messages = BookAskEngine.buildMessages(
          book: book,
          currentChapterIndex: 1,
          evidence: evidence,
          history: const [],
          question: '玄机子是谁？',
          quote: '玄机子',
        );
        expect(messages.first['role'], 'system');
        expect(messages.first['content'], contains('绝不能提及'));
        expect(messages.last['content'], isNot(contains('幕后大反派')));
      } finally {
        tmp.deleteSync(recursive: true);
      }
    });

    test('extractChapterCitations 与 exportSessionMarkdown 准确无越界', () {
      final book = Book(
        id: 'b_cit',
        title: '雪国',
        author: '川端康成',
        format: BookFormat.txt,
        path: '/tmp/snow.txt',
        chapters: [
          ChapterRef(title: '第一章 隧道', charCount: 500),
          ChapterRef(title: '第二章 驹子', charCount: 600),
          ChapterRef(title: '第三章 结局', charCount: 700),
        ],
      );
      final retrieved = [
        const BookAskCitation(
          chapterIndex: 0,
          chapterTitle: '第一章 隧道',
          charOffset: 42,
          snippet: '穿过县界长长的隧道',
        ),
      ];
      final citations = BookAskEngine.extractChapterCitations(
        replyText: '详见 [第1章] 的开篇与 [第2章] 的描写，绝不引用 [第3章]。',
        book: book,
        maxChapterIndex: 1,
        retrieved: retrieved,
      );
      expect(citations.map((c) => c.chapterIndex), [0, 1]);
      expect(citations.first.charOffset, 42);

      final session = BookAskSession(
        id: 's1',
        bookId: book.id,
        title: '隧道意象',
        createdAt: 1,
        updatedAt: 2,
        messages: [
          BookAskMessage(
            id: 'm1',
            role: 'user',
            content: '开篇写了什么？',
            quote: '穿过县界长长的隧道',
            createdAt: 1,
          ),
          BookAskMessage(
            id: 'm2',
            role: 'assistant',
            content: '描写了进入雪国的转场 [第1章]。',
            citations: citations,
            createdAt: 2,
          ),
        ],
      );
      final md = BookAskEngine.exportSessionMarkdown(
        book: book,
        session: session,
      );
      expect(md, contains('# 《雪国》阅读笔记与问书记录'));
      expect(md, contains('引用章节：第 1 章、第 2 章'));
    });
  });

  test('SakuraDatabase v3 持久化 book_ai_sessions/messages 并支持级联删除', () async {
    final db = await SakuraDatabase.open(
      dbPath: ':memory:',
      factory: databaseFactoryFfi,
    );
    try {
      await db.upsertBookAiSession({
        'id': 's_db_1',
        'book_id': 'book_x',
        'title': '测试会话',
        'created_at': 100,
        'updated_at': 200,
      });
      await db.insertBookAiMessage({
        'id': 'm_db_1',
        'session_id': 's_db_1',
        'role': 'user',
        'content': '问题',
        'quote': '引文',
        'chapter_index': 1,
        'used_whole_book': 1,
        'citations_json': '[]',
        'created_at': 101,
      });
      final sessions = await db.loadBookAiSessions('book_x');
      expect(sessions.length, 1);
      final msgs = await db.loadBookAiMessages('s_db_1');
      expect(msgs.length, 1);
      expect(msgs.first['quote'], '引文');

      await db.deleteBookAiSession('s_db_1');
      expect(await db.loadBookAiSessions('book_x'), isEmpty);
      expect(await db.loadBookAiMessages('s_db_1'), isEmpty);
    } finally {
      await db.close();
    }
  });

  testWidgets('BookAskSheet 携带引用卡片、流式回答、可点击跳回章节并持久化历史', (tester) async {
    final tmp = Directory.systemTemp.createTempSync('sakura_ask_sheet_');
    late final SakuraDatabase db;
    late final BookStore store;
    late final Book book;
    const ch0 = '第一章 神秘的青铜铃铛首次出现。';
    const ch1 = '第二章 少年再遇玄机子。';
    final dirs = AppDirs(files: tmp.path, cache: tmp.path);
    final prefs = AppPrefs(dirsOverride: dirs);
    prefs.setAiConfig(
      baseUrl: 'https://api.test.local/v1',
      apiKey: 'sk-test',
      model: 'gpt-test',
      includeReading: true,
    );

    await tester.runAsync(() async {
      db = await SakuraDatabase.open(
        dbPath: ':memory:',
        factory: databaseFactoryFfi,
      );
      store = BookStore(dirsOverride: dirs);
      await store.load();
      final bookFile = File('${tmp.path}/sample.txt');
      bookFile.writeAsStringSync('$ch0\n$ch1');
      book = Book(
        id: 'b_widget',
        title: '测试书',
        author: '作者',
        format: BookFormat.txt,
        path: bookFile.path,
        chapters: [
          ChapterRef(
            title: '第一章',
            start: 0,
            end: ch0.length,
            charCount: ch0.length,
          ),
          ChapterRef(
            title: '第二章',
            start: ch0.length + 1,
            end: ch0.length + 1 + ch1.length,
            charCount: ch1.length,
          ),
        ],
      );
      store.addOnline(book);
    });

    final mockClient = MockClient.streaming((request, bodyStream) async {
      final sse = [
        'data: ${jsonEncode({
          'choices': [
            {
              'delta': {'content': '青铜铃铛首次出现在 [第1章]。'},
            },
          ],
        })}\n\n',
        'data: [DONE]\n\n',
      ].join();
      return http.StreamedResponse(
        Stream.value(utf8.encode(sse)),
        200,
        headers: {'content-type': 'text/event-stream'},
      );
    });
    final aiService = AiService(client: mockClient);
    final annotations = ReaderAnnotationStore(database: db);

    int? jumpedChapter;
    int? jumpedOffset;

    try {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: BookAskSheet(
              store: store,
              book: book,
              prefs: prefs,
              currentChapterIndex: 1,
              currentChapterText: ch1,
              initialQuote: '青铜铃铛',
              annotationStore: annotations,
              database: db,
              aiService: aiService,
              onJumpToChapter: (ch, off) {
                jumpedChapter = ch;
                jumpedOffset = off;
              },
            ),
          ),
        ),
      );
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 120)),
      );
      await tester.pump();

      // 引用卡片与防剧透徽标可见
      expect(find.text('青铜铃铛'), findsOneWidget);
      expect(find.textContaining('≤ 第 2 章 · 防剧透'), findsOneWidget);
      expect(find.text('这人是谁'), findsOneWidget);
      expect(find.text('前情提要'), findsOneWidget);

      // 切换「查全书」并发送提问
      await tester.tap(find.text('查全书'));
      await tester.pump();
      await tester.enterText(find.byType(TextField), '青铜铃铛在哪出现过？');
      await tester.tap(find.byTooltip('发送'));
      for (var i = 0; i < 6; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump(const Duration(milliseconds: 100));
      }

      // 流式回答与可点击章节芯片
      expect(
        find.textContaining('青铜铃铛首次出现在', findRichText: true),
        findsOneWidget,
      );
      final chip = find.text('第 1 章');
      expect(chip, findsOneWidget);

      await tester.tap(chip);
      await tester.pump();
      expect(jumpedChapter, 0);
      expect(jumpedOffset, isNotNull);

      // 等待异步 SQLite 写入落盘后验证会话与两条消息
      final persisted = await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        final sessions = await db.loadBookAiSessions(book.id);
        final msgs = sessions.isEmpty
            ? <Map<String, Object?>>[]
            : await db.loadBookAiMessages(sessions.first['id'].toString());
        return (sessions.length, msgs.length);
      });
      expect(persisted, (1, 2));
    } finally {
      aiService.dispose();
      prefs.dispose();
      await tester.runAsync(() => db.close());
      try {
        tmp.deleteSync(recursive: true);
      } catch (_) {}
    }
  });

  test('detectAskAccess 与 BookAskWebSearch 正确识别 /联网、解析维基并优雅降级', () async {
    final webCmd = BookAskEngine.detectAskAccess('/联网 晚清海防历史背景');
    expect(webCmd.web, isTrue);
    expect(webCmd.cleanQuestion, '晚清海防历史背景');

    final internet = BookAskEngine.detectAskAccess('互联网的发展历程');
    expect(internet.web, isFalse);

    final wikiClient = MockClient((req) async {
      if (req.url.host.contains('wikipedia.org')) {
        return http.Response(
          jsonEncode({
            'query': {
              'search': [
                {
                  'title': '晚清海防',
                  'snippet': '<span class="searchmatch">海防</span>是清末重要议题。',
                },
              ],
            },
          }),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }
      return http.Response('', 404);
    });
    final results = await BookAskWebSearch.search('晚清海防', client: wikiClient);
    expect(results.length, 1);
    expect(results.first.title, '晚清海防');
    expect(results.first.snippet, '海防是清末重要议题。');
    expect(results.first.url, contains('zh.wikipedia.org/wiki/'));

    final failClient = MockClient((_) async => http.Response('err', 500));
    expect(await BookAskWebSearch.search('晚清海防', client: failClient), isEmpty);
  });

  test('BookNotesPortability 支持整书 Markdown / JSON 无损导出、导入及去重', () async {
    final srcDb = await SakuraDatabase.open(
      dbPath: ':memory:',
      factory: databaseFactoryFfi,
    );
    final dstDb = await SakuraDatabase.open(
      dbPath: ':memory:',
      factory: databaseFactoryFfi,
    );
    try {
      final book = Book(
        id: 'book_port',
        title: '雪国',
        author: '川端康成',
        format: BookFormat.txt,
        path: '/tmp/snow.txt',
        chapters: [ChapterRef(title: '第一章', charCount: 800)],
      );
      const ann = ReaderAnnotation(
        id: 'ann_1',
        bookId: 'book_port',
        chapterIndex: 0,
        startOffset: 10,
        endOffset: 24,
        quote: '穿过县界长长的隧道，便是雪国。',
        note: '开篇意象极美',
        createdAt: 100,
        updatedAt: 100,
      );
      final session = BookAskSession(
        id: 'ses_1',
        bookId: 'book_port',
        title: '开篇讨论',
        createdAt: 100,
        updatedAt: 200,
        messages: [
          BookAskMessage(
            id: 'msg_1',
            role: 'user',
            content: '这句话写什么？',
            quote: '穿过县界长长的隧道',
            createdAt: 100,
          ),
          BookAskMessage(
            id: 'msg_2',
            role: 'assistant',
            content: '描写进入雪国的转场 [第1章]。',
            citations: const [
              BookAskCitation(
                chapterIndex: 0,
                chapterTitle: '第一章',
                charOffset: 10,
              ),
              BookAskCitation(
                chapterIndex: -1,
                chapterTitle: '川端康成',
                url: 'https://zh.wikipedia.org/wiki/川端康成',
              ),
            ],
            createdAt: 200,
          ),
        ],
      );

      final md = BookNotesPortability.exportBookMarkdown(
        book: book,
        annotations: const [ann],
        sessions: [session],
      );
      expect(md, contains('# 《雪国》阅读笔记与问书合集'));
      expect(md, contains('开篇意象极美'));
      expect(md, contains('[川端康成](https://zh.wikipedia.org/wiki/川端康成)'));

      final jsonText = BookNotesPortability.exportBookJson(
        book: book,
        annotations: const [ann],
        sessions: [session],
      );

      final dstStore = ReaderAnnotationStore(database: dstDb);
      final first = await BookNotesPortability.importBookJson(
        jsonText: jsonText,
        targetBookId: 'book_target',
        annotationStore: dstStore,
        database: dstDb,
      );
      expect(first.addedAnnotations, 1);
      expect(first.addedSessions, 1);
      expect(first.addedMessages, 2);
      expect(first.skipped, 0);

      final loadedSessions = await BookNotesPortability.loadAllSessions(
        dstDb,
        'book_target',
      );
      expect(loadedSessions.length, 1);
      expect(loadedSessions.first.messages.last.citations.length, 2);
      expect(
        loadedSessions.first.messages.last.citations.last.isWebSource,
        isTrue,
      );

      // 重复导入自动跳过
      final second = await BookNotesPortability.importBookJson(
        jsonText: jsonText,
        targetBookId: 'book_target',
        annotationStore: dstStore,
        database: dstDb,
      );
      expect(second.addedAnnotations, 0);
      expect(second.addedSessions, 0);
      expect(second.addedMessages, 0);
      expect(second.skipped, 2);
    } finally {
      await srcDb.close();
      await dstDb.close();
    }
  });
}
