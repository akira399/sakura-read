import 'package:flutter/material.dart';

import '../../core/database/sakura_database.dart';
import '../../source/legado_native_engine.dart';
import '../../source/models.dart';

/// 章评 / 章节笔记底栏弹层（支持书源 `ruleReview` 在线章评 + 本地 SQLite 笔记）。
Future<void> showChapterReviewSheet(
  BuildContext context, {
  required String bookId,
  required int chapterIndex,
  required String chapterTitle,
  BookSource? source,
  String? chapterUrl,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (_) => FractionallySizedBox(
      heightFactor: 0.72,
      child: ChapterReviewSheet(
        bookId: bookId,
        chapterIndex: chapterIndex,
        chapterTitle: chapterTitle,
        source: source,
        chapterUrl: chapterUrl,
      ),
    ),
  );
}

class ChapterReviewSheet extends StatefulWidget {
  const ChapterReviewSheet({
    super.key,
    required this.bookId,
    required this.chapterIndex,
    required this.chapterTitle,
    this.source,
    this.chapterUrl,
  });

  final String bookId;
  final int chapterIndex;
  final String chapterTitle;
  final BookSource? source;
  final String? chapterUrl;

  @override
  State<ChapterReviewSheet> createState() => _ChapterReviewSheetState();
}

class _ChapterReviewSheetState extends State<ChapterReviewSheet> {
  final TextEditingController _ctrl = TextEditingController();
  List<Map<String, Object?>> _localReviews = [];
  List<Map<String, String>> _onlineReviews = [];
  bool _loadingOnline = false;

  @override
  void initState() {
    super.initState();
    _loadLocal();
    _loadOnline();
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  Future<void> _loadLocal() async {
    final db = SakuraDatabase.shared;
    if (db == null) return;
    final rows = await db.loadTableRows(
      'local_chapter_reviews',
      orderBy: 'created_at DESC',
    );
    if (!mounted) return;
    setState(() {
      _localReviews = rows
          .where(
            (r) =>
                r['book_id'] == widget.bookId &&
                r['chapter_index'] == widget.chapterIndex,
          )
          .toList();
    });
  }

  Future<void> _loadOnline() async {
    final src = widget.source;
    final reviewRule = src?.reviewRule;
    final url = reviewRule?.reviewUrl ?? widget.chapterUrl;
    if (src == null || reviewRule == null || url == null || url.isEmpty) return;
    if (!LegadoNativeEngine.isAvailable) return;
    setState(() => _loadingOnline = true);
    try {
      final list = await LegadoNativeEngine.getReview(src, url);
      if (mounted) setState(() => _onlineReviews = list);
    } catch (_) {
    } finally {
      if (mounted) setState(() => _loadingOnline = false);
    }
  }

  Future<void> _addLocal() async {
    final text = _ctrl.text.trim();
    if (text.isEmpty) return;
    final db = SakuraDatabase.shared;
    final row = <String, Object?>{
      'id': 'rev_${DateTime.now().microsecondsSinceEpoch}',
      'book_id': widget.bookId,
      'chapter_index': widget.chapterIndex,
      'author': '我',
      'content': text,
      'created_at': DateTime.now().millisecondsSinceEpoch,
    };
    if (db != null) {
      await db.upsertTableRow('local_chapter_reviews', row);
    }
    _ctrl.clear();
    if (mounted) {
      setState(() => _localReviews = [row, ..._localReviews]);
    }
  }

  Future<void> _deleteLocal(String id) async {
    final db = SakuraDatabase.shared;
    if (db != null) {
      await db.deleteTableRow('local_chapter_reviews', 'id = ?', [id]);
    }
    if (mounted) {
      setState(
        () =>
            _localReviews = _localReviews.where((r) => r['id'] != id).toList(),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final bottom = MediaQuery.viewInsetsOf(context).bottom;
    return Padding(
      padding: EdgeInsets.only(bottom: bottom),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Text(
              '章评 · ${widget.chapterTitle}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.titleMedium
                  ?.copyWith(fontWeight: FontWeight.w700),
            ),
          ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              children: [
                if (_loadingOnline)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 12),
                    child: Center(child: CircularProgressIndicator()),
                  ),
                if (_onlineReviews.isNotEmpty) ...[
                  Text(
                    '书源章评 (${_onlineReviews.length})',
                    style: Theme.of(context).textTheme.labelMedium,
                  ),
                  const SizedBox(height: 6),
                  for (final r in _onlineReviews)
                    Card(
                      child: ListTile(
                        title: Text(
                          r['content'] ?? '',
                          style: const TextStyle(fontSize: 13.5),
                        ),
                        subtitle: Text(
                          '${r['author'] ?? '书友'} ${r['time'] ?? ''}'.trim(),
                          style: const TextStyle(fontSize: 11.5),
                        ),
                      ),
                    ),
                  const SizedBox(height: 12),
                ],
                Text(
                  '我的本章想法 (${_localReviews.length})',
                  style: Theme.of(context).textTheme.labelMedium,
                ),
                const SizedBox(height: 6),
                if (_localReviews.isEmpty)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 16),
                    child: Text('还没有写下想法，在下方记录一句吧～'),
                  )
                else
                  for (final r in _localReviews)
                    Card(
                      child: ListTile(
                        title: Text(
                          (r['content'] ?? '').toString(),
                          style: const TextStyle(fontSize: 13.5),
                        ),
                        trailing: IconButton(
                          icon: const Icon(Icons.delete_outline_rounded),
                          onPressed: () =>
                              _deleteLocal((r['id'] ?? '').toString()),
                        ),
                      ),
                    ),
              ],
            ),
          ),
          const Divider(height: 1),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _ctrl,
                    decoration: const InputDecoration(
                      hintText: '写下本章想法…',
                      isDense: true,
                    ),
                    onSubmitted: (_) => _addLocal(),
                  ),
                ),
                const SizedBox(width: 8),
                FilledButton(onPressed: _addLocal, child: const Text('发送')),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
