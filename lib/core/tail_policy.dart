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
    this.minHedgeBytes = 16 * 1024,
  });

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
    final budget = (totalMissingBytes * maxDuplicateAmplification).round();
    if (outstandingDuplicateBytes >= budget && remainingBytes < 256 * 1024) {
      return false;
    }

    // 0 表示当前观测窗口没有落盘字节，不能把它当成“速度无限快”。
    // 停滞分片由接管逻辑处理；这里只允许较大的区间换一条路径收口。
    final stalled = currentSpeedBps <= 0;
    if (stalled) return remainingBytes >= 256 * 1024;
    final currentEtaMs = remainingBytes * 1000 ~/ currentSpeedBps;
    final half = (remainingBytes / 2).ceil();
    final helperSpeed = helperSpeedBps > 0 ? helperSpeedBps : currentSpeedBps;
    if (helperSpeed <= 0) return false;

    // 原持有者负责前半段，辅助连接在一个 RTT 后负责后半段；两条分支
    // 是并行的，不能再把“整段交给辅助连接”的时间当成拆分后的耗时。
    final originalHalfEtaMs = half * 1000 ~/ currentSpeedBps;
    final helperHalfEtaMs = rttMs + half * 1000 ~/ helperSpeed;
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
    if (remainingBytes < minHedgeBytes) return false;
    if (outstandingDuplicateBytes >= 2 * remainingBytes) return false;
    final budget = (totalMissingBytes * maxDuplicateAmplification).round();
    if (outstandingDuplicateBytes + remainingBytes > budget) return false;
    final currentEtaMs = currentSpeedBps > 0
        ? remainingBytes * 1000 ~/ currentSpeedBps
        : 60000;
    if (currentSpeedBps <= 0 && remainingBytes < 256 * 1024) return false;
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
  }) {
    if (duplicateCount >= 2 || remainingBytes < minHedgeBytes) return false;
    if (outstandingDuplicateBytes + remainingBytes >
        (totalMissingBytes * maxDuplicateAmplification).round()) {
      return false;
    }
    return true;
  }
}
