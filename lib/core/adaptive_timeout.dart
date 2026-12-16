/// 根据源 RTT 与近期吞吐调整请求等待窗口。
///
/// 这里只计算超时，不负责取消请求。所有值都有上下限，避免一个异常
/// 样本让连接永久挂起，也避免高 RTT 网络被固定的短超时反复误杀。
class AdaptiveTimeoutPolicy {
  final int rttEwmaMs;
  final int? recentChunkMs;
  final bool receivingData;

  const AdaptiveTimeoutPolicy({
    this.rttEwmaMs = 120,
    this.recentChunkMs,
    this.receivingData = false,
  });

  Duration get responseHeaders {
    // 至少容纳 3 个 RTT；弱网下最多 20 秒。
    final ms = (rttEwmaMs * 4).clamp(4000, 20000);
    return Duration(milliseconds: ms);
  }

  Duration get stall {
    // 有持续数据时每次读取都会重置停滞计时；这里的窗口只决定“多久没有
    // 任何字节”。偶发慢块取最近块耗时的 4 倍，完全无样本时按 RTT 估算。
    final observed = recentChunkMs ?? (rttEwmaMs * 4);
    final ms = (observed * 4).clamp(10000, 30000);
    return Duration(
      milliseconds: receivingData ? ms : (ms * 0.75).round().clamp(8000, 30000),
    );
  }

  AdaptiveTimeoutPolicy recordRtt(int sampleMs) {
    final next = rttEwmaMs <= 0
        ? sampleMs
        : ((rttEwmaMs * 0.7) + (sampleMs * 0.3)).round();
    return AdaptiveTimeoutPolicy(
      rttEwmaMs: next.clamp(20, 5000),
      recentChunkMs: recentChunkMs,
      receivingData: receivingData,
    );
  }

  AdaptiveTimeoutPolicy recordChunk(
    Duration elapsed, {
    required bool receiving,
  }) {
    final sample = elapsed.inMilliseconds.clamp(1, 120000);
    final next = recentChunkMs == null
        ? sample
        : ((recentChunkMs! * 0.6) + (sample * 0.4)).round();
    return AdaptiveTimeoutPolicy(
      rttEwmaMs: rttEwmaMs,
      recentChunkMs: next,
      receivingData: receiving,
    );
  }
}
