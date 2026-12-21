import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/database/sakura_database.dart';
import '../../data/models.dart';
import '../../platform/native_bridge.dart';
import '../reader/annotation_models.dart';
import 'book_ask_engine.dart';

/// 单本书笔记与 AI 对话导入统计。
class BookNotesImportResult {
  const BookNotesImportResult({
    required this.addedAnnotations,
    required this.addedSessions,
    required this.addedMessages,
    required this.skipped,
  });

  final int addedAnnotations;
  final int addedSessions;
  final int addedMessages;
  final int skipped;

  String get summary =>
      '导入完成：新增笔记 $addedAnnotations 条、对话 $addedSessions 组（$addedMessages 条消息）'
      '${skipped > 0 ? '，跳过重复 $skipped 项' : ''}';
}

/// 单本书「划线批注 + 本书 AI 问书对话」无损导入导出（`.md` / `.json`）。
class BookNotesPortability {
  BookNotesPortability._();

  static const String formatTag = 'sakura_notes_v1';

  /// 导出整本书的全部划线批注与全部 AI 问书对话为易读 Markdown。
  static String exportBookMarkdown({
    required Book book,
    required List<ReaderAnnotation> annotations,
    required List<BookAskSession> sessions,
  }) {
    final buf = StringBuffer()
      ..writeln('# 《${book.title}》阅读笔记与问书合集')
      ..writeln();
    if (book.author.isNotEmpty) {
      buf.writeln('- 作者：${book.author}');
    }
    buf
      ..writeln('- 划线与批注：${annotations.length} 条')
      ..writeln('- AI 问书会话：${sessions.length} 组')
      ..writeln();

    if (annotations.isNotEmpty) {
      buf
        ..writeln('## 划线与批注')
        ..writeln();
      for (final a in annotations) {
        buf.writeln('> ${a.quote.replaceAll('\n', '\n> ')}');
        if (a.note.trim().isNotEmpty) {
          buf.writeln('\n批注：${a.note.trim()}');
        }
        buf.writeln('\n— 第 ${a.chapterIndex + 1} 章\n');
      }
    }

    if (sessions.isNotEmpty) {
      buf
        ..writeln('## AI 问书对话记录')
        ..writeln();
      for (final s in sessions) {
        buf
          ..writeln('### 会话：${s.title}')
          ..writeln();
        for (final msg in s.messages) {
          if (msg.isError) continue;
          if (msg.isUser) {
            buf.writeln('**问**：${msg.content.trim()}');
            if (msg.quote.trim().isNotEmpty) {
              buf.writeln('\n> ${msg.quote.trim().replaceAll('\n', '\n> ')}');
            }
            buf.writeln();
          } else {
            buf.writeln(msg.content.trim());
            if (msg.citations.isNotEmpty) {
              buf.writeln(
                '\n引用：${msg.citations.map((c) => c.isWebSource ? '[${c.displayLabel}](${c.url})' : c.displayLabel).join('、')}',
              );
            }
            buf.writeln();
          }
        }
      }
    }

    return buf.toString().trim();
  }

  /// 导出无损 `sakura_notes_v1` JSON 包（可用于跨设备无损导入与去重）。
  static String exportBookJson({
    required Book book,
    required List<ReaderAnnotation> annotations,
    required List<BookAskSession> sessions,
  }) {
    final payload = <String, dynamic>{
      'format': formatTag,
      'version': 1,
      'bookId': book.id,
      'bookTitle': book.title,
      'author': book.author,
      'exportedAt': DateTime.now().toIso8601String(),
      'annotations': annotations.map((a) => a.toDbRow()).toList(),
      'sessions': sessions
          .map(
            (s) => {
              ...s.toDbRow(),
              'messages': s.messages
                  .where((m) => !m.isError)
                  .map((m) => m.toDbRow(s.id))
                  .toList(),
            },
          )
          .toList(),
    };
    return const JsonEncoder.withIndent('  ').convert(payload);
  }

  /// 从无损 JSON 导入笔记与对话至目标书籍（按 ID 去重，保留本地已有记录）。
  static Future<BookNotesImportResult> importBookJson({
    required String jsonText,
    required String targetBookId,
    required ReaderAnnotationStore annotationStore,
    SakuraDatabase? database,
  }) async {
    final decoded = jsonDecode(jsonText);
    if (decoded is! Map) {
      throw const FormatException('不是有效的笔记备份 JSON');
    }

    var addedAnnotations = 0;
    var addedSessions = 0;
    var addedMessages = 0;
    var skipped = 0;

    final existingAnnIds = annotationStore.all.map((a) => a.id).toSet();
    final rawAnns = decoded['annotations'];
    if (rawAnns is List) {
      for (final item in rawAnns) {
        if (item is! Map) {
          skipped++;
          continue;
        }
        final map = Map<String, Object?>.from(item);
        final id = map['id']?.toString() ?? '';
        if (id.isEmpty || existingAnnIds.contains(id)) {
          skipped++;
          continue;
        }
        map['book_id'] = targetBookId;
        await annotationStore.save(ReaderAnnotation.fromDbRow(map));
        existingAnnIds.add(id);
        addedAnnotations++;
      }
    }

    final db = database;
    final rawSessions = decoded['sessions'];
    if (db != null && rawSessions is List) {
      final existingSessions = await db.loadBookAiSessions(targetBookId);
      final existingSessionIds = existingSessions
          .map((s) => s['id']?.toString() ?? '')
          .toSet();

      for (final rawS in rawSessions) {
        if (rawS is! Map) {
          skipped++;
          continue;
        }
        final sid = rawS['id']?.toString() ?? '';
        if (sid.isEmpty) {
          skipped++;
          continue;
        }
        final isNewSession = !existingSessionIds.contains(sid);
        if (isNewSession) {
          await db.upsertBookAiSession({
            'id': sid,
            'book_id': targetBookId,
            'title': rawS['title']?.toString() ?? '导入的对话',
            'created_at': (rawS['created_at'] as num?)?.toInt() ?? 0,
            'updated_at': (rawS['updated_at'] as num?)?.toInt() ?? 0,
          });
          existingSessionIds.add(sid);
          addedSessions++;
        } else {
          skipped++;
        }

        final existingMsgIds = (await db.loadBookAiMessages(sid))
            .map((m) => m['id']?.toString() ?? '')
            .toSet();
        final rawMsgs = rawS['messages'];
        if (rawMsgs is List) {
          for (final rawM in rawMsgs) {
            if (rawM is! Map) continue;
            final mid = rawM['id']?.toString() ?? '';
            if (mid.isEmpty || existingMsgIds.contains(mid)) {
              continue;
            }
            final msgMap = Map<String, Object?>.from(rawM);
            msgMap['session_id'] = sid;
            await db.insertBookAiMessage(msgMap);
            existingMsgIds.add(mid);
            addedMessages++;
          }
        }
      }
    }

    return BookNotesImportResult(
      addedAnnotations: addedAnnotations,
      addedSessions: addedSessions,
      addedMessages: addedMessages,
      skipped: skipped,
    );
  }

  /// 读取某本书的全部持久化问书会话。
  static Future<List<BookAskSession>> loadAllSessions(
    SakuraDatabase? db,
    String bookId,
  ) async {
    if (db == null) return const [];
    final rows = await db.loadBookAiSessions(bookId);
    final result = <BookAskSession>[];
    for (final row in rows) {
      final sid = row['id']?.toString() ?? '';
      if (sid.isEmpty) continue;
      final msgs = (await db.loadBookAiMessages(sid))
          .map(BookAskMessage.fromDbRow)
          .toList();
      result.add(BookAskSession.fromDbRow(row, messages: msgs));
    }
    return result;
  }

  static String _sanitizeFileName(String name) =>
      name.replaceAll(RegExp(r'[\\/:*?"<>|\r\n]+'), '_').trim();

  /// 将导出文件写入下载目录或应用私有目录。
  static Future<File> writeExportFile({
    required String baseFileName,
    required String content,
    String? dirOverride,
  }) async {
    final safeName = _sanitizeFileName(baseFileName);
    Directory dir;
    if (dirOverride != null) {
      dir = Directory(dirOverride);
    } else {
      final dirs = await NativeBridge.appDirs();
      final downloadCandidate = Directory(
        '/storage/emulated/0/Download/SakuraRead',
      );
      dir = Platform.isAndroid
          ? downloadCandidate
          : Directory('${dirs.files}/exports');
      try {
        await dir.create(recursive: true);
      } catch (_) {
        dir = Directory('${dirs.files}/exports');
      }
    }
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    final file = File('${dir.path}/$safeName');
    await file.writeAsString(content, flush: true);
    return file;
  }
}

/// 弹出「本书笔记与 AI 对话导入导出」操作面板。
Future<void> showBookNotesPortabilitySheet(
  BuildContext context, {
  required Book book,
  required ReaderAnnotationStore annotationStore,
  SakuraDatabase? database,
  VoidCallback? onImported,
}) async {
  final messenger = ScaffoldMessenger.maybeOf(context);
  final db = database ?? SakuraDatabase.shared;

  void toast(String msg) {
    messenger?.showSnackBar(
      SnackBar(content: Text(msg), duration: const Duration(seconds: 3)),
    );
  }

  await showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    builder: (ctx) => SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(8, 0, 8, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.description_outlined),
              title: const Text('导出 Markdown 笔记（.md）'),
              subtitle: const Text('合并本书全部划线批注与 AI 问书记录，同时复制到剪贴板'),
              onTap: () async {
                Navigator.pop(ctx);
                try {
                  final sessions = await BookNotesPortability.loadAllSessions(
                    db,
                    book.id,
                  );
                  final md = BookNotesPortability.exportBookMarkdown(
                    book: book,
                    annotations: annotationStore.highlightsAndNotes,
                    sessions: sessions,
                  );
                  await Clipboard.setData(ClipboardData(text: md));
                  final file = await BookNotesPortability.writeExportFile(
                    baseFileName: '${book.title}-笔记与问书.md',
                    content: md,
                  );
                  toast('已复制并导出至：${file.path}');
                } catch (e) {
                  toast('导出失败：$e');
                }
              },
            ),
            ListTile(
              leading: const Icon(Icons.data_object_rounded),
              title: const Text('导出无损备份（.json）'),
              subtitle: const Text('保留完整偏移量、颜色与会话历史，可按 ID 去重恢复'),
              onTap: () async {
                Navigator.pop(ctx);
                try {
                  final sessions = await BookNotesPortability.loadAllSessions(
                    db,
                    book.id,
                  );
                  final jsonText = BookNotesPortability.exportBookJson(
                    book: book,
                    annotations: annotationStore.highlightsAndNotes,
                    sessions: sessions,
                  );
                  final file = await BookNotesPortability.writeExportFile(
                    baseFileName: '${book.title}-sakura-notes.json',
                    content: jsonText,
                  );
                  toast('无损备份已导出至：${file.path}');
                } catch (e) {
                  toast('导出失败：$e');
                }
              },
            ),
            ListTile(
              leading: const Icon(Icons.file_upload_outlined),
              title: const Text('导入笔记与对话（.json）'),
              subtitle: const Text('从 sakura-notes.json 恢复，自动跳过重复条目'),
              onTap: () async {
                Navigator.pop(ctx);
                try {
                  final picked = await NativeBridge.pickBackupFile();
                  if (picked == null || picked.isEmpty) return;
                  final content = await File(picked).readAsString();
                  final result = await BookNotesPortability.importBookJson(
                    jsonText: content,
                    targetBookId: book.id,
                    annotationStore: annotationStore,
                    database: db,
                  );
                  onImported?.call();
                  toast(result.summary);
                } catch (e) {
                  toast('导入失败：$e');
                }
              },
            ),
          ],
        ),
      ),
    ),
  );
}
