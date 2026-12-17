import 'dart:io';

import 'package:flutter/services.dart';

/// 使用系统能力保护翻译设置里的 API Key/Secret：
///   * Windows：DPAPI（CryptProtectData，绑定当前 Windows 用户）
///   * Android：Android Keystore 中不可导出的 AES-GCM 密钥
/// 平台通道不可用（例如单元测试/Web）时返回 null，由调用方退回明文并
/// 保持旧数据兼容。
class SecretCodec {
  static const _channel = MethodChannel('app.inkfetch/secure');
  static const prefix = 'enc1:';

  // flutter_test 不会为自定义通道挂原生实现，调用会一直等待；测试环境
  // 直接退回明文存储（测试用的也是内存 KeyValueStore，不落盘）。
  static bool get _isTest => Platform.environment['FLUTTER_TEST'] == 'true';

  static Future<String?> protect(String plain) async {
    if (_isTest) return null;
    try {
      final value = await _channel
          .invokeMethod<String>('protect', {'value': plain})
          .timeout(const Duration(seconds: 2));
      return value;
    } catch (_) {
      return null;
    }
  }

  static Future<String?> unprotect(String encoded) async {
    if (_isTest) return null;
    try {
      return await _channel
          .invokeMethod<String>('unprotect', {'value': encoded})
          .timeout(const Duration(seconds: 2));
    } catch (_) {
      return null;
    }
  }
}
