import 'dart:async';

import 'retry_policy.dart';

/// 同一进程内所有下载任务共享的主机限流状态。
final RequestCoordinator sharedRequestCoordinator = RequestCoordinator();

/// 跨任务共享的主机级请求协调。
///
/// 只保存主机名、冷却截止时间和少量请求计数，不保存 URL、路径或请求头。
/// 连接总数由 AppController 的任务配额约束；这里处理 429/503 后的同主机
/// 冷却，避免多个任务同时重试同一个已经要求降速的主机。
class RequestCoordinator {
  final Map<String, DateTime> _cooldownUntil = {};
  final Map<String, int> _rateLimitedCounts = {};

  String hostForUrl(String url) {
    final host = Uri.tryParse(url)?.host.toLowerCase() ?? '';
    return host;
  }

  DateTime? cooldownUntil(String host) {
    final until = _cooldownUntil[host];
    if (until == null) return null;
    if (!until.isAfter(DateTime.now())) {
      _cooldownUntil.remove(host);
      return null;
    }
    return until;
  }

  /// 在发出下一个 Range 请求前等待主机冷却结束。
  ///
  /// [cancel] 由调用方提供；返回 false 表示等待被取消，调用方不得发请求。
  Future<bool> waitForHost(
    String host, {
    bool Function()? cancelled,
    Duration pollInterval = const Duration(milliseconds: 200),
  }) async {
    while (true) {
      if (cancelled?.call() ?? false) return false;
      final until = cooldownUntil(host);
      if (until == null) return true;
      var remaining = until.difference(DateTime.now());
      if (remaining <= Duration.zero) continue;
      if (remaining > pollInterval) remaining = pollInterval;
      await Future<void>.delayed(remaining);
    }
  }

  void recordFailure(
    String host,
    DownloadFailureKind kind, {
    Duration? retryAfter,
    DateTime? now,
  }) {
    if (host.isEmpty) return;
    if (kind != DownloadFailureKind.rateLimited) return;
    final current = now ?? DateTime.now();
    final previous = _rateLimitedCounts[host] ?? 0;
    _rateLimitedCounts[host] = previous + 1;
    final delay = retryAfter ?? const Duration(seconds: 30);
    final until = current.add(delay);
    final existing = _cooldownUntil[host];
    if (existing == null || until.isAfter(existing)) {
      _cooldownUntil[host] = until;
    }
    // 避免长期运行后无界积累主机条目。
    if (_cooldownUntil.length > 128) {
      final expired = _cooldownUntil.keys
          .where((key) => !_cooldownUntil[key]!.isAfter(current))
          .toList();
      for (final key in expired) {
        _cooldownUntil.remove(key);
        _rateLimitedCounts.remove(key);
      }
    }
  }

  void recordSuccess(String host, {DateTime? now}) {
    if (host.isEmpty) return;
    final current = now ?? DateTime.now();
    final until = _cooldownUntil[host];
    if (until != null && until.isAfter(current)) {
      // 冷却开始前已经发出的旧请求也可能成功；它不能代表限流已解除。
      // 计数仍保留到冷却结束，避免一次旧成功响应引发新一轮重试风暴。
      return;
    }
    _rateLimitedCounts.remove(host);
    _cooldownUntil.remove(host);
  }

  int rateLimitedCount(String host) => _rateLimitedCounts[host] ?? 0;

  void clear() {
    _cooldownUntil.clear();
    _rateLimitedCounts.clear();
  }
}
