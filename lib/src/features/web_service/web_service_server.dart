import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../data/backup_service.dart';
import '../../data/book_store.dart';
import '../../data/prefs.dart';
import '../../platform/native_bridge.dart';
import '../../source/models.dart';
import '../../source/source_store.dart';

/// 局域网 HTTP Web 服务（对齐阅读 3.0 Web 服务端与局域网备份互传）。
///
/// 提供：
/// - `GET /`：网页控制台（查看书架、上传本地书、粘贴导入书源、下载/上传备份）
/// - `GET /api/bookshelf`：书架 JSON
/// - `POST /api/uploadBook?name=xxx.txt`：上传 TXT/EPUB 直接入架
/// - `GET /api/bookSources` & `POST /api/bookSources`：读取/导入书源
/// - `GET /api/backup` & `GET /api/lanTransfer`：生成并下载全量备份 ZIP
/// - `POST /api/restore`：上传备份 ZIP 直接恢复
class WebServiceServer {
  WebServiceServer({
    required this.prefs,
    required this.bookStore,
    required this.sourceStore,
    this.onLog,
  });

  final AppPrefs prefs;
  final BookStore bookStore;
  final SourceStore sourceStore;
  final void Function(String line)? onLog;

  HttpServer? _server;
  String _hostIp = '127.0.0.1';
  int _port = 1122;

  bool get isRunning => _server != null;
  int get port => _port;
  String get hostIp => _hostIp;
  String get url => 'http://$_hostIp:$_port';

  void _log(String msg) {
    final now = DateTime.now();
    final hh = now.hour.toString().padLeft(2, '0');
    final mm = now.minute.toString().padLeft(2, '0');
    final ss = now.second.toString().padLeft(2, '0');
    onLog?.call('[$hh:$mm:$ss] $msg');
  }

  Future<String> start({int port = 1122}) async {
    await stop();
    _port = port;
    _hostIp = await _detectLocalIp();
    final server = await HttpServer.bind(InternetAddress.anyIPv4, port);
    _server = server;
    _port = server.port;
    _log('Web 服务已启动：$url');
    unawaited(
      server.forEach((req) async {
        try {
          await _handle(req);
        } catch (e) {
          _log('请求异常 ${req.uri.path}: $e');
          try {
            req.response
              ..statusCode = HttpStatus.internalServerError
              ..write(jsonEncode({'error': e.toString()}));
            await req.response.close();
          } catch (_) {}
        }
      }),
    );
    return url;
  }

  Future<void> stop() async {
    final s = _server;
    _server = null;
    if (s != null) {
      await s.close(force: true);
      _log('Web 服务已停止');
    }
  }

  Future<void> _handle(HttpRequest req) async {
    final path = req.uri.path;
    final method = req.method.toUpperCase();
    req.response.headers.add('Access-Control-Allow-Origin', '*');
    req.response.headers.add(
      'Access-Control-Allow-Methods',
      'GET, POST, OPTIONS',
    );
    req.response.headers.add(
      'Access-Control-Allow-Headers',
      'Content-Type, X-File-Name',
    );

    if (method == 'OPTIONS') {
      req.response.statusCode = HttpStatus.noContent;
      await req.response.close();
      return;
    }

    if (method == 'GET' && (path == '/' || path == '/index.html')) {
      req.response.headers.contentType = ContentType.html;
      req.response.write(_consoleHtml);
      await req.response.close();
      _log('GET /');
      return;
    }

    if (method == 'GET' && path == '/api/bookshelf') {
      final list = bookStore.books
          .map(
            (b) => {
              'id': b.id,
              'title': b.title,
              'author': b.author,
              'format': b.format.name,
              'progress': b.progressLabel,
              'chapterCount': b.chapterCount,
              'latestChapterTitle': b.latestChapterTitle,
            },
          )
          .toList();
      await _json(req.response, {'books': list, 'count': list.length});
      _log('GET /api/bookshelf (${list.length})');
      return;
    }

    if (method == 'GET' && path == '/api/bookSources') {
      final list = sourceStore.sources.map((s) => s.toJson()).toList();
      await _json(req.response, list);
      _log('GET /api/bookSources (${list.length})');
      return;
    }

    if (method == 'POST' && path == '/api/bookSources') {
      final body = await utf8.decoder.bind(req).join();
      final decoded = jsonDecode(body);
      final parsed = BookSource.listFromJson(decoded);
      final report = sourceStore.addAll(parsed);
      await _json(req.response, {
        'ok': true,
        'added': report.added,
        'updated': report.updated,
      });
      _log('POST /api/bookSources (+${report.added} / ~${report.updated})');
      return;
    }

    if (method == 'POST' && path == '/api/uploadBook') {
      final name =
          req.uri.queryParameters['name'] ??
          req.headers.value('X-File-Name') ??
          'upload_${DateTime.now().millisecondsSinceEpoch}.txt';
      final safeName = Uri.decodeComponent(name)
          .replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
      final dirs = await NativeBridge.appDirs();
      final target = File('${dirs.files}/imports/$safeName');
      await target.parent.create(recursive: true);
      final bytes = await _readBytes(req);
      await target.writeAsBytes(bytes, flush: true);
      final res = await bookStore.importFile(target.path);
      await _json(req.response, {
        'ok': res.success,
        'book': res.book?.title ?? safeName,
      });
      _log('POST /api/uploadBook ($safeName)');
      return;
    }

    if (method == 'GET' &&
        (path == '/api/backup' || path == '/api/lanTransfer')) {
      final backupSvc = BackupService(
        prefs: prefs,
        bookStoreOverride: bookStore,
        sourceStoreOverride: sourceStore,
      );
      final zipFile = await backupSvc.createBackup();
      final bytes = await zipFile.readAsBytes();
      req.response.headers.contentType = ContentType('application', 'zip');
      req.response.headers.add(
        'Content-Disposition',
        'attachment; filename="sakura-backup.zip"',
      );
      req.response.add(bytes);
      await req.response.close();
      _log('GET $path (${bytes.length} bytes)');
      return;
    }

    if (method == 'POST' && path == '/api/restore') {
      final bytes = await _readBytes(req);
      final dirs = await NativeBridge.appDirs();
      final tmp = File('${dirs.cache}/web-restore.zip');
      await tmp.writeAsBytes(bytes, flush: true);
      final backupSvc = BackupService(
        prefs: prefs,
        bookStoreOverride: bookStore,
        sourceStoreOverride: sourceStore,
      );
      final result = await backupSvc.restore(tmp);
      await _json(req.response, {
        'ok': result.hasRestored,
        'summary': result.summary,
      });
      _log('POST /api/restore (${result.hasRestored ? "OK" : "EMPTY"})');
      return;
    }

    req.response.statusCode = HttpStatus.notFound;
    await _json(req.response, {'error': 'Not Found'});
  }

  static Future<void> _json(HttpResponse resp, Object data) async {
    resp.headers.contentType = ContentType.json;
    resp.write(jsonEncode(data));
    await resp.close();
  }

  static Future<List<int>> _readBytes(HttpRequest req) async {
    final chunks = <int>[];
    await for (final chunk in req) {
      chunks.addAll(chunk);
    }
    return chunks;
  }

  static Future<String> _detectLocalIp() async {
    try {
      final ifaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLinkLocal: false,
      );
      for (final iface in ifaces) {
        for (final addr in iface.addresses) {
          if (!addr.isLoopback && !addr.address.startsWith('169.254.')) {
            return addr.address;
          }
        }
      }
    } catch (_) {}
    return '127.0.0.1';
  }

  static const String _consoleHtml = '''<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width,initial-scale=1" />
<title>樱读 Web 控制台</title>
<style>
  body{font-family:system-ui,-apple-system,sans-serif;max-width:860px;margin:24px auto;padding:0 16px;background:#faf8f6;color:#241b25}
  .card{background:#fff;border:1px solid #e7dfe4;border-radius:16px;padding:16px;margin-bottom:14px}
  button{background:#e86a92;color:#fff;border:none;border-radius:10px;padding:8px 16px;font-weight:600;cursor:pointer}
  textarea{width:100%;height:110px;border-radius:10px;border:1px solid #d7ccd3;padding:8px;font-family:monospace}
</style>
</head>
<body>
  <h1>🌸 樱读 Web 控制台</h1>
  <div class="card">
    <h3>书架</h3>
    <div id="shelf">加载中…</div>
  </div>
  <div class="card">
    <h3>上传本地书籍 (.txt / .epub)</h3>
    <input type="file" id="bookFile" accept=".txt,.epub" />
    <button onclick="uploadBook()">上传入架</button>
    <p id="bookMsg"></p>
  </div>
  <div class="card">
    <h3>导入书源 (Legado JSON)</h3>
    <textarea id="srcJson" placeholder="粘贴 bookSource.json 内容"></textarea><br/>
    <button onclick="importSources()">导入书源</button>
    <p id="srcMsg"></p>
  </div>
  <div class="card">
    <h3>备份与恢复</h3>
    <a href="/api/backup"><button>下载完整备份 ZIP</button></a>
  </div>
<script>
async function loadShelf(){
  const r = await fetch('/api/bookshelf'); const d = await r.json();
  document.getElementById('shelf').innerHTML = d.books.length
    ? d.books.map(b => `<div><b>\${b.title}</b> · \${b.author||''} (\${b.progress})</div>`).join('')
    : '书架为空';
}
async function uploadBook(){
  const f = document.getElementById('bookFile').files[0]; if(!f) return;
  const buf = await f.arrayBuffer();
  const r = await fetch('/api/uploadBook?name='+encodeURIComponent(f.name), {method:'POST', body:buf});
  const d = await r.json(); document.getElementById('bookMsg').textContent = '已导入：'+d.book; loadShelf();
}
async function importSources(){
  const r = await fetch('/api/bookSources', {method:'POST', body:document.getElementById('srcJson').value});
  const d = await r.json(); document.getElementById('srcMsg').textContent = `新增 \${d.added}，更新 \${d.updated}`;
}
loadShelf();
</script>
</body></html>''';
}
