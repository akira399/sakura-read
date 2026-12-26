import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

enum AudioPlayState { idle, loading, playing, paused, completed, error }

/// Cross-page audiobook streaming controller backed by Android `AudioStreamPlayer`.
class AudioBookPlayer extends ChangeNotifier {
  AudioBookPlayer._() : _bindPlatform = true {
    _eventSub = _events.receiveBroadcastStream().listen(
      _handleNativeEvent,
      onError: (Object err) {
        _state = AudioPlayState.error;
        _errorMessage = '$err';
        notifyListeners();
      },
    );
  }

  /// Injectable test constructor that avoids touching platform channels.
  AudioBookPlayer.forTest() : _bindPlatform = false;

  static final AudioBookPlayer instance = AudioBookPlayer._();

  static const MethodChannel _channel = MethodChannel(
    'sakuraread/audio_player',
  );
  static const EventChannel _events = EventChannel(
    'sakuraread/audio_player_events',
  );

  final bool _bindPlatform;
  StreamSubscription<dynamic>? _eventSub;
  Timer? _sleepTimer;

  AudioPlayState _state = AudioPlayState.idle;
  int _positionMs = 0;
  int _durationMs = 0;
  int _bufferedPercent = 0;
  double _speed = 1.0;
  Duration? _sleepRemaining;
  bool _sleepAfterChapter = false;
  String? _errorMessage;
  String? _activeBookId;
  int _activeChapterIndex = 0;
  String _activeTitle = '';
  String _activeSubtitle = '';

  VoidCallback? onNextRequested;
  VoidCallback? onPrevRequested;
  VoidCallback? onTrackCompleted;

  AudioPlayState get state => _state;
  int get positionMs => _positionMs;
  int get durationMs => _durationMs;
  int get bufferedPercent => _bufferedPercent;
  double get speed => _speed;
  Duration? get sleepRemaining => _sleepRemaining;
  bool get sleepAfterChapter => _sleepAfterChapter;
  String? get errorMessage => _errorMessage;
  String? get activeBookId => _activeBookId;
  int get activeChapterIndex => _activeChapterIndex;
  String get activeTitle => _activeTitle;
  String get activeSubtitle => _activeSubtitle;
  bool get isPlaying => _state == AudioPlayState.playing;
  bool get isLoading => _state == AudioPlayState.loading;

  void _handleNativeEvent(dynamic raw) {
    if (raw is! Map) return;
    final event = raw['event']?.toString() ?? '';
    if (event == 'state') {
      final s = raw['state']?.toString() ?? '';
      _state = switch (s) {
        'loading' => AudioPlayState.loading,
        'playing' => AudioPlayState.playing,
        'paused' => AudioPlayState.paused,
        'completed' => AudioPlayState.completed,
        'error' => AudioPlayState.error,
        _ => AudioPlayState.idle,
      };
      _positionMs = (raw['positionMs'] as num?)?.toInt() ?? _positionMs;
      _durationMs = (raw['durationMs'] as num?)?.toInt() ?? _durationMs;
      _bufferedPercent =
          (raw['bufferedPercent'] as num?)?.toInt() ?? _bufferedPercent;
      if (_state != AudioPlayState.error) _errorMessage = null;
      notifyListeners();
    } else if (event == 'error') {
      _state = AudioPlayState.error;
      _errorMessage = raw['message']?.toString() ?? '音频播放失败';
      notifyListeners();
    } else if (event == 'completed') {
      _state = AudioPlayState.completed;
      notifyListeners();
      if (_sleepAfterChapter) {
        _sleepAfterChapter = false;
        _cancelSleepTimer();
        notifyListeners();
        return;
      }
      onTrackCompleted?.call();
    } else if (event == 'command') {
      final cmd = raw['command']?.toString() ?? '';
      if (cmd == 'next') {
        onNextRequested?.call();
      } else if (cmd == 'prev') {
        onPrevRequested?.call();
      } else if (cmd == 'stop') {
        _state = AudioPlayState.idle;
        notifyListeners();
      }
    }
  }

  Future<void> playTrack({
    required String bookId,
    required int chapterIndex,
    required String url,
    Map<String, String> headers = const {},
    required String title,
    String subtitle = '',
    int startPositionMs = 0,
    bool overlayEnabled = false,
  }) async {
    _activeBookId = bookId;
    _activeChapterIndex = chapterIndex;
    _activeTitle = title;
    _activeSubtitle = subtitle;
    _positionMs = startPositionMs.clamp(0, 1 << 30);
    _durationMs = 0;
    _bufferedPercent = 0;
    _errorMessage = null;
    _state = _bindPlatform ? AudioPlayState.loading : AudioPlayState.playing;
    notifyListeners();
    if (!_bindPlatform) return;
    try {
      await _channel.invokeMethod<void>('play', {
        'url': url,
        'headers': headers,
        'title': title,
        'subtitle': subtitle,
        'startPositionMs': startPositionMs,
        'speed': _speed,
        'overlayEnabled': overlayEnabled,
      });
    } catch (e) {
      _state = AudioPlayState.error;
      _errorMessage = '$e';
      notifyListeners();
    }
  }

  Future<void> togglePlayPause() async {
    if (_state == AudioPlayState.playing) {
      await pause();
    } else {
      await resume();
    }
  }

  Future<void> pause() async {
    _state = AudioPlayState.paused;
    notifyListeners();
    if (!_bindPlatform) return;
    try {
      await _channel.invokeMethod<void>('pause');
    } catch (_) {}
  }

  Future<void> resume() async {
    _state = AudioPlayState.playing;
    notifyListeners();
    if (!_bindPlatform) return;
    try {
      await _channel.invokeMethod<void>('resume');
    } catch (_) {}
  }

  Future<void> seekTo(int positionMs) async {
    final maxMs = _durationMs > 0 ? _durationMs : (1 << 30);
    _positionMs = positionMs.clamp(0, maxMs);
    notifyListeners();
    if (!_bindPlatform) return;
    try {
      await _channel.invokeMethod<void>('seekTo', {'positionMs': _positionMs});
    } catch (_) {}
  }

  Future<void> skipBy(int deltaSeconds) =>
      seekTo(_positionMs + deltaSeconds * 1000);

  Future<void> setSpeed(double value) async {
    _speed = value.clamp(0.5, 2.5);
    notifyListeners();
    if (!_bindPlatform) return;
    try {
      await _channel.invokeMethod<void>('setSpeed', {'speed': _speed});
    } catch (_) {}
  }

  void setSleepTimer(Duration? duration, {bool afterChapter = false}) {
    _cancelSleepTimer();
    _sleepAfterChapter = afterChapter;
    if (afterChapter || duration == null) {
      _sleepRemaining = null;
      notifyListeners();
      return;
    }
    _sleepRemaining = duration;
    _sleepTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      final rem = _sleepRemaining;
      if (rem == null || rem.inSeconds <= 1) {
        timer.cancel();
        _sleepTimer = null;
        _sleepRemaining = null;
        unawaited(pause());
        return;
      }
      _sleepRemaining = Duration(seconds: rem.inSeconds - 1);
      notifyListeners();
    });
    notifyListeners();
  }

  void _cancelSleepTimer() {
    _sleepTimer?.cancel();
    _sleepTimer = null;
  }

  Future<void> stop() async {
    _cancelSleepTimer();
    _sleepRemaining = null;
    _sleepAfterChapter = false;
    _state = AudioPlayState.idle;
    _activeBookId = null;
    _positionMs = 0;
    _durationMs = 0;
    notifyListeners();
    if (!_bindPlatform) return;
    try {
      await _channel.invokeMethod<void>('stop');
    } catch (_) {}
  }

  @override
  void dispose() {
    _cancelSleepTimer();
    _eventSub?.cancel();
    super.dispose();
  }
}
