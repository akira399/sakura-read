import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

import '../../data/backup_service.dart';
import '../../data/book_store.dart';
import '../../data/prefs.dart';
import '../../platform/native_bridge.dart';
import '../../source/source_store.dart';
import 'web_service_server.dart';

/// Web 服务与局域网备份互传控制台（对齐阅读 3.0 Web 服务）。
class WebServicePage extends StatefulWidget {
  const WebServicePage({
    super.key,
    required this.prefs,
    required this.bookStore,
    required this.sourceStore,
  });

  final AppPrefs prefs;
  final BookStore bookStore;
  final SourceStore sourceStore;

  @override
  State<WebServicePage> createState() => _WebServicePageState();
}

class _WebServicePageState extends State<WebServicePage> {
  late final WebServiceServer _server;
  final TextEditingController _portCtrl = TextEditingController(text: '1122');
  final TextEditingController _peerCtrl = TextEditingController();
  final List<String> _logs = [];
  bool _receiving = false;

  @override
  void initState() {
    super.initState();
    _server = WebServiceServer(
      prefs: widget.prefs,
      bookStore: widget.bookStore,
      sourceStore: widget.sourceStore,
      onLog: (line) {
        if (!mounted) return;
        setState(() {
          _logs.insert(0, line);
          if (_logs.length > 40) _logs.removeLast();
        });
      },
    );
  }

  @override
  void dispose() {
    _server.stop();
    _portCtrl.dispose();
    _peerCtrl.dispose();
    super.dispose();
  }

  Future<void> _toggle() async {
    if (_server.isRunning) {
      await _server.stop();
    } else {
      final port = int.tryParse(_portCtrl.text.trim()) ?? 1122;
      try {
        await _server.start(port: port.clamp(1024, 65535));
      } catch (e) {
        if (mounted) {
          ScaffoldMessenger.of(context)
              .showSnackBar(SnackBar(content: Text('启动失败：$e')));
        }
      }
    }
    if (mounted) setState(() {});
  }

  Future<void> _receiveLanBackup() async {
    var base = _peerCtrl.text.trim();
    if (base.isEmpty) return;
    if (!base.startsWith('http://') && !base.startsWith('https://')) {
      base = 'http://$base';
    }
    if (base.endsWith('/')) base = base.substring(0, base.length - 1);
    setState(() => _receiving = true);
    try {
      final resp = await http
          .get(Uri.parse('$base/api/lanTransfer'))
          .timeout(const Duration(seconds: 25));
      if (resp.statusCode != 200) {
        throw StateError('HTTP ${resp.statusCode}');
      }
      final dirs = await NativeBridge.appDirs();
      final tmp = File('${dirs.cache}/lan-transfer.zip');
      await tmp.writeAsBytes(resp.bodyBytes, flush: true);
      final svc = BackupService(
        prefs: widget.prefs,
        bookStoreOverride: widget.bookStore,
        sourceStoreOverride: widget.sourceStore,
      );
      final res = await svc.restore(tmp);
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(res.summary)));
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('局域网拉取失败：$e')));
      }
    } finally {
      if (mounted) setState(() => _receiving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final running = _server.isRunning;
    return Scaffold(
      appBar: AppBar(title: const Text('Web 服务与局域网传输')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      const Expanded(
                        child: Text(
                          '局域网 Web 控制台',
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                      Switch(value: running, onChanged: (_) => _toggle()),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Text(
                    running
                        ? '同一 Wi-Fi 下用电脑或另一台手机浏览器打开：'
                        : '开启后可在电脑浏览器管理书架、传书、导入书源和下载备份。',
                    style: const TextStyle(fontSize: 12.5),
                  ),
                  if (running) ...[
                    const SizedBox(height: 10),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 10,
                      ),
                      decoration: BoxDecoration(
                        color: Theme.of(context).colorScheme.primaryContainer,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: SelectableText(
                              _server.url,
                              style: TextStyle(
                                fontWeight: FontWeight.w700,
                                color: Theme.of(context)
                                    .colorScheme
                                    .onPrimaryContainer,
                              ),
                            ),
                          ),
                          IconButton(
                            tooltip: '复制地址',
                            color: Theme.of(context)
                                .colorScheme
                                .onPrimaryContainer,
                            icon: const Icon(Icons.copy_rounded, size: 18),
                            onPressed: () {
                              Clipboard.setData(
                                ClipboardData(text: _server.url),
                              );
                              ScaffoldMessenger.of(context).showSnackBar(
                                const SnackBar(content: Text('已复制 Web 服务地址')),
                              );
                            },
                          ),
                        ],
                      ),
                    ),
                  ],
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      const Text('端口：'),
                      SizedBox(
                        width: 96,
                        child: TextField(
                          controller: _portCtrl,
                          enabled: !running,
                          keyboardType: TextInputType.number,
                          decoration: const InputDecoration(isDense: true),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    '局域网接收备份',
                    style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
                  ),
                  const SizedBox(height: 6),
                  const Text(
                    '输入另一台开启 Web 服务的设备地址，一键拉取并恢复其全量备份。',
                    style: TextStyle(fontSize: 12.5),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: _peerCtrl,
                    decoration: const InputDecoration(
                      labelText: '发送端地址',
                      hintText: 'http://192.168.1.10:1122',
                    ),
                  ),
                  const SizedBox(height: 10),
                  FilledButton.icon(
                    onPressed: _receiving ? null : _receiveLanBackup,
                    icon: _receiving
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.download_rounded, size: 18),
                    label: Text(_receiving ? '接收中…' : '拉取并恢复备份'),
                  ),
                ],
              ),
            ),
          ),
          if (_logs.isNotEmpty) ...[
            const SizedBox(height: 12),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      '运行日志',
                      style: TextStyle(fontWeight: FontWeight.w700),
                    ),
                    const SizedBox(height: 6),
                    for (final l in _logs)
                      Text(
                        l,
                        style: const TextStyle(
                          fontSize: 11.5,
                          fontFamily: 'monospace',
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
