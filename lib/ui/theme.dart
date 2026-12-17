import 'package:flutter/material.dart';

/// ─────────────────────────────────────────────────────────────
/// 墨取的设计令牌：纸、墨、朱砂。
///
/// 配色只讲一件事——这是「一张纸上的墨」。底是宣纸，字是墨，
/// 需要被看见的那一点用朱砂。所以：
///   · 主按钮是墨色实底，不是彩色。彩色只留给「正在发生的事」。
///   · 朱砂只用在：当前所在位置、进行中的进度、开关打开、关键数字。
///   · 松绿只表示「成了」，藤黄只表示「等一下」，绛红只表示「坏了」。
///
/// 字体仍然只有一族（系统黑体），层次靠字重与字号；
/// 数字走等宽，只为速度跳动时不抖。
/// ─────────────────────────────────────────────────────────────

/// 正文与标题统一使用的无衬线族。
///
/// Flutter 在 Windows 上默认走 Roboto，而 Roboto 没有中文字形，
/// 中文会逐字回退到系统字体，同一段文字里粗细与字形不一致。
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
/// 那些字就会变成方块。所以回退链里必须放一个中文字体。
const List<String> kMonoFallback = [
  'Microsoft YaHei UI',
  'Microsoft YaHei',
  'Noto Sans SC',
  'PingFang SC',
  'Segoe UI',
  'Consolas',
  'monospace',
];

/// 朱砂：品牌色，也是「正在进行」的信号色。
const Color kCinnabar = Color(0xFFC8452C);

/// 内容列的统一最大宽度。四个页面共用同一根中轴，
/// 切换导航时左右边缘不动，卡片的起止位置完全一致。
const double kContentWidth = 960;

/// 旧松烟绿常量名保留，避免历史调用编译失败。
const Color kPine = Color(0xFF2E7D5B);

/// 任务源配色：取自国画颜料，饱和度压低，放在一起不打架。
///
/// 为什么是 10 个而不是 6 个：候选池机制会让「开局没用上的源」在下载
/// 过程中被启用，在跑的源最多能到 12 个。配色不够用时后来的源会和前面
/// 的源撞成同一个颜色，分片色带上就分不清是谁在下了——那正好毁掉了
/// 候选池最该提供的可解释性。
const List<Color> kSitePalette = [
  Color(0xFF2F5D8C), // 靛
  Color(0xFF2E7D5B), // 松
  Color(0xFFB98A1B), // 藤黄
  Color(0xFF8C4A6B), // 绛
  Color(0xFF2E8C93), // 青
  Color(0xFFA65E3A), // 赭
  Color(0xFF6A4C93), // 黛
  Color(0xFFD9B978), // 缃
  Color(0xFF6F6A62), // 墨灰
  Color(0xFF3F8C7D), // 竹青
];

const List<Color> _kSitePaletteDark = [
  Color(0xFF6E9BC9),
  Color(0xFF5CB894),
  Color(0xFFD8A441),
  Color(0xFFC583A6),
  Color(0xFF63BFC4),
  Color(0xFFD08A62),
  Color(0xFF9E86C4),
  Color(0xFFE8CE9C),
  Color(0xFFA7A199),
  Color(0xFF74BCAB),
];

/// 按下标取源配色；超出配色表时循环取用，而不是全部压成最后一个颜色。
///
/// 压成最后一个颜色会让所有多出来的源长得一模一样；循环至少还能区分。
Color siteColor(int siteIndex) => kSitePalette[siteIndex % kSitePalette.length];

/// 动效时长与曲线。全应用只用这一套，避免各页面各写各的。
class Motion {
  /// 按下反馈：缩放与墨点。
  static const Duration tap = Duration(milliseconds: 110);

  /// 状态切换：开关、选中、展开。
  static const Duration quick = Duration(milliseconds: 180);

  /// 内容出现：淡入上移、页面切换。
  static const Duration base = Duration(milliseconds: 260);

  /// 大动作：加速环、进度带生长。
  static const Duration slow = Duration(milliseconds: 520);

  static const Curve out = Curves.easeOutCubic;
  static const Curve emphasized = Curves.easeOutQuint;
  static const Curve inOut = Curves.easeInOutCubic;

  /// 设置中的「减少装饰动画」与系统无障碍设置的统一入口。
  static bool reduceMotionOf(BuildContext context) =>
      ReduceMotionScope.of(context);

  /// 装饰性动画在减少动态效果时立即完成；进度等状态文字不受影响。
  static Duration durationOf(BuildContext context, Duration duration) =>
      reduceMotionOf(context) ? Duration.zero : duration;
}

/// 全局减少动画开关。AppShell 会接入 `controller.settings.reduceMotion`；
/// 测试或其他宿主也可在 MaterialApp 外层包裹本组件。
class ReduceMotionScope extends InheritedWidget {
  final bool enabled;

  const ReduceMotionScope({
    super.key,
    required this.enabled,
    required super.child,
  });

  /// 显式设置与系统「移除动画」取或，应用设置不能覆盖系统无障碍偏好。
  static bool of(BuildContext context) {
    final scope = context
        .dependOnInheritedWidgetOfExactType<ReduceMotionScope>();
    final systemReduced = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    return (scope?.enabled ?? false) || systemReduced;
  }

  @override
  bool updateShouldNotify(ReduceMotionScope oldWidget) =>
      enabled != oldWidget.enabled;
}

/// 主要按钮共用的状态遮罩；禁用时不响应悬停、按压或焦点高亮。
WidgetStateProperty<Color?> appStateOverlay(Color foreground) {
  return WidgetStateProperty.resolveWith((states) {
    if (states.contains(WidgetState.disabled)) return Colors.transparent;
    if (states.contains(WidgetState.pressed)) {
      return foreground.withValues(alpha: 0.14);
    }
    if (states.contains(WidgetState.focused)) {
      return foreground.withValues(alpha: 0.16);
    }
    if (states.contains(WidgetState.hovered)) {
      return foreground.withValues(alpha: 0.08);
    }
    return Colors.transparent;
  });
}

/// 键盘焦点除遮罩外再有一圈清晰描边，鼠标悬停时不出现。
WidgetStateProperty<BorderSide?> appFocusSide(
  Color accent, {
  BorderSide? unfocused,
}) {
  return WidgetStateProperty.resolveWith((states) {
    if (states.contains(WidgetState.focused)) {
      return BorderSide(color: accent, width: 2);
    }
    return unfocused;
  });
}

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

/// 大标题：同族字体、更重的字重、收紧的字距。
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

/// 一套明暗色板，页面统一从这里取色。
class AppPalette {
  final bool dark;
  const AppPalette({required this.dark});

  static AppPalette of(BuildContext context) =>
      AppPalette(dark: Theme.of(context).brightness == Brightness.dark);

  /// 浅色是宣纸，深色是研开的墨。
  Color get background =>
      dark ? const Color(0xFF12110F) : const Color(0xFFF4F1EA);
  Color get surface => dark ? const Color(0xFF1B1917) : const Color(0xFFFCFBF7);
  Color get surfaceAlt =>
      dark ? const Color(0xFF262320) : const Color(0xFFECE7DC);
  Color get border => dark ? const Color(0xFF34302A) : const Color(0xFFDDD6C8);
  Color get borderStrong =>
      dark ? const Color(0xFF4A443B) : const Color(0xFFC4BBA8);
  Color get ink => dark ? const Color(0xFFF3EFE6) : const Color(0xFF1B1A17);
  Color get muted => dark ? const Color(0xFFABA394) : const Color(0xFF5E584D);
  // faint 用于辅助说明/状态文字；浅色/深色下都要保证对表面色对比度接近
  // WCAG AA 4.5:1，避免小字号在纸色底上发虚。
  Color get faint => dark ? const Color(0xFF9A9384) : const Color(0xFF6E6759);

  Color get accent => dark ? const Color(0xFFE9654B) : kCinnabar;
  Color get positive =>
      dark ? const Color(0xFF5CB894) : const Color(0xFF2E7D5B);
  Color get danger => dark ? const Color(0xFFF0796B) : const Color(0xFFB3261E);
  Color get warning => dark ? const Color(0xFFD8A441) : const Color(0xFFA9760F);
  Color get info => dark ? const Color(0xFF6E9BC9) : const Color(0xFF2F5D8C);

  /// 主按钮：墨色实底。深色下反过来用纸色，道理一样——最重的那一块。
  Color get primaryFill =>
      dark ? const Color(0xFFF3EFE6) : const Color(0xFF1B1A17);
  Color get onPrimaryFill =>
      dark ? const Color(0xFF17150F) : const Color(0xFFFAF7F0);

  /// 任务源色带，随明暗换一组。
  List<Color> get sites => dark ? _kSitePaletteDark : kSitePalette;

  Color site(int index) => sites[index % sites.length];

  /// 朱砂的淡底：选中态、进行中卡片的底色。
  Color get accentWash => accent.withValues(alpha: dark ? 0.16 : 0.10);
}

ThemeData buildAppTheme(Brightness brightness) {
  final palette = AppPalette(dark: brightness == Brightness.dark);

  final scheme = ColorScheme(
    brightness: brightness,
    primary: palette.primaryFill,
    onPrimary: palette.onPrimaryFill,
    secondary: palette.accent,
    onSecondary: Colors.white,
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
    fontFamily: kSans,
    fontFamilyFallback: kSansFallback,
  );

  final text = base.textTheme.apply(
    bodyColor: palette.ink,
    displayColor: palette.ink,
  );

  return base.copyWith(
    textTheme: text.copyWith(
      displaySmall: displayStyle(size: 30, color: palette.ink),
      headlineMedium: displayStyle(size: 23, color: palette.ink),
      headlineSmall: displayStyle(
        size: 19,
        weight: FontWeight.w600,
        letterSpacing: -0.2,
        color: palette.ink,
      ),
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
    cardTheme: CardThemeData(
      elevation: 0,
      color: palette.surface,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(18),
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
    materialTapTargetSize: MaterialTapTargetSize.padded,
    // 主动作：墨色实底，不用通栏黑条。
    filledButtonTheme: FilledButtonThemeData(
      style:
          FilledButton.styleFrom(
            backgroundColor: palette.primaryFill,
            foregroundColor: palette.onPrimaryFill,
            minimumSize: const Size(0, 46),
            padding: const EdgeInsets.symmetric(horizontal: 22),
            tapTargetSize: MaterialTapTargetSize.padded,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(14),
            ),
            textStyle: const TextStyle(
              fontSize: 13.5,
              fontWeight: FontWeight.w600,
              letterSpacing: 0.3,
            ),
          ).copyWith(
            overlayColor: appStateOverlay(palette.onPrimaryFill),
            side: appFocusSide(palette.accent),
          ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style:
          OutlinedButton.styleFrom(
            minimumSize: const Size(0, 46),
            padding: const EdgeInsets.symmetric(horizontal: 18),
            foregroundColor: palette.ink,
            backgroundColor: Colors.transparent,
            tapTargetSize: MaterialTapTargetSize.padded,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(14),
            ),
            textStyle: const TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w500,
            ),
          ).copyWith(
            overlayColor: appStateOverlay(palette.ink),
            side: appFocusSide(
              palette.accent,
              unfocused: BorderSide(color: palette.borderStrong),
            ),
          ),
    ),
    textButtonTheme: TextButtonThemeData(
      style:
          TextButton.styleFrom(
            foregroundColor: palette.muted,
            minimumSize: const Size(0, 34),
            padding: const EdgeInsets.symmetric(horizontal: 10),
            tapTargetSize: MaterialTapTargetSize.padded,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(8),
            ),
            textStyle: const TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w500,
            ),
          ).copyWith(
            overlayColor: appStateOverlay(palette.ink),
            side: appFocusSide(palette.accent),
          ),
    ),
    iconButtonTheme: IconButtonThemeData(
      style:
          IconButton.styleFrom(
            foregroundColor: palette.muted,
            minimumSize: const Size(44, 44),
            tapTargetSize: MaterialTapTargetSize.padded,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(10),
            ),
          ).copyWith(
            overlayColor: appStateOverlay(palette.ink),
            side: appFocusSide(palette.accent),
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
        if (states.contains(WidgetState.selected)) return palette.accent;
        return palette.surfaceAlt;
      }),
      thumbColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.selected)) {
          return palette.dark ? const Color(0xFF17150F) : Colors.white;
        }
        return palette.dark ? const Color(0xFF4A443B) : Colors.white;
      }),
      trackOutlineColor: WidgetStatePropertyAll(palette.border),
    ),
    navigationBarTheme: NavigationBarThemeData(
      backgroundColor: palette.surface,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      height: 64,
      indicatorColor: palette.accentWash,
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
      backgroundColor: palette.ink,
      contentTextStyle: TextStyle(color: palette.background, fontSize: 12.5),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      insetPadding: const EdgeInsets.all(16),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: palette.surface,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(20),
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
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
    ),
    popupMenuTheme: PopupMenuThemeData(
      color: palette.surface,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: palette.border),
      ),
      textStyle: TextStyle(fontSize: 12.5, color: palette.ink),
    ),
    tooltipTheme: TooltipThemeData(
      decoration: BoxDecoration(
        color: palette.ink,
        borderRadius: BorderRadius.circular(6),
      ),
      textStyle: TextStyle(fontSize: 11.5, color: palette.background),
      waitDuration: const Duration(milliseconds: 500),
    ),
  );
}

/// 纯色画布。界面不靠渐变与光晕取悦，靠排布与留白。
///
/// 这里必须是「撑满可用空间」的容器，而不是 ColoredBox：
/// ColoredBox 会按子组件的尺寸绘制，一旦页面内容比屏幕矮，
/// 下方就会露出窗口底色——在安卓上表现为一条纯黑。
class AppBackground extends StatelessWidget {
  final Widget child;
  const AppBackground({super.key, required this.child});

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return SizedBox.expand(
      child: ColoredBox(
        color: palette.background,
        child: Material(type: MaterialType.transparency, child: child),
      ),
    );
  }
}
