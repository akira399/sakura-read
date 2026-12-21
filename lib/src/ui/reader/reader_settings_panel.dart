import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../../data/pet_store.dart';
import '../../data/prefs.dart';
import '../folder_picker_page.dart';

/// 阅读设置面板（阅读器底部弹层 / 设置页共用）。
///
/// 布局：**三页签**（排版 / 外观 / 更多）。
/// 紧凑模式下限高约屏幕 42%（≤45%），调整字号 / 页边距时上方正文保持可见。
class ReaderSettingsPanel extends StatefulWidget {
  const ReaderSettingsPanel({
    super.key,
    required this.prefs,
    this.petStore,
    this.compact = false,
  });

  final AppPrefs prefs;

  /// 桌宠仓库（提供「阅读时显示桌宠」开关；为空则不显示该项）。
  final PetStore? petStore;

  /// 紧凑模式（阅读器弹层）：限制整体高度，只占屏幕下半部。
  final bool compact;

  @override
  State<ReaderSettingsPanel> createState() => _ReaderSettingsPanelState();
}

class _ReaderSettingsPanelState extends State<ReaderSettingsPanel> {
  int _tab = 0;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: widget.prefs,
      builder: (context, _) {
        final body = Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            _tabSelector(),
            const SizedBox(height: 12),
            switch (_tab) {
              0 => _typographyTab(),
              1 => _appearanceTab(),
              _ => _moreTab(),
            },
          ],
        );
        if (!widget.compact) return body;
        // 紧凑模式：限高（约屏幕 42%，严格 ≤ 45%），保证正文区域始终可见。
        final h = (MediaQuery.sizeOf(context).height * .42).clamp(280.0, 360.0);
        return SizedBox(
          height: h,
          child: SingleChildScrollView(child: body),
        );
      },
    );
  }

  Widget _tabSelector() {
    return SizedBox(
      width: double.infinity,
      child: SegmentedButton<int>(
        segments: const [
          ButtonSegment(value: 0, label: Text('排版')),
          ButtonSegment(value: 1, label: Text('外观')),
          ButtonSegment(value: 2, label: Text('更多')),
        ],
        selected: {_tab},
        onSelectionChanged: (s) => setState(() => _tab = s.first),
        showSelectedIcon: false,
        style: const ButtonStyle(visualDensity: VisualDensity.compact),
      ),
    );
  }

  /// 排版：预设方案 / 字号 / 行距 / 段间距 / 字间距 / 左右边距 / 上下留白 / 缩进与对齐。
  Widget _typographyTab() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        const _Label('一键排版预设'),
        const SizedBox(height: 6),
        Wrap(
          spacing: 8,
          runSpacing: 6,
          children: [
            for (final preset in _kTypographyPresets)
              ChoiceChip(
                label: Text(preset.label),
                selected: _matchesPreset(preset),
                visualDensity: VisualDensity.compact,
                onSelected: (_) => widget.prefs.applyTypographyPreset(
                  fontSize: preset.fontSize,
                  lineHeight: preset.lineHeight,
                  paragraphSpacing: preset.paragraphSpacing,
                  letterSpacing: preset.letterSpacing,
                  readerMarginH: preset.marginH,
                  paragraphIndent: true,
                  textJustify: true,
                ),
              ),
          ],
        ),
        const SizedBox(height: 10),
        _fontSizeRow(),
        _sliderRow(
          label: '行距',
          value: widget.prefs.lineHeight,
          min: 1.0,
          max: 2.6,
          divisions: 16,
          step: 0.1,
          display: widget.prefs.lineHeight.toStringAsFixed(1),
          onChanged: widget.prefs.setLineHeight,
        ),
        _sliderRow(
          label: '段间距',
          value: widget.prefs.paragraphSpacing,
          min: 0,
          max: 40,
          divisions: 40,
          step: 1,
          display: widget.prefs.paragraphSpacing.round().toString(),
          onChanged: widget.prefs.setParagraphSpacing,
        ),
        _sliderRow(
          label: '字间距',
          value: widget.prefs.letterSpacing,
          min: 0,
          max: 3,
          divisions: 30,
          step: 0.1,
          display: widget.prefs.letterSpacing.toStringAsFixed(1),
          onChanged: widget.prefs.setLetterSpacing,
        ),
        const SizedBox(height: 4),
        Row(
          children: [
            Text(
              '左右边距',
              maxLines: 1,
              softWrap: false,
              overflow: TextOverflow.visible,
              style: TextStyle(
                fontSize: 12.5,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
            const Spacer(),
            InkWell(
              onTap: () => widget.prefs.setReaderMarginLinked(
                !widget.prefs.readerMarginLinked,
              ),
              borderRadius: BorderRadius.circular(999),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      widget.prefs.readerMarginLinked
                          ? Icons.link_rounded
                          : Icons.link_off_rounded,
                      size: 14,
                      color: widget.prefs.readerMarginLinked
                          ? Theme.of(context).colorScheme.primary
                          : Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                    const SizedBox(width: 4),
                    Text(
                      widget.prefs.readerMarginLinked ? '左右同步' : '独立调节',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: widget.prefs.readerMarginLinked
                            ? Theme.of(context).colorScheme.primary
                            : Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
        _sliderRow(
          label: '左边距',
          value: widget.prefs.readerMarginLeft,
          min: 0,
          max: 64,
          divisions: 64,
          step: 1,
          display: widget.prefs.readerMarginLeft.round().toString(),
          onChanged: widget.prefs.setReaderMarginLeft,
        ),
        _sliderRow(
          label: '右边距',
          value: widget.prefs.readerMarginRight,
          min: 0,
          max: 64,
          divisions: 64,
          step: 1,
          display: widget.prefs.readerMarginRight.round().toString(),
          onChanged: widget.prefs.setReaderMarginRight,
        ),
        _sliderRow(
          label: '距顶部',
          value: widget.prefs.readerPaddingTop,
          min: 0,
          max: 160,
          divisions: 80,
          step: 2,
          display: widget.prefs.readerPaddingTop.round().toString(),
          onChanged: widget.prefs.setReaderPaddingTop,
        ),
        _sliderRow(
          label: '距底部',
          value: widget.prefs.readerPaddingBottom,
          min: 0,
          max: 160,
          divisions: 80,
          step: 2,
          display: widget.prefs.readerPaddingBottom.round().toString(),
          onChanged: widget.prefs.setReaderPaddingBottom,
        ),
        const SizedBox(height: 6),
        const _Label('字重粗细'),
        const SizedBox(height: 6),
        SizedBox(
          width: double.infinity,
          child: SegmentedButton<int>(
            segments: const [
              ButtonSegment(value: 0, label: Text('细')),
              ButtonSegment(value: 1, label: Text('标准')),
              ButtonSegment(value: 2, label: Text('适中')),
              ButtonSegment(value: 3, label: Text('加粗')),
            ],
            selected: {widget.prefs.readerFontWeightIndex},
            onSelectionChanged: (s) =>
                widget.prefs.setReaderFontWeightIndex(s.first),
            showSelectedIcon: false,
            style: const ButtonStyle(visualDensity: VisualDensity.compact),
          ),
        ),
        const SizedBox(height: 6),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          dense: true,
          value: widget.prefs.paragraphIndent,
          onChanged: widget.prefs.setParagraphIndent,
          title: const Text('段首缩进两格', style: TextStyle(fontSize: 13.5)),
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          dense: true,
          value: widget.prefs.textJustify,
          onChanged: widget.prefs.setTextJustify,
          title: const Text('正文两端对齐', style: TextStyle(fontSize: 13.5)),
          subtitle: Text(
            '让每一行左右边缘更整齐',
            style: TextStyle(
              fontSize: 11,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          dense: true,
          value: widget.prefs.pageTurnContinuation,
          onChanged: widget.prefs.setPageTurnContinuation,
          title: const Text('翻页段落接续', style: TextStyle(fontSize: 13.5)),
          subtitle: Text(
            '段落跨页断开时，下一页顶部提示上页尾行内容',
            style: TextStyle(
              fontSize: 11,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          dense: true,
          value: widget.prefs.preferEpubOriginal,
          onChanged: widget.prefs.setPreferEpubOriginal,
          title: const Text('EPUB 默认原书排版', style: TextStyle(fontSize: 13.5)),
          subtitle: Text(
            '打开 EPUB 时直接使用原生图文排布与注释弹窗',
            style: TextStyle(
              fontSize: 11,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        ),
        const SizedBox(height: 6),
        const _Label('简繁转换'),
        const SizedBox(height: 6),
        SizedBox(
          width: double.infinity,
          child: SegmentedButton<String>(
            segments: const [
              ButtonSegment(value: 'off', label: Text('原文')),
              ButtonSegment(value: 't2s', label: Text('繁 → 简')),
              ButtonSegment(value: 's2t', label: Text('简 → 繁')),
            ],
            selected: {widget.prefs.chineseConvert},
            onSelectionChanged: (s) => widget.prefs.setChineseConvert(s.first),
            showSelectedIcon: false,
            style: const ButtonStyle(visualDensity: VisualDensity.compact),
          ),
        ),
      ],
    );
  }

  bool _matchesPreset(_TypographyPreset preset) {
    final p = widget.prefs;
    return (p.fontSize - preset.fontSize).abs() < 0.1 &&
        (p.lineHeight - preset.lineHeight).abs() < 0.05 &&
        (p.paragraphSpacing - preset.paragraphSpacing).abs() < 0.5 &&
        (p.letterSpacing - preset.letterSpacing).abs() < 0.05 &&
        (p.readerMarginLeft - preset.marginH).abs() < 0.5 &&
        (p.readerMarginRight - preset.marginH).abs() < 0.5 &&
        p.paragraphIndent &&
        p.textJustify;
  }

  /// 字号行：滑杆 + 快捷 A- / A+ 微调按钮。
  Widget _fontSizeRow() {
    final scheme = Theme.of(context).colorScheme;
    final size = widget.prefs.fontSize;
    return Row(
      children: [
        SizedBox(
          width: 60,
          child: Text(
            '字号',
            maxLines: 1,
            softWrap: false,
            style: TextStyle(fontSize: 12.5, color: scheme.onSurfaceVariant),
          ),
        ),
        _StepButton(
          label: 'A-',
          onTap: size > 12 ? () => widget.prefs.setFontSize(size - 1) : null,
        ),
        Expanded(
          child: SliderTheme(
            data: _compactSliderTheme(context),
            child: Slider(
              value: size.clamp(12, 34),
              min: 12,
              max: 34,
              divisions: 22,
              onChanged: widget.prefs.setFontSize,
            ),
          ),
        ),
        _StepButton(
          label: 'A+',
          onTap: size < 34 ? () => widget.prefs.setFontSize(size + 1) : null,
        ),
        const SizedBox(width: 6),
        SizedBox(
          width: 32,
          child: Text(
            size.round().toString(),
            textAlign: TextAlign.end,
            maxLines: 1,
            softWrap: false,
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w700,
              color: scheme.primary,
              fontFeatures: const [ui.FontFeature.tabularFigures()],
            ),
          ),
        ),
      ],
    );
  }

  /// 外观：日夜切换 / 纸张主题色板 / 字体。
  Widget _appearanceTab() {
    final scheme = Theme.of(context).colorScheme;
    final nightOn =
        widget.prefs.readerBgIndex >= 4 ||
        widget.prefs.themeMode == ThemeMode.dark ||
        (widget.prefs.themeMode == ThemeMode.system &&
            MediaQuery.platformBrightnessOf(context) == Brightness.dark);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        SizedBox(
          width: double.infinity,
          child: SegmentedButton<bool>(
            segments: const [
              ButtonSegment(
                value: false,
                label: Text('浅色'),
                icon: Icon(Icons.light_mode_rounded, size: 16),
              ),
              ButtonSegment(
                value: true,
                label: Text('夜间'),
                icon: Icon(Icons.dark_mode_rounded, size: 16),
              ),
            ],
            selected: {nightOn},
            onSelectionChanged: (s) => widget.prefs.setNightMode(s.first),
            showSelectedIcon: false,
            style: const ButtonStyle(visualDensity: VisualDensity.compact),
          ),
        ),
        const SizedBox(height: 4),
        Text(
          '日夜切换会同时改变阅读背景与整个软件',
          style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant),
        ),
        const SizedBox(height: 12),
        const _Label('背景'),
        const SizedBox(height: 8),
        Wrap(
          spacing: 10,
          runSpacing: 10,
          children: [
            for (var i = 0; i < kReaderBgs.length; i++)
              _PaperSwatch(
                bg: kReaderBgs[i],
                selected: widget.prefs.readerBgIndex == i,
                accent: scheme.primary,
                outline: scheme.outlineVariant,
                labelColor: scheme.onSurfaceVariant,
                onTap: () => widget.prefs.setReaderBgIndex(i),
              ),
            _PaperSwatch(
              bg: ReaderBg(
                '自定义',
                Color(widget.prefs.customReaderBgColor ?? 0xFFF2ECE1),
                Color(widget.prefs.customReaderTextColor ?? 0xFF2B2824),
              ),
              selected: widget.prefs.readerBgIndex == -1,
              accent: scheme.primary,
              outline: scheme.outlineVariant,
              labelColor: scheme.onSurfaceVariant,
              onTap: _showCustomBgColorDialog,
            ),
          ],
        ),
        const SizedBox(height: 12),
        Wrap(
          spacing: 8,
          runSpacing: 6,
          children: [
            OutlinedButton.icon(
              onPressed: () => _importAsset(true),
              style: OutlinedButton.styleFrom(
                visualDensity: VisualDensity.compact,
              ),
              icon: const Icon(Icons.font_download_outlined, size: 16),
              label: const Text('导入字体'),
            ),
            OutlinedButton.icon(
              onPressed: () => _importAsset(false),
              style: OutlinedButton.styleFrom(
                visualDensity: VisualDensity.compact,
              ),
              icon: const Icon(Icons.wallpaper, size: 16),
              label: const Text('导入背景'),
            ),
            if (widget.prefs.customBackgroundPath.isNotEmpty)
              TextButton(
                onPressed: widget.prefs.clearReaderBackground,
                child: const Text('清除背景'),
              ),
            if (widget.prefs.customFontPath.isNotEmpty)
              ChoiceChip(
                label: const Text('自定义字体'),
                selected:
                    widget.prefs.fontFamily == widget.prefs.customFontFamily,
                onSelected: (_) =>
                    widget.prefs.setFontFamily(widget.prefs.customFontFamily),
              ),
          ],
        ),
        if (widget.prefs.customBackgroundPath.isNotEmpty) ...[
          const SizedBox(height: 6),
          Row(
            children: [
              Text(
                '背景图显色',
                style: TextStyle(
                  fontSize: 11.5,
                  color: scheme.onSurfaceVariant,
                  fontWeight: FontWeight.w600,
                ),
              ),
              Expanded(
                child: Slider(
                  value: widget.prefs.customBackgroundOpacity,
                  min: 0.08,
                  max: 0.85,
                  divisions: 15,
                  onChanged: widget.prefs.setCustomBackgroundOpacity,
                ),
              ),
              Text(
                '${(widget.prefs.customBackgroundOpacity * 100).round()}%',
                style: TextStyle(
                  fontSize: 11.5,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ],
        const SizedBox(height: 8),
        const _Label('字体'),
        const SizedBox(height: 6),
        Wrap(
          spacing: 8,
          runSpacing: 6,
          children: [
            for (final option in kFontOptions)
              ChoiceChip(
                label: Text(
                  option.$1,
                  style: TextStyle(
                    fontFamily: option.$2.isEmpty ? null : option.$2,
                  ),
                ),
                selected: widget.prefs.fontFamily == option.$2,
                onSelected: (_) => widget.prefs.setFontFamily(option.$2),
                visualDensity: VisualDensity.compact,
              ),
          ],
        ),
      ],
    );
  }

  Future<void> _showCustomBgColorDialog() async {
    var bgColor = Color(widget.prefs.customReaderBgColor ?? 0xFFF5ECEF);
    var textColor = Color(widget.prefs.customReaderTextColor ?? 0xFF2E272B);
    const presets = <(String, int, int)>[
      ('樱雾粉', 0xFFFBF0F4, 0xFF3A2930),
      ('晴空蓝', 0xFFEDF5FC, 0xFF233242),
      ('抹茶杏', 0xFFEEF4E8, 0xFF2A3626),
      ('深海墨', 0xFF1A222D, 0xFFCBD5E1),
    ];
    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialog) {
          final r = (bgColor.r * 255).round();
          final g = (bgColor.g * 255).round();
          final b = (bgColor.b * 255).round();
          return AlertDialog(
            title: const Text('自定义阅读配色'),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(14),
                    decoration: BoxDecoration(
                      color: bgColor,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: Colors.black12),
                    ),
                    child: Text(
                      '窗外樱瓣轻落，阅读背景预览效果。',
                      style: TextStyle(color: textColor, fontSize: 13.5),
                    ),
                  ),
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    children: [
                      for (final (name, bg, fg) in presets)
                        ActionChip(
                          label: Text(name),
                          onPressed: () => setDialog(() {
                            bgColor = Color(bg);
                            textColor = Color(fg);
                          }),
                        ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Text('红 R: $r', style: const TextStyle(fontSize: 12)),
                  Slider(
                    value: r.toDouble(),
                    min: 0,
                    max: 255,
                    onChanged: (v) => setDialog(() {
                      bgColor = Color.fromARGB(255, v.round(), g, b);
                      textColor = bgColor.computeLuminance() < 0.35
                          ? const Color(0xFFD5D9E0)
                          : const Color(0xFF2B2824);
                    }),
                  ),
                  Text('绿 G: $g', style: const TextStyle(fontSize: 12)),
                  Slider(
                    value: g.toDouble(),
                    min: 0,
                    max: 255,
                    onChanged: (v) => setDialog(() {
                      bgColor = Color.fromARGB(255, r, v.round(), b);
                      textColor = bgColor.computeLuminance() < 0.35
                          ? const Color(0xFFD5D9E0)
                          : const Color(0xFF2B2824);
                    }),
                  ),
                  Text('蓝 B: $b', style: const TextStyle(fontSize: 12)),
                  Slider(
                    value: b.toDouble(),
                    min: 0,
                    max: 255,
                    onChanged: (v) => setDialog(() {
                      bgColor = Color.fromARGB(255, r, g, v.round());
                      textColor = bgColor.computeLuminance() < 0.35
                          ? const Color(0xFFD5D9E0)
                          : const Color(0xFF2B2824);
                    }),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('应用'),
              ),
            ],
          );
        },
      ),
    );
    if (saved == true && mounted) {
      widget.prefs.setCustomReaderColors(
        bgColor: bgColor.toARGB32(),
        textColor: textColor.toARGB32(),
      );
    }
  }

  Future<void> _importAsset(bool font) async {
    final picked = await Navigator.of(context).push<List<String>>(
      MaterialPageRoute(
        builder: (_) => FolderPickerPage(
          mode: font ? PickerMode.fonts : PickerMode.images,
          title: font ? '选择 TTF / OTF 字体' : '选择阅读背景',
        ),
      ),
    );
    if (picked == null || picked.isEmpty) return;
    try {
      await widget.prefs.importReaderAsset(picked.first, font: font);
    } catch (e) {
      if (mounted) {
        final msg = e is StateError
            ? e.message
            : '导入失败，请选择有效文件（字体最大 60 MB，背景最大 20 MB）';
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(msg)));
      }
    }
  }

  /// 更多：翻页动画（含仿真 3D 卷页） / 屏幕常亮 / 音量键 / 页眉页脚 / 桌宠。
  Widget _moreTab() {
    final scheme = Theme.of(context).colorScheme;
    final petStore = widget.petStore;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        const _Label('翻页动画'),
        const SizedBox(height: 8),
        SizedBox(
          width: double.infinity,
          child: SegmentedButton<PageTurnMode>(
            segments: const [
              ButtonSegment(
                value: PageTurnMode.simulation,
                label: Text('仿真', maxLines: 1, softWrap: false),
              ),
              ButtonSegment(
                value: PageTurnMode.cover,
                label: Text('覆盖', maxLines: 1, softWrap: false),
              ),
              ButtonSegment(
                value: PageTurnMode.slide,
                label: Text('滑动', maxLines: 1, softWrap: false),
              ),
              ButtonSegment(
                value: PageTurnMode.fade,
                label: Text('淡入', maxLines: 1, softWrap: false),
              ),
              ButtonSegment(
                value: PageTurnMode.scroll,
                label: Text('滚动', maxLines: 1, softWrap: false),
              ),
            ],
            selected: {widget.prefs.pageMode},
            onSelectionChanged: (s) => widget.prefs.setPageMode(s.first),
            showSelectedIcon: false,
            style: const ButtonStyle(
              visualDensity: VisualDensity.compact,
              padding: WidgetStatePropertyAll(
                EdgeInsets.symmetric(horizontal: 6),
              ),
              textStyle: WidgetStatePropertyAll(TextStyle(fontSize: 12.5)),
            ),
          ),
        ),
        const SizedBox(height: 4),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          dense: true,
          value: widget.prefs.keepScreenOn,
          onChanged: widget.prefs.setKeepScreenOn,
          title: const Text('阅读时保持屏幕常亮', style: TextStyle(fontSize: 13.5)),
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          dense: true,
          value: widget.prefs.volumeKeyPaging,
          onChanged: widget.prefs.setVolumeKeyPaging,
          title: const Text('音量键翻页', style: TextStyle(fontSize: 13.5)),
          subtitle: Text(
            '音量上 = 上一页，音量下 = 下一页（仅在阅读页生效）',
            style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant),
          ),
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          dense: true,
          value: widget.prefs.readerHeaderVisible,
          onChanged: widget.prefs.setReaderHeaderVisible,
          title: const Text('显示页眉（章节名）', style: TextStyle(fontSize: 13.5)),
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          dense: true,
          value: widget.prefs.readerFooterVisible,
          onChanged: widget.prefs.setReaderFooterVisible,
          title: const Text(
            '显示页脚（时间 / 页码 / 电量）',
            style: TextStyle(fontSize: 13.5),
          ),
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          dense: true,
          value: widget.prefs.readerHideStatusBar,
          onChanged: widget.prefs.setReaderHideStatusBar,
          title: const Text('隐藏系统状态栏', style: TextStyle(fontSize: 13.5)),
          subtitle: Text(
            '关闭后阅读时保留顶部时间与电量状态栏',
            style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant),
          ),
        ),
        const SizedBox(height: 8),
        const _Label('屏幕方向'),
        const SizedBox(height: 6),
        SizedBox(
          width: double.infinity,
          child: SegmentedButton<String>(
            segments: const [
              ButtonSegment(value: 'system', label: Text('跟随')),
              ButtonSegment(value: 'portrait', label: Text('竖屏')),
              ButtonSegment(value: 'landscape', label: Text('横屏')),
              ButtonSegment(value: 'sensor', label: Text('自动')),
            ],
            selected: {widget.prefs.readerOrientation},
            onSelectionChanged: (s) =>
                widget.prefs.setReaderOrientation(s.first),
            showSelectedIcon: false,
            style: const ButtonStyle(visualDensity: VisualDensity.compact),
          ),
        ),
        const SizedBox(height: 8),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          dense: true,
          value: widget.prefs.readerBrightnessFollowSystem,
          onChanged: widget.prefs.setReaderBrightnessFollowSystem,
          title: const Text('亮度跟随系统', style: TextStyle(fontSize: 13.5)),
        ),
        if (!widget.prefs.readerBrightnessFollowSystem)
          _sliderRow(
            label: '亮度',
            value: widget.prefs.readerBrightness,
            min: 0.05,
            max: 1.0,
            divisions: 19,
            display: '${(widget.prefs.readerBrightness * 100).round()}%',
            onChanged: widget.prefs.setReaderBrightness,
          ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          dense: true,
          value: widget.prefs.readerBrightnessGesture,
          onChanged: widget.prefs.setReaderBrightnessGesture,
          title: const Text('左侧上下滑动调亮度', style: TextStyle(fontSize: 13.5)),
        ),
        _sliderRow(
          label: '自动翻页',
          value: widget.prefs.autoReadSpeed,
          min: 1.0,
          max: 30.0,
          divisions: 29,
          display: '${widget.prefs.autoReadSpeed.round()}s',
          onChanged: widget.prefs.setAutoReadSpeed,
        ),
        ListTile(
          contentPadding: EdgeInsets.zero,
          dense: true,
          leading: const Icon(Icons.grid_on_rounded, size: 20),
          title: const Text('点击区域设置（9 宫格）', style: TextStyle(fontSize: 13.5)),
          subtitle: Text(
            '自定义屏幕 9 个区域的翻页/菜单动作',
            style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant),
          ),
          trailing: const Icon(Icons.chevron_right_rounded, size: 20),
          onTap: _showClickActionConfigDialog,
        ),
        if (petStore != null)
          AnimatedBuilder(
            animation: petStore,
            builder: (_, _) => SwitchListTile(
              contentPadding: EdgeInsets.zero,
              dense: true,
              value: petStore.showPetInReader,
              onChanged: petStore.setShowPetInReader,
              title: const Text('阅读时也显示桌宠', style: TextStyle(fontSize: 13.5)),
              subtitle: Text(
                '她会安静陪在屏幕边角，点一下就能聊天～',
                style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant),
              ),
            ),
          ),
      ],
    );
  }

  Future<void> _showClickActionConfigDialog() async {
    const labels = <String, String>{
      'prev': '上一页',
      'next': '下一页',
      'menu': '菜单',
      'prevChapter': '上一章',
      'nextChapter': '下一章',
      'none': '无',
    };
    const cycle = <String>[
      'prev',
      'next',
      'menu',
      'prevChapter',
      'nextChapter',
      'none',
    ];
    var actions = List<String>.from(widget.prefs.clickActions);
    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlg) => AlertDialog(
          title: const Text('点击区域设置（9 宫格）'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text(
                '点击格子切换动作；也可以使用下方快捷预设。',
                style: TextStyle(fontSize: 12),
              ),
              const SizedBox(height: 12),
              SizedBox(
                width: 240,
                height: 240,
                child: GridView.builder(
                  physics: const NeverScrollableScrollPhysics(),
                  gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: 3,
                    mainAxisSpacing: 6,
                    crossAxisSpacing: 6,
                  ),
                  itemCount: 9,
                  itemBuilder: (_, i) {
                    final act = actions[i];
                    return OutlinedButton(
                      onPressed: () {
                        final nextIdx = (cycle.indexOf(act) + 1) % cycle.length;
                        setDlg(() => actions[i] = cycle[nextIdx]);
                      },
                      style: OutlinedButton.styleFrom(
                        padding: EdgeInsets.zero,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10),
                        ),
                      ),
                      child: Text(
                        labels[act] ?? act,
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    );
                  },
                ),
              ),
              const SizedBox(height: 10),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  ActionChip(
                    label: const Text('标准三栏'),
                    onPressed: () => setDlg(
                      () => actions = [
                        'prev',
                        'prev',
                        'next',
                        'prev',
                        'menu',
                        'next',
                        'prev',
                        'next',
                        'next',
                      ],
                    ),
                  ),
                  ActionChip(
                    label: const Text('全屏下一页'),
                    onPressed: () => setDlg(
                      () => actions = [
                        'next',
                        'next',
                        'next',
                        'next',
                        'menu',
                        'next',
                        'next',
                        'next',
                        'next',
                      ],
                    ),
                  ),
                  ActionChip(
                    label: const Text('左手单手'),
                    onPressed: () => setDlg(
                      () => actions = [
                        'next',
                        'next',
                        'prev',
                        'next',
                        'menu',
                        'prev',
                        'next',
                        'next',
                        'prev',
                      ],
                    ),
                  ),
                ],
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () {
                widget.prefs.setClickActions(actions);
                Navigator.pop(ctx);
              },
              child: const Text('保存'),
            ),
          ],
        ),
      ),
    );
  }

  SliderThemeData _compactSliderTheme(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return SliderTheme.of(context).copyWith(
      trackHeight: 3,
      activeTrackColor: scheme.primary,
      inactiveTrackColor: scheme.outlineVariant.withValues(alpha: 0.45),
      thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7),
      overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
    );
  }

  Widget _sliderRow({
    required String label,
    required double value,
    required double min,
    required double max,
    required int divisions,
    required String display,
    required ValueChanged<double> onChanged,
    double? step,
  }) {
    final scheme = Theme.of(context).colorScheme;
    double applyStep(double delta) =>
        (((value + delta) * 100).round() / 100).clamp(min, max).toDouble();
    return Row(
      children: [
        SizedBox(
          width: 60,
          child: Text(
            label,
            maxLines: 1,
            softWrap: false,
            overflow: TextOverflow.visible,
            style: TextStyle(fontSize: 12.5, color: scheme.onSurfaceVariant),
          ),
        ),
        if (step != null)
          _StepButton(
            label: '−',
            onTap: value > min + 1e-6
                ? () => onChanged(applyStep(-step))
                : null,
          ),
        Expanded(
          child: SliderTheme(
            data: _compactSliderTheme(context),
            child: Slider(
              value: value.clamp(min, max),
              min: min,
              max: max,
              divisions: divisions,
              onChanged: onChanged,
            ),
          ),
        ),
        if (step != null) ...[
          _StepButton(
            label: '+',
            onTap: value < max - 1e-6 ? () => onChanged(applyStep(step)) : null,
          ),
          const SizedBox(width: 6),
        ],
        SizedBox(
          width: step != null ? 32 : 36,
          child: Text(
            display,
            textAlign: TextAlign.end,
            maxLines: 1,
            softWrap: false,
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w700,
              color: scheme.primary,
              fontFeatures: const [ui.FontFeature.tabularFigures()],
            ),
          ),
        ),
      ],
    );
  }
}

class _StepButton extends StatelessWidget {
  const _StepButton({required this.label, required this.onTap});

  final String label;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(8),
      child: Container(
        width: 28,
        height: 26,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHighest.withValues(alpha: 0.55),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 11.5,
            fontWeight: FontWeight.w700,
            color: onTap == null
                ? scheme.onSurface.withValues(alpha: 0.3)
                : scheme.onSurface,
          ),
        ),
      ),
    );
  }
}

/// 现代纸张主题色卡：直接预览纸底色 + 墨字色，选中带高亮描边与角标。
class _PaperSwatch extends StatelessWidget {
  const _PaperSwatch({
    required this.bg,
    required this.selected,
    required this.accent,
    required this.outline,
    required this.labelColor,
    required this.onTap,
  });

  final ReaderBg bg;
  final bool selected;
  final Color accent;
  final Color outline;
  final Color labelColor;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          AnimatedContainer(
            duration: const Duration(milliseconds: 160),
            width: 46,
            height: 32,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: bg.color,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                color: selected ? accent : outline.withValues(alpha: 0.7),
                width: selected ? 2.2 : 1,
              ),
              boxShadow: selected
                  ? [
                      BoxShadow(
                        color: accent.withValues(alpha: 0.22),
                        blurRadius: 8,
                        offset: const Offset(0, 2),
                      ),
                    ]
                  : null,
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  'Aa',
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w700,
                    color: bg.textColor,
                  ),
                ),
                if (selected) ...[
                  const SizedBox(width: 2),
                  Icon(Icons.check_rounded, size: 12, color: accent),
                ],
              ],
            ),
          ),
          const SizedBox(height: 4),
          Text(
            bg.name,
            style: TextStyle(
              fontSize: 10.5,
              fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
              color: selected ? accent : labelColor,
            ),
          ),
        ],
      ),
    );
  }
}

class _Label extends StatelessWidget {
  const _Label(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    return Text(
      text,
      style: TextStyle(
        fontSize: 12.5,
        fontWeight: FontWeight.w700,
        color: Theme.of(context).colorScheme.onSurfaceVariant,
      ),
    );
  }
}

class _TypographyPreset {
  const _TypographyPreset({
    required this.label,
    required this.fontSize,
    required this.lineHeight,
    required this.paragraphSpacing,
    required this.letterSpacing,
    required this.marginH,
  });

  final String label;
  final double fontSize;
  final double lineHeight;
  final double paragraphSpacing;
  final double letterSpacing;
  final double marginH;
}

const List<_TypographyPreset> _kTypographyPresets = <_TypographyPreset>[
  _TypographyPreset(
    label: '番茄舒朗',
    fontSize: 19,
    lineHeight: 1.7,
    paragraphSpacing: 16,
    letterSpacing: 0.5,
    marginH: 20,
  ),
  _TypographyPreset(
    label: 'QQ 紧凑',
    fontSize: 17,
    lineHeight: 1.5,
    paragraphSpacing: 8,
    letterSpacing: 0.2,
    marginH: 14,
  ),
  _TypographyPreset(
    label: '纸书经典',
    fontSize: 18,
    lineHeight: 1.8,
    paragraphSpacing: 12,
    letterSpacing: 0.6,
    marginH: 24,
  ),
  _TypographyPreset(
    label: '护眼大字',
    fontSize: 22,
    lineHeight: 1.9,
    paragraphSpacing: 18,
    letterSpacing: 0.8,
    marginH: 18,
  ),
];
