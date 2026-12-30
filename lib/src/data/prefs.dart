import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'persistence.dart';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/theme/sakura_tokens.dart';
import '../core/theme/visual_style_preset.dart';
import '../platform/native_bridge.dart';
import '../source/online_repo.dart';
import 'shelf_sort.dart';
import '../platform/credential_store.dart';

export '../core/theme/visual_style_preset.dart';

/// 翻页方式。
enum PageTurnMode { slide, cover, fade, simulation, scroll }

/// 阅读背景预设。
class ReaderBg {
  const ReaderBg(this.name, this.color, this.textColor);

  final String name;
  final Color color;
  final Color textColor;
}

const List<ReaderBg> kReaderBgs = [
  ReaderBg('纸白', Color(0xFFF7F3EA), Color(0xFF33302B)),
  ReaderBg('米黄', Color(0xFFF3E5C8), Color(0xFF4A3F2D)),
  ReaderBg('护眼绿', Color(0xFFCFE8CF), Color(0xFF2E4230)),
  ReaderBg('浅灰', Color(0xFFE9E9E9), Color(0xFF333333)),
  ReaderBg('夜间', Color(0xFF15161A), Color(0xFFB9BCC4)),
  ReaderBg('纯黑', Color(0xFF000000), Color(0xFF9A9A9A)),
];

/// 字体选项（label, fontFamily）。
const List<(String, String)> kFontOptions = [
  ('默认', ''),
  ('霞鹜文楷', 'LXGWWenKai'),
  ('宋体', 'serif'),
  ('黑体', 'sans-serif'),
  ('等宽', 'monospace'),
];

/// 应用与阅读设置（本地 JSON 持久化）。
class AppPrefs extends ChangeNotifier with ReliablePersistence {
  AppPrefs({this._dirsOverride, CredentialStore? credentials})
    : _credentials = credentials ?? CredentialStore();

  final CredentialStore _credentials;
  bool _credentialsReady = false;
  bool _hadLegacyPlaintextSecrets = false;
  bool _initialLoadPending = false;
  Future<void>? _deferredLoadFuture;

  bool get isInitialLoadPending => _initialLoadPending;
  void markInitialLoadPending() {
    _initialLoadPending = true;
  }

  final AppDirs? _dirsOverride;
  File? _file;
  Timer? _saveTimer;

  // ---- 外观与 2.5 书房风格 ----
  ThemeMode themeMode = ThemeMode.system;
  int accentIndex = 0;
  bool showSplashAnimation = true;
  VisualStylePreset visualStyle = VisualStylePreset.sakuraAtelier;
  ShelfPlankStyle shelfPlankStyle = ShelfPlankStyle.frostedGlass;
  bool ambientCoverAura = true;
  bool floatingGlassDock = true;
  bool shelfSakuraPetals = true;
  bool silkBookmarkAndStamp = true;
  bool bookUnfoldTransition = true;
  bool gyroHaloEnabled = true;
  int gyroHaloColor = 0xFFFFB7D5;
  double gyroHaloIntensity = 0.65;

  static const List<(String, int)> gyroHaloPresets = [
    ('淡粉樱晕', 0xFFFFB7D5),
    ('晴空柔蓝', 0xFF93C5FD),
    ('薄荷微光', 0xFF99F6E4),
    ('星雾淡紫', 0xFFD8B4FE),
    ('暖杏鎏金', 0xFFFDE68A),
    ('月光冰白', 0xFFE2E8F0),
  ];

  // ---- 书架排列 ----
  ShelfSortMode shelfSort = ShelfSortMode.recentRead;
  bool shelfAscending = false;
  ShelfViewMode shelfView = ShelfViewMode.grid;
  List<String> manualShelfOrder = <String>[];

  // ---- 阅读 ----
  double fontSize = 18;
  double lineHeight = 1.75;
  double letterSpacing = 0;
  double readerMarginLeft = 20;
  double readerMarginRight = 20;
  bool readerMarginLinked = false;
  double get readerMarginH => (readerMarginLeft + readerMarginRight) / 2;
  bool textJustify = true;

  /// 段间距（每段之间的额外空隙，单位 px）。
  ///
  /// 用户反馈：「行距、段距不能调到负的，间隔还是有点大」——原先行距最小
  /// 只能到 1.2、段间距写死 12px，想让排版更紧凑也没办法。这里把行距下限
  /// 放开到 1.0，并把段间距做成可调（0 = 完全紧贴）。
  double paragraphSpacing = 12;

  /// 书源搜索并发数（1~32）。
  ///
  /// 用户反馈：「书源搜索能不能设置线程，搜索太难了」——多书源搜索时同时
  /// 请求的书源个数，调大能更快出结果，但弱网/低端机上容易被限流。
  int searchConcurrency = 8;

  /// 在线搜索历史（最多保留 15 条，最新在前）。
  List<String> searchHistory = <String>[];

  /// 阅读器静默预缓存后续章节数（1~10）。
  int readerPreloadChapters = 2;

  void addSearchHistory(String query) {
    final q = query.trim();
    if (q.isEmpty) return;
    searchHistory.remove(q);
    searchHistory.insert(0, q);
    if (searchHistory.length > 15) {
      searchHistory.removeRange(15, searchHistory.length);
    }
    _saveSoon();
    notifyListeners();
  }

  void removeSearchHistory(String query) {
    if (searchHistory.remove(query)) {
      _saveSoon();
      notifyListeners();
    }
  }

  void clearSearchHistory() {
    if (searchHistory.isEmpty) return;
    searchHistory.clear();
    _saveSoon();
    notifyListeners();
  }

  void setReaderPreloadChapters(int count) {
    final clamped = count.clamp(1, 10);
    if (readerPreloadChapters == clamped) return;
    readerPreloadChapters = clamped;
    _saveSoon();
    notifyListeners();
  }

  /// 「人物」X-Ray：正文里的人名是否高亮。
  ///
  /// 只在阅读器内生效；识别结果为空时自然不高亮。默认关闭（按需在「人物」面板开启），
  /// 保持干净纯粹的正文阅读体验。
  bool xrayHighlight = false;

  /// EPUB 是否默认直接进入「原书排版」阅读模式。
  bool preferEpubOriginal = false;

  /// 左右翻页时，若某段被分页打断，则在下一页顶部显示前一行接续提示。
  bool pageTurnContinuation = false;

  /// 正文简繁转换模式：`'off'`（关闭）、`'t2s'`（繁转简）、`'s2t'`（简转繁）。
  String chineseConvert = 'off';

  /// WebDAV 内网自建服务跳过自签名 HTTPS 证书校验（默认关闭）。
  bool webdavAllowInsecureCert = false;

  /// 顶部 / 底部工具条是否用「磨砂玻璃」（实时模糊）观感。
  ///
  /// 用户反馈：「调来调去都没有磨砂」——以前只有半透明蒙层，没有真模糊。
  /// 实时模糊要每帧采样一次背景，低端机会掉帧，所以做成开关（默认关）。
  bool frostedGlass = false;

  /// 正文区距屏幕顶部的留白（上边距）。
  ///
  /// 用户反馈：希望能自己定「正文离顶部多远」（原先是写死的 30）。
  /// 页眉（章节名）也挂在这块留白里。
  double readerPaddingTop = 30;

  /// 正文区距屏幕底部的留白（下边距；页脚挂在这里）。
  double readerPaddingBottom = 46;

  /// 是否显示页眉（章节名）。
  bool readerHeaderVisible = true;

  /// 是否显示页脚（时间 / 页码 / 电量）。
  bool readerFooterVisible = true;

  /// 阅读时是否隐藏系统顶部状态栏（默认隐藏，关闭后保留系统时间与电量）。
  bool readerHideStatusBar = true;

  /// 字体：默认使用内置「霞鹜文楷」，空串 = 系统默认。
  String fontFamily = 'LXGWWenKai';
  int readerBgIndex = 0;

  /// 日间模式使用的阅读背景（日夜切换时记忆 / 恢复）。
  int lightBgIndex = 0;
  PageTurnMode pageMode = PageTurnMode.slide;
  bool keepScreenOn = true;
  bool paragraphIndent = true;

  /// 音量键翻页：打开后阅读页内音量上/下键 = 上一页/下一页。
  ///
  /// 用户反馈「音量键翻页」——很多人习惯单手用音量键翻页，所以默认开启；
  /// 只在阅读页内生效，退出阅读页立刻解绑，不影响其它页面调音量。
  bool volumeKeyPaging = true;

  // ---- Legado 3.0 阅读交互对齐 ----
  bool readerBrightnessFollowSystem = true;
  double readerBrightness = 0.5;
  bool readerBrightnessGesture = true;
  int readerFontWeightIndex = 1; // 0=w300, 1=w400, 2=w500, 3=w700
  String readerOrientation = 'system'; // system / portrait / landscape / sensor
  List<String> clickActions = <String>[
    'prev',
    'prev',
    'next',
    'prev',
    'menu',
    'next',
    'prev',
    'next',
    'next',
  ];
  double autoReadSpeed = 6.0; // seconds per page (or scroll speed factor)
  bool autoReadScrollMode = false;
  bool autoWebdavBackup = false;
  String activeHttpTtsId = '';

  FontWeight get readerFontWeight => switch (readerFontWeightIndex) {
    0 => FontWeight.w300,
    2 => FontWeight.w500,
    3 => FontWeight.w700,
    _ => FontWeight.w400,
  };

  void setReaderBrightnessFollowSystem(bool v) {
    readerBrightnessFollowSystem = v;
    _saveSoon();
    notifyListeners();
  }

  void setReaderBrightness(double v) {
    readerBrightness = v.clamp(0.01, 1.0);
    readerBrightnessFollowSystem = false;
    _saveSoon();
    notifyListeners();
  }

  void setReaderBrightnessGesture(bool v) {
    readerBrightnessGesture = v;
    _saveSoon();
    notifyListeners();
  }

  void setReaderFontWeightIndex(int v) {
    readerFontWeightIndex = v.clamp(0, 3);
    _saveSoon();
    notifyListeners();
  }

  void setReaderOrientation(String mode) {
    readerOrientation = mode;
    _saveSoon();
    notifyListeners();
  }

  void setClickActions(List<String> actions) {
    if (actions.length != 9) return;
    clickActions = List<String>.from(actions);
    _saveSoon();
    notifyListeners();
  }

  void setAutoReadSpeed(double v) {
    autoReadSpeed = v.clamp(1.0, 30.0);
    _saveSoon();
    notifyListeners();
  }

  void setAutoReadScrollMode(bool v) {
    autoReadScrollMode = v;
    _saveSoon();
    notifyListeners();
  }

  void setAutoWebdavBackup(bool v) {
    autoWebdavBackup = v;
    _saveSoon();
    notifyListeners();
  }

  void setActiveHttpTtsId(String id) {
    activeHttpTtsId = id.trim();
    _saveSoon();
    notifyListeners();
  }

  /// 一键在日间纸色与夜间纸色之间切换阅读背景。
  void toggleReaderNight() {
    final isDark =
        ThemeData.estimateBrightnessForColor(readerBg.color) == Brightness.dark;
    if (isDark) {
      setReaderBgIndex(lightBgIndex >= 0 ? lightBgIndex : 0);
    } else {
      lightBgIndex = readerBgIndex;
      setReaderBgIndex(kReaderBgs.length - 1);
    }
  }

  // ---- 朗读（TTS） ----
  /// 语速（0.5~3.0）。用户反馈：「倍速能加到 3 倍吗」。
  double ttsRate = 1.0;

  /// 音调（0.5~2.0）。
  double ttsPitch = 1.0;

  /// 朗读时自动跟随（翻页 / 滚动到当前段落）。
  bool ttsAutoFollow = true;

  /// 朗读到章节末尾时自动进入下一章。
  bool ttsAutoNextChapter = true;

  /// 退出阅读页后继续在后台听书（关 = 离开阅读页时自动停播）。
  bool ttsContinueOnExitReader = true;

  /// 切到其他应用时显示后台听书悬浮窗。
  bool ttsFloatingOverlay = false;

  /// 朗读引擎包名（空 = 系统默认）。
  ///
  /// 用户反馈：一加等机型自带引擎不会被系统选为默认 → 朗读不可用。
  /// 允许手动指定，并持久化。
  String ttsEngine = '';

  /// 系统 TTS 的音色名（空 = 引擎默认音色）。
  ///
  /// 用户反馈：「不能自己选择男声和女声」——系统引擎都支持 voices 列表，
  /// 以前没有入口，这里记下用户选的音色名（引擎重连后自动套用）。
  String ttsVoice = '';

  /// 朗读音色风格：neutral / female / male / deep（内置离线语音靠音调模拟）。
  /// 内置离线朗读用的语音包 id（'chaowen' = 内置超文；其余为下载的包）。
  String ttsVoicePack = 'chaowen';

  /// 多说话人语音包的说话人编号。
  int ttsVoiceSid = 0;

  /// AI 分角色朗读：对白 / 旁白用不同音色朗读。
  ///
  /// 用户反馈：「番茄那种自动分角色阅读功能支持吗」——本地用规则识别
  /// 对白（「」『』"" 开头或「人名：」开头）并给每个人分配稳定的音高，
  /// 不需要联网、不需要 token。
  bool ttsRolePlay = false;

  // ---- 备份 / WebDAV ----
  /// WebDAV 服务器地址（如 https://dav.jianguoyun.com/dav）。
  String webdavUrl = '';
  String webdavUser = '';
  String webdavPass = '';

  /// 云端目录（相对 WebDAV 根，末尾自动补 /）。
  String webdavDir = 'sakura-read/';

  /// 最近一次成功备份的时间（ISO 字符串，空 = 从未备份）。
  String lastBackupAt = '';

  // ---- AI 助手（小樱） ----
  /// 兼容 OpenAI Chat Completions 的接口地址（如 https://api.openai.com/v1）。

  int searchTimeout = 15;
  String customFontPath = '';
  String customBackgroundPath = '';
  double customBackgroundOpacity = 0.35;
  int? customReaderBgColor;
  int? customReaderTextColor;
  String customSplashPath = '';
  String get customFontFamily =>
      'UserFont-${File(customFontPath).uri.pathSegments.last}';

  Future<void> importReaderAsset(String path, {required bool font}) async {
    final source = File(path);
    final maxBytes = font ? 60 * 1024 * 1024 : 20 * 1024 * 1024;
    if (await source.length() > maxBytes) {
      throw StateError(font ? '字体文件不能超过 60 MB' : '背景图不能超过 20 MB');
    }
    final dirs = _dirsOverride ?? await NativeBridge.appDirs();
    final dot = path.lastIndexOf('.');
    final rawExt = dot >= 0 ? path.substring(dot + 1).toLowerCase() : '';
    final String safeExt;
    if (font) {
      safeExt = (rawExt == 'ttf' || rawExt == 'otf' || rawExt == 'ttc')
          ? rawExt
          : 'ttf';
    } else {
      safeExt =
          (rawExt == 'png' ||
              rawExt == 'jpg' ||
              rawExt == 'jpeg' ||
              rawExt == 'webp' ||
              rawExt == 'gif')
          ? rawExt
          : 'img';
    }
    final target = File(
      '${dirs.files}/reader-assets/${DateTime.now().microsecondsSinceEpoch}.$safeExt',
    );
    await target.parent.create(recursive: true);
    await source.copy(target.path);
    if (font) {
      final old = customFontPath;
      customFontPath = target.path;
      try {
        await _loadUserFont();
      } catch (_) {
        customFontPath = old;
        rethrow;
      }
      fontFamily = customFontFamily;
    } else {
      customBackgroundPath = target.path;
    }
    await flush();
    notifyListeners();
  }

  Future<void> _loadUserFont() async {
    if (customFontPath.isEmpty) return;
    final bytes = await File(customFontPath).readAsBytes();
    await (FontLoader(
      customFontFamily,
    )..addFont(Future.value(ByteData.sublistView(bytes)))).load();
  }

  void clearReaderBackground() {
    customBackgroundPath = '';
    _saveSoon();
    notifyListeners();
  }

  void setCustomBackgroundOpacity(double v) {
    final clamped = v.clamp(0.08, 0.85).toDouble();
    if (customBackgroundOpacity == clamped) return;
    customBackgroundOpacity = clamped;
    _saveSoon();
    notifyListeners();
  }

  void setCustomReaderColors({required int bgColor, required int textColor}) {
    customReaderBgColor = bgColor;
    customReaderTextColor = textColor;
    readerBgIndex = -1;
    _saveSoon();
    notifyListeners();
  }

  Future<void> importCustomSplash(String path) async {
    final source = File(path);
    if (await source.length() > 30 * 1024 * 1024) {
      throw StateError('开屏图 / GIF 文件不能超过 30 MB');
    }
    final dirs = _dirsOverride ?? await NativeBridge.appDirs();
    final dot = path.lastIndexOf('.');
    final rawExt = dot >= 0 ? path.substring(dot + 1).toLowerCase() : '';
    final safeExt =
        (rawExt == 'gif' ||
            rawExt == 'webp' ||
            rawExt == 'png' ||
            rawExt == 'jpg' ||
            rawExt == 'jpeg')
        ? rawExt
        : 'png';
    final target = File(
      '${dirs.files}/reader-assets/splash_${DateTime.now().microsecondsSinceEpoch}.$safeExt',
    );
    await target.parent.create(recursive: true);
    await source.copy(target.path);
    customSplashPath = target.path;
    await flush();
    notifyListeners();
  }

  Future<void> clearCustomSplash() async {
    customSplashPath = '';
    await flush();
    notifyListeners();
  }

  void setSearchOptions(int count, int seconds) {
    searchConcurrency = count.clamp(1, 999);
    OnlineRepo.defaultConcurrency = searchConcurrency;
    searchTimeout = seconds.clamp(5, 30);
    _saveSoon();
    notifyListeners();
  }

  String aiBaseUrl = '';

  /// API Key（只保存在本机设置文件里）。
  String aiApiKey = '';

  /// 模型名（如 gpt-4o-mini / deepseek-chat）。
  String aiModel = '';

  /// 聊天时把书架 / 进度 / 时长等阅读数据一起发给模型。
  bool aiIncludeReading = true;

  /// 阅读器内「问书」是否默认开启防剧透（默认开启）。
  bool aiAskSpoilerFree = true;

  /// 使用内置的本地小模型（离线运行，不联网、不需要 Key）。
  ///
  /// 用户反馈集中在两点：不想额外花钱配 API Key、担心阅读数据被上传。
  /// 打开后整个对话都在本机跑（模型文件需要先下载，见 [aiLocalModelId]）。
  bool aiUseLocalModel = false;

  /// 选中的本地模型 id（空 = 用 [localModelCatalog] 里推荐的默认模型；`custom` = 手动导入模型）。
  String aiLocalModelId = '';

  /// 手动导入的本地模型绝对路径（支持 `.gguf` 与 `.litertlm`）。
  String aiCustomModelPath = '';

  // ---- 新手引导 ----
  /// 是否已看过新手引导（看完或跳过后都为 true，只首次启动引导一次）。
  bool guideSeen = false;

  // ---- 首次启动 ----
  /// 是否已同意首启的「使用条款与声明」（同意后才进入新手引导）。
  bool agreementAccepted = false;

  // ---- 更新检查 ----
  /// 启动时自动检查更新（默认开启；设置页可关闭）。
  bool autoCheckUpdate = true;

  /// 显示帧率/耗时浮层（排查卡顿用；默认关闭）。
  bool showPerformanceOverlay = false;

  /// 高刷新率渲染（默认开启）：有 120Hz 屏幕时按最高刷新率出帧，
  /// 而不是被系统钉在 60Hz。关掉更省电。
  bool highRefreshRate = true;

  /// 用户点过「以后再说」的版本（该版本不再自动弹窗；空 = 无）。
  ///
  /// 只影响自动弹窗：设置页「检查更新」仍会展示。
  String skipUpdateVersion = '';

  static const List<Color> accents = SakuraAccents.all;

  static const List<String> accentNames = SakuraAccents.names;

  Color get accent => accents[accentIndex.clamp(0, accents.length - 1)];

  ReaderBg get readerBg {
    if (readerBgIndex == -1 && customReaderBgColor != null) {
      return ReaderBg(
        '自定义',
        Color(customReaderBgColor!),
        Color(customReaderTextColor ?? 0xFF2B2824),
      );
    }
    return kReaderBgs[readerBgIndex.clamp(0, kReaderBgs.length - 1)];
  }

  Future<void> load({AppDirs? dirs, bool deferHeavyInit = false}) async {
    _credentialsReady = false;
    _hadLegacyPlaintextSecrets = false;
    _deferredLoadFuture = null;
    final resolvedDirs = dirs ?? _dirsOverride ?? await NativeBridge.appDirs();
    _file = File('${resolvedDirs.files}/settings.json');
    try {
      if (await _file!.exists()) {
        final data = await readJson(_file!);
        if (data is Map) {
          _hadLegacyPlaintextSecrets =
              data.containsKey('aiApiKey') || data.containsKey('webdavPass');
          themeMode = _themeModeFrom(data['themeMode'] as String?);
          accentIndex = (data['accentIndex'] as num?)?.toInt() ?? 0;
          showSplashAnimation = data['showSplashAnimation'] as bool? ?? true;
          visualStyle = visualStylePresetFrom(data['visualStyle'] as String?);
          shelfPlankStyle = shelfPlankStyleFrom(
            data['shelfPlankStyle'] as String?,
          );
          ambientCoverAura = data['ambientCoverAura'] as bool? ?? true;
          floatingGlassDock = data['floatingGlassDock'] as bool? ?? true;
          shelfSakuraPetals = data['shelfSakuraPetals'] as bool? ?? true;
          silkBookmarkAndStamp = data['silkBookmarkAndStamp'] as bool? ?? true;
          bookUnfoldTransition = data['bookUnfoldTransition'] as bool? ?? true;
          gyroHaloEnabled = data['gyroHaloEnabled'] as bool? ?? true;
          gyroHaloColor =
              (data['gyroHaloColor'] as num?)?.toInt() ?? 0xFFFFB7D5;
          gyroHaloIntensity =
              ((data['gyroHaloIntensity'] as num?)?.toDouble() ?? 0.65).clamp(
                0.15,
                1.0,
              );
          fontSize = (data['fontSize'] as num?)?.toDouble() ?? 18;
          lineHeight = (data['lineHeight'] as num?)?.toDouble() ?? 1.75;
          letterSpacing = (data['letterSpacing'] as num?)?.toDouble() ?? 0;
          final legacyMarginH =
              ((data['readerMarginH'] as num?)?.toDouble() ?? 20)
                  .clamp(0, 64)
                  .toDouble();
          readerMarginLeft =
              ((data['readerMarginLeft'] as num?)?.toDouble() ?? legacyMarginH)
                  .clamp(0, 64)
                  .toDouble();
          readerMarginRight =
              ((data['readerMarginRight'] as num?)?.toDouble() ?? legacyMarginH)
                  .clamp(0, 64)
                  .toDouble();
          readerMarginLinked = data['readerMarginLinked'] as bool? ?? false;
          xrayHighlight = data['xrayHighlight'] as bool? ?? false;
          preferEpubOriginal = data['preferEpubOriginal'] as bool? ?? false;
          pageTurnContinuation = data['pageTurnContinuation'] as bool? ?? false;
          final rawConvert = data['chineseConvert'] as String? ?? 'off';
          chineseConvert = (rawConvert == 't2s' || rawConvert == 's2t')
              ? rawConvert
              : 'off';
          webdavAllowInsecureCert =
              data['webdavAllowInsecureCert'] as bool? ?? false;
          // v10：段间距可调（用户反馈：段与段之间的空隙太大）
          paragraphSpacing =
              ((data['paragraphSpacing'] as num?)?.toDouble() ?? 12).clamp(
                0,
                40,
              );
          searchConcurrency =
              ((data['searchConcurrency'] as num?)?.toInt() ?? 8).clamp(1, 999);
          OnlineRepo.defaultConcurrency = searchConcurrency;
          final rawHistory = data['searchHistory'];
          if (rawHistory is List) {
            searchHistory = rawHistory
                .map((e) => e.toString().trim())
                .where((e) => e.isNotEmpty)
                .take(15)
                .toList();
          }
          readerPreloadChapters =
              ((data['readerPreloadChapters'] as num?)?.toInt() ?? 2).clamp(
                1,
                10,
              );
          // v8：正文上下留白 + 页眉页脚开关（用户反馈：想自己定这些距离）
          readerPaddingTop =
              ((data['readerPaddingTop'] as num?)?.toDouble() ?? 30).clamp(
                0,
                160,
              );
          readerPaddingBottom =
              ((data['readerPaddingBottom'] as num?)?.toDouble() ?? 46).clamp(
                0,
                160,
              );
          readerHeaderVisible = data['readerHeaderVisible'] as bool? ?? true;
          readerFooterVisible = data['readerFooterVisible'] as bool? ?? true;
          readerHideStatusBar = data['readerHideStatusBar'] as bool? ?? true;
          fontFamily = data['fontFamily'] as String? ?? 'LXGWWenKai';
          // v2 迁移：老版本未主动选过字体（空串）时，默认切换到内置霞鹜文楷
          if (fontFamily.isEmpty && ((data['v'] as num?)?.toInt() ?? 0) < 2) {
            fontFamily = 'LXGWWenKai';
          }
          readerBgIndex = (data['readerBgIndex'] as num?)?.toInt() ?? 0;
          lightBgIndex = ((data['lightBgIndex'] as num?)?.toInt() ?? 0)
              .clamp(0, 3)
              .toInt();
          pageMode = _pageModeFrom(data['pageMode'] as String?);
          keepScreenOn = data['keepScreenOn'] as bool? ?? true;
          paragraphIndent = data['paragraphIndent'] as bool? ?? true;
          textJustify = data['textJustify'] as bool? ?? true;
          volumeKeyPaging = data['volumeKeyPaging'] as bool? ?? true;
          // v3：书架排列（老版本无此键时保持默认）
          shelfSort = shelfSortModeFrom(data['shelfSort'] as String?);
          shelfAscending = data['shelfAscending'] as bool? ?? false;
          shelfView = shelfViewModeFrom(data['shelfView'] as String?);
          final rawOrder = data['manualShelfOrder'];
          if (rawOrder is List) {
            manualShelfOrder = rawOrder
                .map((e) => e.toString())
                .where((s) => s.isNotEmpty)
                .toList();
          }
          // v4：朗读设置
          ttsRate = ((data['ttsRate'] as num?)?.toDouble() ?? 1.0).clamp(
            0.5,
            3.0,
          );
          ttsPitch = ((data['ttsPitch'] as num?)?.toDouble() ?? 1.0).clamp(
            0.5,
            2.0,
          );
          ttsAutoFollow = data['ttsAutoFollow'] as bool? ?? true;
          ttsAutoNextChapter = data['ttsAutoNextChapter'] as bool? ?? true;
          ttsContinueOnExitReader =
              data['ttsContinueOnExitReader'] as bool? ?? true;
          ttsFloatingOverlay = data['ttsFloatingOverlay'] as bool? ?? false;
          // v8：朗读引擎（空 = 系统默认）
          ttsEngine = data['ttsEngine'] as String? ?? '';
          // v15：音色 / 分角色 / 磨砂 / 备份
          ttsVoice = data['ttsVoice'] as String? ?? '';
          ttsVoicePack = data['ttsVoicePack'] as String? ?? 'chaowen';
          ttsVoiceSid = (data['ttsVoiceSid'] as num?)?.toInt() ?? 0;
          ttsRolePlay = data['ttsRolePlay'] as bool? ?? false;
          frostedGlass = data['frostedGlass'] as bool? ?? false;
          webdavUrl = data['webdavUrl'] as String? ?? '';
          webdavUser = data['webdavUser'] as String? ?? '';
          webdavPass = data['webdavPass'] as String? ?? '';
          webdavDir = data['webdavDir'] as String? ?? 'sakura-read/';
          lastBackupAt = data['lastBackupAt'] as String? ?? '';
          // v5：新手引导是否已看过
          guideSeen = data['guideSeen'] as bool? ?? false;
          // v6：首启使用条款
          agreementAccepted = data['agreementAccepted'] as bool? ?? false;
          // v7：更新检查
          autoCheckUpdate = data['autoCheckUpdate'] as bool? ?? true;
          showPerformanceOverlay =
              data['showPerformanceOverlay'] as bool? ?? false;
          highRefreshRate = data['highRefreshRate'] as bool? ?? true;
          skipUpdateVersion = data['skipUpdateVersion'] as String? ?? '';
          // v9：AI 助手接口配置
          searchTimeout = ((data['searchTimeout'] as num?)?.toInt() ?? 15)
              .clamp(5, 30);
          customFontPath = data['customFontPath'] as String? ?? '';
          customBackgroundPath = data['customBackgroundPath'] as String? ?? '';
          customBackgroundOpacity =
              ((data['customBackgroundOpacity'] as num?)?.toDouble() ?? 0.35)
                  .clamp(0.08, 0.85);
          customReaderBgColor = (data['customReaderBgColor'] as num?)?.toInt();
          customReaderTextColor = (data['customReaderTextColor'] as num?)
              ?.toInt();
          customSplashPath = data['customSplashPath'] as String? ?? '';
          aiBaseUrl = data['aiBaseUrl'] as String? ?? '';
          aiApiKey = data['aiApiKey'] as String? ?? '';
          aiModel = data['aiModel'] as String? ?? '';
          aiIncludeReading = data['aiIncludeReading'] as bool? ?? true;
          aiAskSpoilerFree = data['aiAskSpoilerFree'] as bool? ?? true;
          // v10：本地小模型（离线 AI）
          aiUseLocalModel = data['aiUseLocalModel'] as bool? ?? false;
          aiLocalModelId = data['aiLocalModelId'] as String? ?? '';
          aiCustomModelPath = data['aiCustomModelPath'] as String? ?? '';
          // v16：Legado 3.0 阅读交互对齐
          readerBrightnessFollowSystem =
              data['readerBrightnessFollowSystem'] as bool? ?? true;
          readerBrightness =
              ((data['readerBrightness'] as num?)?.toDouble() ?? 0.5).clamp(
                0.01,
                1.0,
              );
          readerBrightnessGesture =
              data['readerBrightnessGesture'] as bool? ?? true;
          readerFontWeightIndex =
              ((data['readerFontWeightIndex'] as num?)?.toInt() ?? 1).clamp(
                0,
                3,
              );
          readerOrientation = data['readerOrientation'] as String? ?? 'system';
          final rawClicks = data['clickActions'];
          if (rawClicks is List && rawClicks.length == 9) {
            clickActions = rawClicks.map((e) => e.toString()).toList();
          }
          autoReadSpeed = ((data['autoReadSpeed'] as num?)?.toDouble() ?? 6.0)
              .clamp(1.0, 30.0);
          autoReadScrollMode = data['autoReadScrollMode'] as bool? ?? false;
          autoWebdavBackup = data['autoWebdavBackup'] as bool? ?? false;
          activeHttpTtsId = data['activeHttpTtsId'] as String? ?? '';
        }
      }
    } catch (_) {
      // 读取失败时使用默认设置
    }
    _initialLoadPending = false;
    notifyListeners();
    if (!deferHeavyInit) {
      await completeDeferredLoad();
    }
  }

  /// 完成启动后延后执行的重初始化：安全凭据读取/旧明文迁移与自定义字体加载。
  Future<void> completeDeferredLoad() =>
      _deferredLoadFuture ??= _runDeferredLoad();

  Future<void> _runDeferredLoad() async {
    try {
      final stored = await _credentials.read();
      _credentialsReady = true;
      if (stored != null) {
        Map<String, dynamic>? secrets;
        try {
          final value = jsonDecode(stored);
          if (value is Map && value['credentialVersion'] == 1) {
            secrets = Map<String, dynamic>.from(value);
          }
        } catch (_) {}
        if (secrets != null) {
          aiApiKey = secrets['aiApiKey'] as String? ?? '';
          webdavPass = secrets['webdavPass'] as String? ?? '';
        } else {
          aiApiKey = stored;
        }
      } else if (aiApiKey.isNotEmpty || webdavPass.isNotEmpty) {
        await _credentials.write(
          jsonEncode({
            "credentialVersion": 1,
            "aiApiKey": aiApiKey,
            "webdavPass": webdavPass,
          }),
        );
      }
      // 仅当 settings.json 仍包含旧明文密钥时才重写 strip，避免每次冷启动无意义 fsync
      if (_hadLegacyPlaintextSecrets &&
          _file != null &&
          await _file!.exists()) {
        await flush();
        _hadLegacyPlaintextSecrets = false;
      }
    } catch (error) {
      lastPersistenceError = error;
      if (_file != null) {
        persistenceFailures.value = {...persistenceFailures.value, _file!.path};
      }
    }
    try {
      await _loadUserFont();
    } catch (_) {
      fontFamily = 'LXGWWenKai';
    }
    notifyListeners();
  }

  @override
  void dispose() {
    final hadPendingSave = _saveTimer?.isActive ?? false;
    _saveTimer?.cancel();
    if (hadPendingSave) {
      unawaited(flush().catchError((Object _) {}));
    }
    super.dispose();
  }

  ThemeMode _themeModeFrom(String? value) => switch (value) {
    'light' => ThemeMode.light,
    'dark' => ThemeMode.dark,
    _ => ThemeMode.system,
  };

  PageTurnMode _pageModeFrom(String? value) => switch (value) {
    'cover' => PageTurnMode.cover,
    'fade' => PageTurnMode.fade,
    'simulation' => PageTurnMode.simulation,
    'scroll' => PageTurnMode.scroll,
    _ => PageTurnMode.slide,
  };

  String get themeModeName => switch (themeMode) {
    ThemeMode.light => 'light',
    ThemeMode.dark => 'dark',
    _ => 'system',
  };

  // ---- setters ----

  /// 设置书架排序方式；沿用该方式的默认方向（如从「书名」切换时恢复升序）。
  void setShelfSort(ShelfSortMode v) {
    if (shelfSort == v) return;
    shelfSort = v;
    shelfAscending = v.defaultAscending;
    _saveSoon();
    notifyListeners();
  }

  /// 翻转当前排序方向。
  void toggleShelfAscending() {
    shelfAscending = !shelfAscending;
    _saveSoon();
    notifyListeners();
  }

  void setShelfView(ShelfViewMode v) {
    if (shelfView == v) return;
    shelfView = v;
    _saveSoon();
    notifyListeners();
  }

  // ---- 朗读 setter ----

  void setTtsRate(double v) {
    v = v.clamp(0.5, 3.0).toDouble();
    if (ttsRate == v) return;
    ttsRate = v;
    _saveSoon();
    notifyListeners();
  }

  void setTtsPitch(double v) {
    v = v.clamp(0.5, 2.0).toDouble();
    if (ttsPitch == v) return;
    ttsPitch = v;
    _saveSoon();
    notifyListeners();
  }

  void setTtsAutoFollow(bool v) {
    if (ttsAutoFollow == v) return;
    ttsAutoFollow = v;
    _saveSoon();
    notifyListeners();
  }

  void setTtsAutoNextChapter(bool v) {
    if (ttsAutoNextChapter == v) return;
    ttsAutoNextChapter = v;
    _saveSoon();
    notifyListeners();
  }

  /// 音色风格：neutral / female / male / deep。
  void setTtsVoicePack(String v) {
    if (ttsVoicePack == v) return;
    ttsVoicePack = v;
    _saveSoon();
    notifyListeners();
  }

  void setTtsVoiceSid(int v) {
    if (ttsVoiceSid == v) return;
    ttsVoiceSid = v;
    _saveSoon();
    notifyListeners();
  }

  void setTtsVoice(String v) {
    if (ttsVoice == v) return;
    ttsVoice = v;
    _saveSoon();
    notifyListeners();
  }

  void setTtsRolePlay(bool v) {
    if (ttsRolePlay == v) return;
    ttsRolePlay = v;
    _saveSoon();
    notifyListeners();
  }

  void setTtsContinueOnExitReader(bool v) {
    if (ttsContinueOnExitReader == v) return;
    ttsContinueOnExitReader = v;
    _saveSoon();
    notifyListeners();
  }

  void setTtsFloatingOverlay(bool v) {
    if (ttsFloatingOverlay == v) return;
    ttsFloatingOverlay = v;
    _saveSoon();
    notifyListeners();
  }

  void setFrostedGlass(bool v) {
    if (frostedGlass == v) return;
    frostedGlass = v;
    _saveSoon();
    notifyListeners();
  }

  void setWebdav({String? url, String? user, String? pass, String? dir}) {
    var changed = false;
    if (url != null && url != webdavUrl) {
      webdavUrl = url;
      changed = true;
    }
    if (user != null && user != webdavUser) {
      webdavUser = user;
      changed = true;
    }
    if (pass != null && pass != webdavPass) {
      webdavPass = pass;
      changed = true;
    }
    if (dir != null && dir != webdavDir) {
      webdavDir = dir;
      changed = true;
    }
    if (!changed) return;
    _saveSoon();
    notifyListeners();
  }

  void setLastBackupAt(String v) {
    if (lastBackupAt == v) return;
    lastBackupAt = v;
    _saveSoon();
    notifyListeners();
  }

  /// 朗读引擎（空 = 系统默认）。
  void setTtsEngine(String v) {
    if (ttsEngine == v) return;
    ttsEngine = v;
    _saveSoon();
    notifyListeners();
  }

  void setThemeMode(ThemeMode v) {
    if (themeMode == v) return;
    themeMode = v;
    _saveSoon();
    notifyListeners();
  }

  void setAccentIndex(int v) {
    if (accentIndex == v) return;
    accentIndex = v;
    _saveSoon();
    notifyListeners();
  }

  /// 切换视觉风格预设，同时同步该预设推荐的层板与氛围开关（之后仍可单项微调）。
  void applyVisualStylePreset(VisualStylePreset preset) {
    visualStyle = preset;
    switch (preset) {
      case VisualStylePreset.sakuraAtelier:
        shelfPlankStyle = ShelfPlankStyle.frostedGlass;
        ambientCoverAura = true;
        floatingGlassDock = true;
        shelfSakuraPetals = true;
        silkBookmarkAndStamp = true;
        gyroHaloEnabled = true;
      case VisualStylePreset.liquidGlass:
        shelfPlankStyle = ShelfPlankStyle.minimal;
        ambientCoverAura = true;
        floatingGlassDock = true;
        shelfSakuraPetals = false;
        silkBookmarkAndStamp = false;
        gyroHaloEnabled = true;
      case VisualStylePreset.kyotoWashi:
        shelfPlankStyle = ShelfPlankStyle.warmWood;
        ambientCoverAura = true;
        floatingGlassDock = false;
        shelfSakuraPetals = true;
        silkBookmarkAndStamp = true;
        gyroHaloEnabled = true;
      case VisualStylePreset.animePop:
        shelfPlankStyle = ShelfPlankStyle.obiBand;
        ambientCoverAura = false;
        floatingGlassDock = true;
        shelfSakuraPetals = false;
        silkBookmarkAndStamp = false;
        gyroHaloEnabled = true;
      case VisualStylePreset.pureMinimal:
        accentIndex = SakuraAccents.all.indexOf(SakuraAccents.ink);
        shelfPlankStyle = ShelfPlankStyle.minimal;
        ambientCoverAura = false;
        floatingGlassDock = false;
        shelfSakuraPetals = false;
        silkBookmarkAndStamp = false;
        gyroHaloEnabled = false;
    }
    _saveSoon();
    notifyListeners();
  }

  void setVisualStyle(VisualStylePreset v) {
    if (visualStyle == v) return;
    visualStyle = v;
    _saveSoon();
    notifyListeners();
  }

  void setShelfPlankStyle(ShelfPlankStyle v) {
    if (shelfPlankStyle == v) return;
    shelfPlankStyle = v;
    _saveSoon();
    notifyListeners();
  }

  void setAmbientCoverAura(bool v) {
    if (ambientCoverAura == v) return;
    ambientCoverAura = v;
    _saveSoon();
    notifyListeners();
  }

  void setFloatingGlassDock(bool v) {
    if (floatingGlassDock == v) return;
    floatingGlassDock = v;
    _saveSoon();
    notifyListeners();
  }

  void setShelfSakuraPetals(bool v) {
    if (shelfSakuraPetals == v) return;
    shelfSakuraPetals = v;
    _saveSoon();
    notifyListeners();
  }

  void setSilkBookmarkAndStamp(bool v) {
    if (silkBookmarkAndStamp == v) return;
    silkBookmarkAndStamp = v;
    _saveSoon();
    notifyListeners();
  }

  void setBookUnfoldTransition(bool v) {
    if (bookUnfoldTransition == v) return;
    bookUnfoldTransition = v;
    _saveSoon();
    notifyListeners();
  }

  void setFontSize(double v) {
    v = v.clamp(12, 34).toDouble();
    if (fontSize == v) return;
    fontSize = v;
    _saveSoon();
    notifyListeners();
  }

  void setLineHeight(double v) {
    // 下限放到 1.0：用户反馈想把行距调得更紧凑（原来最小 1.2）
    v = v.clamp(1.0, 2.6).toDouble();
    if (lineHeight == v) return;
    lineHeight = v;
    _saveSoon();
    notifyListeners();
  }

  void setSearchConcurrency(int v) {
    v = v.clamp(1, 999);
    if (searchConcurrency == v) return;
    searchConcurrency = v;
    OnlineRepo.defaultConcurrency = v;
    _saveSoon();
    notifyListeners();
  }

  void setParagraphSpacing(double v) {
    v = v.clamp(0, 40).toDouble();
    if (paragraphSpacing == v) return;
    paragraphSpacing = v;
    _saveSoon();
    notifyListeners();
  }

  void setTextJustify(bool v) {
    if (textJustify == v) return;
    textJustify = v;
    _saveSoon();
    notifyListeners();
  }

  void setManualShelfOrder(List<String> ids) {
    manualShelfOrder = ids.where((e) => e.isNotEmpty).toList();
    _saveSoon();
    notifyListeners();
  }

  void applyTypographyPreset({
    required double fontSize,
    required double lineHeight,
    required double paragraphSpacing,
    required double letterSpacing,
    required double readerMarginH,
    double? readerMarginLeft,
    double? readerMarginRight,
    required bool paragraphIndent,
    required bool textJustify,
  }) {
    this.fontSize = fontSize.clamp(12, 34).toDouble();
    this.lineHeight = lineHeight.clamp(1.0, 2.6).toDouble();
    this.paragraphSpacing = paragraphSpacing.clamp(0, 40).toDouble();
    this.letterSpacing = letterSpacing.clamp(0, 3).toDouble();
    this.readerMarginLeft = (readerMarginLeft ?? readerMarginH)
        .clamp(0, 64)
        .toDouble();
    this.readerMarginRight = (readerMarginRight ?? readerMarginH)
        .clamp(0, 64)
        .toDouble();
    this.paragraphIndent = paragraphIndent;
    this.textJustify = textJustify;
    _saveSoon();
    notifyListeners();
  }

  void setXrayHighlight(bool v) {
    if (xrayHighlight == v) return;
    xrayHighlight = v;
    _saveSoon();
    notifyListeners();
  }

  void setPreferEpubOriginal(bool v) {
    if (preferEpubOriginal == v) return;
    preferEpubOriginal = v;
    _saveSoon();
    notifyListeners();
  }

  void setPageTurnContinuation(bool v) {
    if (pageTurnContinuation == v) return;
    pageTurnContinuation = v;
    _saveSoon();
    notifyListeners();
  }

  void setChineseConvert(String mode) {
    final normalized = (mode == 't2s' || mode == 's2t') ? mode : 'off';
    if (chineseConvert == normalized) return;
    chineseConvert = normalized;
    _saveSoon();
    notifyListeners();
  }

  void setWebdavAllowInsecureCert(bool v) {
    if (webdavAllowInsecureCert == v) return;
    webdavAllowInsecureCert = v;
    _saveSoon();
    notifyListeners();
  }

  void setLetterSpacing(double v) {
    v = v.clamp(0, 3).toDouble();
    if (letterSpacing == v) return;
    letterSpacing = v;
    _saveSoon();
    notifyListeners();
  }

  void setReaderMarginH(double v) {
    v = v.clamp(0, 64).toDouble();
    if (readerMarginLeft == v && readerMarginRight == v) return;
    readerMarginLeft = v;
    readerMarginRight = v;
    _saveSoon();
    notifyListeners();
  }

  void setReaderMarginLeft(double v) {
    v = v.clamp(0, 64).toDouble();
    final nextRight = readerMarginLinked ? v : readerMarginRight;
    if (readerMarginLeft == v && readerMarginRight == nextRight) return;
    readerMarginLeft = v;
    readerMarginRight = nextRight;
    _saveSoon();
    notifyListeners();
  }

  void setReaderMarginRight(double v) {
    v = v.clamp(0, 64).toDouble();
    final nextLeft = readerMarginLinked ? v : readerMarginLeft;
    if (readerMarginRight == v && readerMarginLeft == nextLeft) return;
    readerMarginRight = v;
    readerMarginLeft = nextLeft;
    _saveSoon();
    notifyListeners();
  }

  void setReaderMarginLinked(bool v) {
    if (readerMarginLinked == v) return;
    readerMarginLinked = v;
    _saveSoon();
    notifyListeners();
  }

  /// 正文距顶部留白（页眉也挂在这里）。
  void setReaderPaddingTop(double v) {
    v = v.clamp(0, 160).toDouble();
    if (readerPaddingTop == v) return;
    readerPaddingTop = v;
    _saveSoon();
    notifyListeners();
  }

  /// 正文距底部留白（页脚挂在这里）。
  void setReaderPaddingBottom(double v) {
    v = v.clamp(0, 160).toDouble();
    if (readerPaddingBottom == v) return;
    readerPaddingBottom = v;
    _saveSoon();
    notifyListeners();
  }

  void setReaderHeaderVisible(bool v) {
    if (readerHeaderVisible == v) return;
    readerHeaderVisible = v;
    _saveSoon();
    notifyListeners();
  }

  void setReaderFooterVisible(bool v) {
    if (readerFooterVisible == v) return;
    readerFooterVisible = v;
    _saveSoon();
    notifyListeners();
  }

  void setReaderHideStatusBar(bool v) {
    if (readerHideStatusBar == v) return;
    readerHideStatusBar = v;
    _saveSoon();
    notifyListeners();
  }

  void setFontFamily(String v) {
    if (fontFamily == v) return;
    fontFamily = v;
    _saveSoon();
    notifyListeners();
  }

  void setReaderBgIndex(int v) {
    if (readerBgIndex == v) return;
    readerBgIndex = v;
    // 用户手动选择浅色背景时，记入「日间背景」（供日夜切换恢复）
    if (v >= 0 && v < 4) lightBgIndex = v;
    _saveSoon();
    notifyListeners();
  }

  /// 当前是否为「夜间」：深色阅读背景（夜间 / 纯黑）或全局深色主题。
  bool get isNight => readerBgIndex >= 4 || themeMode == ThemeMode.dark;

  /// 一键切换日夜：阅读背景与全局主题同步。
  void setNightMode(bool night) {
    if (night) {
      if (readerBgIndex < 4) lightBgIndex = readerBgIndex;
      readerBgIndex = 4; // 夜间
      themeMode = ThemeMode.dark;
    } else {
      readerBgIndex = lightBgIndex.clamp(0, 3).toInt();
      themeMode = ThemeMode.light;
    }
    _saveSoon();
    notifyListeners();
  }

  void setPageMode(PageTurnMode v) {
    if (pageMode == v) return;
    pageMode = v;
    _saveSoon();
    notifyListeners();
  }

  void setKeepScreenOn(bool v) {
    if (keepScreenOn == v) return;
    keepScreenOn = v;
    _saveSoon();
    notifyListeners();
  }

  void setVolumeKeyPaging(bool v) {
    if (volumeKeyPaging == v) return;
    volumeKeyPaging = v;
    _saveSoon();
    notifyListeners();
  }

  void setParagraphIndent(bool v) {
    if (paragraphIndent == v) return;
    paragraphIndent = v;
    _saveSoon();
    notifyListeners();
  }

  /// 标记新手引导已看过（看完 / 跳过都算）。
  void setGuideSeen(bool v) {
    if (guideSeen == v) return;
    guideSeen = v;
    _saveSoon();
    notifyListeners();
  }

  /// 标记首启使用条款已同意。
  void setAgreementAccepted(bool v) {
    if (agreementAccepted == v) return;
    agreementAccepted = v;
    _saveSoon();
    notifyListeners();
  }

  /// 启动时自动检查更新开关。
  void setShowSplashAnimation(bool value) {
    if (showSplashAnimation == value) return;
    showSplashAnimation = value;
    _saveSoon();
    notifyListeners();
  }

  void setAutoCheckUpdate(bool v) {
    if (autoCheckUpdate == v) return;
    autoCheckUpdate = v;
    _saveSoon();
    notifyListeners();
  }

  void setGyroHaloEnabled(bool v) {
    if (gyroHaloEnabled == v) return;
    gyroHaloEnabled = v;
    _saveSoon();
    notifyListeners();
  }

  void setGyroHaloColor(int argb) {
    if (gyroHaloColor == argb) return;
    gyroHaloColor = argb;
    _saveSoon();
    notifyListeners();
  }

  void setGyroHaloIntensity(double v) {
    final clamped = v.clamp(0.15, 1.0).toDouble();
    if (gyroHaloIntensity == clamped) return;
    gyroHaloIntensity = clamped;
    _saveSoon();
    notifyListeners();
  }

  /// 高刷新率渲染开关。
  void setHighRefreshRate(bool v) {
    if (highRefreshRate == v) return;
    highRefreshRate = v;
    _saveSoon();
    notifyListeners();
  }

  /// 显示帧率浮层开关。
  void setShowPerformanceOverlay(bool v) {
    if (showPerformanceOverlay == v) return;
    showPerformanceOverlay = v;
    _saveSoon();
    notifyListeners();
  }

  /// 记住用户点过「以后再说」的版本（该版本不再自动弹窗）。
  void setSkipUpdateVersion(String v) {
    if (skipUpdateVersion == v) return;
    skipUpdateVersion = v;
    _saveSoon();
    notifyListeners();
  }

  /// 保存 AI 助手接口配置（地址 / Key / 模型 / 是否附带阅读数据）。
  void setAiConfig({
    required String baseUrl,
    required String apiKey,
    required String model,
    required bool includeReading,
  }) {
    aiBaseUrl = baseUrl.trim();
    aiApiKey = apiKey.trim();
    _credentialsReady = true;
    aiModel = model.trim();
    aiIncludeReading = includeReading;
    _saveSoon();
    notifyListeners();
  }

  void setAiAskSpoilerFree(bool value) {
    if (aiAskSpoilerFree == value) return;
    aiAskSpoilerFree = value;
    _saveSoon();
    notifyListeners();
  }

  /// 切换「内置本地模型 / 在线接口」。
  void setAiUseLocalModel(bool value) {
    aiUseLocalModel = value;
    _saveSoon();
    notifyListeners();
  }

  /// 选择要用的本地模型（空字符串 = 用推荐默认模型）。
  void setAiLocalModelId(String id) {
    aiLocalModelId = id.trim();
    _saveSoon();
    notifyListeners();
  }

  /// 保存手动导入的本地模型路径（`.gguf` / `.litertlm`）。
  void setAiCustomModelPath(String path) {
    aiCustomModelPath = path.trim();
    _saveSoon();
    notifyListeners();
  }

  /// 是否已填好可用的在线 AI 接口配置。
  ///
  /// Key 允许为空：Ollama 等本机服务通常不需要鉴权。
  bool get aiHttpConfigured =>
      aiBaseUrl.trim().isNotEmpty && aiModel.trim().isNotEmpty;

  /// AI 助手是否已经可用（在线接口已填 / 或选了本地模型）。
  ///
  /// 本地模型还要看模型文件有没有下载好，那是 LocalModelManager 的事，
  /// 这里只回答「用户选了哪种方式」。
  bool get aiConfigured => aiUseLocalModel || aiHttpConfigured;

  void _saveSoon() {
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(milliseconds: 300), () {
      unawaited(_save().catchError((Object _) {}));
    });
  }

  Future<void> flush() {
    _saveTimer?.cancel();
    return _save();
  }

  Future<void> _save() async {
    final deferred = _deferredLoadFuture;
    if (deferred != null && !_credentialsReady) {
      await deferred;
    }
    final file = _file;
    if (file == null) return;
    final key = jsonEncode({
      "credentialVersion": 1,
      "aiApiKey": aiApiKey,
      "webdavPass": webdavPass,
    });
    return writeJson(
      file,
      jsonEncode({
        'v': 2,
        'themeMode': themeModeName,
        'accentIndex': accentIndex,
        'showSplashAnimation': showSplashAnimation,
        'visualStyle': visualStyle.name,
        'shelfPlankStyle': shelfPlankStyle.name,
        'ambientCoverAura': ambientCoverAura,
        'floatingGlassDock': floatingGlassDock,
        'shelfSakuraPetals': shelfSakuraPetals,
        'silkBookmarkAndStamp': silkBookmarkAndStamp,
        'bookUnfoldTransition': bookUnfoldTransition,
        'gyroHaloEnabled': gyroHaloEnabled,
        'gyroHaloColor': gyroHaloColor,
        'gyroHaloIntensity': gyroHaloIntensity,
        'fontSize': fontSize,
        'lineHeight': lineHeight,
        'letterSpacing': letterSpacing,
        'readerMarginH': readerMarginH,
        'readerMarginLeft': readerMarginLeft,
        'readerMarginRight': readerMarginRight,
        'readerMarginLinked': readerMarginLinked,
        'paragraphSpacing': paragraphSpacing,
        'readerPaddingTop': readerPaddingTop,
        'readerPaddingBottom': readerPaddingBottom,
        'readerHeaderVisible': readerHeaderVisible,
        'readerFooterVisible': readerFooterVisible,
        'readerHideStatusBar': readerHideStatusBar,
        'fontFamily': fontFamily,
        'readerBgIndex': readerBgIndex,
        'lightBgIndex': lightBgIndex,
        'pageMode': pageMode.name,
        'keepScreenOn': keepScreenOn,
        'volumeKeyPaging': volumeKeyPaging,
        'paragraphIndent': paragraphIndent,
        'textJustify': textJustify,
        'shelfSort': shelfSort.name,
        'shelfAscending': shelfAscending,
        'shelfView': shelfView.name,
        'manualShelfOrder': manualShelfOrder,
        'ttsRate': ttsRate,
        'ttsPitch': ttsPitch,
        'ttsAutoFollow': ttsAutoFollow,
        'ttsAutoNextChapter': ttsAutoNextChapter,
        'ttsEngine': ttsEngine,
        'guideSeen': guideSeen,
        'agreementAccepted': agreementAccepted,
        'autoCheckUpdate': autoCheckUpdate,
        'showPerformanceOverlay': showPerformanceOverlay,
        'highRefreshRate': highRefreshRate,
        'skipUpdateVersion': skipUpdateVersion,
        'customFontPath': customFontPath,
        'customBackgroundPath': customBackgroundPath,
        'customBackgroundOpacity': customBackgroundOpacity,
        'customReaderBgColor': customReaderBgColor,
        'customReaderTextColor': customReaderTextColor,
        'customSplashPath': customSplashPath,
        'searchConcurrency': searchConcurrency,
        'searchTimeout': searchTimeout,
        'searchHistory': searchHistory,
        'readerPreloadChapters': readerPreloadChapters,
        'xrayHighlight': xrayHighlight,
        'preferEpubOriginal': preferEpubOriginal,
        'pageTurnContinuation': pageTurnContinuation,
        'chineseConvert': chineseConvert,
        'webdavAllowInsecureCert': webdavAllowInsecureCert,
        'ttsVoice': ttsVoice,
        'ttsVoicePack': ttsVoicePack,
        'ttsVoiceSid': ttsVoiceSid,
        'ttsRolePlay': ttsRolePlay,
        'ttsContinueOnExitReader': ttsContinueOnExitReader,
        'ttsFloatingOverlay': ttsFloatingOverlay,
        'frostedGlass': frostedGlass,
        'webdavUrl': webdavUrl,
        'webdavUser': webdavUser,
        'webdavDir': webdavDir,
        'lastBackupAt': lastBackupAt,
        'aiBaseUrl': aiBaseUrl,
        'aiModel': aiModel,
        'aiIncludeReading': aiIncludeReading,
        'aiAskSpoilerFree': aiAskSpoilerFree,
        'aiUseLocalModel': aiUseLocalModel,
        'aiLocalModelId': aiLocalModelId,
        'aiCustomModelPath': aiCustomModelPath,
        'readerBrightnessFollowSystem': readerBrightnessFollowSystem,
        'readerBrightness': readerBrightness,
        'readerBrightnessGesture': readerBrightnessGesture,
        'readerFontWeightIndex': readerFontWeightIndex,
        'readerOrientation': readerOrientation,
        'clickActions': clickActions,
        'autoReadSpeed': autoReadSpeed,
        'autoReadScrollMode': autoReadScrollMode,
        'autoWebdavBackup': autoWebdavBackup,
        'activeHttpTtsId': activeHttpTtsId,
      }),
      beforeWrite: () async {
        if (!_credentialsReady) {
          throw StateError("Secure credentials could not be loaded");
        }
        await _credentials.write(key);
      },
    );
  }
}
