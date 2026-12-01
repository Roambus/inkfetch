import 'dart:math' as math;

/// 分片抢占的判据与阈值。
///
/// 背景：下载进入后段时，慢源会攥着一大段数据慢慢挪，而快源已经没活干。
/// 以前的解法是「等一轮跑完再重新配权」，但一轮要等所有 worker 都没活，
/// 慢源不放手就一直等。这里改成不等：让闲着的连接**主动去抢**某一个
/// 正在下载的分片，两边同时下，谁先下完用谁的。
///
/// 三个必须守住的约束，都是踩过的坑：
///
///   1. 判据必须看**分片自己**多久没进展，不能看源的整体速度。
///      源可能同时在给别的分片正常传输，用源速度判断会误伤健康分片
///      （实测把总耗时从 16s 拖到 58s）。
///
///   2. 只抢**剩余量不大**或**明显停滞**的分片。整段重下大分片是纯浪费：
///      抢一个还剩 8MB 的分片，等于把已经下好的 8MB 作废。
///
///   3. 抢占要有**上限**，否则闲着的连接会把所有在途分片都复制一份，
///      把带宽摊薄成两份在跑同一条数据。
class StealPolicy {
  /// 剩余量小于这个值时才允许「纯粹因为闲着」去抢。
  ///
  /// 太小则抢不动（后段还剩几百 KB 时够不着），太大则重下浪费多。
  /// 1MB 是折中：剩 1MB 以内重下的代价可以接受，而这正好复盖
  /// 结尾最磨人的那一段。
  final int maxStealBytes;

  /// 分片停滞超过这个时长，无论剩多少都允许被抢。
  ///
  /// 与下载器里的流停滞超时（8 秒）配合：流超时会让持有者自己抛错重试，
  /// 这里给的是一个更早的、跨连接的兜底。
  final Duration stalledAfter;

  /// 同一时刻最多有几个「重复下载」在跑。
  ///
  /// 每个重复下载都在同时消耗一份带宽。设成 2 意味着最多一份数据被
  /// 冗余传输一倍的量，总带宽不会被摊薄到不可用。
  final int maxConcurrentSteals;

  /// 一个分片被抢过几次之后就不再抢了。
  ///
  /// 防的是「抢了还是慢，再抢一次」的循环：一个真的拿不到数据的分片
  /// 被反复复制只会让所有连接一起卡在同一个点上。
  final int maxStealsPerChunk;

  const StealPolicy({
    this.maxStealBytes = 1024 * 1024,
    this.stalledAfter = const Duration(seconds: 8),
    this.maxConcurrentSteals = 2,
    this.maxStealsPerChunk = 2,
  });

  /// 保守策略：只在明显停滞时才抢，不做纯闲置抢占。
  static const conservative = StealPolicy(
    maxStealBytes: 0,
    maxConcurrentSteals: 1,
  );

  /// 激进策略：剩余 2MB 以内都抢，允许 3 份重复。
  static const aggressive = StealPolicy(
    maxStealBytes: 2 * 1024 * 1024,
    maxConcurrentSteals: 3,
  );
}

/// 一个分片当前的「可被抢占」视图。
///
/// 独立于下载器内部结构，这样判据可以单独测试，
/// 不必把整个下载流程拖进测试里。
class StealCandidate {
  /// 分片编号，用于回写结果。
  final int chunk;

  /// 这一片还没写的字节数。
  final int remaining;

  /// 距离上一次收到新字节过了多久。
  final Duration idleFor;

  /// 已经被抢过几次。
  final int steals;

  /// 是否仍在被某个连接下载（不在下载的应该走正常队列，不走抢占）。
  final bool inFlight;

  const StealCandidate({
    required this.chunk,
    required this.remaining,
    required this.idleFor,
    this.steals = 0,
    this.inFlight = true,
  });
}

/// 抢占决策的结果。
class StealDecision {
  /// 值得抢的分片编号（按优先级排序，最该抢的在前）。
  final List<int> targets;

  /// 每个目标被抢的理由，用于日志与界面展示。
  final Map<int, StealReason> reasons;

  const StealDecision(this.targets, this.reasons);

  bool get isEmpty => targets.isEmpty;

  static const empty = StealDecision([], {});
}

enum StealReason {
  /// 持有者停滞太久。
  stalled,

  /// 剩余量小，重下不亏。
  smallRemainder,
}

/// 挑选可以被抢占的分片。
///
/// [idleWorkers] 是当前闲着的连接数——没有闲连接就不该抢，
/// 抢了也没人下。
StealDecision planSteals({
  required List<StealCandidate> candidates,
  required int idleWorkers,
  required int activeSteals,
  StealPolicy policy = const StealPolicy(),
}) {
  if (idleWorkers <= 0) return StealDecision.empty;

  // 还能再开几个重复下载
  final budget = math.min(
    idleWorkers,
    policy.maxConcurrentSteals - activeSteals,
  );
  if (budget <= 0) return StealDecision.empty;

  final scored = <({StealCandidate c, StealReason reason, double score})>[];
  for (final c in candidates) {
    if (!c.inFlight) continue;
    if (c.remaining <= 0) continue;
    if (c.steals >= policy.maxStealsPerChunk) continue;

    // 停滞的优先：它正在浪费一条连接。
    if (c.idleFor >= policy.stalledAfter) {
      // 停得越久、剩得越多，越该抢。剩得多的抢过来收益大。
      final idleRatio =
          c.idleFor.inMilliseconds / policy.stalledAfter.inMilliseconds;
      scored.add((
        c: c,
        reason: StealReason.stalled,
        score: 2.0 * idleRatio + c.remaining / (1 << 20),
      ));
      continue;
    }

    // 剩余量小：重下的代价可控，收益是这一小段不必等慢源。
    if (policy.maxStealBytes > 0 && c.remaining <= policy.maxStealBytes) {
      // 剩得越接近上限，重下越亏，所以按「省下的时间」估分：
      // 剩得少 = 抢过来能很快收掉，性价比高。
      final fraction = c.remaining / policy.maxStealBytes;
      scored.add((
        c: c,
        reason: StealReason.smallRemainder,
        score: 1.0 - fraction * 0.5,
      ));
    }
  }

  if (scored.isEmpty) return StealDecision.empty;

  scored.sort((a, b) => b.score.compareTo(a.score));

  final picked = scored.take(budget).toList();
  return StealDecision(
    [for (final p in picked) p.c.chunk],
    {for (final p in picked) p.c.chunk: p.reason},
  );
}

/// 抢占阈值判定：某个源是否该被降权。
///
/// 不是「停用」——停用会让它彻底退出，而它可能只是这一段慢。
/// 降权只是让它少拿分片，下一轮还有机会回来。
bool shouldDownweight({
  required int sourceSpeedBps,
  required int medianSpeedBps,
  double threshold = 0.25,
}) {
  if (medianSpeedBps <= 0) return false;
  if (sourceSpeedBps <= 0) return true;
  return sourceSpeedBps < medianSpeedBps * threshold;
}

/// 计算一组速度的中位数。中位数比平均更抗单个离群值。
int medianSpeed(List<int> speeds) {
  final list = [...speeds]..sort();
  if (list.isEmpty) return 0;
  final mid = list.length ~/ 2;
  if (list.length.isOdd) return list[mid];
  return (list[mid - 1] + list[mid]) ~/ 2;
}
