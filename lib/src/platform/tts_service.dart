import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'native_bridge.dart';
import '../data/tts_voice_catalog.dart';
import '../data/tts_voice_store.dart';
import 'offline_tts.dart';

/// 系统朗读（TTS）服务：封装原生 TextToSpeech。
///
/// - 自动挑选可用引擎（优先中文可用者）；
/// - 支持**手动指定引擎**（用户反馈：一加等机型自带引擎被忽略 → 朗读不可用）；
/// - 指定引擎失败时**自动回退**到其它可用引擎，避免「用不了」；
/// - 系统一个引擎都没有时，**兜底用内置离线语音**（sherpa-onnx 合成 +
///   原生 MediaPlayer 播放），彻底解决「系统未安装 TTS 引擎 → 听不了书」；
/// - 「按段落」朗读：一次播报一段，播完自动播下一段，便于跳段 / 调速；
/// - 播放器状态通过 [ChangeNotifier] 暴露给 UI。
class TtsService extends ChangeNotifier {
  TtsService._();

  static final TtsService instance = TtsService._();

  /// 与原生共用的通道名（见 MainActivity.kt）。
  static const MethodChannel _channel = MethodChannel('sakuramanga/native');

  bool _supported = false;
  bool _ready = false;
  bool _speaking = false;
  bool _paused = false;
  String? _lastError;

  /// 用户指定的引擎包名（null / 空 = 交给系统挑默认）。
  String? _preferredEngine;

  /// 当前实际生效的引擎（用于诊断提示）。
  String? _activeEngine;

  /// 当前朗读的段落序号（-1 = 未开始）。
  int _index = -1;

  /// 待朗读的段落列表。
  List<String> _paragraphs = const [];

  /// 是否正在用内置离线语音（系统引擎全都用不了时的兜底）。
  bool _usingOffline = false;

  /// 当前选中的语音包 id 与说话人（多说话人模型用）。
  String _voicePack = ttsVoiceCatalog.first.id;
  int _voiceSid = 0;

  /// 当前语音包 id。
  String get voicePack => _voicePack;

  /// 当前说话人编号。
  int get voiceSid => _voiceSid;

  /// 内置离线语音的合成目录（WAV 落地位置）。
  String? _offlineDir;

  /// 当前语速（内置离线语音合成时按它调速）。
  double _rate = 1.0;

  /// 合成请求序号：只播放「最新一次」合成结果，避免暂停后残留的音频抢播。
  int _speakSeq = 0;

  /// 预合成下一段缓存键（index|rate|sid|hash）及正在进行中的 Future。
  String? _prefetchKey;
  Future<bool>? _prefetchFuture;
  int? _prefetchSeq;

  /// 定时停止状态。
  Timer? _sleepTimer;
  DateTime? _sleepUntil;
  bool _stopAfterChapter = false;
  Timer? _sleepUiTick;

  /// 定时结束触发自动停播时的通知回调。
  VoidCallback? onSleepStopped;

  String _mediaTitle = '樱读听书';
  String _mediaSubtitle = '';

  String? _activeBookId;
  int _activeChapterIndex = 0;
  List<SpeechParagraph> _activeSpeechParagraphs = const [];
  bool _floatingOverlayEnabled = false;
  bool _advancingChapter = false;

  String? get activeBookId => _activeBookId;
  int get activeChapterIndex => _activeChapterIndex;
  List<SpeechParagraph> get activeSpeechParagraphs => _activeSpeechParagraphs;
  bool get floatingOverlayEnabled => _floatingOverlayEnabled;
  String get mediaTitle => _mediaTitle;
  String get mediaSubtitle => _mediaSubtitle;

  /// 更新当前正在朗读的书籍与章节会话（供全局迷你条、系统悬浮窗及退出阅读页后续播使用）。
  void setActiveSession({
    required String bookId,
    required int chapterIndex,
    required String bookTitle,
    required String chapterTitle,
    required List<SpeechParagraph> paragraphs,
  }) {
    _activeBookId = bookId;
    _activeChapterIndex = chapterIndex;
    _activeSpeechParagraphs = paragraphs;
    setNowPlayingMeta(title: bookTitle, subtitle: chapterTitle);
  }

  /// 清理当前朗读会话归属。
  void clearActiveSession() {
    _activeBookId = null;
    _activeChapterIndex = 0;
    _activeSpeechParagraphs = const [];
  }

  /// 即时同步系统悬浮窗开关到原生前台服务。
  Future<void> setFloatingOverlayEnabled(bool value) async {
    if (_floatingOverlayEnabled == value) return;
    _floatingOverlayEnabled = value;
    await NativeBridge.setTtsFloatingOverlay(value);
    if (_speaking || _paused) {
      unawaited(_syncMediaNotification());
    }
    notifyListeners();
  }

  /// 更新媒体通知栏展示的书名与章节名（供蓝牙 / 锁屏 / 通知栏展示）。
  void setNowPlayingMeta({required String title, String subtitle = ''}) {
    _mediaTitle = title.trim().isEmpty ? '樱读听书' : title.trim();
    _mediaSubtitle = subtitle.trim();
    if (_speaking || _paused) {
      unawaited(_syncMediaNotification());
    }
  }

  Future<void> _syncMediaNotification() async {
    final state = _speaking
        ? 'playing'
        : _paused
        ? 'paused'
        : 'stopped';
    final progress = (_index >= 0 && _paragraphs.isNotEmpty)
        ? '第 ${_index + 1} / ${_paragraphs.length} 段'
        : '';
    try {
      await _channel.invokeMethod('ttsUpdateMediaNotification', {
        'state': state,
        'title': _mediaTitle,
        'subtitle': _mediaSubtitle,
        'progress': progress,
        'overlayEnabled': _floatingOverlayEnabled,
      });
    } catch (_) {}
  }

  Duration? get sleepRemaining {
    final until = _sleepUntil;
    if (until == null) return null;
    final rem = until.difference(DateTime.now());
    if (rem.isNegative) return Duration.zero;
    return rem;
  }

  bool get stopAfterChapter => _stopAfterChapter;

  bool get hasSleepTimer => _sleepUntil != null || _stopAfterChapter;

  void setSleepTimer(Duration? duration) {
    _sleepTimer?.cancel();
    _sleepTimer = null;
    _sleepUiTick?.cancel();
    _sleepUiTick = null;
    if (duration == null) {
      _sleepUntil = null;
      notifyListeners();
      return;
    }
    _stopAfterChapter = false;
    _sleepUntil = DateTime.now().add(duration);
    _sleepTimer = Timer(duration, () {
      _sleepTimer = null;
      _sleepUiTick?.cancel();
      _sleepUiTick = null;
      _sleepUntil = null;
      unawaited(stop());
      onSleepStopped?.call();
      notifyListeners();
    });
    _sleepUiTick = Timer.periodic(const Duration(seconds: 15), (_) {
      if (_sleepUntil == null) {
        _sleepUiTick?.cancel();
        _sleepUiTick = null;
        return;
      }
      notifyListeners();
    });
    notifyListeners();
  }

  void setStopAfterChapter(bool value) {
    _sleepTimer?.cancel();
    _sleepTimer = null;
    _sleepUiTick?.cancel();
    _sleepUiTick = null;
    _sleepUntil = null;
    _stopAfterChapter = value;
    notifyListeners();
  }

  void cancelSleepTimer() {
    _sleepTimer?.cancel();
    _sleepTimer = null;
    _sleepUiTick?.cancel();
    _sleepUiTick = null;
    _sleepUntil = null;
    _stopAfterChapter = false;
    notifyListeners();
  }

  /// 每个段落的音高（AI 分角色朗读用；null = 全部用 [_pitch]）。
  ///
  /// 用户反馈「番茄那种自动分角色阅读功能支持吗」——本地按对白 / 旁白
  /// 识别，给每个角色一个稳定的音高，逐段下发，不需要联网。
  List<double>? _pitchMap;

  /// 当前基础音高（分角色时作为基准值）。
  double _pitch = 1.0;

  /// 用户选定的音色名（空 = 引擎默认）。
  String? _voice;

  /// 播完一段后的回调（用于翻页 / 滚动跟随）。
  void Function(int index)? onParagraph;

  /// 全部播完的回调。
  VoidCallback? onFinished;

  /// 阅读页不在前台/已退出时，本章播完后由全局协调器接管续播下一章。
  Future<bool> Function(String bookId, int nextChapterIndex)?
  onBackgroundNextChapter;

  /// 后台续播进度回调（即使阅读页已退出，也能把最新章节与偏移持久化到书架）。
  void Function(String bookId, int chapterIndex, int offset)?
  onBackgroundProgress;

  /// 点击媒体通知或系统悬浮窗返回阅读页时的回调。
  VoidCallback? onOpenReaderRequested;

  bool get supported => _supported;
  bool get ready => _ready;
  bool get speaking => _speaking;
  bool get paused => _paused;
  String? get lastError => _lastError;
  int get index => _index;
  int get total => _paragraphs.length;

  /// 用户指定的引擎（设置页展示用）。
  String? get preferredEngine => _preferredEngine;

  /// 实际生效的引擎（可能与指定值不同：指定失败时回退过）。
  String? get activeEngine => _activeEngine;

  /// 当前是否在用内置离线语音（设置页据此显示「内置语音」）。
  bool get usingOffline => _usingOffline;

  /// 设置页用的引擎候选列表：内置语音排在最前，避免用户「一个都装不了」。
  static const String builtinEngineId = OfflineTtsEngine.engineId;

  /// 指定朗读引擎（null / 空 = 系统默认）；会重置连接以便下次用新引擎。
  Future<void> setPreferredEngine(String? engine) async {
    final next = (engine == null || engine.isEmpty) ? null : engine;
    if (_preferredEngine == next) return;
    // 换引擎必须重建原生 TTS 实例（否则继续用旧引擎）
    await _teardown();
    _preferredEngine = next;
    notifyListeners();
  }

  /// 初始化（惰性）：探测引擎并尝试建立 TTS 连接。
  ///
  /// 返回 true = 可用；false = 设备无可用引擎（调用方应提示用户去安装）。
  ///
  /// 关键改进（用户反馈「一加15自带语音引擎，用不了朗读」）：
  /// 以前只试「指定引擎（默认 null → 系统默认）」一次，失败即放弃。
  /// 现在按「用户指定 → 系统默认 → 逐个可用引擎」依次尝试，
  /// 任一成功即可用——显著提高国产 ROM（自带引擎未注册为默认）的成功率。
  ///
  /// 最后还有一层兜底：系统引擎全都用不了时启动**内置离线语音**
  /// （用户反馈「朗读暂时不可用 · 系统未安装语音合成引擎」）。
  Future<bool> ensureReady() async {
    if (_ready) return true;
    if (_supported && _lastError != null && _preferredEngine == null) {
      return false;
    }
    _supported = true;

    // 用户显式选了内置语音 → 不走系统引擎，直接起离线引擎
    if (_preferredEngine == builtinEngineId) {
      return _ensureOffline();
    }

    final candidates = <String?>[
      if (_preferredEngine != null) _preferredEngine,
      null, // 系统默认（让系统自己挑）
      ...await engines(), // 兜底：逐个试设备上所有引擎
    ];

    for (final engine in candidates) {
      final ok = await _tryInit(engine);
      if (ok) {
        _ready = true;
        _usingOffline = false;
        _activeEngine = engine ?? _activeEngine ?? 'system';
        _lastError = null;
        if (_voice != null && _voice!.isNotEmpty) {
          await _applyVoice();
        }
        notifyListeners();
        return true;
      }
    }

    // 系统引擎全军覆没 → 内置离线语音兜底
    if (await _ensureOffline()) return true;

    _ready = false;
    _lastError = OfflineTtsEngine.instance.lastError ?? '系统未安装可用的语音引擎，或引擎初始化失败';
    notifyListeners();
    return false;
  }

  /// 切换内置离线语音的语音包 / 说话人。
  ///
  /// 单说话人包只换模型；多说话人包（如 aishell3 的 174 人）不重启引擎，
  /// 只换 synthesize 的 sid。
  Future<bool> setVoicePack(String packId, int sid) async {
    final changed = _voicePack != packId || _voiceSid != sid;
    _voicePack = packId;
    _voiceSid = sid;
    if (changed) {
      _prefetchKey = null;
      _prefetchFuture = null;
    }
    if (!_usingOffline) {
      // 还没起引擎，等真正朗读时按新配置加载
      return true;
    }
    final ok = await _applyVoicePack();
    if (changed && _speaking) {
      unawaited(_speakCurrent(flush: true));
    }
    return ok;
  }

  /// 把当前语音包配置应用到引擎。
  Future<bool> _applyVoicePack() async {
    final pack = ttsVoicePackById(_voicePack);
    final engine = OfflineTtsEngine.instance;
    if (pack == null || pack.bundled) {
      return engine.resetToBundled();
    }
    try {
      final dir = await TtsVoiceStore.instance.packDir(pack.id);
      final files = resolveTtsVoiceFiles(dir);
      if (files == null) {
        _lastError = '语音包「${pack.name}」文件不完整，请重新下载';
        notifyListeners();
        return await engine.resetToBundled();
      }
      final ok = await engine.configureVoice(dir: dir, files: files);
      if (!ok) {
        _lastError = engine.lastError ?? '语音包加载失败，已回到内置音色';
        notifyListeners();
        return await engine.resetToBundled();
      }
      return true;
    } catch (e) {
      _lastError = '语音包加载失败：$e';
      notifyListeners();
      return await engine.resetToBundled();
    }
  }

  /// 启动内置离线语音（失败返回 false）。
  Future<bool> _ensureOffline() async {
    final ok = await _applyVoicePack();
    if (ok) {
      _ready = true;
      _usingOffline = true;
      _activeEngine = builtinEngineId;
      _lastError = null;
      notifyListeners();
    }
    return ok;
  }

  /// 用指定引擎尝试初始化（失败返回 false，不抛异常）。
  Future<bool> _tryInit(String? engine) async {
    try {
      final ok = await _channel.invokeMethod<bool>('ttsInit', {
        'engine': engine,
      });
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  /// 断开原生 TTS（换引擎 / 重试前调用）。
  Future<void> _teardown() async {
    try {
      await _channel.invokeMethod('ttsShutdown');
    } catch (_) {}
    _ready = false;
    _speaking = false;
    _index = -1;
    _usingOffline = false;
  }

  /// 重置错误状态并强制重新初始化（设置页「重试」用）。
  Future<bool> reinit() async {
    await _teardown();
    _lastError = null;
    _supported = false;
    notifyListeners();
    return ensureReady();
  }

  /// 设备上可用的 TTS 引擎包名列表。
  Future<List<String>> engines() async {
    try {
      final list = await _channel.invokeListMethod<String>('ttsEngines');
      return list ?? const [];
    } catch (_) {
      return const [];
    }
  }

  /// 开始朗读一组段落（从 [from] 段开始）。
  Future<void> start(
    List<String> paragraphs, {
    int from = 0,
    double rate = 1.0,
    double pitch = 1.0,
    List<double>? pitches,
  }) async {
    if (!await ensureReady()) return;
    _pitchMap = pitches;
    await _applyVoice();
    _paragraphs = paragraphs.where((p) => p.trim().isNotEmpty).toList();
    if (_paragraphs.isEmpty) return;
    _index = from.clamp(0, _paragraphs.length - 1);
    _lastError = null;
    _paused = false;
    _speaking = true;
    await _setRate(rate);
    await _setPitch(pitch);
    _listenNative();
    await _speakCurrent(flush: true);
    unawaited(_syncMediaNotification());
    notifyListeners();
  }

  /// 继续朗读（暂停后恢复 / 从头开始）。
  Future<void> resume({
    double rate = 1.0,
    double pitch = 1.0,
    List<double>? pitches,
  }) async {
    if (_paragraphs.isEmpty) return;
    if (!await ensureReady()) return;
    if (pitches != null) _pitchMap = pitches;
    await _applyVoice();
    _lastError = null;
    _paused = false;
    _speaking = true;
    await _setRate(rate);
    await _setPitch(pitch);
    await _speakCurrent(flush: true);
    unawaited(_syncMediaNotification());
    notifyListeners();
  }

  /// 暂停（停止当前播报，保留进度）。
  Future<void> pause() async {
    _paused = true;
    _speaking = false;
    _speakSeq++;
    try {
      await _channel.invokeMethod('ttsStop');
    } catch (_) {}
    unawaited(_syncMediaNotification());
    notifyListeners();
  }

  /// 停止并清空。
  Future<void> stop() async {
    _paused = false;
    _speaking = false;
    _index = -1;
    _paragraphs = const [];
    _lastError = null;
    _speakSeq++;
    _clearPrefetch();
    cancelSleepTimer();
    clearActiveSession();
    try {
      await _channel.invokeMethod('ttsStop');
    } catch (_) {}
    unawaited(_syncMediaNotification());
    notifyListeners();
  }

  void _clearPrefetch() {
    _prefetchKey = null;
    _prefetchFuture = null;
    _prefetchSeq = null;
  }

  /// 跳到指定段落。
  Future<void> seek(int index, {double rate = 1.0}) async {
    if (_paragraphs.isEmpty) return;
    _index = index.clamp(0, _paragraphs.length - 1);
    if (_activeBookId != null && _index < _activeSpeechParagraphs.length) {
      onBackgroundProgress?.call(
        _activeBookId!,
        _activeChapterIndex,
        _activeSpeechParagraphs[_index].offset,
      );
    }
    if (!_speaking) {
      unawaited(_syncMediaNotification());
      notifyListeners();
      return;
    }
    await _setRate(rate);
    await _speakCurrent(flush: true);
    unawaited(_syncMediaNotification());
    notifyListeners();
  }

  /// 下一段 / 上一段。
  Future<void> next({double rate = 1.0}) => seek(_index + 1, rate: rate);

  /// 后台播控用：若已到章尾则自动切下一章，否则播下一段。
  Future<void> nextOrAdvanceChapter({double rate = 1.0}) async {
    if (_paragraphs.isEmpty) return;
    if (_index >= _paragraphs.length - 1) {
      await _handleChapterComplete();
      return;
    }
    await next(rate: rate);
  }

  Future<void> previous({double rate = 1.0}) => seek(_index - 1, rate: rate);

  /// 调整语速（立即生效于后续段落）。
  Future<void> setRate(double rate) async {
    await _setRate(rate);
    if (_speaking) {
      // 重新播报当前段以应用新语速
      await _speakCurrent(flush: true);
    }
  }

  Future<void> setPitch(double pitch) => _setPitch(pitch);

  /// 设备当前引擎支持的音色名列表（只含中文音色；空 = 引擎不提供）。
  Future<List<String>> voices() async {
    if (_usingOffline) return const [];
    try {
      final list = await _channel.invokeListMethod<String>('ttsVoices');
      return list ?? const [];
    } catch (_) {
      return const [];
    }
  }

  /// 指定音色（空 = 引擎默认音色）。
  ///
  /// 用户反馈「不能自己选择男声和女声」——音色名持久化在设置里，
  /// 每次开始朗读前自动套用（换引擎时由原生返回 false，静默忽略）。
  Future<bool> setPreferredVoice(String voice) async {
    _voice = voice.isEmpty ? null : voice;
    final ok = await _applyVoice();
    if (!_usingOffline && _speaking && ok) {
      await _speakCurrent(flush: true);
    }
    return ok;
  }

  Future<bool> _applyVoice() async {
    if (_usingOffline) return false;
    try {
      final ok = await _channel.invokeMethod<bool>('ttsSetVoice', {
        'name': _voice,
      });
      return ok ?? false;
    } catch (_) {
      return false;
    }
  }

  Future<void> _setRate(double rate) async {
    // 内置离线语音在合成时按 _rate 调速，无需下发原生（系统引擎才会用到）
    _rate = rate;
    if (_usingOffline) return;
    try {
      await _channel.invokeMethod('ttsSetRate', {'rate': rate});
    } catch (_) {}
  }

  Future<void> _setPitch(double pitch, {bool remember = true}) async {
    if (remember) _pitch = pitch;
    // 内置离线语音靠原生 MediaPlayer 的变速不变调模拟音调（男声 / 女声），
    // 所以这里不跳过，仍然下发；系统引擎走同一通道的 setPitch。
    try {
      await _channel.invokeMethod('ttsSetPitch', {'pitch': pitch});
    } catch (_) {}
  }

  Future<void> _speakCurrent({bool flush = true}) async {
    final i = _index;
    if (i < 0 || i >= _paragraphs.length) return;
    // 分角色朗读：每段用自己的音高；没分配就回落用户设定的基础音高。
    final map = _pitchMap;
    final wanted = (map != null && i < map.length) ? map[i] : _pitch;
    await _setPitch(wanted, remember: false);
    if (_usingOffline) {
      await _speakOffline(_paragraphs[i], i);
      return;
    }
    try {
      await _channel.invokeMethod('ttsSpeak', {
        'text': _paragraphs[i],
        'utteranceId': 'p$i',
        'flush': flush,
      });
    } catch (_) {}
  }

  String _offlinePrefetchKey(int index, String clean) =>
      '$index|${_rate.toStringAsFixed(2)}|$_voiceSid|${clean.hashCode}';

  /// 内置离线语音：优先复用预合成结果 → 交给原生播放 → 后台预合成下一段以消除停顿。
  Future<void> _speakOffline(String text, int index) async {
    final engine = OfflineTtsEngine.instance;
    final seq = ++_speakSeq;
    final dir = await _offlinePath();
    if (!_speaking) return;
    final clean = text.replaceAll(RegExp(r'[\u0001-\u0008\u000b-\u001f]'), '');
    final key = _offlinePrefetchKey(index, clean);
    final outPath = '$dir/p$index.wav';

    bool ok;
    if (_prefetchKey == key && _prefetchFuture != null) {
      ok = await _prefetchFuture!;
      _prefetchFuture = null;
    } else {
      _prefetchKey = key;
      _prefetchSeq = seq;
      ok = await engine.synthesize(
        clean,
        outPath: outPath,
        speed: _rate,
        sid: _voiceSid,
      );
    }

    // 合成期间用户可能已经暂停 / 跳段 / 点了下一段：只播最新那次
    if (seq != _speakSeq || !_speaking || _index != index) return;
    if (!ok) {
      _lastError = engine.lastError ?? '内置语音合成失败';
      notifyListeners();
      await _onOfflineError();
      return;
    }
    try {
      await _channel.invokeMethod<bool>('ttsPlayFile', {
        'path': outPath,
        'utteranceId': 'p$index',
      });
    } catch (_) {}

    if (seq == _speakSeq && _speaking && !_paused) {
      unawaited(_prefetchOffline(index + 1, seq, dir));
    }
  }

  Future<void> _prefetchOffline(int nextIndex, int seq, String dir) async {
    if (nextIndex < 0 || nextIndex >= _paragraphs.length) return;
    if (!_speaking || _paused || seq != _speakSeq) return;
    final clean = _paragraphs[nextIndex].replaceAll(
      RegExp(r'[\u0001-\u0008\u000b-\u001f]'),
      '',
    );
    if (clean.trim().isEmpty) return;
    final key = _offlinePrefetchKey(nextIndex, clean);
    if (_prefetchKey == key && _prefetchFuture != null) return;
    _prefetchKey = key;
    _prefetchSeq = seq;
    final fut = OfflineTtsEngine.instance.synthesize(
      clean,
      outPath: '$dir/p$nextIndex.wav',
      speed: _rate,
      sid: _voiceSid,
    );
    _prefetchFuture = fut;
    try {
      await fut;
    } catch (_) {
      if (_prefetchSeq == seq && _prefetchKey == key) {
        _prefetchFuture = null;
      }
    }
  }

  /// 合成文件落地目录（App 缓存目录下 tts_speech/）。
  Future<String> _offlinePath() async {
    final cached = _offlineDir;
    if (cached != null) return cached;
    final dirs = await NativeBridge.appDirs();
    final dir = Directory('${dirs.cache}/tts_speech');
    if (!dir.existsSync()) dir.createSync(recursive: true);
    _offlineDir = dir.path;
    return dir.path;
  }

  /// 内置语音出错：停下来并提示，避免「点了朗读没反应」。
  Future<void> _onOfflineError() async {
    _speaking = false;
    notifyListeners();
    onError?.call(_lastError ?? '内置语音出错了');
  }

  /// 朗读出错时的回调（UI 用来弹提示）。
  void Function(String message)? onError;

  bool _listening = false;

  Future<void> _handleChapterComplete() async {
    final finishedCb = onFinished;
    if (finishedCb != null) {
      _speaking = false;
      _index = -1;
      _clearPrefetch();
      unawaited(_syncMediaNotification());
      finishedCb();
      notifyListeners();
      return;
    }
    final bookId = _activeBookId;
    final bgNext = onBackgroundNextChapter;
    if (!_stopAfterChapter &&
        bgNext != null &&
        bookId != null &&
        !_advancingChapter) {
      _advancingChapter = true;
      try {
        final started = await bgNext(bookId, _activeChapterIndex + 1);
        if (started) return;
      } catch (_) {
      } finally {
        _advancingChapter = false;
      }
    }
    _speaking = false;
    _paused = false;
    _index = -1;
    _paragraphs = const [];
    _clearPrefetch();
    clearActiveSession();
    unawaited(_syncMediaNotification());
    notifyListeners();
  }

  @visibleForTesting
  Future<void> handleChapterCompleteForTest() => _handleChapterComplete();

  /// 监听原生侧的播报进度事件（start / done / error）。
  void _listenNative() {
    if (_listening) return;
    _listening = true;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'ttsOpenReader') {
        onOpenReaderRequested?.call();
        return;
      }
      if (call.method == 'ttsMediaCommand') {
        final cmd = call.arguments as String?;
        switch (cmd) {
          case 'toggle':
            if (_speaking) {
              await pause();
            } else if (_paused && _paragraphs.isNotEmpty) {
              await resume(rate: _rate, pitch: _pitch, pitches: _pitchMap);
            }
          case 'play':
            if (_paused && _paragraphs.isNotEmpty) {
              await resume(rate: _rate, pitch: _pitch, pitches: _pitchMap);
            }
          case 'pause':
            if (_speaking) await pause();
          case 'next':
            if (_paragraphs.isNotEmpty) {
              if (_index >= _paragraphs.length - 1) {
                await _handleChapterComplete();
              } else {
                await next(rate: _rate);
              }
            }
          case 'prev':
            if (_paragraphs.isNotEmpty) await previous(rate: _rate);
          case 'stop':
            await stop();
        }
        return;
      }
      if (call.method != 'ttsState') return;
      final args = (call.arguments as Map?) ?? {};
      final state = args['state'] as String?;
      switch (state) {
        case 'start':
          if (_lastError != null) {
            _lastError = null;
            notifyListeners();
          }
          break;
        case 'done':
          if (!_speaking || _paused) return;
          final uttId = (args['utteranceId'] as String?) ?? '';
          if (uttId.isNotEmpty && uttId != 'p$_index') return;
          _lastError = null;
          final next = _index + 1;
          if (next >= _paragraphs.length) {
            await _handleChapterComplete();
            return;
          }
          _index = next;
          if (_activeBookId != null && next < _activeSpeechParagraphs.length) {
            onBackgroundProgress?.call(
              _activeBookId!,
              _activeChapterIndex,
              _activeSpeechParagraphs[next].offset,
            );
          }
          onParagraph?.call(next);
          unawaited(_syncMediaNotification());
          notifyListeners();
          await _speakCurrent(flush: true);
          break;
        case 'error':
          final uttId = (args['utteranceId'] as String?) ?? '';
          if (_usingOffline && uttId.isEmpty) {
            return;
          }
          _speaking = false;
          _clearPrefetch();
          _lastError = '朗读出错，请检查语音引擎';
          unawaited(_syncMediaNotification());
          notifyListeners();
          onError?.call(_lastError!);
          break;
      }
    });
  }

  /// 释放原生资源（App 退出时调用）。
  Future<void> shutdown() async {
    _clearPrefetch();
    cancelSleepTimer();
    try {
      await _channel.invokeMethod('ttsShutdown');
    } catch (_) {}
    _ready = false;
    _speaking = false;
    _index = -1;
    _usingOffline = false;
    OfflineTtsEngine.instance.dispose();
  }
}

/// 一段可朗读文本 + 它在原文中的起始偏移（用于朗读自动跟随）。
class SpeechParagraph {
  const SpeechParagraph(this.text, this.offset);

  final String text;

  /// 在传入原文中的字符起始位置。
  final int offset;
}

/// EPUB 插图占位标记：`\u0001IMG:文件名\u0001`（与 EpubParser 保持一致）。
///
/// 朗读前必须整段剔除，否则语音引擎会把标记里的文件名逐字念出来。
final RegExp _imageMarker = RegExp('\u0001IMG:[^\u0001]*\u0001');

/// 把章节正文切成适合朗读的段落（带原文偏移）。
///
/// 规则：按行切 → 去空行 → 合并相邻短行到 [maxLen] 以内；超长行按标点断句。
List<SpeechParagraph> splitForSpeechWithOffsets(
  String text, {
  int maxLen = 200,
  int minLen = 40,
}) {
  final out = <SpeechParagraph>[];
  final buf = StringBuffer();
  var bufStart = -1;

  void flush() {
    final s = buf.toString().trim();
    if (s.isNotEmpty && bufStart >= 0) out.add(SpeechParagraph(s, bufStart));
    buf.clear();
    bufStart = -1;
  }

  var lineStart = 0;
  for (final rawLine in text.split('\n')) {
    final start = lineStart;
    lineStart += rawLine.length + 1; // +1 为换行符
    // 插图标记（\u0001IMG:pic1.png\u0001）不是正文：不剔掉的话内置语音会把
    // 「IMG pic1 png」逐字念出来（系统引擎同样会照读）。这里先整段移除，
    // 只剩标记的行自然变空行被跳过；offset 仍按原始行首计算，不影响自动跟读。
    final line = rawLine
        .replaceAll(_imageMarker, '')
        .replaceAll('［插图］', '')
        .replaceAll('　', ' ')
        .replaceAll('\r', '')
        .trim();
    if (line.isEmpty) continue;

    if (line.length > maxLen) {
      flush();
      for (final seg in _splitLongLineWithOffsets(
        rawLine,
        start,
        maxLen,
        minLen,
      )) {
        out.add(seg);
      }
      continue;
    }
    if (buf.isEmpty) {
      bufStart = start;
      buf.write(line);
    } else if (buf.length + line.length + 1 <= maxLen) {
      buf.write(' ');
      buf.write(line);
    } else {
      flush();
      bufStart = start;
      buf.write(line);
    }
    if (buf.length >= maxLen) flush();
  }
  flush();
  return out;
}

/// 把超长行按标点切成 [maxLen] 以内的片段（保留原行内偏移）。
List<SpeechParagraph> _splitLongLineWithOffsets(
  String rawLine,
  int lineStart,
  int maxLen,
  int minLen,
) {
  final out = <SpeechParagraph>[];
  final line = rawLine;
  var start = 0;
  while (start < line.length) {
    var end = (start + maxLen).clamp(0, line.length);
    if (end < line.length) {
      final window = line.substring(start, end);
      final cut = window.lastIndexOf(RegExp(r'[。！？；，、…]'));
      if (cut >= minLen) end = start + cut + 1;
    }
    final seg = line.substring(start, end).trim();
    if (seg.isNotEmpty) {
      out.add(SpeechParagraph(seg, lineStart + start));
    }
    start = end;
  }
  return out;
}

/// 把章节正文切成适合朗读的段落（只要文本）。
List<String> splitForSpeech(String text, {int maxLen = 200, int minLen = 40}) =>
    splitForSpeechWithOffsets(
      text,
      maxLen: maxLen,
      minLen: minLen,
    ).map((p) => p.text).toList();
