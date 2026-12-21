import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/theme/sakura_tokens.dart';
import '../core/theme/visual_style_preset.dart';

/// 二次元风格主题：2.0 日式轻编辑美学（Editorial Anime Minimalism），全面遵循 Material Design 3 规范。
class SakuraTheme {
  static const Color sakura = SakuraAccents.sakura;
  static const Color lavender = SakuraAccents.wisteria;

  static ThemeData build(
    Color accent,
    Brightness brightness, {
    VisualStylePreset visualStyle = VisualStylePreset.sakuraAtelier,
  }) {
    final isDark = brightness == Brightness.dark;
    final isPure = visualStyle == VisualStylePreset.pureMinimal;
    final tokens = isPure
        ? (isDark
              ? SakuraColors.pureDark(accent)
              : SakuraColors.pureLight(accent))
        : (isDark ? SakuraColors.dark(accent) : SakuraColors.light(accent));
    final seedScheme = ColorScheme.fromSeed(
      seedColor: accent,
      brightness: brightness,
      dynamicSchemeVariant: isPure
          ? DynamicSchemeVariant.monochrome
          : DynamicSchemeVariant.tonalSpot,
    );

    // MD3 色彩对比度保护：深色模式使用 tone-80/tone-20 避免深墨色等强调色在暗底失去对比度；
    // 浅色模式保留品牌主色并自动匹配高对比度 onPrimary。
    final primary = isDark ? seedScheme.primary : accent;
    final onPrimary = isDark
        ? seedScheme.onPrimary
        : (ThemeData.estimateBrightnessForColor(primary) == Brightness.dark
              ? Colors.white
              : const Color(0xFF1C1B1F));
    final secondary = isDark
        ? seedScheme.secondary
        : (isPure ? seedScheme.secondary : lavender);
    final onSecondary = isDark
        ? seedScheme.onSecondary
        : (ThemeData.estimateBrightnessForColor(secondary) == Brightness.dark
              ? Colors.white
              : const Color(0xFF1C1B1F));

    // MD3 5 级 Surface Container 色阶（与当前预设色板完全对齐，避免纯白极简渗出粉灰）
    final surfaceLowest = isDark
        ? const Color(0xFF0D0D10)
        : const Color(0xFFFFFFFF);
    final surfaceLow = isPure
        ? (isDark ? const Color(0xFF171719) : const Color(0xFFF8F9FA))
        : tokens.card;
    final surfaceContainer = tokens.surfaceSubtle;
    final surfaceHigh = isPure
        ? (isDark ? const Color(0xFF28282C) : const Color(0xFFECEEF1))
        : Color.lerp(tokens.surfaceSubtle, tokens.hairline, 0.45)!;
    final surfaceHighest = isPure
        ? (isDark ? const Color(0xFF323237) : const Color(0xFFE4E7EC))
        : tokens.hairline;
    final outline = Color.lerp(tokens.hairline, tokens.inkSecondary, 0.42)!;

    final colorScheme = seedScheme.copyWith(
      primary: primary,
      onPrimary: onPrimary,
      secondary: secondary,
      onSecondary: onSecondary,
      surface: tokens.canvas,
      surfaceContainerLowest: surfaceLowest,
      surfaceContainerLow: surfaceLow,
      surfaceContainer: surfaceContainer,
      surfaceContainerHigh: surfaceHigh,
      surfaceContainerHighest: surfaceHighest,
      outline: outline,
      outlineVariant: tokens.hairline,
      onSurface: tokens.inkPrimary,
      onSurfaceVariant: tokens.inkSecondary,
    );

    final base = ThemeData(
      useMaterial3: true,
      colorScheme: colorScheme,
      extensions: [tokens],
    );
    final titleColor = tokens.inkPrimary;

    // MD3 标准 Type Scale（全部从 base.textTheme 派生以保持全局字体族不丢失）
    final textTheme = base.textTheme.copyWith(
      headlineSmall: base.textTheme.headlineSmall?.copyWith(
        color: titleColor,
        fontSize: 24,
        fontWeight: FontWeight.w700,
        height: 1.33,
      ),
      titleLarge: base.textTheme.titleLarge?.copyWith(
        color: titleColor,
        fontSize: 22,
        fontWeight: FontWeight.w700,
        height: 1.27,
        letterSpacing: 0.1,
      ),
      titleMedium: base.textTheme.titleMedium?.copyWith(
        color: titleColor,
        fontSize: 16,
        fontWeight: FontWeight.w600,
        height: 1.50,
        letterSpacing: 0.15,
      ),
      titleSmall: base.textTheme.titleSmall?.copyWith(
        color: titleColor,
        fontSize: 14,
        fontWeight: FontWeight.w600,
        height: 1.43,
        letterSpacing: 0.1,
      ),
      bodyLarge: base.textTheme.bodyLarge?.copyWith(
        color: titleColor,
        fontSize: 16,
        fontWeight: FontWeight.w400,
        height: 1.50,
      ),
      bodyMedium: base.textTheme.bodyMedium?.copyWith(
        color: titleColor,
        fontSize: 14,
        fontWeight: FontWeight.w400,
        height: 1.43,
      ),
      bodySmall: base.textTheme.bodySmall?.copyWith(
        color: tokens.inkSecondary,
        fontSize: 12,
        fontWeight: FontWeight.w400,
        height: 1.33,
      ),
      labelLarge: base.textTheme.labelLarge?.copyWith(
        fontSize: 14,
        fontWeight: FontWeight.w600,
        height: 1.43,
        letterSpacing: 0.1,
      ),
      labelMedium: base.textTheme.labelMedium?.copyWith(
        fontSize: 12,
        fontWeight: FontWeight.w600,
        height: 1.33,
        letterSpacing: 0.4,
      ),
      labelSmall: base.textTheme.labelSmall?.copyWith(
        fontSize: 11,
        fontWeight: FontWeight.w500,
        height: 1.45,
        letterSpacing: 0.4,
      ),
    );

    return base.copyWith(
      textTheme: textTheme,
      scaffoldBackgroundColor: colorScheme.surface,
      dividerColor: colorScheme.outlineVariant,
      dividerTheme: DividerThemeData(
        color: colorScheme.outlineVariant,
        thickness: 1,
        space: 1,
      ),
      // MD3 Large shape (16dp) + Tonal surfaceContainerLow
      cardTheme: CardThemeData(
        elevation: 0,
        color: colorScheme.surfaceContainerLow,
        surfaceTintColor: Colors.transparent,
        margin: EdgeInsets.zero,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(color: colorScheme.outlineVariant, width: 1),
        ),
      ),
      appBarTheme: AppBarTheme(
        backgroundColor: Colors.transparent,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 2,
        centerTitle: false,
        foregroundColor: titleColor,
        titleTextStyle: textTheme.titleLarge,
        systemOverlayStyle: isDark
            ? SystemUiOverlayStyle.light
            : SystemUiOverlayStyle.dark,
        iconTheme: IconThemeData(color: titleColor),
      ),
      // MD3 NavigationBar: 72dp 高 + Stadium 胶囊指示器 + labelMedium 12sp
      navigationBarTheme: NavigationBarThemeData(
        height: 72,
        backgroundColor: colorScheme.surfaceContainer,
        surfaceTintColor: Colors.transparent,
        indicatorShape: const StadiumBorder(),
        indicatorColor: colorScheme.secondaryContainer,
        labelBehavior: NavigationDestinationLabelBehavior.alwaysShow,
        iconTheme: WidgetStateProperty.resolveWith((states) {
          final selected = states.contains(WidgetState.selected);
          return IconThemeData(
            color: selected
                ? colorScheme.onSecondaryContainer
                : colorScheme.onSurfaceVariant,
            size: 24,
          );
        }),
        labelTextStyle: WidgetStateProperty.resolveWith((states) {
          final selected = states.contains(WidgetState.selected);
          return textTheme.labelMedium!.copyWith(
            fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
            color: selected
                ? colorScheme.onSurface
                : colorScheme.onSurfaceVariant,
          );
        }),
      ),
      // MD3 NavigationRail（Medium >=600dp / Expanded >=840dp 自适应侧栏）
      navigationRailTheme: NavigationRailThemeData(
        backgroundColor: colorScheme.surface,
        indicatorShape: const StadiumBorder(),
        indicatorColor: colorScheme.secondaryContainer,
        labelType: NavigationRailLabelType.all,
        selectedIconTheme: IconThemeData(
          color: colorScheme.onSecondaryContainer,
          size: 24,
        ),
        unselectedIconTheme: IconThemeData(
          color: colorScheme.onSurfaceVariant,
          size: 24,
        ),
        selectedLabelTextStyle: textTheme.labelMedium!.copyWith(
          fontWeight: FontWeight.w700,
          color: colorScheme.onSurface,
        ),
        unselectedLabelTextStyle: textTheme.labelMedium!.copyWith(
          fontWeight: FontWeight.w500,
          color: colorScheme.onSurfaceVariant,
        ),
      ),
      // MD3 Standard FAB: 16dp 圆角 + primaryContainer Tonal 配色
      floatingActionButtonTheme: FloatingActionButtonThemeData(
        backgroundColor: colorScheme.primaryContainer,
        foregroundColor: colorScheme.onPrimaryContainer,
        elevation: 3,
        highlightElevation: 6,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      ),
      // MD3 Chip: 8dp Small 圆角 + secondaryContainer 选中态
      chipTheme: base.chipTheme.copyWith(
        backgroundColor: colorScheme.surfaceContainerLow,
        selectedColor: colorScheme.secondaryContainer,
        side: BorderSide(color: colorScheme.outlineVariant),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
        labelStyle: textTheme.labelLarge?.copyWith(
          color: colorScheme.onSurface,
        ),
      ),
      // MD3 Dialog: 28dp Extra Large 圆角 + surfaceContainerHigh
      dialogTheme: DialogThemeData(
        backgroundColor: colorScheme.surfaceContainerHigh,
        surfaceTintColor: Colors.transparent,
        elevation: 6,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(28)),
        titleTextStyle: textTheme.headlineSmall,
        contentTextStyle: textTheme.bodyMedium?.copyWith(
          color: colorScheme.onSurfaceVariant,
        ),
      ),
      // MD3 BottomSheet: 28dp Extra Large 顶圆角 + 拖动手柄
      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor: colorScheme.surfaceContainerLow,
        surfaceTintColor: Colors.transparent,
        elevation: 2,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
        ),
        dragHandleColor: colorScheme.onSurfaceVariant.withValues(alpha: 0.4),
        showDragHandle: true,
      ),
      // MD3 TextField: 12dp Medium 圆角 + 2dp primary 聚焦框
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: colorScheme.surfaceContainerHighest.withValues(alpha: 0.45),
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 16,
          vertical: 14,
        ),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide(color: colorScheme.outline),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide(color: colorScheme.outlineVariant),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide(color: colorScheme.primary, width: 2),
        ),
      ),
      listTileTheme: ListTileThemeData(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        iconColor: colorScheme.onSurfaceVariant,
        titleTextStyle: textTheme.bodyLarge,
        subtitleTextStyle: textTheme.bodySmall,
      ),
      switchTheme: SwitchThemeData(
        thumbColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) {
            return colorScheme.onPrimary;
          }
          return colorScheme.outline;
        }),
        trackColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) {
            return colorScheme.primary;
          }
          return colorScheme.surfaceContainerHighest;
        }),
        trackOutlineColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) {
            return Colors.transparent;
          }
          return colorScheme.outline;
        }),
      ),
      segmentedButtonTheme: SegmentedButtonThemeData(
        style: SegmentedButton.styleFrom(
          shape: const StadiumBorder(),
          selectedBackgroundColor: colorScheme.secondaryContainer,
          selectedForegroundColor: colorScheme.onSecondaryContainer,
          side: BorderSide(color: colorScheme.outline),
        ),
      ),
      popupMenuTheme: PopupMenuThemeData(
        color: colorScheme.surfaceContainer,
        surfaceTintColor: Colors.transparent,
        elevation: 3,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      ),
      searchBarTheme: SearchBarThemeData(
        elevation: const WidgetStatePropertyAll(0),
        backgroundColor: WidgetStatePropertyAll(
          colorScheme.surfaceContainerHigh,
        ),
        shape: const WidgetStatePropertyAll(StadiumBorder()),
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          shape: const StadiumBorder(),
          minimumSize: const Size(64, 44),
          padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 12),
          textStyle: textTheme.labelLarge,
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          shape: const StadiumBorder(),
          minimumSize: const Size(64, 44),
          side: BorderSide(color: colorScheme.outline),
          padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 12),
          textStyle: textTheme.labelLarge,
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          shape: const StadiumBorder(),
          minimumSize: const Size(48, 44),
          textStyle: textTheme.labelLarge,
        ),
      ),
      snackBarTheme: SnackBarThemeData(
        behavior: SnackBarBehavior.floating,
        backgroundColor: colorScheme.inverseSurface,
        contentTextStyle: textTheme.bodyMedium?.copyWith(
          color: colorScheme.onInverseSurface,
        ),
        actionTextColor: colorScheme.inversePrimary,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      ),
      sliderTheme: SliderThemeData(
        trackHeight: 4,
        activeTrackColor: colorScheme.primary,
        inactiveTrackColor: colorScheme.surfaceContainerHighest,
        thumbColor: colorScheme.primary,
        overlayColor: colorScheme.primary.withValues(alpha: .14),
        thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 8),
      ),
    );
  }

  /// 顶部渐变（书架 / 章节列表头图）。
  ///
  /// 使用**对角**渐变（topLeft → bottomRight）。
  ///
  /// 头部使用时把渐变容器铺满**整个头部**（含状态栏区域）——应用运行在
  /// 「边到边」模式下，状态栏本身透明，头部渐变会直接透到状态栏底下，
  /// 效果是「状态栏与头部浑然一体」（用户偏好这种透明观感）。
  static LinearGradient headerGradient(BuildContext context, {Color? accent}) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final canvas = Theme.of(context).extension<SakuraColors>()?.canvas;
    if (canvas == const Color(0xFFFFFFFF)) {
      return const LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [Color(0xFFFFFFFF), Color(0xFFF8F9FA)],
      );
    }
    if (canvas == const Color(0xFF121212)) {
      return const LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [Color(0xFF1A1A1C), Color(0xFF121212)],
      );
    }
    final a = accent ?? Theme.of(context).colorScheme.primary;
    if (isDark) {
      return LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [
          Color.lerp(const Color(0xFF271C33), a, 0.16)!,
          const Color(0xFF181422),
        ],
      );
    }
    return LinearGradient(
      begin: Alignment.topLeft,
      end: Alignment.bottomRight,
      colors: [
        Color.lerp(const Color(0xFFFFF8F5), a, 0.08)!,
        Color.lerp(const Color(0xFFFBF6F1), a, 0.03)!,
      ],
    );
  }
}
