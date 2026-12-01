import 'dart:io';

import 'package:flutter/services.dart';

import 'endpoints.dart';
import 'relay.dart';

/// Windows 系统代理（PAC 模式）的读写。
///
/// 为什么用 PAC 而不是普通代理：用户的诉求是「只针对 GitHub，
/// 其他流量还是走默认网络」。普通代理会把所有站点都推给中转，
/// 既影响其它上网，也浪费服务器带宽。PAC 能让 Windows 按域名
/// 精确决定走不走代理。
///
/// 写入位置是当前用户的 IE/系统代理设置（HKCU），不需要管理员权限：
/// `HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings`
/// 里的 `AutoConfigURL` 值。
///
/// 停用时删除该值并恢复我们改动前的状态——不改动用户原本的代理配置。
class WindowsProxy {
  static const MethodChannel _channel = MethodChannel('app.inkfetch/proxy');

  static bool get isSupported => Platform.isWindows;

  /// PAC 文件地址（放在站点上，由编译期注入；未配置时为 null）。
  static String? get pacUrl => kPacUrl;

  /// 按用户手填的服务器地址推导 PAC 地址；没填或格式不对时返回 null。
  ///
  /// 与 [pacUrl] 的关系：编译期注入的是「官方站点自带的 PAC」，
  /// 用户手填的是「他自己的服务器」。前者优先，两者都没有时才判为未配置。
  static const String pacFileName = 'inkfetch-gh.pac';

  static String? pacUrlFor(String? userBaseUrl) {
    final normalized = normalizeRelayBaseUrl(userBaseUrl);
    if (normalized == null) return pacUrl;
    return '$normalized/inkfetch-gh.pac';
  }

  /// 是否已配置 PAC 地址。未配置时加速入口应判为不可用。
  static bool get isConfigured => kPacUrl != null;

  /// 读取当前是否已启用我们的 PAC。
  static Future<bool> isEnabled() async {
    if (!isSupported) return false;
    try {
      final value = await _channel.invokeMethod<String>('getAutoConfigUrl');
      final expected = pacUrl;
      return value != null && expected != null && value == expected;
    } catch (_) {
      return false;
    }
  }

  /// 启用 PAC。
  ///
  /// 会先记下原有的 AutoConfigURL，停用时恢复，
  /// 避免把用户自己配的 PAC 弄丢。
  ///
  /// [userBaseUrl] 是用户在设置里手填的服务器；给了就用他服务器上的 PAC，
  /// 没给才用编译期注入的那个。
  static Future<(bool, String)> enable([String? userBaseUrl]) async {
    if (!isSupported) return (false, '当前平台不支持');
    final url = pacUrlFor(userBaseUrl);
    if (url == null) {
      return (false, '本版本未配置中转地址，加速功能不可用');
    }
    try {
      final ok = await _channel.invokeMethod<bool>('setAutoConfigUrl', {
        'url': url,
      });
      if (ok == true) {
        return (true, '已启用中转（仅 GitHub 域名走代理）');
      }
      return (false, '设置系统代理失败');
    } catch (error) {
      return (false, '设置系统代理失败：$error');
    }
  }

  /// 停用 PAC，恢复到启用前。
  static Future<(bool, String)> disable() async {
    if (!isSupported) return (false, '当前平台不支持');
    try {
      final ok = await _channel.invokeMethod<bool>('restoreAutoConfigUrl');
      if (ok == true) return (true, '已关闭中转，网络恢复默认');
      return (false, '恢复系统代理失败');
    } catch (error) {
      return (false, '恢复系统代理失败：$error');
    }
  }
}
