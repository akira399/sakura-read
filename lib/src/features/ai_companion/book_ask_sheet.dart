import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:gpt_markdown/gpt_markdown.dart';
import 'package:http/http.dart' as http;

import '../../core/database/sakura_database.dart';
import '../../data/ai_service.dart';
import '../../data/book_store.dart';
import '../../data/local_llm.dart';
import '../../data/models.dart';
import '../../data/prefs.dart';
import '../../platform/url_launcher.dart';
import '../../ui/ai_settings_page.dart';
import '../pet/pet_mood_bus.dart';
import '../reader/annotation_models.dart';
import 'book_ask_engine.dart';
import 'book_notes_portability.dart';

/// 便捷弹窗入口：在阅读器内呼出「本书问书」持久化底部抽屉。
Future<void> showBookAskSheet(
  BuildContext context, {
  required BookStore store,
  required Book book,
  required AppPrefs prefs,
  required int currentChapterIndex,
  int currentCharOffset = 0,
  String currentChapterText = '',
  String initialQuote = '',
  ReaderAnnotationStore? annotationStore,
  SakuraDatabase? database,
  AiService? aiService,
  http.Client? webSearchClient,
  void Function(int chapterIndex, int charOffset)? onJumpToChapter,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: Colors.transparent,
    builder: (_) => BookAskSheet(
      store: store,
      book: book,
      prefs: prefs,
      currentChapterIndex: currentChapterIndex,
      currentCharOffset: currentCharOffset,
      currentChapterText: currentChapterText,
      initialQuote: initialQuote,
      annotationStore: annotationStore,
      database: database,
      aiService: aiService,
      webSearchClient: webSearchClient,
      onJumpToChapter: onJumpToChapter,
    ),
  );
}

/// 受 `yldm-ai/dr-reader` 启发重构的阅读器内「本书问书」多轮抽屉：
/// - 绑定当前书籍并持久化在 SQLite（支持历史切换与新建会话）
/// - 可移除引用原文卡片 + 开关「查全书」（严格防剧透 `<= 当前章`）
/// - 4 个高频快捷能力：这人是谁 / 前情提要 / 语境解释 / 找前文段落（有引用时附「翻译」）
/// - 流式 Markdown 输出 + 可点击 `[第X章]` 跳回原文 + 存为笔记 + 导出 Markdown
class BookAskSheet extends StatefulWidget {
  const BookAskSheet({
    super.key,
    required this.store,
    required this.book,
    required this.prefs,
    required this.currentChapterIndex,
    this.currentCharOffset = 0,
    this.currentChapterText = '',
    this.initialQuote = '',
    this.annotationStore,
    this.database,
    this.aiService,
    this.webSearchClient,
    this.onJumpToChapter,
  });

  final BookStore store;
  final Book book;
  final AppPrefs prefs;
  final int currentChapterIndex;
  final int currentCharOffset;
  final String currentChapterText;
  final String initialQuote;
  final ReaderAnnotationStore? annotationStore;
  final SakuraDatabase? database;
  final AiService? aiService;
  final http.Client? webSearchClient;
  final void Function(int chapterIndex, int charOffset)? onJumpToChapter;

  @override
  State<BookAskSheet> createState() => _BookAskSheetState();
}

class _BookAskSheetState extends State<BookAskSheet> {
  static final math.Random _rng = math.Random();

  late final AiService _service;
  late final bool _ownsService;
  final TextEditingController _input = TextEditingController();
  final FocusNode _focusNode = FocusNode();
  final ScrollController _scroll = ScrollController();

  SakuraDatabase? get _db => widget.database ?? SakuraDatabase.shared;

  List<BookAskSession> _sessions = [];
  BookAskSession? _activeSession;
  bool _loadingHistory = true;
  bool _showingHistory = false;

  String _pendingQuote = '';
  bool _forceWholeBook = false;
  bool _forceWebSearch = false;
  late bool _spoilerFree;
  int? _onlineCachedCount;
  final Map<String, String> _retrievalNotes = <String, String>{};

  AiCancelToken? _cancelToken;
  bool _streaming = false;
  bool _retrieving = false;

  bool get _isConfigured {
    if (widget.prefs.aiUseLocalModel) {
      return LocalModelManager.instance.isDownloaded;
    }
    return widget.prefs.aiHttpConfigured;
  }

  int get _boundChapterNum =>
      (widget.book.chapterCount > 0
          ? widget.currentChapterIndex.clamp(0, widget.book.chapterCount - 1)
          : 0) +
      1;

  String _newId(String prefix) =>
      '${prefix}_${DateTime.now().microsecondsSinceEpoch.toRadixString(36)}_${_rng.nextInt(1 << 20).toRadixString(36)}';

  @override
  void initState() {
    super.initState();
    _ownsService = widget.aiService == null;
    _service = widget.aiService ?? AiService();
    _pendingQuote = widget.initialQuote.trim();
    _spoilerFree = widget.prefs.aiAskSpoilerFree;
    unawaited(_loadSessions());
    if (widget.book.format == BookFormat.online) {
      unawaited(
        widget.store.cachedChapterCount(widget.book.id).then((n) {
          if (mounted) setState(() => _onlineCachedCount = n);
        }),
      );
    }
  }

  void _setSpoilerFree(bool v) {
    if (_spoilerFree == v) return;
    setState(() => _spoilerFree = v);
    widget.prefs.setAiAskSpoilerFree(v);
  }

  @override
  void dispose() {
    _cancelToken?.cancel('sheet_disposed');
    if (_streaming && widget.prefs.aiUseLocalModel) {
      unawaited(LocalLlmEngine.cancel());
    }
    kPetMoodBus.onAiIdle();
    _input.dispose();
    _focusNode.dispose();
    _scroll.dispose();
    if (_ownsService) {
      _service.dispose();
    }
    super.dispose();
  }

  BookAskSession _createEmptySession() {
    final now = DateTime.now().millisecondsSinceEpoch;
    return BookAskSession(
      id: _newId('bas'),
      bookId: widget.book.id,
      title: '新对话',
      createdAt: now,
      updatedAt: now,
    );
  }

  Future<void> _loadSessions() async {
    final db = _db;
    if (db == null) {
      if (!mounted) return;
      setState(() {
        _activeSession = _createEmptySession();
        _loadingHistory = false;
      });
      return;
    }
    try {
      final rows = await db.loadBookAiSessions(widget.book.id);
      final loaded = <BookAskSession>[];
      for (final row in rows) {
        final sid = row['id']?.toString() ?? '';
        if (sid.isEmpty) continue;
        final msgRows = await db.loadBookAiMessages(sid);
        final msgs = msgRows.map(BookAskMessage.fromDbRow).toList();
        loaded.add(BookAskSession.fromDbRow(row, messages: msgs));
      }
      if (!mounted) return;
      setState(() {
        _sessions = loaded;
        _activeSession = loaded.isNotEmpty
            ? loaded.first
            : _createEmptySession();
        _loadingHistory = false;
      });
      _scrollToBottom();
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _activeSession = _createEmptySession();
        _loadingHistory = false;
      });
    }
  }

  void _startNewSession() {
    _stopGeneration();
    setState(() {
      _activeSession = _createEmptySession();
      _showingHistory = false;
    });
  }

  Future<void> _deleteSession(BookAskSession session) async {
    final db = _db;
    if (db != null) {
      await db.deleteBookAiSession(session.id);
    }
    if (!mounted) return;
    setState(() {
      _sessions.removeWhere((s) => s.id == session.id);
      if (_activeSession?.id == session.id) {
        _activeSession = _sessions.isNotEmpty
            ? _sessions.first
            : _createEmptySession();
      }
    });
  }

  Future<void> _persistSessionAndMessage(
    BookAskSession session,
    BookAskMessage message,
  ) async {
    final db = _db;
    if (db == null) return;
    try {
      await db.upsertBookAiSession(session.toDbRow());
      await db.insertBookAiMessage(message.toDbRow(session.id));
    } catch (_) {}
  }

  void _stopGeneration() {
    if (_cancelToken != null) {
      _cancelToken!.cancel('user_stopped');
      _cancelToken = null;
    }
    if (widget.prefs.aiUseLocalModel && _streaming) {
      unawaited(LocalLlmEngine.cancel());
    }
    kPetMoodBus.onAiIdle();
    if (mounted) {
      setState(() {
        _streaming = false;
        _retrieving = false;
      });
    }
  }

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients) return;
      _scroll.animateTo(
        _scroll.position.maxScrollExtent,
        duration: const Duration(milliseconds: 160),
        curve: Curves.easeOut,
      );
    });
  }

  void _snack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), duration: const Duration(seconds: 2)),
    );
  }

  Future<void> _exportMarkdown() async {
    final annotations = widget.annotationStore;
    if (annotations == null) {
      final session = _activeSession;
      if (session == null) return;
      final md = BookAskEngine.exportSessionMarkdown(
        book: widget.book,
        session: session,
      );
      await Clipboard.setData(ClipboardData(text: md));
      _snack('已复制 Markdown 笔记（含本书问书记录）');
      return;
    }
    await showBookNotesPortabilitySheet(
      context,
      book: widget.book,
      annotationStore: annotations,
      database: _db,
      onImported: () => unawaited(_loadSessions()),
    );
  }

  Future<void> _saveReplyAsNote(BookAskMessage reply) async {
    final store = widget.annotationStore;
    if (store == null) {
      await Clipboard.setData(ClipboardData(text: reply.content));
      _snack('当前未挂载笔记本，已复制回答内容');
      return;
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    final quote = _findPrecedingQuote(reply);
    await store.save(
      ReaderAnnotation(
        id: ReaderAnnotation.newId(),
        bookId: widget.book.id,
        chapterIndex: reply.chapterIndex,
        startOffset: widget.currentCharOffset,
        endOffset: widget.currentCharOffset + quote.length,
        quote: quote.isNotEmpty ? quote : '问书摘录（第 ${reply.chapterIndex + 1} 章）',
        note: reply.content.trim(),
        colorIndex: 0,
        kind: 'note',
        createdAt: now,
        updatedAt: now,
      ),
    );
    _snack('已存入本书划线笔记');
  }

  String _findPrecedingQuote(BookAskMessage reply) {
    final msgs = _activeSession?.messages ?? const [];
    final idx = msgs.indexOf(reply);
    if (idx > 0 && msgs[idx - 1].isUser) {
      return msgs[idx - 1].quote.isNotEmpty
          ? msgs[idx - 1].quote
          : msgs[idx - 1].content;
    }
    return '';
  }

  Future<void> _sendPreset(String kind) async {
    final q = _pendingQuote.trim();
    switch (kind) {
      case 'who':
        setState(() => _forceWholeBook = true);
        final prompt = q.isNotEmpty
            ? (_spoilerFree
                  ? '「$q」是谁？请基于已读前文梳理其身份、首次出场、与主角的关系及最近动态，标注章节号。'
                  : '「$q」是谁？请结合全书梳理其身份背景、首次出场、与主角的关系及关键发展，标注章节号。')
            : (_spoilerFree
                  ? '请梳理本章出场的主要人物：各自的身份、首次出场、与主角的关系，标注章节号。'
                  : '请梳理本章出场的主要人物：各自的身份背景、与主角的关系及后续核心作用，标注章节号。');
        await _sendQuestion(prompt, forceWholeBook: true);
      case 'recap':
        await _sendQuestion(
          _spoilerFree
              ? '请基于已读内容生成防剧透「前情提要」：当前主线进展、重要角色动态以及尚未解开的伏笔。'
              : '请梳理截至目前的前情提要与核心主线脉络：当前进展、重要角色动态与关键伏笔。',
          forceWholeBook: true,
          isRecap: true,
        );
      case 'explain':
        final prompt = q.isNotEmpty
            ? '请结合当前上下文，用简明中文解释这句话里的难词、典故或潜台词，并说明它在情节里的作用。'
            : '请帮我解读当前阅读段落的核心含义、暗含线索或难懂表达。';
        await _sendQuestion(prompt);
      case 'translate':
        await _sendQuestion('请自然流畅地翻译这段文字：外文或文言译为现代简体中文；现代中文则附英文对照并简析关键词。');
      case 'find':
        setState(() => _forceWholeBook = true);
        if (_input.text.trim().isEmpty) {
          _input.text = '/全书 ';
          _input.selection = TextSelection.collapsed(
            offset: _input.text.length,
          );
          _focusNode.requestFocus();
          _snack(
            _spoilerFree ? '输入想回溯的情节关键词即可在已读前文中检索' : '输入关键词即可在全书已缓存/本地章节中检索',
          );
        } else {
          await _sendQuestion(_input.text.trim(), forceWholeBook: true);
        }
    }
  }

  Future<void> _sendQuestion(
    String rawText, {
    bool forceWholeBook = false,
    bool isRecap = false,
    String? retryQuote,
  }) async {
    final trimmed = rawText.trim();
    if (trimmed.isEmpty) return;
    if (!_isConfigured) {
      _snack('请先配置 AI 接口或下载本地模型');
      return;
    }

    _stopGeneration();
    final session = _activeSession ?? _createEmptySession();
    _activeSession = session;

    final access = BookAskEngine.detectAskAccess(
      trimmed,
      forceWholeBook: forceWholeBook || _forceWholeBook,
      forceWeb: _forceWebSearch,
    );
    final questionText = access.cleanQuestion.isNotEmpty
        ? access.cleanQuestion
        : trimmed;
    final quoteToUse = (retryQuote ?? _pendingQuote).trim();
    final now = DateTime.now().millisecondsSinceEpoch;

    if (session.messages.isEmpty) {
      session.title = BookAskEngine.sessionTitleFor(questionText);
      if (!_sessions.any((s) => s.id == session.id)) {
        _sessions.insert(0, session);
      }
    }
    session.updatedAt = now;

    final priorHistory = List<BookAskMessage>.of(session.messages);
    final userMsg = BookAskMessage(
      id: _newId('bam'),
      role: 'user',
      content: questionText,
      quote: quoteToUse,
      chapterIndex: widget.currentChapterIndex,
      usedWholeBook: access.wholeBook || isRecap,
      createdAt: now,
    );
    final assistantMsg = BookAskMessage(
      id: _newId('bam'),
      role: 'assistant',
      content: '',
      chapterIndex: widget.currentChapterIndex,
      usedWholeBook: access.wholeBook || isRecap,
      createdAt: now + 1,
      streaming: true,
    );

    final token = AiCancelToken();
    _cancelToken = token;

    setState(() {
      _showingHistory = false;
      session.messages.add(userMsg);
      session.messages.add(assistantMsg);
      _input.clear();
      if (retryQuote == null) _pendingQuote = '';
      _retrieving = true;
      _streaming = true;
    });
    _scrollToBottom();
    kPetMoodBus.onAiThinking();
    unawaited(_persistSessionAndMessage(session, userMsg));

    BookAskRetrievalResult? evidence;
    var webResults = const <BookAskWebResult>[];
    try {
      final evidenceFuture = BookAskEngine.retrieveSafeEvidence(
        store: widget.store,
        book: widget.book,
        currentChapterIndex: widget.currentChapterIndex,
        currentCharOffset: widget.currentCharOffset,
        currentChapterText: widget.currentChapterText,
        question: questionText,
        quote: quoteToUse,
        useWholeBook: access.wholeBook,
        isRecap: isRecap,
        spoilerFree: _spoilerFree,
      );
      final webQuery = quoteToUse.isNotEmpty && quoteToUse.length <= 24
          ? quoteToUse
          : questionText;
      final webFuture = access.web
          ? BookAskWebSearch.search(
              webQuery,
              bookTitle: widget.book.title,
              client: widget.webSearchClient,
            )
          : Future<List<BookAskWebResult>>.value(const []);
      evidence = await evidenceFuture;
      webResults = await webFuture;
      if (!mounted || token.isCancelled) return;
      final noteParts = <String>[];
      if (evidence.usedWholeBook) {
        if (widget.book.format == BookFormat.online &&
            evidence.scannedChapters < evidence.totalSearchScope) {
          noteParts.add(
            '本地扫描已缓存 ${evidence.scannedChapters}/${evidence.totalSearchScope} 章（未缓存章跳过）',
          );
        } else {
          noteParts.add('本地检索 ${evidence.scannedChapters} 章');
        }
      }
      if (access.web) {
        noteParts.add(
          webResults.isNotEmpty ? '联网参考 ${webResults.length} 条' : '联网未命中相关网页',
        );
      }
      if (noteParts.isNotEmpty) {
        _retrievalNotes[assistantMsg.id] = noteParts.join(' · ');
      }
      setState(() => _retrieving = false);

      final messages = BookAskEngine.buildMessages(
        book: widget.book,
        currentChapterIndex: widget.currentChapterIndex,
        evidence: evidence,
        history: priorHistory,
        question: questionText,
        quote: quoteToUse,
        webResults: webResults,
        spoilerFree: _spoilerFree,
      );

      if (widget.prefs.aiUseLocalModel) {
        await _runLocal(assistantMsg, messages, token);
      } else {
        var speaking = false;
        await for (final chunk in _service.streamMessages(
          prefs: widget.prefs,
          messages: messages,
          cancelToken: token,
        )) {
          if (!mounted || token.isCancelled) break;
          if (!speaking) {
            speaking = true;
            kPetMoodBus.onAiSpeaking();
          }
          setState(() => assistantMsg.content += chunk);
          _scrollToBottom();
        }
      }

      if (!mounted || token.isCancelled) return;
      final citations = [
        ...BookAskEngine.extractChapterCitations(
          replyText: assistantMsg.content,
          book: widget.book,
          maxChapterIndex: evidence.maxChapterIndex,
          retrieved: evidence.wholeBookSnippets,
        ),
        for (final w in webResults.take(3))
          BookAskCitation(
            chapterIndex: -1,
            chapterTitle: w.title,
            snippet: w.snippet,
            url: w.url,
          ),
      ];
      setState(() {
        assistantMsg.citations = citations;
        assistantMsg.streaming = false;
        session.updatedAt = DateTime.now().millisecondsSinceEpoch;
      });
      await _persistSessionAndMessage(session, assistantMsg);
    } on AiException catch (e) {
      if (mounted && !token.isCancelled) {
        setState(() {
          assistantMsg.content = e.message;
          assistantMsg.isError = true;
          assistantMsg.streaming = false;
        });
      }
    } catch (_) {
      if (mounted && !token.isCancelled) {
        setState(() {
          assistantMsg.content = '回答生成中断了，请检查网络或模型配置后重试。';
          assistantMsg.isError = true;
          assistantMsg.streaming = false;
        });
      }
    } finally {
      if (_cancelToken == token) {
        _cancelToken = null;
      }
      kPetMoodBus.onAiIdle();
      if (mounted) {
        setState(() {
          _retrieving = false;
          _streaming = false;
          assistantMsg.streaming = false;
        });
      }
    }
  }

  Future<void> _runLocal(
    BookAskMessage assistantMsg,
    List<Map<String, dynamic>> messages,
    AiCancelToken token,
  ) async {
    final manager = LocalModelManager.instance;
    if (!manager.isReady) {
      final ok = await manager.ensureLoaded();
      if (!ok) {
        throw AiException(manager.error ?? '本地模型加载失败');
      }
    }
    final systemPrompt =
        messages.isNotEmpty && messages.first['role'] == 'system'
        ? messages.first['content']?.toString() ?? ''
        : '';
    final userPrompt = messages.isNotEmpty
        ? messages.last['content']?.toString() ?? ''
        : '';
    final req = await LocalLlmChat.buildRequest(
      history: const [],
      userText: userPrompt,
      includeReading: false,
    );
    var acc = '';
    var speaking = false;
    final stream = await LocalLlmEngine.generate(
      req.userText,
      system: systemPrompt.isNotEmpty ? systemPrompt : req.system,
      history: req.history,
    );
    await for (final event in stream) {
      if (!mounted || token.isCancelled) {
        await LocalLlmEngine.cancel();
        break;
      }
      if (event.isError) throw AiException('本地模型出错：${event.text}');
      if (event.isDone) break;
      if (!speaking) {
        speaking = true;
        kPetMoodBus.onAiSpeaking();
      }
      if (acc.isNotEmpty && event.text.startsWith(acc)) {
        acc = event.text;
      } else {
        acc += event.text;
      }
      setState(() => assistantMsg.content = LocalLlmChat.clean(acc));
      _scrollToBottom();
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final viewInsets = MediaQuery.viewInsetsOf(context).bottom;
    final maxHeight = MediaQuery.sizeOf(context).height * 0.84;

    return Padding(
      padding: EdgeInsets.only(bottom: viewInsets),
      child: Material(
        color: scheme.surface,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
        clipBehavior: Clip.antiAlias,
        child: SizedBox(
          height: maxHeight,
          child: Column(
            children: [
              // 顶部拖拽条
              Padding(
                padding: const EdgeInsets.only(top: 10, bottom: 2),
                child: Container(
                  width: 36,
                  height: 4,
                  decoration: BoxDecoration(
                    color: scheme.outlineVariant,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
              _buildHeader(scheme),
              const Divider(height: 1),
              Expanded(
                child: _loadingHistory
                    ? const Center(child: CircularProgressIndicator())
                    : _showingHistory
                    ? _buildHistoryList(scheme)
                    : _buildThread(scheme),
              ),
              const Divider(height: 1),
              _buildComposer(scheme),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildHeader(ColorScheme scheme) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 8, 8),
      child: Row(
        children: [
          Icon(Icons.auto_awesome_rounded, size: 19, color: scheme.primary),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '问书 · 《${widget.book.title}》',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w800,
                  ),
                ),
                const SizedBox(height: 2),
                GestureDetector(
                  onTap: () => _setSpoilerFree(!_spoilerFree),
                  child: Text(
                    _spoilerFree
                        ? '≤ 第 $_boundChapterNum 章 · 防剧透'
                        : '第 $_boundChapterNum 章 · 允许剧透',
                    key: const ValueKey('book-ask-spoiler-subtitle'),
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: _spoilerFree ? scheme.primary : scheme.tertiary,
                    ),
                  ),
                ),
              ],
            ),
          ),
          IconButton(
            tooltip: '新建对话',
            visualDensity: VisualDensity.compact,
            onPressed: _startNewSession,
            icon: const Icon(Icons.add_comment_outlined, size: 20),
          ),
          IconButton(
            tooltip: '本书历史对话',
            visualDensity: VisualDensity.compact,
            onPressed: () => setState(() => _showingHistory = !_showingHistory),
            icon: Icon(
              _showingHistory ? Icons.chat_outlined : Icons.history_rounded,
              size: 20,
              color: _showingHistory ? scheme.primary : null,
            ),
          ),
          IconButton(
            tooltip: '导入 / 导出笔记与对话',
            visualDensity: VisualDensity.compact,
            onPressed: _exportMarkdown,
            icon: const Icon(Icons.ios_share_rounded, size: 19),
          ),
        ],
      ),
    );
  }

  Widget _buildHistoryList(ColorScheme scheme) {
    if (_sessions.isEmpty) {
      return Center(
        child: Text(
          '还没有本书历史对话',
          style: TextStyle(color: scheme.onSurfaceVariant),
        ),
      );
    }
    return ListView.separated(
      padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 12),
      itemCount: _sessions.length,
      separatorBuilder: (_, _) => const SizedBox(height: 6),
      itemBuilder: (context, index) {
        final s = _sessions[index];
        final active = s.id == _activeSession?.id;
        return Material(
          color: active
              ? scheme.primaryContainer.withValues(alpha: 0.45)
              : scheme.surfaceContainerLow,
          borderRadius: BorderRadius.circular(14),
          child: ListTile(
            dense: true,
            title: Text(
              s.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontWeight: FontWeight.w600),
            ),
            subtitle: Text('${s.messages.length} 条消息'),
            trailing: IconButton(
              icon: const Icon(Icons.delete_outline_rounded, size: 18),
              tooltip: '删除对话',
              onPressed: () => _deleteSession(s),
            ),
            onTap: () => setState(() {
              _activeSession = s;
              _showingHistory = false;
            }),
          ),
        );
      },
    );
  }

  Widget _buildThread(ColorScheme scheme) {
    final messages = _activeSession?.messages ?? const <BookAskMessage>[];
    if (!_isConfigured) {
      return _buildUnconfiguredBanner(scheme);
    }
    if (messages.isEmpty) {
      return SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(16, 20, 16, 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '基于已读原文回答，绝不剧透第 $_boundChapterNum 章之后。',
              style: TextStyle(fontSize: 13, color: scheme.onSurfaceVariant),
            ),
            const SizedBox(height: 14),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                ActionChip(
                  avatar: const Icon(Icons.person_search_rounded, size: 16),
                  label: const Text('这人是谁'),
                  onPressed: () => _sendPreset('who'),
                ),
                ActionChip(
                  avatar: const Icon(Icons.history_edu_rounded, size: 16),
                  label: const Text('前情提要'),
                  onPressed: () => _sendPreset('recap'),
                ),
                ActionChip(
                  avatar: const Icon(Icons.menu_book_rounded, size: 16),
                  label: const Text('语境解释'),
                  onPressed: () => _sendPreset('explain'),
                ),
                ActionChip(
                  avatar: const Icon(Icons.manage_search_rounded, size: 16),
                  label: const Text('找前文段落'),
                  onPressed: () => _sendPreset('find'),
                ),
                if (_pendingQuote.isNotEmpty)
                  ActionChip(
                    avatar: const Icon(Icons.translate_rounded, size: 16),
                    label: const Text('翻译'),
                    onPressed: () => _sendPreset('translate'),
                  ),
              ],
            ),
          ],
        ),
      );
    }

    return ListView.builder(
      controller: _scroll,
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 16),
      itemCount: messages.length,
      itemBuilder: (context, index) =>
          _buildMessageBubble(messages[index], index),
    );
  }

  Widget _buildUnconfiguredBanner(ColorScheme scheme) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.auto_awesome_outlined, size: 36, color: scheme.primary),
            const SizedBox(height: 10),
            const Text(
              '还没配置 AI 模型',
              style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 6),
            Text(
              '支持 OpenAI / DeepSeek / Gemini / Kimi 或本地离线 GGUF 模型',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 12.5, color: scheme.onSurfaceVariant),
            ),
            const SizedBox(height: 14),
            FilledButton.icon(
              onPressed: () async {
                await Navigator.of(context).push(
                  MaterialPageRoute(
                    builder: (_) => AiSettingsPage(prefs: widget.prefs),
                  ),
                );
                if (mounted) setState(() {});
              },
              icon: const Icon(Icons.tune_rounded, size: 18),
              label: const Text('去配置 AI'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildMessageBubble(BookAskMessage msg, int index) {
    final scheme = Theme.of(context).colorScheme;
    if (msg.isUser) {
      return Align(
        alignment: Alignment.centerRight,
        child: Container(
          constraints: const BoxConstraints(maxWidth: 300),
          margin: const EdgeInsets.only(bottom: 12),
          padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 10),
          decoration: BoxDecoration(
            color: scheme.primaryContainer,
            borderRadius: const BorderRadius.only(
              topLeft: Radius.circular(16),
              topRight: Radius.circular(16),
              bottomLeft: Radius.circular(16),
              bottomRight: Radius.circular(4),
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (msg.quote.isNotEmpty) ...[
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 5,
                  ),
                  margin: const EdgeInsets.only(bottom: 6),
                  decoration: BoxDecoration(
                    color: scheme.surface.withValues(alpha: 0.65),
                    borderRadius: BorderRadius.circular(8),
                    border: Border(
                      left: BorderSide(color: scheme.primary, width: 2.5),
                    ),
                  ),
                  child: Text(
                    msg.quote,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      color: scheme.onSurfaceVariant,
                      height: 1.4,
                    ),
                  ),
                ),
              ],
              Text(
                msg.content,
                style: TextStyle(
                  fontSize: 13.5,
                  color: scheme.onPrimaryContainer,
                  height: 1.45,
                ),
              ),
              if (msg.usedWholeBook) ...[
                const SizedBox(height: 4),
                Text(
                  _spoilerFree ? '已启用防剧透前文检索' : '已启用全书检索',
                  style: TextStyle(
                    fontSize: 10.5,
                    color: scheme.primary,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ],
          ),
        ),
      );
    }

    return Align(
      alignment: Alignment.centerLeft,
      child: Container(
        width: double.infinity,
        margin: const EdgeInsets.only(bottom: 14),
        padding: const EdgeInsets.all(13),
        decoration: BoxDecoration(
          color: msg.isError
              ? scheme.errorContainer.withValues(alpha: 0.5)
              : scheme.surfaceContainerLow,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(
            color: msg.isError
                ? scheme.error.withValues(alpha: 0.35)
                : scheme.outlineVariant.withValues(alpha: 0.5),
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (msg.streaming && msg.content.isEmpty)
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    _retrieving
                        ? (_spoilerFree ? '正在检索已读前文…' : '正在检索全书内容…')
                        : '正在翻书思考…',
                    style: TextStyle(
                      fontSize: 12.5,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
              )
            else
              GptMarkdown(
                msg.content,
                style: TextStyle(
                  fontSize: 13.5,
                  height: 1.6,
                  color: msg.isError
                      ? scheme.onErrorContainer
                      : scheme.onSurface,
                ),
              ),
            if (!msg.streaming && _retrievalNotes[msg.id] != null) ...[
              const SizedBox(height: 6),
              Text(
                _retrievalNotes[msg.id]!,
                style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant),
              ),
            ],
            if (!msg.streaming && msg.citations.isNotEmpty) ...[
              const SizedBox(height: 10),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final c in msg.citations)
                    ActionChip(
                      visualDensity: VisualDensity.compact,
                      avatar: Icon(
                        c.isWebSource
                            ? Icons.public_rounded
                            : Icons.bookmark_outline_rounded,
                        size: 14,
                        color: scheme.primary,
                      ),
                      label: Text(
                        c.displayLabel,
                        style: const TextStyle(fontSize: 11.5),
                      ),
                      onPressed: () async {
                        if (c.isWebSource) {
                          final ok = await launchUrlString(c.url);
                          if (!ok) {
                            await Clipboard.setData(ClipboardData(text: c.url));
                            _snack('已复制来源链接');
                          }
                          return;
                        }
                        if (widget.onJumpToChapter != null) {
                          Navigator.of(context).pop();
                          widget.onJumpToChapter!(c.chapterIndex, c.charOffset);
                        }
                      },
                    ),
                ],
              ),
            ],
            if (!msg.streaming && msg.content.isNotEmpty) ...[
              const SizedBox(height: 6),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TextButton.icon(
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                    ),
                    onPressed: () {
                      Clipboard.setData(ClipboardData(text: msg.content));
                      _snack('已复制回答');
                    },
                    icon: const Icon(Icons.copy_rounded, size: 14),
                    label: const Text('复制', style: TextStyle(fontSize: 12)),
                  ),
                  if (!msg.isError)
                    TextButton.icon(
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                      ),
                      onPressed: () => _saveReplyAsNote(msg),
                      icon: const Icon(Icons.note_add_outlined, size: 14),
                      label: const Text('存为笔记', style: TextStyle(fontSize: 12)),
                    ),
                  if (msg.isError && index > 0)
                    TextButton.icon(
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                      ),
                      onPressed: () {
                        final prev = _activeSession!.messages[index - 1];
                        if (!prev.isUser) return;
                        unawaited(
                          _sendQuestion(
                            prev.content,
                            forceWholeBook: prev.usedWholeBook,
                            retryQuote: prev.quote,
                          ),
                        );
                      },
                      icon: const Icon(Icons.refresh_rounded, size: 14),
                      label: const Text('重试', style: TextStyle(fontSize: 12)),
                    ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildComposer(ColorScheme scheme) {
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (_pendingQuote.isNotEmpty)
              Container(
                margin: const EdgeInsets.only(bottom: 8),
                padding: const EdgeInsets.fromLTRB(10, 6, 4, 6),
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerHighest.withValues(alpha: 0.6),
                  borderRadius: BorderRadius.circular(10),
                  border: Border(
                    left: BorderSide(color: scheme.primary, width: 3),
                  ),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        _pendingQuote,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      tooltip: '移除引用',
                      icon: const Icon(Icons.close_rounded, size: 16),
                      onPressed: () => setState(() => _pendingQuote = ''),
                    ),
                  ],
                ),
              ),
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  FilterChip(
                    key: const ValueKey('book-ask-spoiler-toggle'),
                    visualDensity: VisualDensity.compact,
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    selected: _spoilerFree,
                    label: const Text('防剧透', style: TextStyle(fontSize: 11.5)),
                    avatar: Icon(
                      _spoilerFree
                          ? Icons.visibility_off_outlined
                          : Icons.visibility_outlined,
                      size: 14,
                      color: _spoilerFree
                          ? scheme.primary
                          : scheme.onSurfaceVariant,
                    ),
                    showCheckmark: false,
                    onSelected: _setSpoilerFree,
                  ),
                  const SizedBox(width: 6),
                  FilterChip(
                    visualDensity: VisualDensity.compact,
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    selected: _forceWholeBook,
                    label: const Text('查全书', style: TextStyle(fontSize: 11.5)),
                    avatar: Icon(
                      Icons.manage_search_rounded,
                      size: 15,
                      color: _forceWholeBook
                          ? scheme.primary
                          : scheme.onSurfaceVariant,
                    ),
                    showCheckmark: false,
                    onSelected: (v) => setState(() => _forceWholeBook = v),
                  ),
                  const SizedBox(width: 6),
                  FilterChip(
                    visualDensity: VisualDensity.compact,
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    selected: _forceWebSearch,
                    label: const Text('联网', style: TextStyle(fontSize: 11.5)),
                    avatar: Icon(
                      Icons.public_rounded,
                      size: 14,
                      color: _forceWebSearch
                          ? scheme.primary
                          : scheme.onSurfaceVariant,
                    ),
                    showCheckmark: false,
                    onSelected: (v) => setState(() => _forceWebSearch = v),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    _forceWebSearch
                        ? (_spoilerFree ? '必应/百科联网（自动防剧透）' : '必应/百科联网（允许剧透）')
                        : (_forceWholeBook
                              ? (widget.book.format == BookFormat.online &&
                                        _onlineCachedCount != null &&
                                        _onlineCachedCount! <
                                            widget.book.chapterCount
                                    ? '在线书仅已缓存 $_onlineCachedCount/${widget.book.chapterCount} 章可本地检索'
                                    : (_spoilerFree
                                          ? '将在已读前文（1–$_boundChapterNum 章）检索'
                                          : '将检索全书全部章节'))
                              : (_spoilerFree ? '已开启防剧透' : '已关闭防剧透')),
                    style: TextStyle(
                      fontSize: 11,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 6),
            Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Expanded(
                  child: TextField(
                    controller: _input,
                    focusNode: _focusNode,
                    minLines: 1,
                    maxLines: 4,
                    textInputAction: TextInputAction.send,
                    onSubmitted: (v) {
                      if (!_streaming) unawaited(_sendQuestion(v));
                    },
                    decoration: InputDecoration(
                      hintText: _spoilerFree
                          ? '问问这本书，输入 /全书 可检索已读前文…'
                          : '问问这本书，输入 /全书 可检索全书内容…',
                      hintStyle: TextStyle(
                        fontSize: 13,
                        color: scheme.onSurfaceVariant,
                      ),
                      isDense: true,
                      filled: true,
                      fillColor: scheme.surfaceContainerHighest.withValues(
                        alpha: 0.45,
                      ),
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 10,
                      ),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(18),
                        borderSide: BorderSide.none,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                _streaming
                    ? IconButton.filledTonal(
                        tooltip: '停止生成',
                        onPressed: _stopGeneration,
                        icon: const Icon(Icons.stop_rounded),
                      )
                    : IconButton.filled(
                        tooltip: '发送',
                        onPressed: () => unawaited(_sendQuestion(_input.text)),
                        icon: const Icon(Icons.arrow_upward_rounded),
                      ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
