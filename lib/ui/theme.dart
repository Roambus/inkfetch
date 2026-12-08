import 'package:flutter/material.dart';

/// ─────────────────────────────────────────────────────────────
/// 墨取的设计基调：宣纸 + 墨。
///
/// 只用一种字音：系统无衬线（中文走系统黑体，拉丁走系统 UI 字体），
/// 靠字重与字号建立层次，而不是靠换字体。
///
/// 之前试过「标题用宋体、正文用黑体」，结果同一个界面上两种中文字体
/// 混排，按钮与标题风格割裂，看起来又乱又土。中文字体一旦换，整套
/// 界面的语气就断了，所以这里收回成单一字体：
///   - 标题：同族、更重、字距收紧
///   - 正文：同族、常规字重
///   - 数字：等宽，只为对齐，不为风格
///
/// 颜色只用两族：墨（中性，从纸白到墨黑）与一点朱砂、一点松烟绿。
/// ─────────────────────────────────────────────────────────────

/// 正文与标题统一使用的无衬线族。
///
/// Flutter 在 Windows 上默认走 Roboto，但 Roboto 没有中文字形，
/// 中文会逐个字回退到系统字体，导致同一段文字里粗细与字形不一致。
/// 显式指定雅黑优先，让中英文都落在同一个族上。
const String kSans = 'Microsoft YaHei UI';

const List<String> kSansFallback = [
  'Microsoft YaHei',
  'Noto Sans SC',
  'PingFang SC',
  'Segoe UI',
  'Roboto',
  'sans-serif',
];

/// 等宽字体，只用于需要纵向对齐的数字与路径。
const String kMono = 'Cascadia Mono';

/// 关键：等宽字体不含中日韩字形。一旦有人把中文也套上 kMono，
/// 那些字就会变成方块（「64 分片 · 4 个源」这行曾经整句是豆腐块）。
/// 所以回退链里必须放一个中文字体，让中文自动落到它上面。
const List<String> kMonoFallback = [
  'Microsoft YaHei UI',
  'Microsoft YaHei',
  'Noto Sans SC',
  'PingFang SC',
  'Segoe UI',
  'Consolas',
  'monospace',
];

/// 朱砂：只用于失败与危险，不做装饰。
const Color kCinnabar = Color(0xFFE25C67);

/// 霓虹靛蓝是新品牌主色，旧松烟绿仅保留常量名兼容少量图表调用。
const Color kPine = Color(0xFF635BFF);

/// 任务源配色：在蓝紫主调上加入青、橙和玫红，保证状态可区分。
const List<Color> kSitePalette = [
  Color(0xFF635BFF),
  Color(0xFF00A6A6),
  Color(0xFFFF9F43),
  Color(0xFFE25C9B),
  Color(0xFF4C8DFF),
  Color(0xFF8B7CF6),
];

Color siteColor(int siteIndex) =>
    kSitePalette[siteIndex.clamp(0, kSitePalette.length - 1).toInt()];

/// 数字统一走等宽 + 等宽数字，避免速度跳动时整行抖动。
TextStyle dataStyle({
  double size = 13,
  FontWeight weight = FontWeight.w600,
  Color? color,
  double letterSpacing = -0.2,
}) {
  return TextStyle(
    fontFamily: kMono,
    fontFamilyFallback: kMonoFallback,
    fontSize: size,
    fontWeight: weight,
    letterSpacing: letterSpacing,
    color: color,
    fontFeatures: const [FontFeature.tabularFigures()],
    height: 1.15,
  );
}

/// 大标题用：同族字体、更重的字重、收紧的字距。
/// 不再换字体，只用字重和字距做层次。
TextStyle displayStyle({
  double size = 30,
  FontWeight weight = FontWeight.w700,
  Color? color,
  double letterSpacing = -0.6,
  double height = 1.2,
}) {
  return TextStyle(
    fontSize: size,
    fontWeight: weight,
    letterSpacing: letterSpacing,
    color: color,
    height: height,
  );
}

/// 一套克制的明暗色板，页面统一从这里取色。
class AppPalette {
  final bool dark;
  const AppPalette({required this.dark});

  static AppPalette of(BuildContext context) =>
      AppPalette(dark: Theme.of(context).brightness == Brightness.dark);

  /// 浅色是冷雾灰，深色是近黑的靛蓝；表面采用清晰的分层卡片。
  Color get background =>
      dark ? const Color(0xFF0B0D14) : const Color(0xFFF4F6FC);
  Color get surface => dark ? const Color(0xFF141824) : Colors.white;
  Color get surfaceAlt =>
      dark ? const Color(0xFF1D2231) : const Color(0xFFEEF1F9);
  Color get border => dark ? const Color(0xFF282F42) : const Color(0xFFE2E7F2);
  Color get borderStrong =>
      dark ? const Color(0xFF3A435C) : const Color(0xFFC9D1E3);
  Color get ink => dark ? const Color(0xFFF1F3FB) : const Color(0xFF151A2D);
  Color get muted => dark ? const Color(0xFFA0A9C0) : const Color(0xFF5E6880);
  Color get faint => dark ? const Color(0xFF6F7891) : const Color(0xFF929BB1);

  Color get accent => dark ? const Color(0xFF9A94FF) : const Color(0xFF5549F5);
  Color get positive =>
      dark ? const Color(0xFF54D6B5) : const Color(0xFF087F6B);
  Color get danger => dark ? const Color(0xFFFF8D96) : const Color(0xFFC73E4B);
  Color get warning => dark ? const Color(0xFFFFC56E) : const Color(0xFF9A6100);
  Color get cyan => dark ? const Color(0xFF65D9E8) : const Color(0xFF087E8B);

  Color get primaryFill =>
      dark ? const Color(0xFF746BFF) : const Color(0xFF5B50F6);
  Color get onPrimaryFill => Colors.white;
}

ThemeData buildAppTheme(Brightness brightness) {
  final palette = AppPalette(dark: brightness == Brightness.dark);

  final scheme = ColorScheme(
    brightness: brightness,
    primary: palette.primaryFill,
    onPrimary: palette.onPrimaryFill,
    secondary: palette.accent,
    onSecondary: palette.onPrimaryFill,
    error: palette.danger,
    onError: Colors.white,
    surface: palette.surface,
    onSurface: palette.ink,
    surfaceContainerHighest: palette.surfaceAlt,
    outline: palette.border,
    outlineVariant: palette.border,
  );

  final base = ThemeData(
    useMaterial3: true,
    brightness: brightness,
    colorScheme: scheme,
    scaffoldBackgroundColor: palette.background,
    splashFactory: InkSparkle.splashFactory,
    visualDensity: VisualDensity.standard,
    // Flutter 默认字体是 Roboto，而 Roboto 没有中文字形。
    // 结果是中文全靠系统逐字回退：不同字重会落到不同的中文字体上，
    // 粗细与字形对不齐，看起来就是「字体不对、很丑」。
    // 这里显式指定中文字族，让所有中文都来自同一个字体族。
    fontFamily: kSans,
    fontFamilyFallback: kSansFallback,
  );

  final text = base.textTheme.apply(
    bodyColor: palette.ink,
    displayColor: palette.ink,
  );

  return base.copyWith(
    textTheme: text.copyWith(
      // 页面标题：同族字体，加粗 + 收紧字距，不再换字体。
      displaySmall: displayStyle(size: 30, color: palette.ink),
      headlineMedium: displayStyle(size: 23, color: palette.ink),
      headlineSmall: displayStyle(
        size: 19,
        weight: FontWeight.w600,
        letterSpacing: -0.2,
        color: palette.ink,
      ),
      // 文件名这类「有身份的内容」用无衬线加重。
      titleLarge: text.titleLarge?.copyWith(
        fontSize: 17,
        fontWeight: FontWeight.w600,
        letterSpacing: -0.1,
        height: 1.35,
      ),
      titleMedium: text.titleMedium?.copyWith(
        fontSize: 13.5,
        fontWeight: FontWeight.w600,
        letterSpacing: 0.1,
        height: 1.4,
      ),
      titleSmall: text.titleSmall?.copyWith(
        fontSize: 12.5,
        fontWeight: FontWeight.w600,
      ),
      bodyLarge: text.bodyLarge?.copyWith(fontSize: 14, height: 1.65),
      bodyMedium: text.bodyMedium?.copyWith(fontSize: 13, height: 1.65),
      bodySmall: text.bodySmall?.copyWith(fontSize: 12, height: 1.6),
      labelLarge: text.labelLarge?.copyWith(
        fontSize: 13,
        fontWeight: FontWeight.w600,
        letterSpacing: 0.2,
      ),
      labelSmall: text.labelSmall?.copyWith(
        fontSize: 10,
        fontWeight: FontWeight.w600,
        letterSpacing: 1.1,
      ),
    ),
    canvasColor: palette.background,
    appBarTheme: const AppBarTheme(
      backgroundColor: Colors.transparent,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      scrolledUnderElevation: 0,
    ),
    // 面板：只有一个层级的容器，圆角与描边克制。
    cardTheme: CardThemeData(
      elevation: 0,
      color: palette.surface,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: palette.border),
      ),
      margin: EdgeInsets.zero,
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: Colors.transparent,
      hintStyle: TextStyle(
        fontSize: 13.5,
        color: palette.faint,
        fontWeight: FontWeight.w400,
      ),
      border: InputBorder.none,
      enabledBorder: InputBorder.none,
      focusedBorder: InputBorder.none,
      contentPadding: const EdgeInsets.symmetric(horizontal: 2, vertical: 6),
    ),
    // 主要动作：墨绿实底，不用通栏黑条。
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        backgroundColor: palette.primaryFill,
        foregroundColor: palette.onPrimaryFill,
        minimumSize: const Size(0, 48),
        padding: const EdgeInsets.symmetric(horizontal: 22),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        textStyle: const TextStyle(
          fontSize: 13.5,
          fontWeight: FontWeight.w600,
          letterSpacing: 0.3,
        ),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        minimumSize: const Size(0, 48),
        padding: const EdgeInsets.symmetric(horizontal: 18),
        foregroundColor: palette.ink,
        backgroundColor: palette.surface,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        side: BorderSide(color: palette.borderStrong),
        textStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        foregroundColor: palette.muted,
        minimumSize: const Size(0, 34),
        padding: const EdgeInsets.symmetric(horizontal: 10),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
        textStyle: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500),
      ),
    ),
    iconButtonTheme: IconButtonThemeData(
      style: IconButton.styleFrom(
        foregroundColor: palette.muted,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
      ),
    ),
    dividerTheme: DividerThemeData(
      color: palette.border,
      thickness: 1,
      space: 1,
    ),
    sliderTheme: SliderThemeData(
      trackHeight: 3,
      activeTrackColor: palette.accent,
      inactiveTrackColor: palette.surfaceAlt,
      thumbColor: palette.accent,
      showValueIndicator: ShowValueIndicator.never,
      overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
      thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
    ),
    switchTheme: SwitchThemeData(
      trackColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.selected)) {
          return palette.accent.withValues(alpha: 0.9);
        }
        return palette.surfaceAlt;
      }),
      thumbColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.selected)) {
          return palette.dark ? const Color(0xFF0C0E10) : Colors.white;
        }
        return palette.dark ? const Color(0xFF4A5158) : Colors.white;
      }),
      trackOutlineColor: WidgetStatePropertyAll(palette.border),
    ),
    navigationBarTheme: NavigationBarThemeData(
      backgroundColor: palette.surface,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      height: 64,
      indicatorColor: palette.accent.withValues(alpha: 0.12),
      labelTextStyle: WidgetStateProperty.resolveWith((states) {
        final selected = states.contains(WidgetState.selected);
        return TextStyle(
          fontSize: 11,
          fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
          letterSpacing: 0.4,
          color: selected ? palette.ink : palette.faint,
        );
      }),
      iconTheme: WidgetStateProperty.resolveWith((states) {
        final selected = states.contains(WidgetState.selected);
        return IconThemeData(
          size: 19,
          color: selected ? palette.accent : palette.faint,
        );
      }),
    ),
    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      backgroundColor: palette.dark
          ? const Color(0xFF23272C)
          : const Color(0xFF1A1D1B),
      contentTextStyle: const TextStyle(
        color: Color(0xFFEDEAE3),
        fontSize: 12.5,
      ),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
      insetPadding: const EdgeInsets.all(16),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: palette.surface,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: palette.border),
      ),
      titleTextStyle: displayStyle(
        size: 17,
        weight: FontWeight.w600,
        color: palette.ink,
        letterSpacing: -0.2,
      ),
      contentTextStyle: TextStyle(
        fontSize: 13,
        height: 1.7,
        color: palette.muted,
      ),
    ),
    bottomSheetTheme: BottomSheetThemeData(
      backgroundColor: palette.surface,
      surfaceTintColor: Colors.transparent,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
    ),
    popupMenuTheme: PopupMenuThemeData(
      color: palette.surface,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: BorderSide(color: palette.border),
      ),
      textStyle: TextStyle(fontSize: 12.5, color: palette.ink),
    ),
    tooltipTheme: TooltipThemeData(
      decoration: BoxDecoration(
        color: palette.dark ? const Color(0xFF2A2F34) : const Color(0xFF1A1D1B),
        borderRadius: BorderRadius.circular(5),
      ),
      textStyle: const TextStyle(fontSize: 11.5, color: Color(0xFFEDEAE3)),
      waitDuration: const Duration(milliseconds: 500),
    ),
  );
}

/// 纯色画布。界面不靠渐变与光晕取悦，靠排布与留白。
///
/// 注意这里必须是「撑满可用空间」的容器，而不是 ColoredBox：
/// ColoredBox 会按子组件的尺寸绘制，一旦页面内容比屏幕矮
/// （例如空列表、短设置页），下方就会露出窗口底色——在安卓上
/// 表现为一条纯黑，画面被切成两半。
class AppBackground extends StatelessWidget {
  final Widget child;
  const AppBackground({super.key, required this.child});

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return SizedBox.expand(
      child: ColoredBox(
        color: palette.background,
        child: Material(
          // 透明 Material 提供 ink 与文字样式继承，本身不画背景。
          type: MaterialType.transparency,
          child: child,
        ),
      ),
    );
  }
}
