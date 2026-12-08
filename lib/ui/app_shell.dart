import 'package:flutter/material.dart';

import '../core/update_check.dart';
import '../state/accel_controller.dart';
import '../state/app_controller.dart';
import 'downloads_hub.dart';
import 'github_accel_page.dart';
import 'settings_page.dart';
import 'theme.dart';
import 'update_dialog.dart';
import 'widgets.dart';

class AppShell extends StatefulWidget {
  final AppController controller;
  final AccelController accel;

  const AppShell({super.key, required this.controller, required this.accel});

  @override
  State<AppShell> createState() => _AppShellState();
}

class _AppShellState extends State<AppShell> {
  late int _lastNoticeSeq;

  /// 已经弹过更新的那次结果。用对象本身做标记，避免同一份结果反复弹。
  UpdateCheckResult? _shownUpdate;

  AppController get c => widget.controller;
  AccelController get accel => widget.accel;

  @override
  void initState() {
    super.initState();
    _lastNoticeSeq = c.noticeSeq;
    c.addListener(_onControllerChanged);
  }

  @override
  void dispose() {
    c.removeListener(_onControllerChanged);
    super.dispose();
  }

  void _onControllerChanged() {
    _maybeShowUpdate();
    if (c.noticeSeq == _lastNoticeSeq) return;
    _lastNoticeSeq = c.noticeSeq;
    final message = c.notice;
    if (message == null || message.isEmpty) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final messenger = ScaffoldMessenger.maybeOf(context);
      messenger?.hideCurrentSnackBar();
      messenger?.showSnackBar(SnackBar(content: Text(message)));
    });
  }

  /// 有新版本就弹一次。
  ///
  /// 时序上要避开首次启动的「选保存位置」提示：两个弹窗同时出现会把
  /// 界面压住，用户不知道该先处理哪个。所以更新提示排在文件夹提示之后。
  void _maybeShowUpdate() {
    final update = c.pendingUpdate;
    if (update == null) return;
    if (identical(update, _shownUpdate)) return;
    if (c.needsInitialFolder) return;
    _shownUpdate = update;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      // 等首帧与可能的文件夹提示落定，再弹更新。
      await Future<void>.delayed(const Duration(milliseconds: 600));
      if (!mounted) return;
      if (c.pendingUpdate == null || c.needsInitialFolder) return;
      await showUpdateDialog(context, c, update);
    });
  }

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    return ListenableBuilder(
      listenable: c,
      builder: (context, _) => MediaQuery(
        data: media.copyWith(
          textScaler: media.textScaler.clamp(maxScaleFactor: 1.3),
        ),
        child: c.needsInitialFolder
            ? _FolderOnboarding(controller: c)
            : LayoutBuilder(
                builder: (context, constraints) {
                  final wide = constraints.maxWidth >= 900;
                  return Scaffold(
                    backgroundColor: Colors.transparent,
                    body: AppBackground(
                      child: SafeArea(
                        bottom: false,
                        child: wide
                            ? Row(
                                children: [
                                  _SideBar(controller: c),
                                  Expanded(child: _content()),
                                ],
                              )
                            : _content(),
                      ),
                    ),
                    bottomNavigationBar: wide
                        ? null
                        : _BottomBar(controller: c),
                  );
                },
              ),
      ),
    );
  }

  /// 只构建当前页，避免常驻四页产生大量无效语义节点。
  Widget _content() {
    return switch (c.tabIndex) {
      // 下载 / 进行中 / 历史 都在 DownloadsHub 里用标签切换，
      // 不再占用三个顶级导航位。
      1 => GithubAccelPage(accel: accel),
      2 => SettingsPage(controller: c),
      _ => DownloadsHub(controller: c, accel: accel),
    };
  }
}

/// 桌面侧栏：印章 + 宋体品牌字，导航项左侧一条墨线指示当前位置。
class _SideBar extends StatelessWidget {
  final AppController controller;
  const _SideBar({required this.controller});

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Container(
      width: 232,
      margin: const EdgeInsets.fromLTRB(16, 16, 8, 16),
      decoration: BoxDecoration(
        color: palette.surface,
        borderRadius: BorderRadius.circular(28),
        border: Border.all(color: palette.border),
        boxShadow: [
          BoxShadow(
            color: palette.ink.withValues(alpha: 0.035),
            blurRadius: 24,
            offset: const Offset(0, 10),
          ),
        ],
      ),
      padding: const EdgeInsets.fromLTRB(14, 24, 14, 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: Row(
              children: [
                const BrandMark(size: 34),
                const SizedBox(width: 11),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '墨取',
                        style: displayStyle(
                          size: 18,
                          weight: FontWeight.w700,
                          color: palette.ink,
                          letterSpacing: 2,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        'INKFETCH',
                        style: TextStyle(
                          fontFamily: kMono,
                          fontFamilyFallback: kMonoFallback,
                          fontSize: 8.5,
                          fontWeight: FontWeight.w600,
                          letterSpacing: 2.2,
                          color: palette.faint,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 32),
          for (final item in _buildNavItems(controller))
            _SideNavItem(
              item: item,
              selected: controller.tabIndex == item.index,
              onTap: () => controller.setTab(item.index),
            ),
          const Spacer(),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Divider(color: palette.border),
                const SizedBox(height: 14),
                Text(
                  '本地运行',
                  style: TextStyle(
                    fontSize: 11,
                    color: palette.muted,
                    fontWeight: FontWeight.w500,
                  ),
                ),
                const SizedBox(height: 3),
                Text(
                  '不上传任何数据',
                  style: TextStyle(fontSize: 10.5, color: palette.faint),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _SideNavItem extends StatelessWidget {
  final _NavItem item;
  final bool selected;
  final VoidCallback onTap;

  const _SideNavItem({
    required this.item,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Material(
        color: selected
            ? palette.accent.withValues(alpha: 0.11)
            : Colors.transparent,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(15)),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(13, 13, 13, 13),
            child: Row(
              children: [
                Icon(
                  item.icon,
                  size: 17,
                  color: selected ? palette.accent : palette.faint,
                ),
                const SizedBox(width: 11),
                Expanded(
                  child: Text(
                    item.label,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                      letterSpacing: 0.6,
                      color: selected ? palette.ink : palette.muted,
                    ),
                  ),
                ),
                if (item.badge != null)
                  _NavBadge(count: item.badge!(context), active: selected),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _NavBadge extends StatelessWidget {
  final int count;
  final bool active;
  const _NavBadge({required this.count, required this.active});

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    if (count <= 0) return const SizedBox.shrink();
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
      decoration: BoxDecoration(
        color: active ? palette.accent : palette.surfaceAlt,
        borderRadius: BorderRadius.circular(3),
      ),
      child: Text(
        '$count',
        style: dataStyle(
          size: 9.5,
          weight: FontWeight.w600,
          color: active ? palette.onPrimaryFill : palette.muted,
          letterSpacing: 0,
        ),
      ),
    );
  }
}

/// 手机底部栏：选中项上方一小段墨线，比整块着色克制。
class _BottomBar extends StatelessWidget {
  final AppController controller;
  const _BottomBar({required this.controller});

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return SafeArea(
      top: false,
      minimum: const EdgeInsets.fromLTRB(16, 0, 16, 12),
      child: Container(
        height: 70,
        padding: const EdgeInsets.all(6),
        decoration: BoxDecoration(
          color: palette.surface.withValues(alpha: 0.96),
          borderRadius: BorderRadius.circular(24),
          border: Border.all(color: palette.border),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.08),
              blurRadius: 24,
              offset: const Offset(0, 8),
            ),
          ],
        ),
        child: Row(
          children: [
            for (final item in _buildNavItems(controller))
              Expanded(
                child: _BottomTab(
                  item: item,
                  selected: controller.tabIndex == item.index,
                  badge: item.badge?.call(context) ?? 0,
                  onTap: () => controller.setTab(item.index),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _BottomTab extends StatelessWidget {
  final _NavItem item;
  final bool selected;
  final int badge;
  final VoidCallback onTap;

  const _BottomTab({
    required this.item,
    required this.selected,
    required this.badge,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Material(
      color: selected
          ? palette.accent.withValues(alpha: 0.11)
          : Colors.transparent,
      borderRadius: BorderRadius.circular(18),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(18),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              selected ? item.selectedIcon : item.icon,
              size: 21,
              color: selected ? palette.accent : palette.faint,
            ),
            const SizedBox(height: 4),
            Text(
              item.label,
              style: TextStyle(
                fontSize: 10.5,
                fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                color: selected ? palette.ink : palette.faint,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _FolderOnboarding extends StatelessWidget {
  final AppController controller;
  const _FolderOnboarding({required this.controller});

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return AppBackground(
      child: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 480),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const BrandMark(size: 64),
                  const SizedBox(height: 28),
                  Text(
                    '先选一个下载文件夹',
                    textAlign: TextAlign.center,
                    style: displayStyle(size: 28, color: palette.ink),
                  ),
                  const SizedBox(height: 12),
                  Text(
                    'Android 需要一次文件夹授权，墨取才能把文件保存到公共目录，'
                    '并让你通过其他应用打开文件或所在位置。',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 14,
                      height: 1.7,
                      color: palette.muted,
                    ),
                  ),
                  const SizedBox(height: 28),
                  Container(
                    padding: const EdgeInsets.all(18),
                    decoration: BoxDecoration(
                      color: palette.accent.withValues(alpha: 0.08),
                      borderRadius: BorderRadius.circular(20),
                      border: Border.all(
                        color: palette.accent.withValues(alpha: 0.18),
                      ),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        _FolderHint(
                          icon: Icons.folder_open_rounded,
                          text: '推荐选择 Download 或 Documents 中的文件夹',
                        ),
                        const SizedBox(height: 12),
                        _FolderHint(
                          icon: Icons.lock_outline_rounded,
                          text: '仅访问你授权的目录，不申请全部存储权限',
                        ),
                        const SizedBox(height: 12),
                        _FolderHint(
                          icon: Icons.restart_alt_rounded,
                          text: '授权会持久保存，下次启动无需重复选择',
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 28),
                  FilledButton.icon(
                    onPressed: controller.pickingFolder
                        ? null
                        : () => controller.pickDownloadDirectory(initial: true),
                    icon: controller.pickingFolder
                        ? const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.folder_shared_outlined),
                    label: Text(
                      controller.pickingFolder ? '等待系统选择…' : '选择文件夹并继续',
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextButton(
                    onPressed: controller.pickingFolder
                        ? null
                        : () => controller.pickDownloadDirectory(initial: true),
                    child: const Text('如果取消了授权，点这里重试'),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _FolderHint extends StatelessWidget {
  final IconData icon;
  final String text;
  const _FolderHint({required this.icon, required this.text});

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(icon, size: 19, color: palette.accent),
        const SizedBox(width: 10),
        Expanded(
          child: Text(
            text,
            style: TextStyle(fontSize: 13, height: 1.5, color: palette.ink),
          ),
        ),
      ],
    );
  }
}

class _NavItem {
  final int index;
  final IconData icon;
  final IconData selectedIcon;
  final String label;

  /// 导航项右侧的计数（未完成任务数），没有就不显示。
  final int Function(BuildContext)? badge;

  const _NavItem(
    this.index,
    this.icon,
    this.label, {
    IconData? selectedIcon,
    this.badge,
  }) : selectedIcon = selectedIcon ?? icon;
}

/// 导航项由 shell 在使用处补上 controller 的计数。
List<_NavItem> _buildNavItems(AppController c) => [
  _NavItem(
    0,
    Icons.explore_outlined,
    '发现',
    selectedIcon: Icons.explore_rounded,
    badge: (_) => c.incompleteTasks.length,
  ),
  _NavItem(1, Icons.bolt_outlined, '加速', selectedIcon: Icons.bolt_rounded),
  _NavItem(
    2,
    Icons.settings_outlined,
    '设置',
    selectedIcon: Icons.settings_rounded,
  ),
];
