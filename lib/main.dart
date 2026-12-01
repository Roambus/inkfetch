import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'core/cli.dart';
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
  runZonedGuarded(
    () {
      FlutterError.onError = (details) {
        FlutterError.presentError(details);
        if (kReleaseMode) debugPrint('界面异常：${details.exception}');
      };
      runApp(
        InkFetchApp(controller: AppController(), accel: AccelController()),
      );
    },
    (error, stack) {
      debugPrint('未捕获异常：$error');
    },
  );
}

class InkFetchApp extends StatefulWidget {
  final AppController controller;
  final AccelController accel;

  const InkFetchApp({
    super.key,
    required this.controller,
    required this.accel,
  });

  @override
  State<InkFetchApp> createState() => _InkFetchAppState();
}

class _InkFetchAppState extends State<InkFetchApp> {
  late String _theme;

  @override
  void initState() {
    super.initState();
    _theme = widget.controller.settings.theme;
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
