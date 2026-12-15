import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/theme/sakura_tokens.dart';
import '../../data/book_store.dart';
import '../../data/pet_store.dart';
import '../../data/prefs.dart';
import '../../platform/native_bridge.dart';
import '../../platform/tts_service.dart';
import '../reader/reader_page.dart';

/// Root navigator key shared with global overlays.
final GlobalKey<NavigatorState> kTtsMiniNavigatorKey =
    GlobalKey<NavigatorState>();

/// Checks Android overlay permission and guides the user to grant it before enabling
/// the background floating audiobook bubble.
Future<bool> ensureOverlayPermissionWithGuide(BuildContext context) async {
  if (await NativeBridge.canDrawOverlays()) {
    return true;
  }
  if (!context.mounted) return false;
  final go = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(22)),
      title: const Row(
        children: [
          Icon(Icons.picture_in_picture_alt_rounded, size: 22),
          SizedBox(width: 8),
          Expanded(
            child: Text(
              '开启后台听书悬浮窗权限',
              style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800),
            ),
          ),
        ],
      ),
      content: const Text(
        '开启「显示在其他应用上层」权限后，切出樱读刷其他软件时，桌面边缘会保留一个可拖动的听书小气泡，'
        '随时点击就能暂停、切段或一键回到当前朗读页。\n\n'
        '授权完成后返回樱读即可生效。',
        style: TextStyle(fontSize: 13.5, height: 1.6),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx, false),
          child: const Text('暂不开启'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(ctx, true),
          child: const Text('去开启权限'),
        ),
      ],
    ),
  );
  if (go == true) {
    await NativeBridge.requestOverlayPermission();
  }
  return false;
}

/// Global in-app floating mini player pill shown above the bookshelf/settings tabs
/// whenever audiobook TTS stays active outside [ReaderPage].
class TtsMiniPlayer extends StatelessWidget {
  const TtsMiniPlayer({
    super.key,
    required this.store,
    required this.prefs,
    required this.petStore,
    required this.navigatorKey,
  });

  final BookStore store;
  final AppPrefs prefs;
  final PetStore petStore;
  final GlobalKey<NavigatorState> navigatorKey;

  void _openReader() {
    final bookId = TtsService.instance.activeBookId;
    if (bookId == null) return;
    final nav = navigatorKey.currentState;
    if (nav == null) return;
    nav.push(
      MaterialPageRoute(
        builder: (_) => ReaderPage(
          store: store,
          prefs: prefs,
          bookId: bookId,
          chapterIndex: TtsService.instance.activeChapterIndex,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final tts = TtsService.instance;
    return AnimatedBuilder(
      animation: Listenable.merge([tts, petStore]),
      builder: (context, _) {
        final visible =
            (tts.speaking || tts.paused) &&
            !petStore.readerActive &&
            tts.activeBookId != null;
        if (!visible) return const SizedBox.shrink();

        final sakura = context.sakura;
        final scheme = Theme.of(context).colorScheme;
        final isDark = Theme.of(context).brightness == Brightness.dark;
        final subParts = <String>[
          if (tts.mediaSubtitle.isNotEmpty) tts.mediaSubtitle,
          if (tts.index >= 0 && tts.total > 0)
            '第 ${tts.index + 1} / ${tts.total} 段',
        ];
        final subtitle = subParts.isEmpty
            ? (tts.speaking ? '正在后台听书' : '已暂停')
            : subParts.join(' · ');

        return Positioned(
          left: 14,
          right: 14,
          bottom: 88,
          child: SafeArea(
            top: false,
            child: Material(
              color: isDark
                  ? sakura.card.withValues(alpha: 0.96)
                  : const Color(0xFF1F2430),
              elevation: 8,
              shadowColor: Colors.black.withValues(alpha: 0.28),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(22),
                side: BorderSide(
                  color: isDark
                      ? sakura.hairline
                      : Colors.white.withValues(alpha: 0.12),
                ),
              ),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                onTap: _openReader,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(12, 8, 6, 8),
                  child: Row(
                    children: [
                      Container(
                        width: 36,
                        height: 36,
                        decoration: BoxDecoration(
                          color: scheme.primary.withValues(alpha: 0.18),
                          shape: BoxShape.circle,
                        ),
                        child: Icon(
                          tts.speaking
                              ? Icons.graphic_eq_rounded
                              : Icons.headphones_rounded,
                          size: 19,
                          color: isDark
                              ? scheme.primary
                              : const Color(0xFFFFB7C5),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              tts.mediaTitle,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: isDark
                                    ? sakura.inkPrimary
                                    : Colors.white,
                                fontSize: 13,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            const SizedBox(height: 1),
                            Text(
                              subtitle,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: isDark
                                    ? sakura.inkSecondary
                                    : Colors.white.withValues(alpha: 0.72),
                                fontSize: 11,
                              ),
                            ),
                          ],
                        ),
                      ),
                      IconButton(
                        tooltip: tts.speaking ? '暂停' : '继续',
                        visualDensity: VisualDensity.compact,
                        color: isDark ? sakura.inkPrimary : Colors.white,
                        icon: Icon(
                          tts.speaking
                              ? Icons.pause_rounded
                              : Icons.play_arrow_rounded,
                          size: 24,
                        ),
                        onPressed: () {
                          if (tts.speaking) {
                            unawaited(tts.pause());
                          } else {
                            unawaited(
                              tts.resume(
                                rate: prefs.ttsRate,
                                pitch: prefs.ttsPitch.clamp(0.5, 2.0),
                              ),
                            );
                          }
                        },
                      ),
                      IconButton(
                        tooltip: '下一段',
                        visualDensity: VisualDensity.compact,
                        color: isDark ? sakura.inkPrimary : Colors.white,
                        icon: const Icon(Icons.skip_next_rounded, size: 20),
                        onPressed: () {
                          unawaited(
                            tts.nextOrAdvanceChapter(rate: prefs.ttsRate),
                          );
                        },
                      ),
                      IconButton(
                        tooltip: '停止听书',
                        visualDensity: VisualDensity.compact,
                        color: isDark
                            ? sakura.inkSecondary
                            : Colors.white.withValues(alpha: 0.78),
                        icon: const Icon(Icons.close_rounded, size: 19),
                        onPressed: () => unawaited(tts.stop()),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
