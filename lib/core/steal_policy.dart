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
  /// 1MB 是折中：剩 1MB 以内重下的代价可以接受，而这正好覆盖
  /// 结尾最磨人的那一段。
  final int maxStealBytes;

  /// 非停滞但持有者明显更慢时，允许抢的剩余量上限（默认 8MB）。
  ///
  /// 慢片走到尾段常常还剩好几 MB：只按 [maxStealBytes] 1MB 判断，要等
  /// 它磨到 1MB 才会被帮，前面 3~7MB 的等待完全被浪费。
  final int maxSlowStealBytes;

  /// 持有者速度至少慢于辅助连接多少倍才触发 [maxSlowStealBytes] 规则。
  final double minSlowdownRatio;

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
    this.maxSlowStealBytes = 8 * 1024 * 1024,
    this.minSlowdownRatio = 3.0,
    this.stalledAfter = const Duration(seconds: 8),
    this.maxConcurrentSteals = 2,
    this.maxStealsPerChunk = 2,
  });

  /// 保守策略：只在明显停滞时才抢，不做纯闲置抢占。
  static const conservative = StealPolicy(
    maxStealBytes: 0,
    maxSlowStealBytes: 0,
    maxConcurrentSteals: 1,
  );

  /// 激进策略：剩余 2MB 以内都抢，允许 3 份重复，慢持有者上限放宽到 16MB。
  static const aggressive = StealPolicy(
    maxStealBytes: 2 * 1024 * 1024,
    maxSlowStealBytes: 16 * 1024 * 1024,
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

  /// 持有这一片的连接近期的实测速度（字节/秒）；未知为 0。
  final int holderBps;

  /// 当前可用的最快辅助连接速度（字节/秒）；未知为 0。
  final int helperBps;

  const StealCandidate({
    required this.chunk,
    required this.remaining,
    required this.idleFor,
    this.steals = 0,
    this.inFlight = true,
    this.holderBps = 0,
    this.helperBps = 0,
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

  /// 剩余量小，并且换快连接确实能省时间。
  smallRemainder,

  /// 剩余量仍大，但持有者比辅助连接慢至少 [StealPolicy.minSlowdownRatio] 倍。
  slowHolder,
}

/// 预计通过换连接节省的秒数（不做任何 I/O）。
///
/// `剩余量/持有者速度 - 剩余量/辅助连接速度`。任一速度未知时返回 null，
/// 调用方退回旧的保守打分，避免把“没测到速度”当成“速度为 0”。
double? estimatedStealSaveSeconds({
  required int remainingBytes,
  required int holderBps,
  required int helperBps,
}) {
  if (remainingBytes <= 0 || holderBps <= 0 || helperBps <= 0) return null;
  return remainingBytes / holderBps - remainingBytes / helperBps;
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
  int helperBps = 0,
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

    final helper = c.helperBps > 0 ? c.helperBps : helperBps;
    final saveSeconds = estimatedStealSaveSeconds(
      remainingBytes: c.remaining,
      holderBps: c.holderBps,
      helperBps: helper,
    );

    // 停滞的优先：它正在浪费一条连接。速度未知时沿用旧打分。
    if (c.idleFor >= policy.stalledAfter) {
      final idleRatio =
          c.idleFor.inMilliseconds / policy.stalledAfter.inMilliseconds;
      final score = saveSeconds != null
          ? 1000.0 + saveSeconds.clamp(0, 300)
          : 1000.0 + 2.0 * idleRatio + c.remaining / (1 << 20);
      scored.add((c: c, reason: StealReason.stalled, score: score));
      continue;
    }

    final smallAllowed =
        policy.maxStealBytes > 0 && c.remaining <= policy.maxStealBytes;
    final slowAllowed =
        policy.maxSlowStealBytes > 0 &&
        c.remaining <= policy.maxSlowStealBytes &&
        c.holderBps > 0 &&
        helper > 0 &&
        helper >= c.holderBps * policy.minSlowdownRatio;
    if (!smallAllowed && !slowAllowed) continue;

    double score;
    if (saveSeconds != null) {
      // 预计省不到 150ms 的重复请求得不偿失，还会白占一份带宽。
      if (saveSeconds < 0.15) continue;
      score = saveSeconds;
    } else if (smallAllowed) {
      // 速度未知时保留旧的保守打分，不把“没测到”当“没收益”。
      score = 1.0 - (c.remaining / policy.maxStealBytes) * 0.5;
    } else {
      continue;
    }
    scored.add((
      c: c,
      reason: smallAllowed
          ? StealReason.smallRemainder
          : StealReason.slowHolder,
      score: score,
    ));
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
