import 'dart:math' as math;

import 'models.dart';

// 每个分片请求都要先付一次 RTT 拿响应头，这段时间连接不传数据。
// 按 2MB/s、GitHub 约 50ms 头部延迟算：256KB 片损失 28.6%，1MB 片损失 9.1%，
// 8MB 片只剩 1.2%，32MB 片几乎可以忽略。所以下限抬到 1MB、上限放到 32MB。
//
// 分片大小直接决定**请求数**：1GB 的文件按 1MB 分片要发 1024 个请求，
// 每个请求都要重新建连、重新拿响应头；按 32MB 分片只要 32 个。
// 大文件尤其吃亏——请求越碎，尾段逐片收口越慢。
const int kMinChunk = 1024 * 1024;
const int kMaxChunk = 32 * 1024 * 1024;
const int kMaxSites = 8;
const int kMaxTotalConnections = 48;
const int kMaxChunkCount = 8192;

int totalConnectionsFor(int size, int maxTotal) {
  final base = switch (size) {
    < 1 * 1024 * 1024 => 4,
    < 8 * 1024 * 1024 => 16,
    < 64 * 1024 * 1024 => 32,
    < 512 * 1024 * 1024 => 40,
    _ => 48,
  };
  return math.min(base, math.max(1, maxTotal));
}

/// 按文件大小给出的分片下限。
///
/// 档位不是拍脑袋定的，取舍是「请求数」与「单片重下代价」的平衡：
///   * < 8MB：整个文件一次请求就能下完，分成几片反而多付几次往返；
///   * 8~64MB：2MB 一片，兼顾并行度与请求数；
///   * 64MB~512MB：4MB 一片；
///   * 512MB~2GB：8MB 一片；
///   * >= 2GB：16MB 一片。
///
/// 这一层是**下限**而不是最终值：连接数还要往上抬分片大小（见
/// [chunkSizeFor]），两者取大。
int chunkFloorForSize(int size) {
  const mb = 1024 * 1024;
  if (size < 8 * mb) return 1 * mb;
  if (size < 64 * mb) return 2 * mb;
  if (size < 512 * mb) return 4 * mb;
  if (size < 2 * 1024 * mb) return 8 * mb;
  return 16 * mb;
}

/// 初始分片大小。
///
/// 目标是「连接数的 2 倍分片」：
///   * 少于连接数 → 有的连接从头到尾没活干；
///   * 远多于连接数 → 每个分片都要付一次请求往返，尾段还要逐片收口。
///
/// 然后再按文件大小放大一档（大文件用小分片会让请求数成倍膨胀），
/// 最后保证分片数不少于连接数的 1.5 倍——不然收尾时一个分片一条连接，
/// 分片下完就没有下一片可派，尾段会明显变慢。
int chunkSizeFor(int size, int connections) {
  if (size <= 0) return kMinChunk;
  final conns = math.max(1, connections);
  final targetChunks = conns * 2;
  var chunk = (size + targetChunks - 1) ~/ targetChunks;
  // 大文件放大一档：分片越大，请求数越少。
  chunk = math.max(chunk, chunkFloorForSize(size));
  // 分片数下限：至少连接数的 1.5 倍，留出收尾时的并行度。
  final minChunks = (conns * 3) ~/ 2;
  final chunkCap = (size + minChunks - 1) ~/ minChunks;
  if (chunk > chunkCap) chunk = chunkCap;
  chunk = chunk.clamp(kMinChunk, kMaxChunk);
  final chunks = (size + chunk - 1) ~/ chunk;
  if (chunks > kMaxChunkCount) {
    chunk = (size + kMaxChunkCount - 1) ~/ kMaxChunkCount;
  }
  return math.max(1, chunk);
}

/// 把旧分片布局下的已完成分片集合迁移到新布局。
///
/// 续传状态只记录「某一片是否下完」这一个布尔量，不记录片内进度。
/// 所以判定新分片可复用时，必须要求它覆盖的**整个**字节区间都落在
/// 旧已完成分片拼出的覆盖段里；只要有一截没被覆盖，就不能算完成——
/// 否则下载器会跳过它，最终文件那一段仍是占位时的零字节，SHA 校验失败。
/// 这是比「从头重下」更糟的结果，因此这里一律保守：宁可多下几片。
///
/// 返回空集等价于从头下载，是合法结果（例如新旧布局完全没有可对齐的边界）。
///
/// [oldChunkCount] 是旧状态里记录的分片数，用来校验旧布局是否自洽：
/// 旧状态必须刚好覆盖 [total]（`(count-1)*size < total <= count*size`），
/// 否则说明这份状态不可信，整体丢弃。
Set<int> migrateCompletedChunks({
  required int total,
  required int oldChunkSize,
  required int oldChunkCount,
  required int newChunkSize,
  required Iterable<int> oldCompleted,
}) {
  if (total <= 0 || oldChunkSize <= 0 || newChunkSize <= 0) return <int>{};
  if (oldChunkCount <= 0) return <int>{};
  if (oldChunkCount * oldChunkSize < total) return <int>{};
  if ((oldChunkCount - 1) * oldChunkSize >= total) return <int>{};

  // 1. 旧索引 → 字节区间（闭区间）。越界索引直接忽略，不影响其余索引。
  final spans = <(int, int)>[];
  for (final index in oldCompleted) {
    if (index < 0 || index >= oldChunkCount) continue;
    final start = index * oldChunkSize;
    if (start >= total) continue;
    final end = math.min((index + 1) * oldChunkSize, total) - 1;
    spans.add((start, end));
  }
  if (spans.isEmpty) return <int>{};
  spans.sort((a, b) => a.$1.compareTo(b.$1));

  // 2. 合并相邻 / 重叠的区间，得到有序且不相交的覆盖段。
  final merged = <(int, int)>[];
  var start = spans.first.$1;
  var end = spans.first.$2;
  for (var i = 1; i < spans.length; i++) {
    final nextStart = spans[i].$1;
    final nextEnd = spans[i].$2;
    if (nextStart <= end + 1) {
      if (nextEnd > end) end = nextEnd;
    } else {
      merged.add((start, end));
      start = nextStart;
      end = nextEnd;
    }
  }
  merged.add((start, end));

  // 3. 新分片整段被某一段覆盖才算完成。新分片与覆盖段都递增，用游标线性扫。
  final newChunkCount = (total + newChunkSize - 1) ~/ newChunkSize;
  final result = <int>{};
  var cursor = 0;
  for (var j = 0; j < newChunkCount; j++) {
    final newStart = j * newChunkSize;
    final newEnd = math.min((j + 1) * newChunkSize, total) - 1;
    while (cursor < merged.length && merged[cursor].$2 < newStart) {
      cursor++;
    }
    if (cursor == merged.length) break;
    if (merged[cursor].$1 <= newStart && merged[cursor].$2 >= newEnd) {
      result.add(j);
    }
  }
  return result;
}

List<int> allocate(int total, List<double> weights, List<int> caps) {
  final n = weights.length;
  if (n == 0) return [];
  final capTotal = caps.fold<int>(0, (sum, c) => sum + c);
  final effectiveTotal = math.max(n, math.min(total, capTotal));
  final sumWeights = weights.fold<double>(
    0,
    (sum, w) => sum + (w.isFinite && w > 0 ? w : 1.0),
  );
  final normalized = weights
      .map((w) => (w.isFinite && w > 0 ? w : 1.0) / math.max(sumWeights, 1e-9))
      .toList();

  final quotas = List<int>.filled(n, 0);
  for (var i = 0; i < n; i++) {
    quotas[i] = math.min(caps[i], effectiveTotal * normalized[i]).floor();
  }

  for (var i = 0; i < n; i++) {
    if (quotas[i] == 0) {
      int victim = -1;
      for (var j = 0; j < n; j++) {
        if (j != i &&
            quotas[j] > 1 &&
            (victim == -1 || quotas[j] > quotas[victim])) {
          victim = j;
        }
      }
      if (victim != -1) {
        quotas[victim] -= 1;
        quotas[i] = 1;
      } else {
        quotas[i] = math.min(quotas[i], caps[i]);
      }
    }
  }

  var assigned = quotas.fold<int>(0, (a, b) => a + b);
  while (assigned < effectiveTotal) {
    int? best;
    double bestDeficit = double.negativeInfinity;
    for (var i = 0; i < n; i++) {
      if (quotas[i] >= caps[i]) continue;
      final deficit = effectiveTotal * normalized[i] - quotas[i];
      if (deficit > bestDeficit) {
        bestDeficit = deficit;
        best = i;
      }
    }
    if (best == null) break;
    quotas[best] += 1;
    assigned += 1;
  }

  assigned = quotas.fold<int>(0, (a, b) => a + b);
  while (assigned > effectiveTotal) {
    int? smallest;
    for (var i = 0; i < n; i++) {
      if (quotas[i] > 1 && (smallest == null || quotas[i] < quotas[smallest])) {
        smallest = i;
      }
    }
    if (smallest == null) break;
    quotas[smallest] -= 1;
    assigned -= 1;
  }
  return quotas;
}

bool _usable(SourceProbe source) =>
    source.usable && source.status != ProbeStatus.failed;

ThreadPlan planThreads(
  List<SourceProbe> sources,
  int? totalSize,
  int maxTotal,
) {
  final size = totalSize ?? 0;
  final rangeSources = sources
      .where((s) => _usable(s) && s.supportsRange)
      .toList();

  if (rangeSources.isEmpty) {
    SourceProbe? fallback;
    for (final source in sources) {
      if (!_usable(source)) continue;
      if (fallback == null || source.score > fallback.score) {
        fallback = source;
      }
    }
    if (fallback != null) {
      return ThreadPlan(
        totalConnections: 1,
        chunkSize: size > 0 ? size : kMinChunk,
        chunkCount: size > 0 ? 1 : 0,
        sites: [
          SiteAllocation(
            id: fallback.id,
            name: fallback.name,
            url: fallback.url,
            lane: fallback.lane,
            connections: 1,
            score: fallback.score,
            speedBps: fallback.speedBps,
            maxConns: fallback.maxConns,
            latencyMs: fallback.latencyMs,
          ),
        ],
        singleStream: true,
        reason: size > 0 ? '可用源不支持 Range，使用单流下载' : '未获取到文件大小，使用单流下载',
      );
    }
    return const ThreadPlan(
      totalConnections: 0,
      chunkSize: 0,
      chunkCount: 0,
      sites: [],
      singleStream: false,
      reason: '没有可用下载源',
    );
  }

  rangeSources.sort((a, b) => b.score.compareTo(a.score));
  final bestScore = rangeSources.first.score;
  var candidates = rangeSources
      .where((s) => s.score >= bestScore * 0.1)
      .toList();
  final minKeep = math.min(4, rangeSources.length);
  if (candidates.length < minKeep) {
    candidates = rangeSources.take(minKeep).toList();
  }
  final total = math.min(
    kMaxTotalConnections,
    totalConnectionsFor(size, maxTotal),
  );
  var take = math.min(kMaxSites, candidates.length);
  take = math.min(take, math.max(1, total));
  final selected = candidates.take(take).toList();
  final caps = selected.map((s) => math.max(1, s.maxConns)).toList();
  final weights = selected
      .map((s) => math.max(1.0, math.max(s.score, s.speedBps * 0.1)))
      .toList();
  final quotas = allocate(total, weights, caps);
  final totalConnections = quotas.fold<int>(0, (a, b) => a + b);
  final chunkSize = chunkSizeFor(size, totalConnections);
  final chunkCount = size > 0
      ? math.min(kMaxChunkCount, (size + chunkSize - 1) ~/ chunkSize)
      : 0;

  final sites = <SiteAllocation>[];
  for (var i = 0; i < selected.length; i++) {
    final source = selected[i];
    sites.add(
      SiteAllocation(
        id: source.id,
        name: source.name,
        url: source.url,
        lane: source.lane,
        connections: quotas[i],
        score: source.score,
        speedBps: source.speedBps,
        maxConns: source.maxConns,
        latencyMs: source.latencyMs,
      ),
    );
  }

  return ThreadPlan(
    totalConnections: totalConnections,
    chunkSize: chunkSize,
    chunkCount: chunkCount,
    sites: sites,
    singleStream: false,
    reason:
        '${sites.length} 个可用源按实测速度分配 $totalConnections 条连接，分片 ${humanChunk(chunkSize)}',
  );
}

/// 按单任务连接配额缩减/重分配探测计划。
///
/// 关键约束：任何源都不能因为“只剩它一个”而超过自己的 `maxConns`。
/// 超出各源上限的配额不会被硬塞出去，而是留在预算里，等候选源晋升后
/// 由下载器继续使用。
ProbeReport resizeProbeReportForQuota(ProbeReport report, int quota) {
  final plan = report.plan;
  final budget = math.max(0, quota);
  if (plan.sites.isEmpty || budget == 0 || plan.singleStream) return report;
  final selected = plan.sites
      .where((site) => site.connections > 0)
      .take(budget)
      .toList();
  if (selected.isEmpty) return report;

  final caps = [for (final site in selected) math.max(1, site.maxConns)];
  final weights = [
    for (final site in selected) math.max(1, site.connections).toDouble(),
  ];
  final capSum = caps.fold<int>(0, (sum, cap) => sum + cap);
  final target = math.max(selected.length, math.min(budget, capSum));
  final quotas = List<int>.filled(selected.length, 1);
  final sumWeights = weights.fold<double>(0, (sum, w) => sum + w);
  var assigned = selected.length;
  while (assigned < target) {
    int? best;
    double bestDeficit = double.negativeInfinity;
    for (var i = 0; i < selected.length; i++) {
      if (quotas[i] >= caps[i]) continue;
      final ideal = target * weights[i] / math.max(sumWeights, 1e-9);
      final deficit = ideal - quotas[i];
      if (deficit > bestDeficit) {
        bestDeficit = deficit;
        best = i;
      }
    }
    if (best == null) break;
    quotas[best] += 1;
    assigned += 1;
  }

  final sites = <SiteAllocation>[];
  for (var i = 0; i < selected.length; i++) {
    final site = selected[i];
    sites.add(
      SiteAllocation(
        id: site.id,
        name: site.name,
        url: site.url,
        lane: site.lane,
        connections: quotas[i],
        score: site.score,
        speedBps: site.speedBps,
        maxConns: site.maxConns,
        latencyMs: site.latencyMs,
      ),
    );
  }
  return ProbeReport(
    parsed: report.parsed,
    sources: report.sources,
    testedCount: report.testedCount,
    usableCount: report.usableCount,
    rangeCount: report.rangeCount,
    totalSize: report.totalSize,
    baselineHash: report.baselineHash,
    plan: ThreadPlan(
      totalConnections: sites.fold(0, (sum, site) => sum + site.connections),
      chunkSize: plan.chunkSize,
      chunkCount: plan.chunkCount,
      sites: sites,
      singleStream: plan.singleStream,
      reason: plan.reason,
    ),
    expectedSha256: report.expectedSha256,
    probedMs: report.probedMs,
    pool: report.pool,
  );
}

String humanChunk(int value) {
  if (value >= 1024 * 1024) {
    return '${(value / 1024 / 1024).toStringAsFixed(1)} MB';
  }
  if (value >= 1024) {
    return '${(value / 1024).toStringAsFixed(0)} KB';
  }
  return '$value B';
}
