import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// 聚焦搜索框。Ctrl/Cmd+K 与 F6 都指向这个意图。
class FocusSearchIntent extends Intent {
  const FocusSearchIntent();
}

/// 前往顶级导航：0 搜索、1 传输、2 加速、3 设置。
class GoToDestinationIntent extends Intent {
  final int destination;

  const GoToDestinationIntent(this.destination);
}

class OpenSettingsIntent extends Intent {
  const OpenSettingsIntent();
}

/// 暂停或继续当前选中的传输任务。是否可用由接入方按任务状态决定。
class ToggleTransferPlaybackIntent extends Intent {
  const ToggleTransferPlaybackIntent();
}

/// 重试当前选中的任务。
class RetryTransferIntent extends Intent {
  const RetryTransferIntent();
}

/// 请求打开删除确认。该意图的回调只能打开确认框，不能直接删除任务或文件。
class RequestDeleteTransferIntent extends Intent {
  const RequestDeleteTransferIntent();
}

const _searchKeys = <ShortcutActivator, Intent>{
  SingleActivator(LogicalKeyboardKey.keyK, control: true): FocusSearchIntent(),
  SingleActivator(LogicalKeyboardKey.keyK, meta: true): FocusSearchIntent(),
  SingleActivator(LogicalKeyboardKey.f6): FocusSearchIntent(),
};

const _navigationKeys = <ShortcutActivator, Intent>{
  SingleActivator(LogicalKeyboardKey.digit1, control: true):
      GoToDestinationIntent(0),
  SingleActivator(LogicalKeyboardKey.digit2, control: true):
      GoToDestinationIntent(1),
  SingleActivator(LogicalKeyboardKey.digit3, control: true):
      GoToDestinationIntent(2),
  SingleActivator(LogicalKeyboardKey.digit4, control: true):
      GoToDestinationIntent(3),
  SingleActivator(LogicalKeyboardKey.digit1, meta: true): GoToDestinationIntent(
    0,
  ),
  SingleActivator(LogicalKeyboardKey.digit2, meta: true): GoToDestinationIntent(
    1,
  ),
  SingleActivator(LogicalKeyboardKey.digit3, meta: true): GoToDestinationIntent(
    2,
  ),
  SingleActivator(LogicalKeyboardKey.digit4, meta: true): GoToDestinationIntent(
    3,
  ),
  SingleActivator(LogicalKeyboardKey.comma, control: true):
      OpenSettingsIntent(),
  SingleActivator(LogicalKeyboardKey.comma, meta: true): OpenSettingsIntent(),
};

/// 全应用导航快捷键。传输页可在此基础上合并 [kTransferShortcutBindings]。
const Map<ShortcutActivator, Intent> kAppShortcutBindings = {
  ..._searchKeys,
  ..._navigationKeys,
};

/// 传输任务快捷键。R 重试，Delete 只请求删除确认；空格暂停/继续。
///
/// 主会话在传输页的 [Actions] 中接入 [transferShortcutActions] 后生效。
const Map<ShortcutActivator, Intent> kTransferShortcutBindings = {
  SingleActivator(LogicalKeyboardKey.space, includeRepeats: false):
      ToggleTransferPlaybackIntent(),
  SingleActivator(LogicalKeyboardKey.keyR, includeRepeats: false):
      RetryTransferIntent(),
  SingleActivator(
    LogicalKeyboardKey.keyR,
    control: true,
    includeRepeats: false,
  ): RetryTransferIntent(),
  SingleActivator(LogicalKeyboardKey.delete, includeRepeats: false):
      RequestDeleteTransferIntent(),
};

bool _isComposing() {
  final context = FocusManager.instance.primaryFocus?.context;
  if (context == null) return false;
  final editable = context.findAncestorStateOfType<EditableTextState>();
  return editable?.textEditingValue.isComposingRangeValid ?? false;
}

bool _isEditingText() {
  final context = FocusManager.instance.primaryFocus?.context;
  if (context == null) return false;
  return context.findAncestorStateOfType<EditableTextState>() != null;
}

bool _isDialogOrPopupOpen(BuildContext context) {
  // DialogRoute、菜单和底部弹层都是 PopupRoute；普通页面路由不在此列。
  return ModalRoute.of(context) is PopupRoute;
}

/// 输入、IME 组合和弹出路由中禁用上下文快捷键。
///
/// 搜索聚焦是唯一允许在普通文本输入中使用的导航动作；IME 组合期间仍禁用，
/// 避免打断组词。
class _GuardedAction<T extends Intent> extends ContextAction<T> {
  final void Function(T intent)? callback;
  final bool allowInTextField;
  final bool allowOnButton;

  _GuardedAction({
    required this.callback,
    this.allowInTextField = false,
    this.allowOnButton = true,
  });

  @override
  bool isEnabled(T intent, [BuildContext? context]) {
    if (callback == null || _isComposing()) return false;
    if (context != null && _isDialogOrPopupOpen(context)) return false;
    if (!allowInTextField && _isEditingText()) return false;
    if (!allowOnButton && _isButtonFocused()) return false;
    return true;
  }

  @override
  Object? invoke(T intent, [BuildContext? context]) {
    callback?.call(intent);
    return null;
  }
}

bool _isButtonFocused() {
  final context = FocusManager.instance.primaryFocus?.context;
  if (context == null) return false;
  return context.findAncestorWidgetOfExactType<ButtonStyleButton>() != null ||
      context.findAncestorWidgetOfExactType<InkWell>() != null;
}

/// 外壳导航动作。回调由 [AppShortcuts] 注入，不依赖下载控制器。
Map<Type, Action<Intent>> _navigationActions({
  required VoidCallback focusSearch,
  required ValueChanged<int> goTo,
  required VoidCallback openSettings,
}) {
  return <Type, Action<Intent>>{
    FocusSearchIntent: _GuardedAction<FocusSearchIntent>(
      callback: (_) => focusSearch(),
      allowInTextField: true,
    ),
    GoToDestinationIntent: _GuardedAction<GoToDestinationIntent>(
      callback: (intent) => goTo(intent.destination.clamp(0, 3)),
    ),
    OpenSettingsIntent: _GuardedAction<OpenSettingsIntent>(
      callback: (_) => openSettings(),
    ),
  };
}

/// 供传输页接入的任务动作。
///
/// 回调为 null 时对应 Action 被禁用，不会执行任何操作。
/// [onRequestDeleteConfirmation] 必须且只能打开删除确认。
Map<Type, Action<Intent>> transferShortcutActions({
  VoidCallback? onTogglePlayback,
  VoidCallback? onRetry,
  VoidCallback? onRequestDeleteConfirmation,
}) {
  return <Type, Action<Intent>>{
    if (onTogglePlayback != null)
      ToggleTransferPlaybackIntent:
          _GuardedAction<ToggleTransferPlaybackIntent>(
            callback: (_) => onTogglePlayback(),
            allowOnButton: false,
          ),
    if (onRetry != null)
      RetryTransferIntent: _GuardedAction<RetryTransferIntent>(
        callback: (_) => onRetry(),
        allowOnButton: true,
      ),
    if (onRequestDeleteConfirmation != null)
      RequestDeleteTransferIntent: _GuardedAction<RequestDeleteTransferIntent>(
        callback: (_) => onRequestDeleteConfirmation(),
        allowOnButton: true,
      ),
  };
}

/// 传输页接入点：把本组件放在任务子树根部，并传入当前选中任务的动作。
///
/// 未传的回调保持禁用；删除回调必须只负责打开确认框。
/// 键位定义见 [kTransferShortcutBindings]，可直接用于按钮 `shortcut` 提示。
class TransferShortcutScope extends StatelessWidget {
  final VoidCallback? onTogglePlayback;
  final VoidCallback? onRetry;
  final VoidCallback? onRequestDeleteConfirmation;
  final Widget child;

  const TransferShortcutScope({
    super.key,
    this.onTogglePlayback,
    this.onRetry,
    this.onRequestDeleteConfirmation,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    return Shortcuts(
      debugLabel: 'Transfer actions',
      shortcuts: kTransferShortcutBindings,
      child: Actions(
        actions: transferShortcutActions(
          onTogglePlayback: onTogglePlayback,
          onRetry: onRetry,
          onRequestDeleteConfirmation: onRequestDeleteConfirmation,
        ),
        child: child,
      ),
    );
  }
}

/// 将导航快捷键与动作放在外壳层。
class AppShortcuts extends StatefulWidget {
  final VoidCallback focusSearch;
  final ValueChanged<int> goTo;
  final VoidCallback openSettings;
  final VoidCallback? togglePlayback;
  final VoidCallback? retryTransfer;
  final VoidCallback? requestDeleteConfirmation;
  final Widget child;

  const AppShortcuts({
    super.key,
    required this.focusSearch,
    required this.goTo,
    required this.openSettings,
    this.togglePlayback,
    this.retryTransfer,
    this.requestDeleteConfirmation,
    required this.child,
  });

  @override
  State<AppShortcuts> createState() => _AppShortcutsState();
}

class _AppShortcutsState extends State<AppShortcuts> {
  final FocusNode _fallbackFocus = FocusNode(debugLabel: 'App shortcuts');

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || _isEditingText() || _isButtonFocused()) return;
        final primary = FocusManager.instance.primaryFocus;
        if (primary != null &&
            primary.context != null &&
            primary.context!.widget is Focus &&
            primary != _fallbackFocus) {
          // Navigator 根作用域不是可操作控件；把键盘焦点收回到应用内。
          _fallbackFocus.requestFocus();
          return;
        }
        if (primary == null || primary.context == null) {
          _fallbackFocus.requestFocus();
        }
      });
    });
  }

  @override
  void dispose() {
    _fallbackFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Shortcuts(
      debugLabel: 'App navigation',
      shortcuts: {...kAppShortcutBindings, ...kTransferShortcutBindings},
      child: Actions(
        actions: {
          ..._navigationActions(
            focusSearch: widget.focusSearch,
            goTo: widget.goTo,
            openSettings: widget.openSettings,
          ),
          ...transferShortcutActions(
            onTogglePlayback: widget.togglePlayback,
            onRetry: widget.retryTransfer,
            onRequestDeleteConfirmation: widget.requestDeleteConfirmation,
          ),
        },
        child: Focus(
          focusNode: _fallbackFocus,
          canRequestFocus: true,
          child: widget.child,
        ),
      ),
    );
  }
}
