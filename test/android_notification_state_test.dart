import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/platform.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('AndroidNotificationThrottle', () {
    test('默认每秒最多发送一次，间隔结束后允许下一次', () {
      final throttle = AndroidNotificationThrottle();
      final start = DateTime(2026, 12, 10, 12);
      expect(throttle.shouldSend(start), isTrue);
      expect(
        throttle.shouldSend(start.add(const Duration(milliseconds: 999))),
        isFalse,
      );
      expect(
        throttle.shouldSend(start.add(const Duration(milliseconds: 1000))),
        isTrue,
      );
      throttle.reset();
      expect(throttle.shouldSend(start), isTrue);
    });
  });

  test('非 Android 平台通知调用安全返回，不访问 MethodChannel', () async {
    expect(NativeBridge.isAndroid, isFalse);
    const state = AndroidNotificationState(
      fileName: 'a.bin',
      phase: 'downloading',
      text: '10%',
      done: 10,
      total: 100,
      indeterminate: false,
    );
    await NativeBridge.startDownloadNotification(state);
    await NativeBridge.updateDownloadNotification(state);
    await NativeBridge.stopDownloadNotification();
    expect(await NativeBridge.requestNotificationPermission(), isNull);
  }, skip: Platform.isAndroid ? '仅验证非 Android 安全降级' : false);
}
