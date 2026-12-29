import 'package:flutter/material.dart';

import '../core/desktop_window.dart';
import '../core/models.dart';
import '../core/update_check.dart';
import '../state/accel_controller.dart';
import '../state/app_controller.dart';
import 'download_page.dart';
import 'github_accel_page.dart';
import 'home_page.dart';
import 'settings_page.dart';
import 'shortcuts.dart';
import 'theme.dart';
import 'transfer_dock.dart';
import 'update_dialog.dart';
import 'widgets.dart';

/// 顶级导航只有四件事，按用户真正会做的顺序排：
/// 搜索 → 传输 → 加速 → 设置。
///
/// 「传输」不是新页面，而是把「进行中 / 队列 / 未完成 / 记录」收在一处：
/// 开始下载之后用户只关心进度，不想在导航里找它。
class AppShell extends StatefulWidget {
  final AppController controller;
  final AccelController accel;

  const AppShell({super.key, required this.controller, required this.accel});

  @override
  State<AppShell> createState() => _AppShellState();
}

class _AppShellState extends State<AppShell> with TickerProviderStateMixin {
  late int _lastNoticeSeq;

  /// 搜索框焦点归外壳持有：Ctrl+K 这类全局快捷键要够得着它。
  final FocusNode _searchFocus = FocusNode();

  /// 已经弹过更新的那次结果。用对象本身做标记，避免同一份结果反复弹。
  UpdateCheckResult? _shownUpdate;

  String? _toast;
  int _toastId = 0;
  late final AnimationController _toastTimer =
      AnimationController(
        vsync: this,
        duration: const Duration(milliseconds: 2800),
      )..addStatusListener((status) {
        if (status == AnimationStatus.completed && mounted) {
          setState(() => _toast = null);
        }
      });

  AppController get c => widget.controller;
  AccelController get accel => widget.accel;

  late final _ShellSignals _shell;

  @override
  void initState() {
    super.initState();
    _lastNoticeSeq = c.noticeSeq;
    _shell = _ShellSignals(c);
    c.addListener(_onControllerChanged);
  }

  @override
  void dispose() {
    c.removeListener(_onControllerChanged);
    _shell.dispose();
    _toastTimer.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  void _onControllerChanged() {
    _maybeShowUpdate();
    if (c.noticeSeq == _lastNoticeSeq) return;
    _lastNoticeSeq = c.noticeSeq;
    final message = c.notice;
    if (message == null || message.isEmpty) return;
    _showToast(message);
  }

  /// 顶部提示条。代替 SnackBar：位置固定、颜色跟着语义走。
  void _showToast(String message) {
    if (!mounted) return;
    setState(() {
      _toast = message;
      _toastId++;
    });
    _toastTimer.forward(from: 0);
  }

  /// 点一下提示条立刻收起——看清了就让它走，不干等 3 秒。
  void _dismissToast() {
    if (_toast == null) return;
    setState(() => _toast = null);
    _toastTimer.stop();
  }

  void _focusSearch() {
    _go(0);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _searchFocus.requestFocus();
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
      await Future<void>.delayed(const Duration(milliseconds: 600));
      if (!mounted) return;
      if (c.pendingUpdate == null || c.needsInitialFolder) return;
      await showUpdateDialog(context, c, update);
    });
  }

  /// 当前所在的顶级导航。
  ///
  /// 控制器只认识「下载区的三个分段」和三个页签；这里把它们翻译成
  /// 用户看到的四个入口，控制器本身不用改。
  int get _nav {
    if (c.tabIndex == 1) return 2;
    if (c.tabIndex == 2) return 3;
    return c.downloadSection == 0 ? 0 : 1;
  }

  void _go(int nav) {
    switch (nav) {
      case 0:
        c.setTab(0);
        c.setDownloadSection(0);
      case 1:
        c.setTab(0);
        c.setDownloadSection(1);
      case 2:
        c.setTab(1);
      case _:
        c.setTab(2);
    }
  }

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    return ListenableBuilder(
      listenable: _shell,
      builder: (context, _) => ReduceMotionScope(
        enabled: c.settings.reduceMotion,
        child: MediaQuery(
          data: media.copyWith(
            textScaler: media.textScaler.clamp(maxScaleFactor: 1.8),
          ),
          child: c.needsInitialFolder
              ? _FolderOnboarding(controller: c)
              : LayoutBuilder(
                  builder: (context, constraints) {
                    final wide = constraints.maxWidth >= 900;
                    final nav = _nav;
                    final selected = c.selectedTask;
                    final selectedSnapshot = selected?.snapshot;
                    final backScope = PopScope(
                      canPop: !_canGoBack,
                      onPopInvokedWithResult: (didPop, result) {
                        if (didPop) return;
                        _handleBack();
                      },
                      child: AppShortcuts(
                      focusSearch: _focusSearch,
                      goTo: _go,
                      openSettings: () => _go(3),
                      togglePlayback: nav != 1 || selected == null
                          ? null
                          : () {
                              if (selected.snapshot?.phase ==
                                  DownloadPhase.paused) {
                                c.resumeTask(selected.taskId);
                              } else if (selected.isRunning) {
                                c.pauseTask(selected.taskId);
                              }
                            },
                      retryTransfer:
                          nav == 1 && selected != null && selected.canRetry
                          ? () => c.retryTask(selected.taskId)
                          : null,
                      requestDeleteConfirmation:
                          nav == 1 &&
                              selected != null &&
                              !selected.isRunning &&
                              selectedSnapshot != null
                          ? () => confirmDeletePartialTask(
                              context,
                              c,
                              selectedSnapshot,
                            )
                          : null,
                      child: Scaffold(
                        backgroundColor: Colors.transparent,
                        body: AppBackground(
                          child: SafeArea(
                            bottom: false,
                            child: Column(
                              children: [
                                if (DesktopWindow.isSupported)
                                  const DesktopTitleBar(),
                                Expanded(
                                  child: Row(
                                    children: [
                                      if (wide)
                                        _Rail(
                                          current: nav,
                                          onTap: _go,
                                          transferCount: _transferCount,
                                        ),
                                      Expanded(
                                        child: Stack(
                                          children: [
                                            Column(
                                              children: [
                                                Expanded(
                                                  child: ListenableBuilder(
                                                    listenable: c,
                                                    builder: (context, _) =>
                                                        _pages(nav),
                                                  ),
                                                ),
                                                // 传输坞：只要有任务在跑，别的页面也得看得见。
                                                // 进度走独立的 downloadProgress 通知，
                                                // 不把外壳和当前页面一起拖着重绘。
                                                if (nav != 1)
                                                  RepaintBoundary(
                                                    child: TransferDock(
                                                      controller: c,
                                                      onOpen: () => _go(1),
                                                    ),
                                                  ),
                                              ],
                                            ),
                                            _toastLayer(),
                                          ],
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                        bottomNavigationBar: wide
                            ? null
                            : _BottomBar(
                                current: nav,
                                onTap: _go,
                                transferCount: _transferCount,
                              ),
                      ),
                      ),
                    );
                    return backScope;
                  },
                ),
        ),
      ),
    );
  }

  int get _transferCount => c.incompleteTasks.length + c.queuedUrls.length;

  bool get _hasSearchContext =>
      c.discoveryResult != null ||
      c.repositoryDetail != null ||
      c.searchQuery.trim().isNotEmpty ||
      c.urlInput.trim().isNotEmpty ||
      c.searching ||
      c.aiSearching;

  /// 是否存在应用内可返回的层级（由系统返回键统一消费）。
  bool get _canGoBack =>
      c.repositoryDetail != null ||
      (c.tabIndex == 0 && c.downloadSection == 0 && _hasSearchContext) ||
      c.tabIndex != 0 ||
      c.downloadSection != 0;

  /// Android 系统返回键（以及预测性返回手势）的统一层级：
  /// 仓库详情 → 清空搜索回到初始首页 → 回到搜索分段 → 回到首页页签 → 允许系统退出。
  void _handleBack() {
    if (c.repositoryDetail != null) {
      c.closeRepository();
      return;
    }
    if (c.tabIndex == 0 && c.downloadSection == 0 && _hasSearchContext) {
      c.clearSearch();
      return;
    }
    if (c.tabIndex != 0) {
      c.setTab(0);
      return;
    }
    if (c.downloadSection != 0) {
      c.setDownloadSection(0);
    }
  }

  /// 只构建当前页。换页不做过渡：内容瞬间到位，比整页滑动更利落。
  Widget _pages(int nav) {
    final page = switch (nav) {
      1 => TransfersPage(controller: c),
      2 => GithubAccelPage(accel: accel),
      3 => SettingsPage(controller: c),
      _ => HomePage(controller: c, searchFocus: _searchFocus),
    };
    return page;
  }

  Widget _toastLayer() {
    return Positioned(
      left: 0,
      right: 0,
      bottom: 18,
      child: AnimatedSwitcher(
        duration: Motion.durationOf(context, Motion.base),
        switchInCurve: Motion.emphasized,
        switchOutCurve: Motion.out,
        transitionBuilder: (child, animation) => FadeTransition(
          opacity: animation,
          child: SlideTransition(
            position: Tween<Offset>(
              begin: const Offset(0, 0.5),
              end: Offset.zero,
            ).animate(animation),
            child: child,
          ),
        ),
        child: _toast == null
            ? const SizedBox.shrink()
            : _Toast(
                key: ValueKey(_toastId),
                message: _toast!,
                onDismiss: _dismissToast,
              ),
      ),
    );
  }
}

/// 外壳只关心导航、关闭保护、提示条和窗口关闭协商这些低频状态。
/// 下载进度每 300ms 通知一次时，它会比对快照并在无关字段变化时屏蔽通知，
/// 避免整个 Scaffold、导航栏、标题栏跟着进度一起重建。
class _ShellSignals extends ChangeNotifier {
  final AppController controller;
  late _ShellSnapshot _last;
  bool _attached = false;

  _ShellSignals(this.controller) {
    _last = _read();
    controller.addListener(_onChanged);
    _attached = true;
  }

  _ShellSnapshot _read() {
    final selected = controller.selectedTask;
    return _ShellSnapshot(
      tabIndex: controller.tabIndex,
      downloadSection: controller.downloadSection,
      needsInitialFolder: controller.needsInitialFolder,
      reduceMotion: controller.settings.reduceMotion,
      transferCount:
          controller.incompleteTasks.length + controller.queuedUrls.length,
      selectedTaskId: selected?.taskId,
      selectedPhase: selected?.snapshot?.phase,
      selectedRunning: selected?.isRunning ?? false,
      selectedCanRetry: selected?.canRetry ?? false,
      selectedHasSnapshot: selected?.snapshot != null,
      hasRepositoryDetail: controller.repositoryDetail != null,
      hasSearchContext:
          controller.discoveryResult != null ||
          controller.searchQuery.trim().isNotEmpty ||
          controller.urlInput.trim().isNotEmpty ||
          controller.searching ||
          controller.aiSearching,
      pendingUpdate: identical(controller.pendingUpdate, null) ? 0 : 1,
    );
  }

  void _onChanged() {
    final next = _read();
    if (next == _last) return;
    _last = next;
    notifyListeners();
  }

  @override
  void dispose() {
    if (_attached) controller.removeListener(_onChanged);
    super.dispose();
  }
}

class _ShellSnapshot {
  final int tabIndex;
  final int downloadSection;
  final bool needsInitialFolder;
  final bool reduceMotion;
  final int transferCount;
  final String? selectedTaskId;
  final DownloadPhase? selectedPhase;
  final bool selectedRunning;
  final bool selectedCanRetry;
  final bool selectedHasSnapshot;
  final bool hasRepositoryDetail;
  final bool hasSearchContext;
  final int pendingUpdate;

  const _ShellSnapshot({
    required this.tabIndex,
    required this.downloadSection,
    required this.needsInitialFolder,
    required this.reduceMotion,
    required this.transferCount,
    required this.selectedTaskId,
    required this.selectedPhase,
    required this.selectedRunning,
    required this.selectedCanRetry,
    required this.selectedHasSnapshot,
    required this.hasRepositoryDetail,
    required this.hasSearchContext,
    required this.pendingUpdate,
  });

  @override
  bool operator ==(Object other) =>
      other is _ShellSnapshot &&
      other.tabIndex == tabIndex &&
      other.downloadSection == downloadSection &&
      other.needsInitialFolder == needsInitialFolder &&
      other.reduceMotion == reduceMotion &&
      other.transferCount == transferCount &&
      other.selectedTaskId == selectedTaskId &&
      other.selectedPhase == selectedPhase &&
      other.selectedRunning == selectedRunning &&
      other.selectedCanRetry == selectedCanRetry &&
      other.selectedHasSnapshot == selectedHasSnapshot &&
      other.hasRepositoryDetail == hasRepositoryDetail &&
      other.hasSearchContext == hasSearchContext &&
      other.pendingUpdate == pendingUpdate;

  @override
  int get hashCode => Object.hash(
    tabIndex,
    downloadSection,
    needsInitialFolder,
    reduceMotion,
    transferCount,
    selectedTaskId,
    selectedPhase,
    selectedRunning,
    selectedCanRetry,
    selectedHasSnapshot,
    hasRepositoryDetail,
    hasSearchContext,
    pendingUpdate,
  );
}

/// 提示条：左边一个语义色点，右边一句话。点一下就收起。
class _Toast extends StatelessWidget {
  final String message;
  final VoidCallback onDismiss;
  const _Toast({super.key, required this.message, required this.onDismiss});

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final bad =
        message.contains('失败') ||
        message.contains('无法') ||
        message.contains('错误') ||
        message.contains('连不上');
    final good = message.contains('完成') || message.contains('已设置');
    final color = bad
        ? palette.danger
        : good
        ? palette.positive
        : palette.accent;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 520, minHeight: 48),
        child: Tooltip(
          message: '关闭提示',
          excludeFromSemantics: true,
          child: Semantics(
            button: true,
            label: '通知：$message',
            onTap: onDismiss,
            child: ExcludeSemantics(
              child: InkWell(
                onTap: onDismiss,
                borderRadius: BorderRadius.circular(14),
                focusColor: palette.accent.withValues(alpha: 0.2),
                child: Container(
                  margin: const EdgeInsets.symmetric(horizontal: 20),
                  constraints: const BoxConstraints(minHeight: 48),
                  padding: const EdgeInsets.fromLTRB(14, 11, 16, 11),
                  decoration: BoxDecoration(
                    color: palette.ink,
                    borderRadius: BorderRadius.circular(14),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.18),
                        blurRadius: 24,
                        offset: const Offset(0, 8),
                      ),
                    ],
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: 7,
                        height: 7,
                        decoration: BoxDecoration(
                          color: color,
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: 10),
                      Flexible(
                        child: Text(
                          message,
                          style: TextStyle(
                            fontSize: 12.5,
                            height: 1.5,
                            color: palette.background,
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
      ),
    );
  }
}

/// 桌面侧栏：品牌在上，四个入口居中，底部一行本地运行说明。
class _Rail extends StatelessWidget {
  final int current;
  final ValueChanged<int> onTap;
  final int transferCount;

  const _Rail({
    required this.current,
    required this.onTap,
    required this.transferCount,
  });

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Container(
      width: 104,
      padding: const EdgeInsets.fromLTRB(10, 18, 10, 16),
      decoration: BoxDecoration(
        border: Border(right: BorderSide(color: palette.border)),
      ),
      child: Column(
        children: [
          const BrandMark(size: 40),
          const SizedBox(height: 10),
          Text(
            '墨取',
            style: displayStyle(size: 16, color: palette.ink, letterSpacing: 2),
          ),
          const SizedBox(height: 26),
          for (final item in _navItems(transferCount))
            _RailItem(
              item: item,
              selected: current == item.index,
              onTap: () => onTap(item.index),
            ),
          const Spacer(),
          Text(
            '本地运行',
            style: TextStyle(
              fontSize: 10.5,
              color: palette.faint,
              fontWeight: FontWeight.w600,
              letterSpacing: 0.4,
            ),
          ),
          const SizedBox(height: 3),
          Text('不上传数据', style: TextStyle(fontSize: 10, color: palette.faint)),
        ],
      ),
    );
  }
}

/// 侧栏入口。
///
/// 会话标签式：没有按钮状的色块。选中靠左侧一根朱砂竖条 +
/// 文字变墨加重来表态；悬停只有一层几乎不可见的纸灰。
class _RailItem extends StatefulWidget {
  final _NavItem item;
  final bool selected;
  final VoidCallback onTap;

  const _RailItem({
    required this.item,
    required this.selected,
    required this.onTap,
  });

  @override
  State<_RailItem> createState() => _RailItemState();
}

class _RailItemState extends State<_RailItem> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final item = widget.item;
    final selected = widget.selected;
    return Padding(
      padding: const EdgeInsets.only(bottom: 2),
      child: Semantics(
        button: true,
        selected: selected,
        label: item.badge > 0 ? '${item.label}，${item.badge} 个任务' : item.label,
        onTap: widget.onTap,
        child: ExcludeSemantics(
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              // 左侧指示条：溢出到侧栏最左缘，像会话列表的当前位置标记。
              Positioned(
                left: -10,
                top: 0,
                bottom: 0,
                child: Center(
                  child: AnimatedContainer(
                    duration: Motion.durationOf(context, Motion.quick),
                    curve: Motion.out,
                    width: 3,
                    height: selected ? 20 : 0,
                    decoration: BoxDecoration(
                      color: selected ? palette.accent : Colors.transparent,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
              ),
              MouseRegion(
                onEnter: (_) => setState(() => _hovered = true),
                onExit: (_) => setState(() => _hovered = false),
                cursor: SystemMouseCursors.click,
                child: Material(
                  color: _hovered && !selected
                      ? palette.surfaceAlt.withValues(alpha: 0.35)
                      : Colors.transparent,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    onTap: widget.onTap,
                    // 悬停由外层 Material 表达；按压与键盘焦点仍需清晰可见。
                    hoverColor: Colors.transparent,
                    splashColor: palette.ink.withValues(alpha: 0.06),
                    highlightColor: palette.ink.withValues(alpha: 0.08),
                    focusColor: palette.accent.withValues(alpha: 0.14),
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(minHeight: 48),
                      child: Padding(
                        // 内容整体右移，和左侧指示条保持呼吸距离。
                        padding: const EdgeInsets.only(
                          left: 9,
                          top: 10,
                          bottom: 10,
                        ),
                        child: Column(
                          children: [
                            Stack(
                              clipBehavior: Clip.none,
                              children: [
                                Icon(
                                  selected ? item.selectedIcon : item.icon,
                                  size: 20,
                                  color: selected
                                      ? palette.ink
                                      : _hovered
                                      ? palette.muted
                                      : palette.faint,
                                ),
                                if (item.badge > 0)
                                  Positioned(
                                    right: -9,
                                    top: -5,
                                    child: AnimatedSwitcher(
                                      duration: Motion.durationOf(
                                        context,
                                        Motion.quick,
                                      ),
                                      switchInCurve: Motion.emphasized,
                                      transitionBuilder: (child, animation) =>
                                          ScaleTransition(
                                            scale: animation,
                                            child: FadeTransition(
                                              opacity: animation,
                                              child: child,
                                            ),
                                          ),
                                      child: _Badge(
                                        key: ValueKey('rail-${item.badge}'),
                                        count: item.badge,
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                            const SizedBox(height: 6),
                            AnimatedDefaultTextStyle(
                              duration: Motion.durationOf(
                                context,
                                Motion.quick,
                              ),
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: selected
                                    ? FontWeight.w700
                                    : FontWeight.w500,
                                color: selected
                                    ? palette.ink
                                    : _hovered
                                    ? palette.muted
                                    : palette.faint,
                              ),
                              child: Text(item.label),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Badge extends StatelessWidget {
  final int count;
  const _Badge({super.key, required this.count});

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
      constraints: const BoxConstraints(minWidth: 15),
      decoration: BoxDecoration(
        color: palette.accent,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(
        '$count',
        textAlign: TextAlign.center,
        style: dataStyle(
          size: 9.5,
          weight: FontWeight.w700,
          color: palette.surface,
          letterSpacing: 0,
        ),
      ),
    );
  }
}

/// 手机底部栏：选中项整块淡朱砂底。
class _BottomBar extends StatelessWidget {
  final int current;
  final ValueChanged<int> onTap;
  final int transferCount;

  const _BottomBar({
    required this.current,
    required this.onTap,
    required this.transferCount,
  });

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Container(
      decoration: BoxDecoration(
        color: palette.surface,
        border: Border(top: BorderSide(color: palette.border)),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          child: Row(
            children: [
              for (final item in _navItems(transferCount))
                Expanded(
                  child: _BottomTab(
                    item: item,
                    selected: current == item.index,
                    onTap: () => onTap(item.index),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _BottomTab extends StatelessWidget {
  final _NavItem item;
  final bool selected;
  final VoidCallback onTap;

  const _BottomTab({
    required this.item,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    // 与桌面侧栏同一套「会话标签」选中态：无色块，文字变墨，
    // 底部一根朱砂短线，两端是同一件设计。
    return Semantics(
      button: true,
      selected: selected,
      label: item.badge > 0 ? '${item.label}，${item.badge} 个任务' : item.label,
      onTap: onTap,
      child: ExcludeSemantics(
        child: Material(
          color: Colors.transparent,
          borderRadius: BorderRadius.circular(10),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onTap,
            hoverColor: palette.surfaceAlt.withValues(alpha: 0.35),
            splashColor: palette.ink.withValues(alpha: 0.06),
            highlightColor: palette.ink.withValues(alpha: 0.08),
            focusColor: palette.accent.withValues(alpha: 0.14),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 48),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Stack(
                      clipBehavior: Clip.none,
                      children: [
                        Icon(
                          selected ? item.selectedIcon : item.icon,
                          size: 21,
                          color: selected ? palette.ink : palette.faint,
                        ),
                        if (item.badge > 0)
                          Positioned(
                            right: -9,
                            top: -5,
                            child: AnimatedSwitcher(
                              duration: Motion.durationOf(
                                context,
                                Motion.quick,
                              ),
                              switchInCurve: Motion.emphasized,
                              transitionBuilder: (child, animation) =>
                                  ScaleTransition(
                                    scale: animation,
                                    child: FadeTransition(
                                      opacity: animation,
                                      child: child,
                                    ),
                                  ),
                              child: _Badge(
                                key: ValueKey('tab-${item.badge}'),
                                count: item.badge,
                              ),
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      item.label,
                      style: TextStyle(
                        fontSize: 10.5,
                        fontWeight: selected
                            ? FontWeight.w700
                            : FontWeight.w500,
                        color: selected ? palette.ink : palette.faint,
                      ),
                    ),
                    const SizedBox(height: 4),
                    AnimatedContainer(
                      duration: Motion.durationOf(context, Motion.quick),
                      curve: Motion.out,
                      height: 2.5,
                      width: selected ? 18 : 0,
                      decoration: BoxDecoration(
                        color: selected ? palette.accent : Colors.transparent,
                        borderRadius: BorderRadius.circular(2),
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

/// Android 首次启动的目录授权。挡住主界面，直到用户选好文件夹。
class _FolderOnboarding extends StatelessWidget {
  final AppController controller;
  const _FolderOnboarding({required this.controller});

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return AppBackground(
      child: SafeArea(
        child: Column(
          children: [
            if (DesktopWindow.isSupported) const DesktopTitleBar(),
            Expanded(
              child: Center(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.all(24),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 460),
                    child: Appear(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          const BrandMark(size: 60),
                          const SizedBox(height: 26),
                          Text(
                            '先选一个下载文件夹',
                            textAlign: TextAlign.center,
                            style: displayStyle(size: 26, color: palette.ink),
                          ),
                          const SizedBox(height: 12),
                          Text(
                            'Android 需要一次文件夹授权，墨取才能把文件保存到公共目录，'
                            '并让你通过其他应用打开文件或所在位置。',
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontSize: 13.5,
                              height: 1.7,
                              color: palette.muted,
                            ),
                          ),
                          const SizedBox(height: 26),
                          AppCard(
                            padding: const EdgeInsets.all(18),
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
                          const SizedBox(height: 24),
                          FilledButton.icon(
                            onPressed: controller.pickingFolder
                                ? null
                                : () => controller.pickDownloadDirectory(
                                    initial: true,
                                  ),
                            icon: controller.pickingFolder
                                ? const SizedBox(
                                    width: 18,
                                    height: 18,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                    ),
                                  )
                                : const Icon(Icons.folder_shared_outlined),
                            label: Text(
                              controller.pickingFolder ? '等待系统选择…' : '选择文件夹并继续',
                            ),
                          ),
                          const SizedBox(height: 8),
                          TextButton(
                            onPressed: controller.pickingFolder
                                ? null
                                : () => controller.pickDownloadDirectory(
                                    initial: true,
                                  ),
                            child: const Text('如果取消了授权，点这里重试'),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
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
        Icon(icon, size: 18, color: palette.accent),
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
  final int badge;

  const _NavItem(
    this.index,
    this.icon,
    this.label, {
    IconData? selectedIcon,
    this.badge = 0,
  }) : selectedIcon = selectedIcon ?? icon;
}

List<_NavItem> _navItems(int transferCount) => [
  const _NavItem(0, Icons.search_rounded, '搜索'),
  _NavItem(
    1,
    Icons.download_outlined,
    '传输',
    selectedIcon: Icons.download_rounded,
    badge: transferCount,
  ),
  const _NavItem(
    2,
    Icons.bolt_outlined,
    '加速',
    selectedIcon: Icons.bolt_rounded,
  ),
  const _NavItem(
    3,
    Icons.tune_outlined,
    '设置',
    selectedIcon: Icons.tune_rounded,
  ),
];
