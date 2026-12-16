import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/adaptive_scheduler.dart';
import 'package:inkfetch/core/models.dart';
import 'package:inkfetch/core/scheduler.dart';

/// TR-5.3 的可控源选择矩阵。
///
/// 这里不访问真实网络：RTT/稳态吞吐作为探测后的确定输入，评分公式与
/// probe.dart 保持一致，初始配额走真实 planThreads，后续窗口走真实调度器。
/// 因而它能复跑“不同 RTT/吞吐组合下如何分配与修正”，但不能替代公网实测。
void main() {
  test('RTT/吞吐矩阵在两个观测窗口内把慢源压到低配额且不超总预算', () {
    const scenarios = <_Scenario>[
      _Scenario('low-rtt-fast-vs-slow', 20, 8 * 1024 * 1024, 30, 256 * 1024),
      _Scenario('high-rtt-fast-vs-slow', 600, 8 * 1024 * 1024, 800, 256 * 1024),
      _Scenario(
        'similar-throughput-different-rtt',
        40,
        2 * 1024 * 1024,
        700,
        2 * 1024 * 1024,
        expectRuntimeDownweight: false,
      ),
      _Scenario(
        'slow-rtt-but-high-throughput',
        700,
        4 * 1024 * 1024,
        50,
        512 * 1024,
      ),
    ];
    final rows = <String>[];
    final now = DateTime.utc(2026, 1, 2);

    for (final scenario in scenarios) {
      final sources = [
        _probe('fast', scenario.fastRtt, scenario.fastBps),
        _probe('slow', scenario.slowRtt, scenario.slowBps),
      ];
      final plan = planThreads(sources, 64 * 1024 * 1024, 8);
      expect(plan.sites, hasLength(2));
      final initial = plan.sites.map((s) => s.connections).toList();
      expect(initial.reduce(math.min), greaterThanOrEqualTo(1));
      expect(initial.reduce(math.max), lessThanOrEqualTo(6));

      var quotas = initial;
      var locked = <bool>[false, false];
      var peaks = <int, int>{};
      var cold = <int, DateTime>{};
      final timeline = <String>['initial=${quotas.join('/')}'];
      for (var window = 1; window <= 2; window++) {
        final observed = [scenario.fastBps, scenario.slowBps];
        final decision = reallocateByMarginalGain(
          observations: [
            for (var i = 0; i < 2; i++)
              SourceObservation(
                siteIndex: i,
                currentQuota: quotas[i],
                previousQuota: window == 1 ? quotas[i] : initial[i],
                observedBps: observed[i],
                previousBps: window == 1 ? observed[i] : observed[i],
                peakBps: peaks[i] ?? 0,
                maxConns: 6,
                locked: locked[i],
                coldUntil: cold[i],
              ),
          ],
          totalBudget: 8,
          now: now.add(Duration(seconds: window * 6)),
        );
        quotas = decision.quotas;
        locked = decision.locked;
        peaks = decision.peakBps;
        cold = decision.coldUntil;
        timeline.add(
          'w$window=${quotas.join('/')}:${decision.reasons.values.map((e) => e.name).join('/')}',
        );
        expect(quotas.fold<int>(0, (a, b) => a + b), lessThanOrEqualTo(8));
        expect(quotas.reduce(math.min), greaterThanOrEqualTo(1));
      }

      final fastIndex = scenario.fastBps >= scenario.slowBps ? 0 : 1;
      final slowIndex = 1 - fastIndex;
      if (scenario.expectRuntimeDownweight) {
        expect(
          quotas[slowIndex],
          1,
          reason: '${scenario.name}: 慢源应在两个窗口内降到 1；$timeline',
        );
      } else {
        expect(
          initial[0],
          greaterThan(initial[1]),
          reason: '${scenario.name}: 同吞吐时低 RTT 源应获得初始偏好',
        );
        expect(quotas, initial, reason: '同吞吐源不应仅凭 RTT 在运行中被降权');
      }
      if (scenario.fastBps >= scenario.slowBps * 4) {
        expect(
          quotas[fastIndex],
          greaterThan(quotas[slowIndex]),
          reason: '${scenario.name}: 快源应保留更多配额；$timeline',
        );
      }
      rows.add('${scenario.name} ${timeline.join(' ')}');
    }
    // 单行报告可供 CI 日志与人工评分引用，不包含 URL 或用户数据。
    // ignore: avoid_print
    print('SOURCE_MATRIX_JSON ${rows.join(' || ')}');
  });
}

class _Scenario {
  final String name;
  final int fastRtt;
  final int fastBps;
  final int slowRtt;
  final int slowBps;
  final bool expectRuntimeDownweight;

  const _Scenario(
    this.name,
    this.fastRtt,
    this.fastBps,
    this.slowRtt,
    this.slowBps, {
    this.expectRuntimeDownweight = true,
  });
}

SourceProbe _probe(String id, int rttMs, int bps) {
  final latencyPenalty = math.min(0.5, (rttMs / 1000.0) * 0.35);
  return SourceProbe(
    id: id,
    name: id,
    url: 'https://example.test/$id.bin',
    lane: 'direct',
    status: ProbeStatus.healthy,
    httpStatus: 206,
    supportsRange: true,
    totalSize: 64 * 1024 * 1024,
    latencyMs: rttMs,
    speedBps: bps,
    score: bps * (1 - latencyPenalty),
    maxConns: 6,
    experimental: false,
  );
}
