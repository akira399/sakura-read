import 'dart:async';
import 'dart:io' show Platform;
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../data/pet_store.dart';
import '../../data/prefs.dart';

/// 全局手机陀螺仪/重力光晕覆盖层：随设备倾斜流动屏幕边缘流光与视差光斑，阅读正文时自动隐藏。
class GyroHaloOverlay extends StatefulWidget {
  const GyroHaloOverlay({
    super.key,
    required this.prefs,
    required this.petStore,
  });

  final AppPrefs prefs;
  final PetStore petStore;

  @override
  State<GyroHaloOverlay> createState() => _GyroHaloOverlayState();
}

class _GyroHaloOverlayState extends State<GyroHaloOverlay> {
  static const EventChannel _channel = EventChannel('sakuraread/motion');

  StreamSubscription<dynamic>? _sub;
  final ValueNotifier<Offset> _gravity = ValueNotifier<Offset>(Offset.zero);
  DateTime _lastEmit = DateTime.fromMillisecondsSinceEpoch(0);

  @override
  void initState() {
    super.initState();
    _syncSensor();
    widget.prefs.addListener(_syncSensor);
    widget.petStore.addListener(_syncSensor);
  }

  @override
  void dispose() {
    widget.prefs.removeListener(_syncSensor);
    widget.petStore.removeListener(_syncSensor);
    _sub?.cancel();
    _sub = null;
    _gravity.dispose();
    super.dispose();
  }

  void _syncSensor() {
    final shouldListen =
        Platform.isAndroid &&
        Platform.environment['FLUTTER_TEST'] != 'true' &&
        widget.prefs.gyroHaloEnabled &&
        !widget.petStore.readerActive;
    if (shouldListen && _sub == null) {
      try {
        _sub = _channel.receiveBroadcastStream().listen(
          (event) {
            if (!mounted || event is! List || event.length < 2) return;
            final now = DateTime.now();
            if (now.difference(_lastEmit).inMilliseconds < 32) return;
            final gx = (event[0] as num).toDouble().clamp(-1.0, 1.0);
            final gy = (event[1] as num).toDouble().clamp(-1.0, 1.0);
            if ((gx - _gravity.value.dx).abs() > 0.012 ||
                (gy - _gravity.value.dy).abs() > 0.012) {
              _lastEmit = now;
              _gravity.value = Offset(gx, gy);
            }
          },
          onError: (Object _) {
            _sub?.cancel();
            _sub = null;
          },
          cancelOnError: true,
        );
      } on MissingPluginException {
        _sub = null;
      } catch (_) {
        _sub = null;
      }
    } else if (!shouldListen && _sub != null) {
      _sub?.cancel();
      _sub = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final reducedMotion = MediaQuery.disableAnimationsOf(context);
    return AnimatedBuilder(
      animation: Listenable.merge([widget.prefs, widget.petStore]),
      builder: (context, _) {
        if (!widget.prefs.gyroHaloEnabled ||
            widget.petStore.readerActive ||
            reducedMotion) {
          return const SizedBox.shrink();
        }
        final isDark = Theme.of(context).brightness == Brightness.dark;
        final color = Color(widget.prefs.gyroHaloColor);
        final intensity = widget.prefs.gyroHaloIntensity.clamp(0.15, 1.0);
        return IgnorePointer(
          child: RepaintBoundary(
            child: CustomPaint(
              painter: _GyroHaloPainter(
                gravity: _gravity,
                color: color,
                intensity: intensity,
                isDark: isDark,
              ),
              willChange: true,
              size: Size.infinite,
            ),
          ),
        );
      },
    );
  }
}

class _GyroHaloPainter extends CustomPainter {
  const _GyroHaloPainter({
    required this.gravity,
    required this.color,
    required this.intensity,
    required this.isDark,
  }) : super(repaint: gravity);

  final ValueNotifier<Offset> gravity;
  final Color color;
  final double intensity;
  final bool isDark;

  @override
  void paint(Canvas canvas, Size size) {
    final g = gravity.value;
    if (size.isEmpty) return;

    // 浅色底适当加深一点饱和明度，确保淡粉樱晕等浅色在白底上也一眼可见
    final hsl = HSLColor.fromColor(color);
    final deeper = hsl
        .withLightness((hsl.lightness - 0.14).clamp(0.35, 0.85))
        .withSaturation((hsl.saturation + 0.12).clamp(0.0, 1.0))
        .toColor();
    final haloColor = Color.lerp(color, deeper, isDark ? 0.15 : 0.48)!;
    final alphaScale = isDark ? 0.72 : 1.0;
    final peakAlpha = (0.46 * intensity * alphaScale).clamp(0.10, 0.52);

    // 1. 对角斜切微光带（随左右倾斜扫过屏幕）
    final sheenPaint = Paint()
      ..shader = LinearGradient(
        begin: Alignment(-1.0 + g.dx * 0.45, -1.0 + g.dy * 0.25),
        end: Alignment(1.0 + g.dx * 0.45, 1.0 + g.dy * 0.25),
        colors: [
          haloColor.withValues(alpha: 0),
          haloColor.withValues(alpha: peakAlpha * 0.24),
          haloColor.withValues(alpha: 0),
        ],
        stops: const [0.22, 0.50, 0.78],
      ).createShader(Offset.zero & size);
    canvas.drawRect(Offset.zero & size, sheenPaint);

    // 2. 视差主光斑 + 反向平衡副光斑（明显流动位移）
    final cx = size.width * (0.5 - g.dx * 0.44);
    final cy = size.height * (0.30 + g.dy * 0.34);
    final center = Offset(cx, cy);
    final radius = size.shortestSide * 0.50;
    final primaryPaint = Paint()
      ..shader = RadialGradient(
        colors: [
          haloColor.withValues(alpha: peakAlpha),
          haloColor.withValues(alpha: peakAlpha * 0.45),
          haloColor.withValues(alpha: 0),
        ],
        stops: const [0.0, 0.48, 1.0],
      ).createShader(Rect.fromCircle(center: center, radius: radius));
    canvas.drawCircle(center, radius, primaryPaint);

    final secondaryCenter = Offset(
      size.width * (0.5 + g.dx * 0.40),
      size.height * (0.78 - g.dy * 0.28),
    );
    final secondaryRadius = size.shortestSide * 0.40;
    final secondaryPaint = Paint()
      ..shader =
          RadialGradient(
            colors: [
              haloColor.withValues(alpha: peakAlpha * 0.78),
              haloColor.withValues(alpha: peakAlpha * 0.28),
              haloColor.withValues(alpha: 0),
            ],
            stops: const [0.0, 0.5, 1.0],
          ).createShader(
            Rect.fromCircle(center: secondaryCenter, radius: secondaryRadius),
          );
    canvas.drawCircle(secondaryCenter, secondaryRadius, secondaryPaint);

    // 3. 屏幕边缘重力流光环带（手机一歪，边框高光就跟着滑转）
    final sweepAngle = math.atan2(g.dy, -g.dx) - math.pi / 4;
    final rimRect = Offset.zero & size;
    final rimRRect = RRect.fromRectAndRadius(
      rimRect,
      const Radius.circular(24),
    );
    final sweepShader = SweepGradient(
      colors: [
        haloColor.withValues(alpha: 0),
        haloColor.withValues(alpha: (peakAlpha * 1.15).clamp(0.0, 0.72)),
        Colors.white.withValues(alpha: (peakAlpha * 0.65).clamp(0.0, 0.45)),
        haloColor.withValues(alpha: (peakAlpha * 0.90).clamp(0.0, 0.62)),
        haloColor.withValues(alpha: 0),
      ],
      stops: const [0.0, 0.16, 0.26, 0.38, 0.60],
      transform: GradientRotation(sweepAngle),
    ).createShader(rimRect);

    final softRimPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 26
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 14)
      ..shader = sweepShader;
    canvas.drawRRect(rimRRect, softRimPaint);

    final crispRimPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3.5
      ..shader = sweepShader;
    canvas.drawRRect(rimRRect, crispRimPaint);
  }

  @override
  bool shouldRepaint(covariant _GyroHaloPainter oldDelegate) =>
      oldDelegate.gravity != gravity ||
      oldDelegate.color != color ||
      oldDelegate.intensity != intensity ||
      oldDelegate.isDark != isDark;
}
