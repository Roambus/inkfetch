import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'core/cli.dart';
import 'core/desktop_window.dart';
import 'state/accel_controller.dart';
import 'state/app_controller.dart';
import 'ui/app_shell.dart';
import 'ui/theme.dart';

Future<void> main(List<String> arguments) async {
  // 命令行模式：桌面端只要带了参数就完全不启动 Flutter 引擎。
  //
  // 判断放在最前面是因为 CLI 只需要 Dart 侧的 HTTP 与文件 IO，
  // 起引擎（以及 Windows 上的窗口）纯属浪费。没有参数时行为与以前
  // 完全一致：走下面原来的 UI 启动路径。
  if (shouldRunCli(arguments)) {
    final code = await runCli(arguments);
    // exit() 之后不会再有机会刷缓冲，先把这一行 JSON 推出去。
    try {
      await stdout.flush();
      await stderr.flush();
    } catch (_) {}
    exit(code);
  }

  WidgetsFlutterBinding.ensureInitialized();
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

  @override
  void initState() {
    super.initState();
    _theme = widget.controller.settings.theme;
    _relayUrl = widget.controller.settings.relayBaseUrl;
    widget.controller.addListener(_onControllerChanged);
    widget.controller.init();
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onControllerChanged);
    super.dispose();
  }

  /// 只有主题变化时才重建 MaterialApp，避免下载进度刷新导致整棵树反复重建。
  void _onControllerChanged() {
    // 中转地址改了，加速页上一次的测速结论就作废。
    final relay = widget.controller.settings.relayBaseUrl;
    if (relay != _relayUrl) {
      _relayUrl = relay;
      widget.accel.onRelayBaseUrlChanged();
    }
    final next = widget.controller.settings.theme;
    if (next == _theme) return;
    _theme = next;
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
      debugShowCheckedModeBanner: false,
      theme: buildAppTheme(Brightness.light),
      darkTheme: buildAppTheme(Brightness.dark),
      themeMode: mode,
      home: AppShell(controller: widget.controller, accel: widget.accel),
    );
  }
}
