import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/desktop_window.dart';
import '../core/format.dart';
import '../core/models.dart';
import '../core/platform.dart';
import 'theme.dart';

/// ─────────────────────────────────────────────────────────────
/// 组件库。
///
/// 四条纪律：
///   1. 容器只有一个层级（AppCard），不要卡片里套卡片；
///   2. 层级靠留白、字重与发丝线区分，不靠阴影和更多灰阶；
///   3. 数字一律等宽对齐，让速度跳动时整行不抖；
///   4. 动效只回答「现在发生了什么」，不为好看而动。
/// ─────────────────────────────────────────────────────────────

/// 分层表面：纸色底 + 一道发丝边。
class AppCard extends StatelessWidget {
  final Widget child;
  final EdgeInsetsGeometry padding;
  final Color? color;
  final Color? borderColor;
  final double radius;
  final bool border;

  const AppCard({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(20),
    this.color,
    this.borderColor,
    this.radius = 20,
    this.border = true,
  });

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Container(
      decoration: BoxDecoration(
        color: color ?? palette.surface,
        borderRadius: BorderRadius.circular(radius),
        border: border
            ? Border.all(color: borderColor ?? palette.border)
            : null,
      ),
      child: Material(
        type: MaterialType.transparency,
        borderRadius: BorderRadius.circular(radius),
        clipBehavior: Clip.antiAlias,
        child: Padding(padding: padding, child: child),
      ),
    );
  }
}

/// 页面抬头：一行大标题 + 一行说明，右上角放本页主要的动作。
class PageHead extends StatelessWidget {
  final String title;
  final String? subtitle;
  final Widget? trailing;

  const PageHead({
    super.key,
    required this.title,
    this.subtitle,
    this.trailing,
  });

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(title, style: Theme.of(context).textTheme.displaySmall),
              if (subtitle != null) ...[
                const SizedBox(height: 7),
                Text(
                  subtitle!,
                  style: TextStyle(
                    fontSize: 12.5,
                    color: palette.muted,
                    height: 1.5,
                  ),
                ),
              ],
            ],
          ),
        ),
        if (trailing != null) ...[
          const SizedBox(width: 16),
          Padding(padding: const EdgeInsets.only(bottom: 2), child: trailing),
        ],
      ],
    );
  }
}

/// 小节标题。左侧一小段朱砂，是这套界面的排版权记。
class SectionHeader extends StatelessWidget {
  final String title;
  final String? subtitle;
  final Widget? trailing;

  const SectionHeader({
    super.key,
    required this.title,
    this.subtitle,
    this.trailing,
  });

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          width: 3,
          height: 14,
          margin: const EdgeInsets.only(top: 3, right: 10),
          decoration: BoxDecoration(
            color: palette.accent,
            borderRadius: BorderRadius.circular(2),
          ),
        ),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(title, style: Theme.of(context).textTheme.titleMedium),
              if (subtitle != null) ...[
                const SizedBox(height: 4),
                Text(
                  subtitle!,
                  style: TextStyle(
                    fontSize: 11.5,
                    color: palette.muted,
                    height: 1.5,
                  ),
                ),
              ],
            ],
          ),
        ),
        ?trailing,
      ],
    );
  }
}

/// 品牌标记：用应用图标上那只水墨猫，图标、窗口、侧栏必须是同一件东西。
///
/// 猫是墨画在纸上的，墨色本身很深。直接放在深色主题上会糊成一团，
/// 所以始终垫一层纸色——让它在深色界面上仍然读作「一张纸上的墨」。
class BrandMark extends StatelessWidget {
  final double size;
  const BrandMark({super.key, this.size = 34});

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: const Color(0xFFF4F2EC),
        borderRadius: BorderRadius.circular(size * 0.24),
        boxShadow: const [
          BoxShadow(
            color: Color(0x14000000),
            blurRadius: 1,
            offset: Offset(0, 1),
          ),
        ],
      ),
      padding: EdgeInsets.all(size * 0.07),
      child: Image.asset(
        'assets/icon/inkfetch_mark_320.png',
        fit: BoxFit.contain,
        filterQuality: FilterQuality.high,
        excludeFromSemantics: true,
      ),
    );
  }
}

/// 用系统默认程序打开链接；打不开就退回复制链接对话框。
Future<void> openExternalLink(BuildContext context, String url) async {
  final opened = await NativeBridge.openUrl(url);
  if (opened || !context.mounted) return;
  await showCopyLinkDialog(context, url);
}

Future<void> showCopyLinkDialog(BuildContext context, String url) async {
  await showDialog<void>(
    context: context,
    builder: (context) => AlertDialog(
      title: const Text('无法自动打开浏览器'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('可以复制下面的地址，再粘贴到浏览器中打开。'),
          const SizedBox(height: 14),
          SelectableText(
            url,
            style: dataStyle(size: 12, color: AppPalette.of(context).accent),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('关闭'),
        ),
        FilledButton.icon(
          onPressed: () async {
            await Clipboard.setData(ClipboardData(text: url));
            if (!context.mounted) return;
            Navigator.pop(context);
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: const Text('链接已复制到剪贴板'),
                duration: const Duration(seconds: 2),
              ),
            );
          },
          icon: const Icon(Icons.copy_rounded, size: 17),
          label: const Text('复制链接'),
        ),
      ],
    ),
  );
}

/// Windows 无边框窗口的自绘标题栏。
///
/// 左侧整条留白都是拖动区：按住拖动移动窗口，双击切换最大化；
/// 右侧三个按钮对应系统标题栏的最小化 / 最大化 / 关闭。
class DesktopTitleBar extends StatelessWidget {
  const DesktopTitleBar({super.key});

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return SizedBox(
      height: 36,
      child: Row(
        children: [
          Expanded(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onPanStart: (_) => DesktopWindow.startDrag(),
              onDoubleTap: DesktopWindow.toggleMaximize,
              child: const SizedBox.expand(),
            ),
          ),
          _WindowButton(
            glyph: _WindowGlyph.minimize,
            tooltip: '最小化',
            onTap: DesktopWindow.minimize,
          ),
          ValueListenableBuilder<bool>(
            valueListenable: DesktopWindow.maximized,
            builder: (context, maximized, _) => _WindowButton(
              glyph: maximized ? _WindowGlyph.restore : _WindowGlyph.maximize,
              tooltip: maximized ? '还原' : '最大化',
              onTap: DesktopWindow.toggleMaximize,
            ),
          ),
          _WindowButton(
            glyph: _WindowGlyph.close,
            tooltip: '关闭',
            onTap: DesktopWindow.close,
            hoverColor: palette.danger.withValues(alpha: 0.14),
            hoverGlyphColor: palette.danger,
          ),
        ],
      ),
    );
  }
}

/// 窗口按钮的图形。
///
/// 不用 Material 图标：release 构建会按字面量裁剪图标字体，
/// 只在桌面标题栏出现的三个图标很容易被裁掉，界面上只剩空白。
enum _WindowGlyph { minimize, maximize, restore, close }

class _WindowButton extends StatefulWidget {
  final _WindowGlyph glyph;
  final String tooltip;
  final VoidCallback onTap;
  final Color? hoverColor;
  final Color? hoverGlyphColor;

  const _WindowButton({
    required this.glyph,
    required this.tooltip,
    required this.onTap,
    this.hoverColor,
    this.hoverGlyphColor,
  });

  @override
  State<_WindowButton> createState() => _WindowButtonState();
}

class _WindowButtonState extends State<_WindowButton> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Tooltip(
      message: widget.tooltip,
      waitDuration: const Duration(milliseconds: 500),
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          onTap: widget.onTap,
          hoverColor: widget.hoverColor ?? palette.surfaceAlt,
          onHover: (hovered) => setState(() => _hovered = hovered),
          child: SizedBox(
            width: 46,
            height: 36,
            child: Center(
              child: CustomPaint(
                size: const Size.square(14),
                painter: _WindowGlyphPainter(
                  widget.glyph,
                  _hovered
                      ? (widget.hoverGlyphColor ?? palette.ink)
                      : palette.muted,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _WindowGlyphPainter extends CustomPainter {
  final _WindowGlyph glyph;
  final Color color;

  const _WindowGlyphPainter(this.glyph, this.color);

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = 1.3
      ..style = PaintingStyle.stroke;
    final w = size.width;
    final h = size.height;
    switch (glyph) {
      case _WindowGlyph.minimize:
        canvas.drawLine(
          Offset(w * 0.28, h * 0.5),
          Offset(w * 0.72, h * 0.5),
          paint,
        );
      case _WindowGlyph.maximize:
        canvas.drawRect(
          Rect.fromLTWH(w * 0.29, h * 0.29, w * 0.42, h * 0.42),
          paint,
        );
      case _WindowGlyph.restore:
        canvas.drawRect(
          Rect.fromLTWH(w * 0.26, h * 0.36, w * 0.38, h * 0.38),
          paint,
        );
        canvas.drawRect(
          Rect.fromLTWH(w * 0.36, h * 0.26, w * 0.38, h * 0.38),
          paint,
        );
      case _WindowGlyph.close:
        canvas.drawLine(
          Offset(w * 0.31, h * 0.31),
          Offset(w * 0.69, h * 0.69),
          paint,
        );
        canvas.drawLine(
          Offset(w * 0.69, h * 0.31),
          Offset(w * 0.31, h * 0.69),
          paint,
        );
    }
  }

  @override
  bool shouldRepaint(covariant _WindowGlyphPainter oldDelegate) =>
      oldDelegate.glyph != glyph || oldDelegate.color != color;
}

/// 出现动效：淡入 + 上移。用于搜索结果、卡片进场。
///
/// 只在挂载时播一次，之后同一位置重建不会重播——否则滚动一下
/// 整屏都在闪。
class Appear extends StatefulWidget {
  final Widget child;
  final int index;
  final double dy;

  const Appear({super.key, required this.child, this.index = 0, this.dy = 14});

  @override
  State<Appear> createState() => _AppearState();
}

class _AppearState extends State<Appear> with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: Motion.base,
  );
  late final Animation<double> _fade = CurvedAnimation(
    parent: _controller,
    curve: Motion.out,
  );
  late final Animation<Offset> _slide = Tween<Offset>(
    begin: Offset(0, widget.dy / 100),
    end: Offset.zero,
  ).animate(CurvedAnimation(parent: _controller, curve: Motion.emphasized));
  bool _started = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (Motion.reduceMotionOf(context)) {
      _controller.value = 1;
      return;
    }
    if (_started) return;
    _started = true;
    final delay = Duration(milliseconds: 40 * widget.index.clamp(0, 8));
    if (delay == Duration.zero) {
      _controller.forward();
    } else {
      Future<void>.delayed(delay, () {
        if (mounted) _controller.forward();
      });
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return FadeTransition(
      opacity: _fade,
      child: SlideTransition(position: _slide, child: widget.child),
    );
  }
}

/// 按下反馈：整体略微下沉再弹回。用于卡片与自定义按钮。
///
/// 至少保留 48dp 的有效高度；视觉内容仍可保持原来的紧凑尺寸。
/// 焦点、悬停和按压使用与按钮一致的色板状态遮罩。
class Pressable extends StatefulWidget {
  final Widget child;
  final VoidCallback? onTap;
  final BorderRadius? borderRadius;
  final String? semanticLabel;

  const Pressable({
    super.key,
    required this.child,
    this.onTap,
    this.borderRadius,
    this.semanticLabel,
  });

  @override
  State<Pressable> createState() => _PressableState();
}

class _PressableState extends State<Pressable> {
  bool _down = false;
  bool _hovered = false;
  bool _focused = false;

  @override
  void didUpdateWidget(covariant Pressable oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.onTap == null) {
      _down = false;
      _hovered = false;
      _focused = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final enabled = widget.onTap != null;
    final radius = widget.borderRadius ?? BorderRadius.circular(12);
    Color overlayColor = Colors.transparent;
    if (_down && enabled) {
      overlayColor = palette.ink.withValues(alpha: 0.075);
    } else if (_focused && enabled) {
      overlayColor = palette.accent.withValues(alpha: 0.08);
    } else if (_hovered && enabled) {
      overlayColor = palette.ink.withValues(alpha: 0.03);
    }
    return Semantics(
      button: true,
      enabled: enabled,
      focusable: enabled,
      focused: enabled && _focused,
      label: widget.semanticLabel,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
        child: AnimatedOpacity(
          opacity: enabled ? 1 : 0.45,
          duration: Motion.durationOf(context, Motion.quick),
          child: AnimatedScale(
            scale: _down && enabled ? 0.975 : 1,
            duration: Motion.durationOf(context, Motion.tap),
            curve: Motion.out,
            child: Material(
              type: MaterialType.transparency,
              borderRadius: radius,
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                onTap: widget.onTap,
                borderRadius: radius,
                hoverColor: Colors.transparent,
                focusColor: Colors.transparent,
                highlightColor: Colors.transparent,
                onHover: enabled
                    ? (value) {
                        if (_hovered != value) setState(() => _hovered = value);
                      }
                    : null,
                onFocusChange: enabled
                    ? (value) {
                        if (_focused != value) setState(() => _focused = value);
                      }
                    : null,
                onTapDown: enabled
                    ? (_) {
                        if (Platform.isAndroid || Platform.isIOS) {
                          HapticFeedback.selectionClick();
                        }
                        setState(() => _down = true);
                      }
                    : null,
                onTapUp: enabled ? (_) => setState(() => _down = false) : null,
                onTapCancel: enabled
                    ? () => setState(() => _down = false)
                    : null,
                child: Stack(
                  fit: StackFit.passthrough,
                  children: [
                    widget.child,
                    // 前景状态层：不透明卡片/芯片也能看见 hover、按下和焦点环。
                    Positioned.fill(
                      child: IgnorePointer(
                        child: AnimatedContainer(
                          key: const ValueKey('pressable-state-layer'),
                          duration: Motion.durationOf(context, Motion.quick),
                          decoration: BoxDecoration(
                            color: overlayColor,
                            borderRadius: radius,
                            border: _focused && enabled
                                ? Border.all(color: palette.accent, width: 2)
                                : _hovered && enabled
                                ? Border.all(
                                    color: palette.border.withValues(
                                      alpha: 0.9,
                                    ),
                                  )
                                : null,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 骨架占位：一条会扫过光的灰条。
///
/// 动画只播两遍就停——加载中的骨架不该永远闪，也避免卡住测试的
/// pumpAndSettle。
class SkeletonBox extends StatefulWidget {
  final double height;
  final double? width;
  final double radius;

  const SkeletonBox({super.key, this.height = 14, this.width, this.radius = 8});

  @override
  State<SkeletonBox> createState() => _SkeletonBoxState();
}

class _SkeletonBoxState extends State<SkeletonBox>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 900),
  );

  bool _started = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (Motion.reduceMotionOf(context)) {
      _controller.stop();
      _controller.value = 0;
      return;
    }
    if (!_started) {
      _started = true;
      _controller.repeat(count: 2);
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, _) {
        final t = _controller.value;
        return Container(
          height: widget.height,
          width: widget.width,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(widget.radius),
            gradient: LinearGradient(
              colors: [
                palette.surfaceAlt,
                Color.lerp(palette.surfaceAlt, palette.surface, 0.75)!,
                palette.surfaceAlt,
              ],
              stops: [
                (t - 0.35).clamp(0.0, 1.0),
                t.clamp(0.0, 1.0),
                (t + 0.35).clamp(0.0, 1.0),
              ],
            ),
          ),
        );
      },
    );
  }
}

/// 分段标签：当前项下方一道朱砂线，切换时线会滑过去。
class SegmentedTabs extends StatelessWidget {
  final List<SegmentedTab> tabs;
  final int current;
  final ValueChanged<int> onChanged;

  const SegmentedTabs({
    super.key,
    required this.tabs,
    required this.current,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Row(
      children: [
        for (var i = 0; i < tabs.length; i++)
          Padding(
            padding: const EdgeInsets.only(right: 18),
            child: _SegmentTab(
              tab: tabs[i],
              selected: current == i,
              palette: palette,
              onTap: () => onChanged(i),
            ),
          ),
      ],
    );
  }
}

class SegmentedTab {
  final String label;
  final int badge;
  const SegmentedTab(this.label, {this.badge = 0});
}

class _SegmentTab extends StatelessWidget {
  final SegmentedTab tab;
  final bool selected;
  final AppPalette palette;
  final VoidCallback onTap;

  const _SegmentTab({
    required this.tab,
    required this.selected,
    required this.palette,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      selected: selected,
      label: tab.badge > 0 ? '${tab.label}，${tab.badge} 项' : tab.label,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 48),
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(8),
          hoverColor: palette.ink.withValues(alpha: 0.05),
          focusColor: palette.accent.withValues(alpha: 0.14),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 6),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    AnimatedDefaultTextStyle(
                      duration: Motion.durationOf(context, Motion.quick),
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: selected
                            ? FontWeight.w700
                            : FontWeight.w500,
                        color: selected ? palette.ink : palette.muted,
                      ),
                      child: Text(tab.label),
                    ),
                    if (tab.badge > 0) ...[
                      const SizedBox(width: 6),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 5,
                          vertical: 1,
                        ),
                        decoration: BoxDecoration(
                          color: palette.accent,
                          borderRadius: BorderRadius.circular(7),
                        ),
                        child: Text(
                          '${tab.badge}',
                          style: TextStyle(
                            fontSize: 10,
                            fontWeight: FontWeight.w600,
                            color: palette.surface,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
                const SizedBox(height: 7),
                AnimatedContainer(
                  duration: Motion.durationOf(context, Motion.base),
                  curve: Motion.emphasized,
                  height: 2.5,
                  width: selected ? 22 : 0,
                  decoration: BoxDecoration(
                    color: palette.accent,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 可折叠区块：点缀功能默认收起，需要的人点开看细节。
class Collapsible extends StatefulWidget {
  final String title;
  final String? subtitle;
  final Widget child;
  final bool initiallyOpen;
  final Widget? trailing;

  const Collapsible({
    super.key,
    required this.title,
    required this.child,
    this.subtitle,
    this.initiallyOpen = false,
    this.trailing,
  });

  @override
  State<Collapsible> createState() => _CollapsibleState();
}

class _CollapsibleState extends State<Collapsible> {
  late bool _open = widget.initiallyOpen;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InkWell(
          borderRadius: BorderRadius.circular(10),
          onTap: () => setState(() => _open = !_open),
          hoverColor: palette.ink.withValues(alpha: 0.05),
          focusColor: palette.accent.withValues(alpha: 0.14),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 48),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          widget.title,
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: palette.ink,
                          ),
                        ),
                        if (widget.subtitle != null) ...[
                          const SizedBox(height: 3),
                          Text(
                            widget.subtitle!,
                            style: TextStyle(
                              fontSize: 11.5,
                              color: palette.muted,
                              height: 1.5,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                  if (widget.trailing != null) widget.trailing!,
                  const SizedBox(width: 6),
                  AnimatedRotation(
                    turns: _open ? 0.5 : 0,
                    duration: Motion.durationOf(context, Motion.quick),
                    child: Icon(
                      Icons.keyboard_arrow_down_rounded,
                      size: 18,
                      color: palette.muted,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        AnimatedCrossFade(
          duration: Motion.durationOf(context, Motion.base),
          sizeCurve: Motion.out,
          firstCurve: Motion.out,
          secondCurve: Motion.out,
          crossFadeState: _open
              ? CrossFadeState.showSecond
              : CrossFadeState.showFirst,
          firstChild: const SizedBox(width: double.infinity),
          secondChild: Padding(
            padding: const EdgeInsets.only(top: 6, bottom: 4),
            child: widget.child,
          ),
        ),
      ],
    );
  }
}

/// 状态点 + 文字。用一小块实心色块表示状态，比整块着色更克制。
class StatusDot extends StatelessWidget {
  final Color color;
  final String label;
  final bool pulse;

  const StatusDot({
    super.key,
    required this.color,
    required this.label,
    this.pulse = false,
  });

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: label,
      child: ExcludeSemantics(
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            _Dot(color: color, pulse: pulse),
            const SizedBox(width: 7),
            Text(
              label,
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
                color: color,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _Dot extends StatefulWidget {
  final Color color;
  final bool pulse;
  const _Dot({required this.color, required this.pulse});

  @override
  State<_Dot> createState() => _DotState();
}

class _DotState extends State<_Dot> with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1200),
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!widget.pulse || Motion.reduceMotionOf(context)) {
      _controller.stop();
      _controller.value = 0;
    } else if (!_controller.isAnimating) {
      _controller.repeat(count: 3);
    }
  }

  @override
  void didUpdateWidget(covariant _Dot oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.pulse && !oldWidget.pulse && !Motion.reduceMotionOf(context)) {
      _controller.repeat(count: 3);
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 10,
      height: 10,
      child: AnimatedBuilder(
        animation: _controller,
        builder: (context, _) {
          final t = widget.pulse ? _controller.value : 0.0;
          return Stack(
            alignment: Alignment.center,
            children: [
              if (widget.pulse)
                Container(
                  width: 6 + 4 * t,
                  height: 6 + 4 * t,
                  decoration: BoxDecoration(
                    color: widget.color.withValues(alpha: 0.28 * (1 - t)),
                    shape: BoxShape.circle,
                  ),
                ),
              Container(
                width: 6,
                height: 6,
                decoration: BoxDecoration(
                  color: widget.color,
                  shape: BoxShape.circle,
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

class StatusChip extends StatelessWidget {
  final DownloadPhase phase;
  const StatusChip({super.key, required this.phase});

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final color = switch (phase) {
      DownloadPhase.preparing => palette.accent,
      DownloadPhase.downloading => palette.accent,
      DownloadPhase.paused => palette.warning,
      DownloadPhase.verifying => palette.accent,
      DownloadPhase.completed => palette.positive,
      DownloadPhase.failed => palette.danger,
      DownloadPhase.cancelled => palette.warning,
    };
    final live =
        phase == DownloadPhase.preparing ||
        phase == DownloadPhase.downloading ||
        phase == DownloadPhase.verifying;
    return StatusDot(color: color, label: phaseLabel(phase), pulse: live);
  }
}

/// 中性标签：只有背景，没有描边，避免满屏小盒子。
class QuietTag extends StatelessWidget {
  final String text;
  final Color? color;
  const QuietTag({super.key, required this.text, this.color});

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final tint = color ?? palette.muted;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: tint.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(5),
      ),
      child: Text(
        text,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: 10.5,
          color: tint,
          fontWeight: FontWeight.w600,
          letterSpacing: 0.2,
        ),
      ),
    );
  }
}

/// 提示条。用于必须让用户看见、但不能打断流程的说明。
class CautionNote extends StatelessWidget {
  final String text;
  final String? title;
  final bool severe;

  const CautionNote({
    super.key,
    required this.text,
    this.title,
    this.severe = false,
  });

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final color = severe ? palette.danger : palette.warning;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(12, 11, 13, 11),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.07),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: color.withValues(alpha: 0.22)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Icon(Icons.info_outline_rounded, size: 15, color: color),
          ),
          const SizedBox(width: 9),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (title != null) ...[
                  Text(
                    title!,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: color,
                      height: 1.5,
                    ),
                  ),
                  const SizedBox(height: 2),
                ],
                Text(
                  text,
                  style: TextStyle(
                    fontSize: 11.5,
                    height: 1.65,
                    color: palette.muted,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 仪表读数：小号标签在上，等宽大数字在下。
class Reading extends StatelessWidget {
  final String label;
  final String value;
  final Color? accent;
  final double valueSize;

  const Reading({
    super.key,
    required this.label,
    required this.value,
    this.accent,
    this.valueSize = 18,
  });

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          label,
          style: TextStyle(
            fontSize: 10.5,
            color: palette.faint,
            fontWeight: FontWeight.w500,
            letterSpacing: 0.3,
          ),
        ),
        const SizedBox(height: 6),
        Text(
          value,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: dataStyle(
            size: valueSize,
            weight: FontWeight.w600,
            color: accent ?? palette.ink,
          ),
        ),
      ],
    );
  }
}

/// 一排读数，用竖线分隔；窄屏自动折成两列。
class ReadingStrip extends StatelessWidget {
  final List<Widget> items;

  const ReadingStrip({super.key, required this.items});

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final columns = constraints.maxWidth < 560 ? 2 : items.length;
        final rows = <Widget>[];
        for (var i = 0; i < items.length; i += columns) {
          if (i > 0) rows.add(const SizedBox(height: 18));
          final slice = items.sublist(i, (i + columns).clamp(0, items.length));
          rows.add(
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (var j = 0; j < slice.length; j++) ...[
                  if (j > 0)
                    Container(
                      width: 1,
                      height: 32,
                      margin: const EdgeInsets.symmetric(horizontal: 18),
                      color: palette.border,
                    ),
                  Expanded(child: slice[j]),
                ],
              ],
            ),
          );
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: rows,
        );
      },
    );
  }
}

/// 空状态：一句话说清下一步，不摆装饰。
class EmptyState extends StatelessWidget {
  final IconData icon;
  final String title;
  final String description;
  final Widget? action;

  const EmptyState({
    super.key,
    required this.icon,
    required this.title,
    required this.description,
    this.action,
  });

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 56),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 46,
              height: 46,
              decoration: BoxDecoration(
                color: palette.surfaceAlt,
                borderRadius: BorderRadius.circular(14),
              ),
              child: Icon(icon, size: 21, color: palette.muted),
            ),
            const SizedBox(height: 18),
            Text(
              title,
              style: Theme.of(context).textTheme.headlineSmall,
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 9),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 340),
              child: Text(
                description,
                style: TextStyle(
                  fontSize: 12.5,
                  color: palette.muted,
                  height: 1.7,
                ),
                textAlign: TextAlign.center,
              ),
            ),
            if (action != null) ...[const SizedBox(height: 22), action!],
          ],
        ),
      ),
    );
  }
}

/// 探测行右侧「单流 / 速度」的文字样式。
///
/// 「单流」是中文，等宽字体不含中文字形，套上去会变成方块；
/// 速度是纯数字，用等宽才能对齐。
TextStyle _probeValueStyle(ProbeStatus status, AppPalette palette) {
  if (status == ProbeStatus.noRange) {
    return TextStyle(fontSize: 11.5, color: palette.warning);
  }
  return dataStyle(size: 11.5, color: palette.ink, letterSpacing: 0);
}

/// 镜像探测结果行：名称、类型、延迟、速度。
class SourceProbeRow extends StatelessWidget {
  final SourceProbe probe;
  final int? index;

  const SourceProbeRow({super.key, required this.probe, this.index});

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final failed = probe.status == ProbeStatus.failed;
    final dotColor = switch (probe.status) {
      ProbeStatus.healthy => palette.positive,
      ProbeStatus.noRange => palette.warning,
      ProbeStatus.failed => palette.faint,
    };
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 9),
      child: Row(
        children: [
          Container(
            width: 5,
            height: 5,
            decoration: BoxDecoration(color: dotColor, shape: BoxShape.circle),
          ),
          const SizedBox(width: 11),
          Expanded(
            child: Row(
              children: [
                Flexible(
                  child: Text(
                    probe.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w500,
                      color: failed ? palette.faint : palette.ink,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                QuietTag(text: laneLabel(probe.lane)),
              ],
            ),
          ),
          if (failed)
            Text(
              probe.error ?? '不可用',
              style: TextStyle(fontSize: 11, color: palette.faint),
            )
          else ...[
            SizedBox(
              width: 52,
              child: Text(
                '${probe.latencyMs}ms',
                textAlign: TextAlign.right,
                style: dataStyle(
                  size: 11,
                  weight: FontWeight.w400,
                  color: palette.muted,
                  letterSpacing: 0,
                ),
              ),
            ),
            const SizedBox(width: 14),
            SizedBox(
              width: 78,
              child: Text(
                probe.status == ProbeStatus.noRange
                    ? '单流'
                    : humanSpeed(probe.speedBps),
                textAlign: TextAlign.right,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: _probeValueStyle(probe.status, palette),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// 下载来源行：色条标识来源，右侧速度。
class SiteLaneRow extends StatelessWidget {
  final SiteProgress site;
  final int index;

  const SiteLaneRow({super.key, required this.site, required this.index});

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final color = site.disabled ? palette.faint : palette.site(index);
    // 「这个源现在的处境」单独占一行。
    //
    // 为什么不挤在同一行：窄屏上「名称 + 线程 + 状态 + 速度」加起来会
    // 超出可用宽度，Flutter 会直接报溢出。状态标记是次要信息，让它换行
    // 比让布局崩掉划算。没有状态标记时版面与原来完全一致。
    final statusTags = <Widget>[
      // 三种「这个源现在的处境」，各给一个轻量标记。
      // 有了它们，用户扫一眼就知道谁在干活、谁在凑数、谁是被临时拉上来
      // 救场的——不用去猜线程数为什么忽高忽低。
      if (site.promoted) QuietTag(text: '候选顶替', color: palette.accent),
      if (site.throttled && !site.disabled)
        QuietTag(text: '已降权', color: palette.warning),
      if (site.errors > 0)
        QuietTag(text: '${site.errors} 次失败', color: palette.danger),
      if (site.disabled)
        Text('已停用', style: TextStyle(fontSize: 10.5, color: palette.danger)),
    ];
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 9),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 3,
            height: 15,
            decoration: BoxDecoration(
              color: color,
              borderRadius: BorderRadius.circular(2),
            ),
          ),
          const SizedBox(width: 11),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        site.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w500,
                          color: site.disabled ? palette.faint : palette.ink,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    QuietTag(text: '${site.connections} 线程'),
                  ],
                ),
                if (statusTags.isNotEmpty) ...[
                  const SizedBox(height: 5),
                  Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: statusTags,
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(width: 10),
          SizedBox(
            width: 82,
            child: Text(
              humanSpeed(site.speedBps),
              textAlign: TextAlign.right,
              style: dataStyle(
                size: 11.5,
                color: site.disabled ? palette.faint : palette.ink,
                letterSpacing: 0,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 分片条纹——这个应用的视觉签名。
///
/// 多个镜像把一个大文件切成上千片同时拉，这件事本身就是产品。
/// 所以不画成小方块网格，而画成一条连续的色带：未下载是纸色，
/// 已完成的按来源上色，失败是绛红。
class ShardBand extends StatelessWidget {
  final List<int> chunkMap;
  final double height;

  const ShardBand({super.key, required this.chunkMap, this.height = 34});

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    if (chunkMap.isEmpty) {
      return Text(
        '单流下载，无分片视图',
        style: TextStyle(fontSize: 12, color: palette.muted),
      );
    }
    return Semantics(
      label: '分片下载状态',
      value:
          '${chunkMap.where((value) => value > 0).length} 个分片已完成，'
          '${chunkMap.where((value) => value < 0).length} 个失败，'
          '共 ${chunkMap.length} 个分片',
      child: ExcludeSemantics(
        child: ClipRRect(
          borderRadius: BorderRadius.circular(height / 3),
          child: SizedBox(
            height: height,
            child: LayoutBuilder(
              builder: (context, constraints) {
                final cells = constraints.maxWidth.floor().clamp(1, 4000);
                final step = (chunkMap.length / cells).ceil().clamp(
                  1,
                  chunkMap.length,
                );
                final bars = <Widget>[];
                for (var i = 0; i < chunkMap.length; i += step) {
                  final end = (i + step).clamp(0, chunkMap.length);
                  var chosen = 0;
                  for (var j = i; j < end; j++) {
                    final value = chunkMap[j];
                    if (value > 0) {
                      chosen = value;
                      break;
                    }
                    if (value < 0) chosen = value;
                  }
                  bars.add(
                    Expanded(
                      flex: end - i,
                      child: ColoredBox(
                        color: chosen > 0
                            ? palette.site(chosen - 1)
                            : chosen < 0
                            ? palette.danger
                            : palette.surfaceAlt,
                      ),
                    ),
                  );
                }
                return Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: bars,
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}

/// 细线条进度条。
///
/// [animate] 为真时数值变化走补间而不是跳变——传输坞这类持续
/// 刷新的地方用它，进度是「长」出来的，不是一格一格蹦的。
class Meter extends StatelessWidget {
  final double? value;
  final Color? color;
  final double height;
  final bool animate;

  const Meter({
    super.key,
    this.value,
    this.color,
    this.height = 4,
    this.animate = false,
  });

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    Widget bar(double? value) => ClipRRect(
      borderRadius: BorderRadius.circular(height / 2),
      child: LinearProgressIndicator(
        value: value,
        minHeight: height,
        backgroundColor: palette.surfaceAlt,
        color: color ?? palette.accent,
        semanticsLabel: '下载进度',
        semanticsValue: value == null
            ? '正在准备'
            : '${(value.clamp(0.0, 1.0) * 100).round()}%',
      ),
    );
    if (!animate) return bar(value);
    return TweenAnimationBuilder<double>(
      tween: Tween(end: value ?? 0),
      duration: Motion.durationOf(context, Motion.base),
      curve: Motion.out,
      builder: (context, animated, _) =>
          bar(value == null ? null : animated.clamp(0.0, 1.0)),
    );
  }
}

/// 传输中的速度文案。
///
/// 只把「确实有字节在动」的数字显示出来：换源重试、镜像迟迟不吐数据时
/// `speedBps` 会归零，直接渲染成 `0 B/s` 会让界面看起来卡死——用户分不清
/// 是速度真的掉到 0，还是程序已经不干活了。这种窗口期改说「等待响应」，
/// 和分片色块里的「重试中」一起表达同一件事。
String transferSpeedText(DownloadSnapshot snapshot) {
  if (snapshot.phase == DownloadPhase.verifying) {
    final speed = snapshot.verifySpeedBps ?? 0;
    return speed > 0 ? humanSpeed(speed) : '校验中';
  }
  if (snapshot.phase == DownloadPhase.downloading) {
    if (snapshot.speedBps > 0) return humanSpeed(snapshot.speedBps);
    if (snapshot.total > 0 && snapshot.downloaded >= snapshot.total) {
      return '收尾中';
    }
    return '等待响应';
  }
  return humanSpeed(snapshot.speedBps);
}

/// 图例。
class LegendDot extends StatelessWidget {
  final Color color;
  final String label;
  const LegendDot({super.key, required this.color, required this.label});

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 8,
          height: 8,
          decoration: BoxDecoration(
            color: color,
            borderRadius: BorderRadius.circular(2),
          ),
        ),
        const SizedBox(width: 6),
        Text(label, style: TextStyle(fontSize: 10.5, color: palette.muted)),
      ],
    );
  }
}
