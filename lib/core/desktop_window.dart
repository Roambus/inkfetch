import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Windows 无边框窗口的窗口操作。
///
/// 系统标题栏已经去掉，界面自绘标题栏，所以移动、最小化、最大化、
/// 关闭这些原本由标题栏提供的能力要走这条通道交给窗口。
/// 其他平台没有注册这条通道，所有方法安静地什么都不做。
class DesktopWindow {
  static const MethodChannel _channel = MethodChannel('app.inkfetch/window');

  /// 当前平台是否是「系统标题栏去掉、由界面自绘」的桌面窗口。
  static bool get isSupported => !kIsWeb && Platform.isWindows;

  /// 窗口的最大化状态。用户通过贴靠、双击边框等方式改变时，
  /// 原生侧也会推过来，按钮图标据此切换。
  static final ValueNotifier<bool> maximized = ValueNotifier<bool>(false);

  static bool _listening = false;

  /// 开始接收原生的窗口状态。重复调用无副作用。
  static void listen() {
    if (!isSupported || _listening) return;
    _listening = true;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'maximizedChanged') {
        maximized.value = call.arguments == true;
      }
    });
    isMaximized().then((value) {
      if (value != null) maximized.value = value;
    });
  }

  static Future<void> minimize() => _invoke('minimize');

  static Future<void> toggleMaximize() async {
    final value = await _invoke('toggleMaximize');
    if (value is bool) maximized.value = value;
  }

  static Future<void> close() => _invoke('close');

  /// 交给系统开始拖动窗口。最大化时不响应。
  static Future<void> startDrag() => _invoke('startDrag');

  static Future<bool?> isMaximized() async {
    final value = await _invoke('isMaximized');
    return value is bool ? value : null;
  }

  /// 通道只在 Windows 运行时存在；测试环境或别的平台当作无操作。
  static Future<Object?> _invoke(String method) async {
    if (!isSupported) return null;
    try {
      return await _channel.invokeMethod<Object?>(method);
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }
}
