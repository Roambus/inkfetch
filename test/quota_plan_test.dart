import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/models.dart';
import 'package:inkfetch/core/scheduler.dart';
import 'package:inkfetch/core/site_parser.dart';

ProbeReport _report(List<SiteAllocation> sites, {bool single = false}) {
  final parsed = parseSiteUrl(sites.first.url);
  return ProbeReport(
    parsed: parsed,
    sources: const [],
    testedCount: sites.length,
    usableCount: sites.length,
    rangeCount: sites.length,
    totalSize: 16 * 1024 * 1024,
    baselineHash: null,
    expectedSha256: null,
    probedMs: 1,
    plan: ThreadPlan(
      totalConnections: sites.fold(0, (s, x) => s + x.connections),
      chunkSize: 512 * 1024,
      chunkCount: 32,
      sites: sites,
      singleStream: single,
      reason: 'test',
    ),
  );
}

SiteAllocation _site(String id, int connections, int maxConns) =>
    SiteAllocation(
      id: id,
      name: id,
      url: 'https://example.com/$id.bin',
      lane: 'direct',
      connections: connections,
      score: 1,
      speedBps: 1024,
      maxConns: maxConns,
    );

void main() {
  test('单源配额不得超过 maxConns，剩余预算留空等待候选源', () {
    final report = _report([_site('a', 8, 8)]);
    final resized = resizeProbeReportForQuota(report, 32);
    expect(resized.plan.sites.single.connections, 8);
    expect(resized.plan.totalConnections, 8);
  });

  test('多源按权重分配且每条不超过 maxConns，总和等于可用预算', () {
    final report = _report([
      _site('a', 16, 8),
      _site('b', 8, 4),
      _site('c', 4, 6),
    ]);
    final resized = resizeProbeReportForQuota(report, 15);
    final quotas = [for (final s in resized.plan.sites) s.connections];
    expect(quotas, [8, 4, 3]);
    expect(quotas.reduce((a, b) => a + b), 15);
  });

  test('配额超过所有源上限时按上限收口', () {
    final report = _report([
      _site('a', 8, 6),
      _site('b', 4, 4),
    ]);
    final resized = resizeProbeReportForQuota(report, 32);
    expect([for (final s in resized.plan.sites) s.connections], [6, 4]);
    expect(resized.plan.totalConnections, 10);
  });

  test('单流计划与非法配额保持原样', () {
    final report = _report([_site('a', 1, 1)], single: true);
    expect(resizeProbeReportForQuota(report, 32), same(report));
    final normal = _report([_site('a', 4, 8)]);
    expect(resizeProbeReportForQuota(normal, 0), same(normal));
  });
}