import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'kv_store.dart';

/// 单个下载源（按 host:port 聚合）的近期健康记录。
class _SourceHealthEntry {
  int ewmaSpeedBps = 0;
  DateTime? lastSuccess;
  DateTime? lastFailure;
  DateTime? coolingUntil;
  int consecutiveFailures = 0;
  bool supportsRange = true;
}

/// 跨任务共享的下载源健康缓存。
///
/// 探测阶段与下载阶段都会把实测速度/失败写进来；下一次任务探测时可以：
///   * 把最近成功且速度快的镜像排在前面，让首批探测直接命中可用线路；
///   * 对刚被限流/失败的 host 降权（但不彻底禁用，冷却结束自动恢复）；
///   * 利用最近成功记录把探测样本从 512KB 缩到 128KB，缩短 2~4 倍等待。
///
/// 通过 [attachStore] 挂接持久化存储后，健康记录会异步落盘并在下次启动时
/// 恢复（24 小时内有效），不再每次重启 App 都从零探测。测试可以通过
/// [clear] 隔离状态。
class SourceHealthRegistry {
  SourceHealthRegistry._();
  static final SourceHealthRegistry instance = SourceHealthRegistry._();

  static const Duration successTtl = Duration(minutes: 12);
  static const Duration failureCooldown = Duration(seconds: 15);
  static const Duration persistTtl = Duration(hours: 24);
  static const String _storageKey = 'inkfetch.sourceHealth.v1';

  final Map<String, _SourceHealthEntry> _entries = {};
  KeyValueStore? _store;
  bool _loaded = false;
  Future<void>? _persistFuture;

  /// 挂接本地存储并异步恢复上次保存的健康记录（只恢复一次）。
  void attachStore(KeyValueStore store) {
    _store = store;
    if (_loaded) return;
    _loaded = true;
    unawaited(_restore());
  }

  Future<void> _restore() async {
    final store = _store;
    if (store == null) return;
    try {
      final raw = await store.read(_storageKey);
      if (raw == null || raw.isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      final now = DateTime.now();
      decoded.forEach((key, value) {
        if (key is! String || value is! Map) return;
        final lastSuccess = DateTime.tryParse('${value['lastSuccess'] ?? ''}');
        final lastFailure = DateTime.tryParse('${value['lastFailure'] ?? ''}');
        final coolingUntil = DateTime.tryParse('${value['coolingUntil'] ?? ''}');
        final freshSuccess =
            lastSuccess != null &&
            now.difference(lastSuccess).abs() <= persistTtl;
        final cooling = coolingUntil != null && now.isBefore(coolingUntil);
        final recentFailure =
            lastFailure != null &&
            now.difference(lastFailure).abs() <= persistTtl;
        if (!freshSuccess && !cooling && !recentFailure) return;
        final entry = _SourceHealthEntry()
          ..ewmaSpeedBps = (value['speedBps'] as num?)?.round() ?? 0
          ..lastSuccess = lastSuccess
          ..lastFailure = lastFailure
          ..coolingUntil = coolingUntil
          ..consecutiveFailures =
              (value['consecutiveFailures'] as num?)?.toInt() ?? 0
          ..supportsRange = value['supportsRange'] != false;
        _entries[key] = entry;
      });
    } catch (_) {
      // 损坏的健康快照直接忽略，不影响探测。
    }
  }

  Map<String, Object?> _toJsonEntry(_SourceHealthEntry entry) => {
    'speedBps': entry.ewmaSpeedBps,
    'lastSuccess': entry.lastSuccess?.toIso8601String(),
    'lastFailure': entry.lastFailure?.toIso8601String(),
    'coolingUntil': entry.coolingUntil?.toIso8601String(),
    'consecutiveFailures': entry.consecutiveFailures,
    'supportsRange': entry.supportsRange,
  };

  void _schedulePersist() {
    if (_store == null) return;
    // 合并短时间内的多次写入：上一次落盘还没结束时只记一个尾随写。
    if (_persistFuture != null) {
      _persistFuture = _persistFuture!.then((_) => _persistNow());
      return;
    }
    _persistFuture = _persistNow().whenComplete(() => _persistFuture = null);
  }

  Future<void> _persistNow() async {
    final store = _store;
    if (store == null) return;
    try {
      final now = DateTime.now();
      final payload = <String, Object?>{};
      _entries.forEach((key, entry) {
        final last = entry.lastSuccess ?? entry.lastFailure;
        if (last == null || now.difference(last).abs() > persistTtl) return;
        payload[key] = _toJsonEntry(entry);
      });
      await store.write(_storageKey, jsonEncode(payload));
    } catch (_) {}
  }

  /// 立即把当前健康快照写入存储（测试/退出前使用）。
  Future<void> flushPersist() async {
    final pending = _persistFuture;
    if (pending != null) await pending;
    await _persistNow();
  }

  static String keyOf(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null || uri.host.isEmpty) return url;
    return uri.hasPort ? '${uri.host}:${uri.port}' : uri.host;
  }

  _SourceHealthEntry _entryFor(String url) =>
      _entries.putIfAbsent(keyOf(url), _SourceHealthEntry.new);

  /// 最近是否成功过且速度可复用；超过 [successTtl] 返回 null。
  int? cachedSpeedBps(String url, {DateTime? now}) {
    final entry = _entries[keyOf(url)];
    if (entry == null) return null;
    final success = entry.lastSuccess;
    if (success == null || entry.ewmaSpeedBps <= 0) return null;
    final at = now ?? DateTime.now();
    // 冷却中的 host 近期刚失败过，旧速度不可信，探测阶段不采用缓存的样本缩减。
    if (entry.coolingUntil != null && at.isBefore(entry.coolingUntil!)) {
      return null;
    }
    final age = at.difference(success);
    if (age > successTtl || age.isNegative) return null;
    return entry.ewmaSpeedBps;
  }

  bool hasFreshSuccess(String url, {DateTime? now}) =>
      cachedSpeedBps(url, now: now) != null;

  bool isCoolingDown(String url, {DateTime? now}) {
    final until = _entries[keyOf(url)]?.coolingUntil;
    if (until == null) return false;
    return (now ?? DateTime.now()).isBefore(until);
  }

  /// 探测/下载成功，更新平滑速度。
  void recordSuccess(
    String url, {
    required int speedBps,
    bool supportsRange = true,
    DateTime? now,
  }) {
    final entry = _entryFor(url);
    final at = now ?? DateTime.now();
    entry.lastSuccess = at;
    entry.coolingUntil = null;
    entry.consecutiveFailures = 0;
    entry.supportsRange = supportsRange;
    if (speedBps > 0) {
      entry.ewmaSpeedBps = entry.ewmaSpeedBps <= 0
          ? speedBps
          : (entry.ewmaSpeedBps * 0.55 + speedBps * 0.45).round();
    }
    _schedulePersist();
  }

  /// 记录一次失败；限流类错误冷却更久。明确 404/410 不算 host 健康问题。
  void recordFailure(
    String url, {
    int? httpStatus,
    DateTime? now,
  }) {
    if (httpStatus == 404 || httpStatus == 410 || httpStatus == 403) return;
    final entry = _entryFor(url);
    final at = now ?? DateTime.now();
    entry.lastFailure = at;
    entry.consecutiveFailures += 1;
    final throttled = httpStatus == 429 || httpStatus == 503;
    final base = throttled
        ? const Duration(seconds: 25)
        : failureCooldown;
    final multiplier = math.min(4, entry.consecutiveFailures);
    final cooldown = base * multiplier;
    final until = at.add(cooldown);
    if (entry.coolingUntil == null || entry.coolingUntil!.isBefore(until)) {
      entry.coolingUntil = until;
    }
    _schedulePersist();
  }

  /// 探测排序权重：越靠前越应该先被测试。
  int rankScore(String url, {DateTime? now}) {
    final entry = _entries[keyOf(url)];
    if (entry == null) return 0;
    final at = now ?? DateTime.now();
    var score = 0;
    if (entry.coolingUntil != null && at.isBefore(entry.coolingUntil!)) {
      score -= 1000000000;
    }
    final success = entry.lastSuccess;
    if (success != null &&
        at.difference(success) <= successTtl &&
        entry.ewmaSpeedBps > 0) {
      score += entry.ewmaSpeedBps;
    }
    return score;
  }

  void clear() {
    _entries.clear();
    _schedulePersist();
  }
}
