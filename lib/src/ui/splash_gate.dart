import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

import '../data/pet_store.dart';
import 'widgets/sakura_petals.dart';

const String kSplashArtAsset = 'assets/images/splash_reading_v2.jpg';

ui.Image? predecodedSplashArt;

Future<void> predecodeSplashArt(
  Size logicalSize,
  double devicePixelRatio,
) async {
  if (predecodedSplashArt != null) return;
  final cacheWidth = splashArtCacheWidth(logicalSize, devicePixelRatio);
  final data = await rootBundle.load(kSplashArtAsset);
  final codec = await ui.instantiateImageCodec(
    data.buffer.asUint8List(),
    targetWidth: cacheWidth,
  );
  try {
    final frame = await codec.getNextFrame();
    predecodedSplashArt = frame.image;
  } finally {
    codec.dispose();
  }
}

int splashArtCacheWidth(Size logicalSize, double devicePixelRatio) {
  final shortSide = math.min(logicalSize.width, logicalSize.height);
  final target = (shortSide * devicePixelRatio).round();
  if (target <= 0) return 900;
  return math.min(target, 900);
}

/// 冷启动开屏动画：樱花绽放 + 标题浮现 + 花瓣飘落（支持自定义图片 / GIF 动图），最后淡出进入应用。
class SplashGate extends StatefulWidget {
  const SplashGate({
    super.key,
    required this.child,
    this.forcePlay = false,
    this.enabled = true,
    this.duration = const Duration(milliseconds: 2400),
    this.customImagePath = '',
  });

  final Widget child;
  final bool enabled;
  final Duration duration;
  final String customImagePath;

  /// 忽略「进程内只播一次」的限制，强制播一遍（测试 / 调试用）。
  @visibleForTesting
  final bool forcePlay;

  @override
  State<SplashGate> createState() => _SplashGateState();
}

class _SplashGateState extends State<SplashGate>
    with SingleTickerProviderStateMixin {
  /// 每个进程只播放一次。
  static bool _played = false;

  /// 单帧最多推进多少毫秒，避免冷启动首帧跳变瞬间播完整段动画。
  static const int _maxFrameStepMs = 250;

  /// 播到这个进度就把下层页面挂上来，开屏淡出时书架已准备就绪。
  static const double _childMountAt = .25;

  late bool _show = widget.forcePlay || (widget.enabled && !_played);
  bool _childMounted = false;

  /// 绽放进度（0.55 → 1）。
  final ValueNotifier<double> _bloom = ValueNotifier<double>(1);

  /// 文字浮现进度。
  final ValueNotifier<double> _text = ValueNotifier<double>(0);

  /// 淡出进度（0 → 1）。
  final ValueNotifier<double> _fade = ValueNotifier<double>(0);

  late final Ticker _ticker = createTicker(_onTick);

  int _accMs = 0;
  Duration _lastElapsed = Duration.zero;

  @override
  void initState() {
    super.initState();
    if (_show) {
      _played = true;
      _bloom.value = 0.55;
      _ticker.start();
    } else {
      _played = true;
      petMarkSplashDone();
    }
  }

  @override
  void didUpdateWidget(covariant SplashGate oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.forcePlay && !widget.enabled && _show) {
      _ticker.stop();
      _finish();
    }
  }

  int get _durationMs => math.max(1, widget.duration.inMilliseconds);

  void _onTick(Duration elapsed) {
    final delta = (elapsed - _lastElapsed).inMilliseconds;
    _lastElapsed = elapsed;
    if (delta <= 0) return;
    _accMs += delta > _maxFrameStepMs ? _maxFrameStepMs : delta;
    final t = (_accMs / _durationMs).clamp(0.0, 1.0);

    if (t < .24) {
      _bloom.value =
          0.55 +
          0.45 * Curves.easeOutCubic.transform((t / .22).clamp(0.0, 1.0));
    } else if (_bloom.value < 1) {
      _bloom.value = 1;
    }
    if (t > .15 && t < .78) {
      _text.value = t;
    }
    if (t >= .84) {
      _fade.value = Curves.easeInOut.transform(
        ((t - .84) / .16).clamp(0.0, 1.0),
      );
    }
    if (!_childMounted && t >= _childMountAt) {
      _childMounted = true;
      setState(() {});
    }
    if (t >= 1) {
      _ticker.stop();
      _finish();
    }
  }

  void _skip() {
    if (!_show) return;
    _childMounted = true;
    _bloom.value = 1;
    final targetMs = (_durationMs * 0.85).round();
    if (_accMs < targetMs) _accMs = targetMs;
    if (mounted) setState(() {});
  }

  void _finish() {
    if (mounted) {
      setState(() => _show = false);
    }
    if (!widget.forcePlay) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        predecodedSplashArt?.dispose();
        predecodedSplashArt = null;
      });
    }
    petMarkSplashDone();
  }

  @override
  void dispose() {
    _ticker.dispose();
    _bloom.dispose();
    _text.dispose();
    _fade.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Stack(
      children: [
        if (_childMounted || !_show) widget.child,
        if (_show)
          Positioned.fill(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: _skip,
              child: Material(
                type: MaterialType.transparency,
                child: _SplashView(
                  bloom: _bloom,
                  text: _text,
                  fade: _fade,
                  customImagePath: widget.customImagePath,
                ),
              ),
            ),
          ),
      ],
    );
  }
}

class _SplashView extends StatelessWidget {
  const _SplashView({
    required this.bloom,
    required this.text,
    required this.fade,
    required this.customImagePath,
  });

  final ValueListenable<double> bloom;
  final ValueListenable<double> text;
  final ValueListenable<double> fade;
  final String customImagePath;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final mq = MediaQuery.of(context);
    final isLandscape = mq.size.width > mq.size.height;
    final cacheWidth = splashArtCacheWidth(mq.size, mq.devicePixelRatio);

    return ValueListenableBuilder<double>(
      valueListenable: fade,
      builder: (context, f, child) =>
          f <= 0 ? child! : Opacity(opacity: 1 - f, child: child),
      child: Stack(
        fit: StackFit.expand,
        children: <Widget>[
          const Positioned.fill(child: _SplashBackdrop()),
          Positioned.fill(
            child: _SplashPhoto(
              bloom: bloom,
              cacheWidth: cacheWidth,
              isDark: isDark,
              isLandscape: isLandscape,
              customImagePath: customImagePath,
            ),
          ),
          Positioned.fill(
            child: IgnorePointer(
              child: ValueListenableBuilder<double>(
                valueListenable: bloom,
                builder: (context, value, _) => CustomPaint(
                  painter: _OpeningPagesPainter(value.clamp(0.0, 1.0)),
                ),
              ),
            ),
          ),
          if (isDark)
            Positioned.fill(
              child: IgnorePointer(
                child: ColoredBox(color: Colors.black.withValues(alpha: .40)),
              ),
            ),
          const Positioned.fill(
            child: IgnorePointer(child: SakuraPetals(count: 22, opacity: .72)),
          ),
          Align(
            alignment: isLandscape
                ? const Alignment(-0.58, 0)
                : const Alignment(0, -0.62),
            child: _SplashText(text: text, isDark: isDark),
          ),
          Positioned(
            right: 18,
            bottom: mq.padding.bottom + 18,
            child: IgnorePointer(
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 5,
                ),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.24),
                  borderRadius: BorderRadius.circular(999),
                ),
                child: const Text(
                  '轻触跳过',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _SplashBackdrop extends StatelessWidget {
  const _SplashBackdrop();

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: isDark
              ? const [Color(0xFF1A1322), Color(0xFF241A33), Color(0xFF1E1526)]
              : const [_kLightTop, _kLightMid, _kLightBottom],
        ),
      ),
    );
  }
}

class _SplashPhoto extends StatelessWidget {
  const _SplashPhoto({
    required this.bloom,
    required this.cacheWidth,
    required this.isDark,
    required this.isLandscape,
    required this.customImagePath,
  });

  final ValueListenable<double> bloom;
  final int cacheWidth;
  final bool isDark;
  final bool isLandscape;
  final String customImagePath;

  bool get _hasValidCustom =>
      customImagePath.isNotEmpty && File(customImagePath).existsSync();

  bool get _isAnimatedImage {
    final lower = customImagePath.toLowerCase();
    return lower.endsWith('.gif') || lower.endsWith('.webp');
  }

  @override
  Widget build(BuildContext context) {
    final alignment = isLandscape ? const Alignment(0.45, 0) : Alignment.center;
    final fit = isLandscape ? BoxFit.contain : BoxFit.cover;
    final Widget art;
    if (_hasValidCustom) {
      art = Image.file(
        File(customImagePath),
        fit: fit,
        alignment: alignment,
        // 动图（GIF / animated WebP）不能设 cacheWidth，否则 Flutter 会把动图抽成静态首帧
        cacheWidth: _isAnimatedImage ? null : cacheWidth,
        filterQuality: FilterQuality.medium,
        gaplessPlayback: true,
        errorBuilder: (_, _, _) => Image.asset(
          kSplashArtAsset,
          fit: fit,
          alignment: alignment,
          cacheWidth: cacheWidth,
          filterQuality: FilterQuality.low,
          gaplessPlayback: true,
        ),
      );
    } else if (predecodedSplashArt != null) {
      art = RawImage(
        image: predecodedSplashArt,
        fit: fit,
        alignment: alignment,
        filterQuality: FilterQuality.low,
      );
    } else {
      art = Image.asset(
        kSplashArtAsset,
        fit: fit,
        alignment: alignment,
        cacheWidth: cacheWidth,
        filterQuality: FilterQuality.low,
        gaplessPlayback: true,
      );
    }

    return Stack(
      fit: StackFit.expand,
      children: <Widget>[
        RepaintBoundary(child: art),
        ValueListenableBuilder<double>(
          valueListenable: bloom,
          builder: (context, b, _) {
            if (b >= 1) return const SizedBox.shrink();
            final alpha = isDark ? .50 * (1 - b) : .38 * (1 - b);
            return IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: isDark
                        ? [
                            Colors.black.withValues(alpha: alpha),
                            const Color(0xFF241A33).withValues(alpha: alpha),
                            const Color(0xFF1E1526).withValues(alpha: alpha),
                          ]
                        : [
                            _kLightTop.withValues(alpha: alpha),
                            _kLightMid.withValues(alpha: alpha),
                            _kLightBottom.withValues(alpha: alpha),
                          ],
                  ),
                ),
              ),
            );
          },
        ),
      ],
    );
  }
}

class _OpeningPagesPainter extends CustomPainter {
  const _OpeningPagesPainter(this.progress);

  final double progress;

  @override
  void paint(Canvas canvas, Size size) {
    if (progress >= 1) return;
    final width = size.width * .5 * (1 - progress);
    final paint = Paint()
      ..color = const Color(0xFFFFF8F4).withValues(alpha: .45 * (1 - progress));
    final left = Path()
      ..moveTo(0, 0)
      ..lineTo(width, size.height * .04)
      ..quadraticBezierTo(
        width * .8,
        size.height * .5,
        width,
        size.height * .96,
      )
      ..lineTo(0, size.height)
      ..close();
    canvas.drawPath(left, paint);
    canvas.save();
    canvas.translate(size.width, 0);
    canvas.scale(-1, 1);
    canvas.drawPath(left, paint);
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _OpeningPagesPainter oldDelegate) =>
      oldDelegate.progress != progress;
}

/// 标题 + 副标题：只重建这两个小部件，开销可忽略。
class _SplashText extends StatelessWidget {
  const _SplashText({required this.text, required this.isDark});

  final ValueListenable<double> text;
  final bool isDark;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<double>(
      valueListenable: text,
      builder: (context, t, _) {
        final titleIn = Curves.easeOutCubic.transform(
          ((t - .15) / .24).clamp(0.0, 1.0),
        );
        final subIn = Curves.easeOutCubic.transform(
          ((t - .28) / .24).clamp(0.0, 1.0),
        );
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Opacity(
              opacity: titleIn,
              child: Transform.translate(
                offset: Offset(0, 12 * (1 - titleIn)),
                child: Text(
                  '樱 读',
                  style: TextStyle(
                    fontSize: 30,
                    fontWeight: FontWeight.w800,
                    color: isDark ? const Color(0xFFF3A9CC) : _kTitleColor,
                    letterSpacing: 6,
                  ),
                ),
              ),
            ),
            const SizedBox(height: 10),
            Opacity(
              opacity: subIn,
              child: Transform.translate(
                offset: Offset(0, 10 * (1 - subIn)),
                child: Text(
                  '在樱花树下，慢慢读完一本书',
                  style: TextStyle(
                    fontSize: 12,
                    color: isDark ? const Color(0xB3E8D5E8) : _kSubColor,
                    letterSpacing: 2,
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

const _kTitleColor = Color(0xFFD96A9E);
const _kSubColor = Color(0xB3A87E95);
const _kLightTop = Color(0xFFFFFAFC);
const _kLightMid = Color(0xFFFDEEF7);
const _kLightBottom = Color(0xFFF7EFFF);
