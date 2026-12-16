import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'core/cli.dart';
import 'core/desktop_window.dart';
import 'core/kv_store.dart';
import 'state/accel_controller.dart';
import 'state/app_controller.dart';
import 'ui/app_shell.dart';
import 'ui/dialogs.dart';
import 'ui/theme.dart';

/// 跑命令行的外壳。
///
/// Windows 上这个 exe 是 GUI 子系统（双击不弹黑框），代价是 PowerShell /
/// cmd 不会等待它：`$v = & InkFetch.exe --version --json` 会立刻返回空值，
/// 读端一关，Dart 往 stdout 写就抛 `FileSystemException: 管道正在被关闭`。
/// 这个异常出在 stdio 的异步消费端，`try/catch` 包住 `write` 拦不住，会升级成
/// Unhandled Exception 并把退出码改成 255——脚本会误判成下载失败。
///
/// 这里用 zone 兜住输出侧错误：命令该干嘛干嘛，退出码照常返回。
/// 脚本要拿 stdout 的正确姿势是重定向到文件，或者
/// `Start-Process -Wait -RedirectStandardOutput`（见 README）。
Future<int> runCliGuarded(List<String> arguments) async {
  var code = CliExit.downloadFailed;
  final done = Completer<void>();
  runZonedGuarded(
    () async {
      try {
        code = await runCli(arguments);
      } catch (error) {
        // 命令行自己的失败路径已经处理过，能到这里说明是意料之外的问题，
        // 至少保证有一个可读的 stderr 和确定的退出码。
        try {
          stderr.writeln('错误：$error');
        } catch (_) {}
        code = CliExit.downloadFailed;
      } finally {
        if (!done.isCompleted) done.complete();
      }
    },
    (error, stack) {
      // 断管（对面提前关掉管道）属于预期情况，静默吞掉。
      if (error is FileSystemException) return;
      debugPrint('命令行后台异常：$error');
    },
  );
  await done.future;
  return code;
}

Future<void> main(List<String> arguments) async {
  // 命令行模式：桌面端只要带了参数就走纯 Dart 分支，不建窗口、
  // 不构建界面树（Flutter 引擎由嵌入层初始化，这一步省不掉）。
  //
  // 判断放在最前面是因为 CLI 只需要 Dart 侧的 HTTP 与文件 IO，
  // 起窗口纯属浪费。没有参数时行为与以前完全一致：走下面原来的 UI 启动路径。
  if (shouldRunCli(arguments)) {
    final code = await runCliGuarded(arguments);
    // exit() 之后不会再有机会刷缓冲，先把这一行 JSON 推出去。
    try {
      await stdout.flush();
      await stderr.flush();
    } catch (_) {}
    exit(code);
  }

  WidgetsFlutterBinding.ensureInitialized();
  try {
    await initializeWindowsStore();
  } catch (error) {
    // 迁移失败时存储层仍可重试/降级，不能让应用停在启动页。
    debugPrint('Windows 本地数据初始化失败：$error');
  }
  // 无边框窗口的最大化状态由系统改变时需要同步按钮图标；其他平台无操作。
  DesktopWindow.listen();
  final controller = AppController();
  // 加速控制器要读设置里的中转地址：以前这里没接线，设置页填了服务器
  // 加速页也永远显示「未配置」。
  final accel = AccelController(settingsReader: () => controller.settings);
  runZonedGuarded(
    () {
      FlutterError.onError = (details) {
        FlutterError.presentError(details);
        if (kReleaseMode) debugPrint('界面异常：${details.exception}');
      };
      runApp(InkFetchApp(controller: controller, accel: accel));
    },
    (error, stack) {
      debugPrint('未捕获异常：$error');
    },
  );
}

/// 活动任务关闭确认。返回值：cancel/background/when-idle/exit。
Widget buildActiveTaskCloseDialog(
  BuildContext dialogContext, {
  required int count,
}) {
  return AlertDialog(
    title: const Text('下载任务仍在进行'),
    content: Text(
      '当前有 $count 个任务正在下载、校验或保存。\n'
      '直接退出会中断网络连接；已写入并保存的分片可在下次启动后恢复。',
      style: const TextStyle(height: 1.6),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(dialogContext, 'cancel'),
        child: const Text('继续下载'),
      ),
      TextButton(
        onPressed: () => Navigator.pop(dialogContext, 'background'),
        child: const Text('最小化到任务栏'),
      ),
      TextButton(
        onPressed: () => Navigator.pop(dialogContext, 'when-idle'),
        child: const Text('完成后退出'),
      ),
      FilledButton(
        onPressed: () => Navigator.pop(dialogContext, 'exit'),
        child: const Text('仍要退出'),
      ),
    ],
  );
}

class InkFetchApp extends StatefulWidget {
  final AppController controller;
  final AccelController accel;

  const InkFetchApp({super.key, required this.controller, required this.accel});

  @override
  State<InkFetchApp> createState() => _InkFetchAppState();
}

class _InkFetchAppState extends State<InkFetchApp> {
  late String _theme;
  String? _relayUrl;
  bool _reduceMotion = false;
  final GlobalKey<NavigatorState> _navigatorKey = GlobalKey<NavigatorState>();
  bool _networkDialogOpen = false;
  bool _closeDialogOpen = false;
  bool _closeAllowOnce = false;
  bool _exitWhenIdle = false;
  bool _closingAfterIdle = false;

  @override
  void initState() {
    super.initState();
    _theme = widget.controller.settings.theme;
    _relayUrl = widget.controller.settings.relayBaseUrl;
    _reduceMotion = widget.controller.settings.reduceMotion;
    widget.controller.addListener(_onControllerChanged);
    DesktopWindow.closeRequest = _handleCloseRequest;
    widget.controller.init();
  }

  Future<DesktopCloseDecision> _handleCloseRequest() async {
    if (_closeAllowOnce ||
        !widget.controller.settings.confirmCloseWithActiveTasks) {
      return DesktopCloseDecision.continueClose;
    }
    final count = widget.controller.activeTaskCount;
    if (count <= 0) return DesktopCloseDecision.continueClose;
    final context = _navigatorKey.currentContext;
    if (context == null || !mounted || _closeDialogOpen) {
      return DesktopCloseDecision.cancel;
    }
    _closeDialogOpen = true;
    try {
      final choice = await showDialog<String>(
        context: context,
        barrierDismissible: false,
        builder: (dialogContext) =>
            buildActiveTaskCloseDialog(dialogContext, count: count),
      );
      if (choice == 'exit') {
        _closeAllowOnce = true;
        return DesktopCloseDecision.exit;
      }
      if (choice == 'background') {
        await DesktopWindow.minimize();
      }
      if (choice == 'when-idle') {
        _exitWhenIdle = true;
        if (!context.mounted) return DesktopCloseDecision.cancel;
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('将在下载、校验和保存全部结束后退出')));
        _maybeExitWhenIdle();
      }
      return DesktopCloseDecision.cancel;
    } finally {
      _closeDialogOpen = false;
    }
  }

  void _maybeExitWhenIdle() {
    if (!_exitWhenIdle ||
        _closingAfterIdle ||
        _closeDialogOpen ||
        widget.controller.activeTaskCount > 0) {
      return;
    }
    _closingAfterIdle = true;
    _exitWhenIdle = false;
    _closeAllowOnce = true;
    unawaited(DesktopWindow.close());
  }

  Future<void> _maybeShowNetworkConfirmation() async {
    if (_networkDialogOpen || !mounted) return;
    final task = widget.controller.pendingNetworkConfirmationTask;
    final context = _navigatorKey.currentContext;
    if (task == null || context == null) return;
    _networkDialogOpen = true;
    try {
      final allowed = await confirmMeteredDownload(
        context,
        filename: task.snapshot?.filename ?? task.inputUrl,
        totalBytes: task.snapshot?.total,
      );
      if (allowed) {
        await widget.controller.confirmMeteredDownload();
      } else {
        await widget.controller.cancelPendingStart();
      }
    } finally {
      _networkDialogOpen = false;
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onControllerChanged);
    DesktopWindow.closeRequest = null;
    super.dispose();
  }

  /// 只有主题变化时才重建 MaterialApp，避免下载进度刷新导致整棵树反复重建。
  void _onControllerChanged() {
    _maybeExitWhenIdle();
    if (widget.controller.pendingNetworkConfirmationTask != null) {
      scheduleMicrotask(_maybeShowNetworkConfirmation);
    }
    // 中转地址改了，加速页上一次的测速结论就作废。
    final relay = widget.controller.settings.relayBaseUrl;
    if (relay != _relayUrl) {
      _relayUrl = relay;
      widget.accel.onRelayBaseUrlChanged();
    }
    final next = widget.controller.settings.theme;
    final reduceMotion = widget.controller.settings.reduceMotion;
    if (next == _theme && reduceMotion == _reduceMotion) return;
    _theme = next;
    _reduceMotion = reduceMotion;
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final mode = switch (_theme) {
      'dark' => ThemeMode.dark,
      'light' => ThemeMode.light,
      _ => ThemeMode.system,
    };
    return MaterialApp(
      title: '墨取',
      navigatorKey: _navigatorKey,
      debugShowCheckedModeBanner: false,
      theme: buildAppTheme(Brightness.light),
      darkTheme: buildAppTheme(Brightness.dark),
      themeMode: mode,
      builder: (context, child) {
        final motion =
            _reduceMotion || MediaQuery.of(context).disableAnimations;
        return MediaQuery(
          data: MediaQuery.of(context).copyWith(disableAnimations: motion),
          child: child ?? const SizedBox.shrink(),
        );
      },
      home: AppShell(controller: widget.controller, accel: widget.accel),
    );
  }
}
