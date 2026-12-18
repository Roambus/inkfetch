import 'dart:math' as math;

/// 尾部接管/复制是否值得发起的纯成本模型。
///
/// 并行请求不是越多越好：当剩余数据只有几 KB、RTT 却很高时，新建连接的
/// 请求耗时可能比直接读完更久，还会增加镜像限流和重复流量。
class TailCostPolicy {
  /// 复制下载允许的额外流量占未完成总量的比例上限。
  final double maxDuplicateAmplification;

  /// 即使模型判断有收益，也至少保留这么多字节才值得新建请求。
  final int minHedgeBytes;

  const TailCostPolicy({
    this.maxDuplicateAmplification = 0.08,
    // 尾段只剩几 KB 时也允许一条空闲连接低成本对冲；
    // 原来 16KB 的下限会让最后几 KB 只能等慢连接超时。
    this.minHedgeBytes = 1024,
  });

  int _duplicateBudget(int totalMissingBytes) {
    // 尾部字节总量很小时，按 8% 算出的预算可能不足 1KB；
    // 给一个固定下限，避免“小尾巴永远不能对冲”的盲区。
    final ratioBudget = (totalMissingBytes * maxDuplicateAmplification).round();
    return math.max(32 * 1024, ratioBudget);
  }

  /// 新发一个请求的固定额外成本（建连复用、调度、响应头解析）。
  /// 快速大流上如果不计这笔开销，会一路把分片拆到几 KB，请求数暴涨。
  static const int _splitOverheadMs = 120;

  bool shouldSplit({
    required int remainingBytes,
    required int rttMs,
    required int currentSpeedBps,
    required int helperSpeedBps,
    required int outstandingDuplicateBytes,
    required int totalMissingBytes,
  }) {
    if (remainingBytes <= 0) return false;
    if (remainingBytes < minHedgeBytes && rttMs > 250) return false;

    // 这里拆出的是不重叠区间，不会重复传输整段数据。预算只限制同时
    // 在途的“同段复制”；已经超预算时，不再为普通提速发起尾段拆分。
    final budget = _duplicateBudget(totalMissingBytes);
    if (outstandingDuplicateBytes >= budget && remainingBytes < 256 * 1024) {
      return false;
    }

    // 0 表示当前观测窗口没有落盘字节。停滞分片值得让空闲连接拆走一半，
    // 但保留 8KB 下限：低于这个量级再拆只是把尾段打碎成大量小请求。
    final stalled = currentSpeedBps <= 0;
    if (stalled) return remainingBytes >= 8 * 1024;
    final currentEtaMs = remainingBytes * 1000 ~/ currentSpeedBps;
    final half = (remainingBytes / 2).ceil();
    final helperSpeed = helperSpeedBps > 0 ? helperSpeedBps : currentSpeedBps;
    if (helperSpeed <= 0) return false;

    // 原持有者负责前半段，辅助连接在一个 RTT 后负责后半段；两条分支
    // 是并行的，不能再把“整段交给辅助连接”的时间当成拆分后的耗时。
    // 同时计入新请求的固定开销，避免高速连接把分片拆得过碎。
    final originalHalfEtaMs = half * 1000 ~/ currentSpeedBps;
    final helperHalfEtaMs =
        rttMs + _splitOverheadMs + half * 1000 ~/ helperSpeed;
    final splitEtaMs = math.max(originalHalfEtaMs, helperHalfEtaMs);
    return splitEtaMs < currentEtaMs ||
        (currentEtaMs > 8000 && remainingBytes >= 64 * 1024);
  }

  bool shouldDuplicate({
    required int remainingBytes,
    required int rttMs,
    required int currentSpeedBps,
    required int bestAlternativeBps,
    required int duplicateCount,
    required int outstandingDuplicateBytes,
    required int totalMissingBytes,
  }) {
    if (duplicateCount >= 2) return false;
    // 重复下载会同时重传整段；低于 4KB 的尾巴交给拆尾/接管更划算，
    // 否则高速连接会为了几 KB 发出大量重复请求。
    if (remainingBytes < math.max(minHedgeBytes, 4 * 1024)) return false;
    if (outstandingDuplicateBytes >= 2 * remainingBytes) return false;
    final budget = _duplicateBudget(totalMissingBytes);
    if (outstandingDuplicateBytes + remainingBytes > budget) return false;
    final currentEtaMs = currentSpeedBps > 0
        ? remainingBytes * 1000 ~/ currentSpeedBps
        : 60000;
    final alternativeSpeed = math.max(1, bestAlternativeBps);
    final alternativeEtaMs = rttMs + remainingBytes * 1000 ~/ alternativeSpeed;
    return alternativeEtaMs + 250 < currentEtaMs;
  }

  /// 同一段复制请求的保守预算：每个分片最多两次，总量不超过缺失量的
  /// [maxDuplicateAmplification]；已发起但尚未完成的复制也计入。
  bool canSpendDuplicate({
    required int remainingBytes,
    required int duplicateCount,
    required int outstandingDuplicateBytes,
    required int totalMissingBytes,
    bool urgentSlowHolder = false,
    int maxUrgentBytes = 8 * 1024 * 1024,
  }) {
    if (duplicateCount >= 2 ||
        remainingBytes < math.max(minHedgeBytes, 4 * 1024)) {
      return false;
    }
    // 持有者比辅助连接慢数倍时，等它自己磨完的耗时远大于重传代价。
    // 这类慢尾片可以突破总量 8% 的对冲预算，但仍受 8MB 单片与并发上限约束。
    if (urgentSlowHolder &&
        remainingBytes <= maxUrgentBytes &&
        duplicateCount == 0) {
      return true;
    }
    if (outstandingDuplicateBytes + remainingBytes >
        _duplicateBudget(totalMissingBytes)) {
      return false;
    }
    return true;
  }
}
