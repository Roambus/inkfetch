import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// 活动任务关闭请求的最终选择。
///
/// [continueClose] 与 [exit] 都允许原生关闭窗口；区别只保留给界面层表达
/// “后台继续”或“确认退出”的业务语义，原生不据此做额外进程操作。
enum DesktopCloseDecision { cancel, continueClose, exit }

typedef DesktopCloseRequest = FutureOr<DesktopCloseDecision> Function();

/// Windows 无边框窗口的窗口操作。
///
/// 系统标题栏已经去掉，界面自绘标题栏，所以移动、最小化、最大化、
/// 关闭这些原本由标题栏提供的能力要走这条通道交给窗口。
/// 其他平台没有注册这条通道，所有方法安静地什么都不做。
class DesktopWindow {
  static const MethodChannel _channel = MethodChannel('app.inkfetch/window');
  static const MethodChannel _closeChannel = MethodChannel(
    'app.inkfetch/window_close',
  );

  /// 当前平台是否是「系统标题栏去掉、由界面自绘」的桌面窗口。
  static bool get isSupported => !kIsWeb && Platform.isWindows;

  /// 窗口的最大化状态。用户通过贴靠、双击边框等方式改变时，
  /// 原生侧也会推过来，按钮图标据此切换。
  static final ValueNotifier<bool> maximized = ValueNotifier<bool>(false);

  static bool _listening = false;
  static int _activeTaskCount = 0;
  static bool _protectClose = true;
  static bool _closeListening = false;
  static bool _initialized = false;
  static DesktopCloseRequest? _closeRequest;

  /// 当前活动任务数；仅在 [protectClose] 为 true 且大于 0 时拦截关闭。
  static int get activeTaskCount => _activeTaskCount;

  static set activeTaskCount(int value) {
    final next = value < 0 ? 0 : value;
    if (next == _activeTaskCount) return;
    _activeTaskCount = next;
    _updateCloseState();
  }

  /// 是否启用活动任务关闭保护，默认开启。
  static bool get protectClose => _protectClose;

  static set protectClose(bool value) {
    if (value == _protectClose) return;
    _protectClose = value;
    _updateCloseState();
  }

  /// 设置用户关闭窗口时的协商回调；由主界面接入对话框。
  ///
  /// 原生只在保护开启且活动任务数大于 0 时调用。回调触发后，原生会取消
  /// “Dart 未响应”超时，因此界面可以等待用户选择；回调抛异常时按继续关闭。
  static set closeRequest(DesktopCloseRequest? callback) {
    _closeRequest = callback;
    if (_initialized) _ensureCloseListening();
  }

  /// 开始接收原生的窗口状态。重复调用无副作用。
  static void listen() {
    if (!isSupported || _listening) return;
    _listening = true;
    _initialized = true;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'maximizedChanged') {
        maximized.value = call.arguments == true;
      }
    });
    isMaximized().then((value) {
      if (value != null) maximized.value = value;
    });
    _ensureCloseListening();
    unawaited(_syncCloseState());
  }

  static void _updateCloseState() {
    if (!_initialized) return;
    _ensureCloseListening();
    unawaited(_syncCloseState());
  }

  static void _ensureCloseListening() {
    if (!isSupported || _closeListening) return;
    _closeListening = true;
    _closeChannel.setMethodCallHandler(_handleCloseMethodCall);
  }

  static Future<dynamic> _handleCloseMethodCall(MethodCall call) async {
    if (call.method != 'closeRequested') return null;

    // 先确认 Dart 已收到请求，停止原生的未响应看门狗。
    try {
      await _closeChannel.invokeMethod<void>('acknowledgeClose');
    } on MissingPluginException {
      // 旧版原生壳没有该方法；其关闭通道也不会发起协商。
    } on PlatformException {
      // 确认失败不影响下面的回调与最终决策。
    }

    final request = _closeRequest;
    if (request == null) return 'continue';

    try {
      final decision = await request();
      return switch (decision) {
        DesktopCloseDecision.cancel => 'cancel',
        DesktopCloseDecision.continueClose => 'continue',
        DesktopCloseDecision.exit => 'exit',
      };
    } catch (_) {
      // 界面异常不能让窗口永远停在“正在关闭”状态。
      return 'continue';
    }
  }

  static Future<void> _syncCloseState() async {
    if (!isSupported) return;
    try {
      await _closeChannel
          .invokeMethod<void>('setState', <String, Object>{
            'activeTaskCount': _activeTaskCount,
            'protectClose': _protectClose,
          })
          .timeout(const Duration(milliseconds: 500));
    } on MissingPluginException {
      // 非 Windows 或旧版原生壳：保持原有直接关闭行为。
    } on PlatformException {
      // 状态同步失败时沿用原生默认值（保护开启、0 个活动任务）。
    } on TimeoutException {
      // 不因为状态通道卡住而让标题栏关闭按钮永远没有响应。
    }
  }

  static Future<void> minimize() => _invoke('minimize');

  static Future<void> toggleMaximize() async {
    final value = await _invoke('toggleMaximize');
    if (value is bool) maximized.value = value;
  }

  /// 将文件移入 Windows 回收站。失败时抛出 PlatformException，
  /// 不会静默退化为永久删除；其他平台返回 false。
  static Future<bool> moveToRecyclingBin(String path) async {
    if (!isSupported) return false;
    try {
      return await _channel.invokeMethod<bool>('moveToRecyclingBin', {
            'path': path,
          }) ??
          false;
    } on PlatformException {
      rethrow;
    }
  }

  static Future<void> close() async {
    if (!isSupported) return;
    _ensureCloseListening();
    // 保证刚更新的任务数/保护开关先于 WM_CLOSE 被原生看到。
    await _syncCloseState();
    await _invoke('close');
  }

  /// 交给系统开始拖动窗口。最大化时不响应。
  static Future<void> startDrag() => _invoke('startDrag');

  static Future<bool?> isMaximized() async {
    final value = await _invoke('isMaximized');
    return value is bool ? value : null;
  }

  /// 更新 Windows 任务栏进度条。state: none / normal / paused / indeterminate。
  static Future<void> setTaskbarProgress({
    required int done,
    required int total,
    String state = 'normal',
  }) async {
    if (!isSupported) return;
    await _invoke('setTaskbarProgress', {
      'done': done,
      'total': total,
      'state': state,
    });
  }

  /// 弹出系统托盘气泡通知（下载完成/失败时使用）。
  static Future<void> notify({required String title, required String body}) async {
    if (!isSupported) return;
    await _invoke('notify', {'title': title, 'body': body});
  }

  /// 通道只在 Windows 运行时存在；测试环境或别的平台当作无操作。
  static Future<Object?> _invoke(
    String method, [
    Map<String, Object>? arguments,
  ]) async {
    if (!isSupported) return null;
    try {
      return await _channel.invokeMethod<Object?>(
        method,
        arguments == null ? null : <String, Object>{...arguments},
      );
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }
}
