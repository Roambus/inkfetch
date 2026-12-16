import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/adaptive_timeout.dart';

void main() {
  test('高 RTT 获得更长响应头与停滞窗口，但不超过上限', () {
    const slow = AdaptiveTimeoutPolicy(rttEwmaMs: 1200);
    const fast = AdaptiveTimeoutPolicy(rttEwmaMs: 50);
    expect(
      slow.responseHeaders.inMilliseconds,
      greaterThan(fast.responseHeaders.inMilliseconds),
    );
    expect(slow.stall.inMilliseconds, greaterThan(fast.stall.inMilliseconds));
    const extreme = AdaptiveTimeoutPolicy(rttEwmaMs: 100000);
    expect(extreme.responseHeaders.inSeconds, 20);
    expect(extreme.stall.inSeconds, lessThanOrEqualTo(30));
  });

  test('偶发慢块提高容忍，持续无数据仍有有限上限', () {
    final policy = const AdaptiveTimeoutPolicy(rttEwmaMs: 200)
        .recordChunk(const Duration(milliseconds: 2500), receiving: true);
    expect(policy.stall.inMilliseconds, greaterThanOrEqualTo(10000));
    final stalled = AdaptiveTimeoutPolicy(
      rttEwmaMs: 200,
      recentChunkMs: policy.recentChunkMs,
      receivingData: false,
    );
    expect(stalled.stall, lessThan(policy.stall));
    expect(stalled.stall.inSeconds, greaterThanOrEqualTo(8));
  });

  test('RTT 指数平滑且不会被单个样本无限放大', () {
    final next = const AdaptiveTimeoutPolicy(rttEwmaMs: 100).recordRtt(1100);
    expect(next.rttEwmaMs, 400);
    final huge = next.recordRtt(1000000);
    expect(huge.rttEwmaMs, lessThanOrEqualTo(5000));
  });
}
