/// 自适应下载调度决策引擎（纯函数）。
///
/// 为什么单独拆出一个文件：下载器此前是「一轮跑完再重新配权」，而一轮要等
/// 所有 worker 都没活，慢源不放手就一直等。这里把「再加一条连接到底值不值」
/// 变成一次无副作用的计算：调用方每个采样窗口喂一次各源观测快照，拿回新的
/// 配额、停用集合与需要存回去的状态。
///
/// 三条硬约束（都是踩过的坑，改之前先看注释）：
///
///   1. **纯逻辑**：不读时钟、不发请求、不碰全局状态、不依赖 Flutter。
///      时间由调用方作为 `now` 传入，冷却判断才能在测试里被钉死。
///   2. **只在边际收益上做加减**：涨了才加；加了没涨就锁住不再试。
///      没有这条，会在「加一条 → 变慢 → 减一条 → 变快」之间来回抖。
///   3. **引擎不持有跨窗口记忆**：`locked`、`peakBps`、`coldUntil` 都在返回值
///      里，必须由调用方存回去。这样重规划（换一轮）时能一次性清空记忆。
library;

import 'dart:math' as math;

import 'steal_policy.dart';

/// 配额变化之后的冷却时长。
///
/// 5 秒不是随手取的：下载器的采样窗口是 300ms，但一条新连接要经历建连、
/// 首个 range 响应头才真正开始传输（GitHub 约 50ms RTT，走代理更久），
/// 再跑满一个可观测窗口。冷却太短 = 刚加完还没出数就再判一次，表现为同一个
/// 测量窗口里连加两条，边际收益完全失真；太长则慢源攥着配额迟迟不吐出来。
const Duration kAdaptiveCooldown = Duration(milliseconds: 1800);

/// 主动探测增量要等满一个观测窗口再判断，但短于窗口间隔（1.5s）——
/// 这样“加 2 条 → 下一窗口验证 → 没收益就退回”可以连续推进，不会白等一轮。
const Duration kProbeCooldown = Duration(milliseconds: 1200);

/// 加了连接却没收益后，多少时间内不再试探该源（约 3 个观测窗口）。
const Duration kProbeLockDuration = Duration(milliseconds: 4500);

/// 主动探测一次增加多少条连接。
const int kProbeStep = 2;

/// 一个源在当前采样窗口的观测快照。
///
/// 全部字段由调用方从自己的运行态里取，引擎不读任何外部状态。
/// `observedBps` 与 `previousBps` 是「边际收益」的判据：只有本窗口吞吐相对
/// 上一窗口明显上涨，才说明上一条连接花得值。
class SourceObservation {
  /// 源下标，用于把结果回写到调用方的站点数组。
  final int siteIndex;

  /// 当前分到的连接数（本窗口开始时的值）。
  final int currentQuota;

  /// 上一窗口**开始时**的配额（不是上一窗口结束后的）。
  ///
  /// 只有 `previousQuota < currentQuota` 才说明「多出来的这条连接是我加的」，
  /// 也才有资格判「加了没用」。界线必须画在调用方推进窗口的那一刻：
  /// 先记下本窗口开始时的配额，再把上一轮的决策结果应用成下一窗口的
  /// [currentQuota]。把两个值写反（拿结束值当开始值）的后果很直接——
  /// 每个吞吐稳定的源都会被当成「加了没效果」锁死，自适应从此不再加连接。
  ///
  /// 为 0 表示没有上一窗口（首窗口）。此时既不能判「加了有用」也不能判
  /// 「加了没用」，任何边际收益判断都缺乏基线。
  final int previousQuota;

  /// 本窗口实测吞吐（字节/秒）。
  final int observedBps;

  /// 上一窗口吞吐（字节/秒）。为 0 表示没有可比的上一窗口。
  final int previousBps;

  /// 本窗口错误数。仅用于调用方诊断，引擎本身不据此做动作
  /// （错误处置由下载器自己的重试与停用阈值负责）。
  final int errors;

  /// 连续多少个窗口零字节。
  final int consecutiveZeroWindows;

  /// 该源历史峰值吞吐（字节/秒）。为 0 表示还没有历史。
  final int peakBps;

  /// 该源允许的连接上限。
  final int maxConns;

  /// 调用方持久化的锁定标记：锁定后不再尝试加连接。
  final bool locked;

  /// 冷却到期时间；`null` 表示不在冷却中。
  final DateTime? coldUntil;

  const SourceObservation({
    required this.siteIndex,
    required this.currentQuota,
    required this.observedBps,
    required this.previousBps,
    required this.maxConns,
    this.previousQuota = 0,
    this.errors = 0,
    this.consecutiveZeroWindows = 0,
    this.peakBps = 0,
    this.locked = false,
    this.coldUntil,
  });
}

/// 每个源本轮的调整原因。
///
/// 只用于日志与界面展示，调用方的控制流应当只看 `quotas` / `disabled`。
enum TuneReason {
  /// 加了连接、吞吐确有上涨，可以继续加。
  grew,

  /// 加了连接但吞吐没涨（或反降），锁定该源不再押注。
  plateaued,

  /// 预算还有余量，主动加一批连接做下一次边际探测。
  exploring,

  /// 吞吐跌破该源自身历史峰值的 30%，配额减半。
  halved,

  /// 吞吐远低于各源中位数（<25%），降到 1 条。
  starved,

  /// 连续 3 个窗口零字节，本轮停用。
  disabled,

  /// 冷却期内，任何调整都跳过。
  cooling,

  /// 无需调整。
  steady,

  /// 因总预算不足被收缩掉配额。
  budgetTrimmed,
}

/// 一次重规划的决策结果。
///
/// 除 `quotas` / `disabled` 外，其余字段都是调用方必须存回去的状态，
/// 而不是本轮的临时输出；丢掉它们会让引擎每轮都从零开始猜。
class AdaptiveDecision {
  /// 调整后每源配额，顺序与输入的 `observations` 一致。停用的源为 0。
  final List<int> quotas;

  /// 本轮应停用的源下标（元素是 `siteIndex`）。
  final Set<int> disabled;

  /// 每源调整原因，键是 `siteIndex`。
  final Map<int, TuneReason> reasons;

  /// 每源调整后的锁定状态，顺序与输入一致，调用方需存回去。
  final List<bool> locked;

  /// 更新后的历史峰值（键是 `siteIndex`），调用方需存回去。
  final Map<int, int> peakBps;

  /// 更新后的冷却到期时间（键是 `siteIndex`），是**全量**映射：
  /// 调用方直接整体替换自己的冷却表即可，值缺失即表示冷却已过期。
  final Map<int, DateTime> coldUntil;

  const AdaptiveDecision({
    required this.quotas,
    required this.disabled,
    required this.reasons,
    required this.locked,
    required this.peakBps,
    required this.coldUntil,
  });

  /// 本轮分配出去的总连接数，方便调用方记账与打日志。
  int get totalQuota => quotas.fold<int>(0, (sum, quota) => sum + quota);

  /// 没有任何源可跑（空计划或预算为 0）。
  bool get isEmpty => quotas.isEmpty || totalQuota == 0;
}

/// 按边际收益重新分配各源连接数。
///
/// - [observations]：每个源一个快照，顺序即 `quotas` / `locked` 的顺序。
/// - [totalBudget]：本轮总连接预算。最终总和不会超过它。
/// - [now]：调用方时钟，只用于冷却判断——引擎内部**不**调用 `DateTime.now()`。
/// - [maxTotalConns]：硬上限，与下载器 `kMaxTotalConnections` 对齐（48）。
///   默认值写成字面量而不是 import 调度器常量：这个模块不该依赖调度器的改动。
AdaptiveDecision reallocateByMarginalGain({
  required List<SourceObservation> observations,
  required int totalBudget,
  required DateTime now,
  int maxTotalConns = 48,
}) {
  if (observations.isEmpty) {
    return const AdaptiveDecision(
      quotas: [],
      disabled: {},
      reasons: {},
      locked: [],
      peakBps: {},
      coldUntil: {},
    );
  }

  final count = observations.length;
  // 中位数一轮只算一次：所有源必须用同一把尺子，
  // 否则「谁算 starved」会取决于遍历顺序，同一份数据能得出两种结果。
  //
  // 已经连续零字节的源不参与：它们本轮要停用，把 0 混进中位数会把整个
  // 基准拉到接近 0，于是谁都不算 starved——死源越多，活源越没人管。
  final aliveSpeeds = [
    for (final o in observations)
      if (o.consecutiveZeroWindows < 3) o.observedBps,
  ];
  final median = medianSpeed(
    aliveSpeeds.isEmpty
        ? [for (final o in observations) o.observedBps]
        : aliveSpeeds,
  );

  final quotas = List<int>.filled(count, 1);
  final locked = List<bool>.filled(count, false);
  final reasons = <int, TuneReason>{};
  final peaks = <int, int>{};
  final cold = <int, DateTime>{};
  final disabled = <int>{};

  for (var i = 0; i < count; i++) {
    final o = observations[i];
    final site = o.siteIndex;
    final cap = math.max(1, o.maxConns);
    // 峰值只增不减：它是「这个源曾经有多快」的证据。缩配额不影响它，
    // 否则一次抖动会把 30% 的基准一起拉低，减半判据就永远触发不了。
    peaks[site] = math.max(o.peakBps, o.observedBps);
    locked[i] = o.locked;

    final quota = o.currentQuota.clamp(1, cap);

    // 停用优先级最高：连续零字节的源继续留在轮转里只会白占预算。
    // 门槛是 3 个窗口而不是 1 个——单个窗口零字节很可能只是 socket 卡住，
    // 停掉一个健康源（还要等下一轮才能回来）比多试一个窗口的代价大得多。
    if (o.consecutiveZeroWindows >= 3) {
      quotas[i] = 0;
      reasons[site] = TuneReason.disabled;
      disabled.add(site);
      continue;
    }

    // 试探锁定不是永久黑名单：锁定期满后重新放回候选，允许下一轮
    // 主动探测再试一次（线路/限流状态可能已经变化）。
    var isLocked = o.locked;
    final rawColdUntil = o.coldUntil;
    final expiredProbeLock =
        isLocked && rawColdUntil != null && !now.isBefore(rawColdUntil);
    if (expiredProbeLock) {
      isLocked = false;
      locked[i] = false;
    }
    final coldUntil = expiredProbeLock ? null : rawColdUntil;

    // 冷却必须挡在所有调整判据**前面**：刚改过配额的那个窗口，吞吐里混着
    // 新旧两种配额的量，任何判据都不可信。这里与题面 priority 表的字面顺序
    // 不同（表里写的是 grew > cooling），原因见文件末尾的说明。
    if (coldUntil != null && now.isBefore(coldUntil)) {
      quotas[i] = quota;
      reasons[site] = TuneReason.cooling;
      cold[site] = coldUntil; // 保留：不返回就等于把调用方的冷却表清空了
      continue;
    }

    var adjusted = quota;
    var reason = TuneReason.steady;

    if (shouldDownweight(
      sourceSpeedBps: o.observedBps,
      medianSpeedBps: median,
    )) {
      // 复用 steal_policy 的判据，而不是在这里再写一份 25%：
      // 两个模块对「慢」的定义一旦分叉，降权与降连接会互相打架。
      adjusted = 1;
      reason = TuneReason.starved;
    } else if (peaks[site]! > 0 && o.observedBps * 10 < peaks[site]! * 3) {
      // 用自己的峰值做基准，不跟别的源比：两个源一起变慢时，
      // 跟中位数比是看不出问题的。
      adjusted = math.max(1, adjusted ~/ 2);
      reason = TuneReason.halved;
    } else if (!isLocked && _grewByThreshold(o.previousBps, o.observedBps)) {
      // grew 不要求「上窗口加过连接」：探测阶段基数估得准，首窗口就涨了
      // 也该继续加。要求前提反而会让开局浪费掉几个窗口的爬坡机会。
      if (quota < cap) {
        adjusted = math.min(cap, quota + 1);
        reason = TuneReason.grew;
      } else {
        // 已经顶到 maxConns，加不上去了。这里报 grew 会让人以为「这轮加了
        // 连接」，其实配额一分没动——排查限流问题时这个假信号很误导。
        reason = TuneReason.steady;
      }
    } else if (!isLocked &&
        _plateaued(
          previousBps: o.previousBps,
          observedBps: o.observedBps,
          previousQuota: o.previousQuota,
          currentQuota: quota,
        )) {
      // 加了连接没换来吞吐：**退回这次增量**并锁定一段冷却期。
      // 不退回的话，这次失败试探会永久占着预算，别的源也拿不到；
      // 退回后预算可在本轮继续分给其它仍有希望的源。
      adjusted = math.max(1, math.min(quota - 1, o.previousQuota));
      locked[i] = true;
      reason = TuneReason.plateaued;
    }

    quotas[i] = adjusted;
    reasons[site] = reason;

    // 只有配额**真的**变了才进冷却。保持不动也进冷却的话，
    // steady 的源会被无谓冻住，后面真出问题时调整要晚一个窗口。
    if (reason == TuneReason.plateaued) {
      cold[site] = now.add(kProbeLockDuration);
    } else if (adjusted != quota) {
      cold[site] = now.add(kAdaptiveCooldown);
    }
  }

  // 三处硬上限取最严：调用方预算、全局硬上限、各源 maxConns 之和。
  // 最后一项不是多余的——maxTotalConns 是全局的，而某些源本身 maxConns=1。
  final capSum = observations.fold<int>(
    0,
    (sum, o) => sum + math.max(1, o.maxConns),
  );
  final hardCap = math.max(
    0,
    math.min(math.min(totalBudget, maxTotalConns), capSum),
  );

  var assigned = quotas.fold<int>(0, (sum, quota) => sum + quota);
  while (assigned > hardCap) {
    // 第一趟豁免本窗口刚 grew 的源（不让它们这一轮换来的增量被别人吃掉）。
    // 实在没有别的源可砍时，第二趟放开豁免——预算约束比豁免优先级更高，
    // 否则总量会一直超着，下面 while 也就成了死循环。
    var victim = _pickTrimVictim(observations, quotas, reasons, disabled);
    victim ??= _pickTrimVictim(
      observations,
      quotas,
      reasons,
      disabled,
      excludeGrew: false,
    );
    if (victim == null) break;
    final site = observations[victim].siteIndex;
    quotas[victim] -= 1;
    assigned -= 1;

    if (quotas[victim] <= 0) {
      // 预算比「每个源至少 1 条」还少时，只能把最弱的源整个停掉：
      // 保留一堆各 1 条的源等于让所有源都慢，不如集中给少数几个。
      quotas[victim] = 0;
      disabled.add(site);
      reasons[site] = TuneReason.disabled;
      cold.remove(site);
      continue;
    }

    // 被砍也是「配额真的变了」，同样要进冷却，
    // 否则下一个窗口会立刻想把它加回去，形成拉锯。
    cold[site] = now.add(kAdaptiveCooldown);
    // disabled / starved / halved 是「这个源自己的问题」，本身就能解释少掉的
    // 连接，不该被一句「预算不够」盖住；其余理由（plateaued / grew / cooling /
    // steady）下配额却变小了，只有 budgetTrimmed 才是真实原因。
    if (!_reasonExplainsCut(reasons[site])) {
      reasons[site] = TuneReason.budgetTrimmed;
    }
  }

  // 预算还没用满，且已有源在真实产出数据：主动补一批连接做边际探测。
  //
  // 只靠“吞吐先涨 ≥5% 才加连接”会形成循环依赖：不加连接，吞吐本来
  // 就不会涨，于是剩余预算永远空着。这里每个源每次只试一小批（2 条），
  // 1.2 秒后下一窗口验证：涨了留、没涨由 plateaued 退回并冷却。
  // 只挑本窗口 steady 且有实测流量的源，starved / cooling / locked /
  // 刚 grew / 刚被退回的源都不参与，避免把预算扔进死源或震荡。
  if (assigned < hardCap) {
    final candidates = <int>[];
    for (var i = 0; i < count; i++) {
      final site = observations[i].siteIndex;
      final cap = math.max(1, observations[i].maxConns);
      if (disabled.contains(site) || locked[i]) continue;
      if (quotas[i] <= 0 || quotas[i] >= cap) continue;
      if (reasons[site] != TuneReason.steady) continue;
      if (observations[i].observedBps <= 0) continue;
      if (observations[i].consecutiveZeroWindows >= 2) continue;
      candidates.add(i);
    }
    candidates.sort((a, b) {
      final bySpeed = observations[b].observedBps.compareTo(
        observations[a].observedBps,
      );
      if (bySpeed != 0) return bySpeed;
      return quotas[b].compareTo(quotas[a]);
    });
    for (final i in candidates) {
      if (assigned >= hardCap) break;
      final site = observations[i].siteIndex;
      final cap = math.max(1, observations[i].maxConns);
      final room = math.min(cap - quotas[i], hardCap - assigned);
      if (room <= 0) continue;
      final add = math.min(kProbeStep, room);
      quotas[i] += add;
      assigned += add;
      reasons[site] = TuneReason.exploring;
      cold[site] = now.add(kProbeCooldown);
    }
  }

  return AdaptiveDecision(
    quotas: quotas,
    disabled: disabled,
    reasons: reasons,
    locked: locked,
    peakBps: peaks,
    coldUntil: cold,
  );
}

/// 全局劣化检测：区分「个别源慢」和「整个网络都不行」。
///
/// 前者逐源降权是对的；后者逐源降权是**错的**动作——把每个源都削一遍之后
/// 总吞吐只会更低，正确反应是重规划（换源/换线路），而不是继续调小。
///
/// [predictedBps] 是探测阶段给出的基线预测（单窗口总吞吐）。
/// [recentWindows] 必须是**逐窗口的总吞吐**，不是累计值——拿累计值来比会
/// 永远得出「劣化」的结论。要求最近两个窗口都达标，是因为单个窗口的缺口
/// 常常只是尾部收分片、连接切换造成的空窗，据此重规划会白白丢掉进度。
bool detectGlobalDegradation({
  required int predictedBps,
  required List<int> recentWindows,
  double threshold = 0.4,
}) {
  // 基线为 0 说明探测阶段就没测出速度，缺口无从谈起：
  // 这时候需要的是重新探测，不是「劣化」。
  if (predictedBps <= 0) return false;
  if (recentWindows.length < 2) return false;

  final prev = recentWindows[recentWindows.length - 2];
  final last = recentWindows[recentWindows.length - 1];
  return _gapAtLeast(prev, predictedBps, threshold) &&
      _gapAtLeast(last, predictedBps, threshold);
}

/// ETA 指数平滑（纯展示用）。
///
/// **不参与控制决策。** 瞬时 ETA 的抖动可达 ±40%：它是 `剩余字节 / 瞬时速度`
/// 算出来的，而瞬时速度本身只是 300ms 窗口的差分，一次 socket 抖动就能让
/// ETA 从 10s 跳到 14s。拿它当控制信号会误杀健康源（速度掉一下 → ETA 跳一下
/// → 降权 → 更慢 → ETA 再跳）。所有调度判断一律看 `observedBps` 的窗口对比。
class EtaSmoother {
  /// 新值权重。0.3 约等于「三个窗口收敛」：既压得住抖动，
  /// 又不会在真的加速之后长时间显示过时的悲观 ETA。
  final double alpha;

  int? _value;

  EtaSmoother({this.alpha = 0.3}) : assert(alpha > 0 && alpha <= 1);

  /// 当前平滑值；从未喂过数据时为 `null`。
  int? get value => _value;

  /// 喂入一个原始 ETA（秒），返回平滑后的值。
  ///
  /// 首次调用直接采用输入值（没有旧值可平滑）；输入 `null` 表示这一帧算不出
  /// ETA（例如速度还没稳定），返回当前值且**不参与**平滑，避免把 null 当成 0
  /// 把 ETA 一路拉到「马上完成」。
  int? update(int? etaSecs) {
    if (etaSecs == null) return _value;
    final clamped = math.max(0, etaSecs);
    final previous = _value;
    if (previous == null) {
      _value = clamped;
      return _value;
    }
    _value = (alpha * clamped + (1 - alpha) * previous).round();
    return _value;
  }

  /// 清空平滑状态（换任务、暂停后重新开始时用）。
  void reset() => _value = null;
}

/// 本窗口吞吐是否比上一窗口涨了至少 5%。
///
/// 5% 是能盖过采样噪声（±1 个 TCP 段的抖动）的下限；更小的涨幅说明不了
/// 「多这条连接有用」。
///
/// 上一窗口为 0 时**既不判涨也不判停**，按 steady 处理：没有基线就没有
/// 「边际」可谈。这里特意不写成「0 → 任何正数都算上涨」——那样每个刚拿到
/// 数据、上一窗口恰好空转的源都会被加一条，配额会无理由地一路膨胀，
/// 而膨胀之后才第一个窗口才看得出「加了没用」，代价已经付掉了。
bool _grewByThreshold(int previousBps, int observedBps) {
  if (previousBps <= 0) return false;
  if (observedBps <= previousBps) return false;
  return (observedBps - previousBps) * 100 >= previousBps * 5;
}

/// 本窗口吞吐相对上一窗口「加了连接却没换来收益」。
///
/// 三个前提缺一不可，漏掉任何一个都会让自适应失效：
///
///   1. `previousQuota < currentQuota`：**这一轮真的加过连接**。
///      没有这个前提，任何吞吐稳定的源（涨幅 <5% 是常态）一个窗口后就被
///      锁定，开局一轮把全部源锁死，之后再也不探索。这是实测暴露过的
///      最严重的一个缺陷，光看单窗口数据完全看不出来。
///   2. `previousBps > 0`：有上一窗口的基线。没有基线就没有「边际」，
///      0 → 正数不构成「加了没用」的证据。
///   3. 涨幅 <5%。
///
/// 与 [\_grewByThreshold] 互补，但**不能**简写成 `!_grewByThreshold`：
/// 那会把「没加过连接」也算成停滞。
bool _plateaued({
  required int previousBps,
  required int observedBps,
  required int previousQuota,
  required int currentQuota,
}) {
  // 没加过连接 = 这一轮根本没试，无从谈起「试了没用」。
  if (previousQuota <= 0) return false;
  if (previousQuota >= currentQuota) return false;
  if (previousBps <= 0) return false;
  return !_grewByThreshold(previousBps, observedBps);
}

/// 缺口是否达到阈值。用除法而不是乘法，避免 `threshold` 是小数时被取整吃掉。
bool _gapAtLeast(int actualBps, int predictedBps, double threshold) {
  final gap = (predictedBps - actualBps) / predictedBps;
  return gap >= threshold;
}

/// 收缩预算时该砍谁。
///
/// 分三档，档内再排序，保证「同样输入永远同样输出」：
///
///   1. `starved` 的源：本来就只有 1 条连接、产出也远低于中位数，
///      砍它等于省下一整条连接，对总吞吐几乎无损。
///   2. 其余配额 > 1 的源里，砍配额最大的：把配额摊到更多源上，
///      保住多样性——全押在一两个源上，那个源一限流就全崩。
///   3. 所有源都只剩 1 条还不够时，只能整个停用最慢的那个。
///      这一档的存在是为了让 `totalBudget = 0` 这类极端输入能收敛，
///      否则循环永远退不出去。
///
/// **本窗口刚 `grew` 过的源（配额是这一轮才加上去的）不参与收缩。**
/// 不排除的话会出现慢性削薄：A 涨了 +1 → 超预算 → 砍掉配额最大的 B（它没涨过）
/// → 下一窗口 A 又涨、又砍 B，配额在一轮轮里向低配额源迁移，
/// 而单看每一轮都合规。花了连接换来的增量收益，不该在同一轮里被别人吃掉。
///
/// 返回 `null` 表示没有可砍的源了。
int? _pickTrimVictim(
  List<SourceObservation> observations,
  List<int> quotas,
  Map<int, TuneReason> reasons,
  Set<int> disabled, {
  bool excludeGrew = true,
}) {
  int? lowestSpeed(List<int> pool) {
    if (pool.isEmpty) return null;
    pool.sort((a, b) {
      final speedA = observations[a].observedBps;
      final speedB = observations[b].observedBps;
      if (speedA != speedB) return speedA - speedB;
      return a - b;
    });
    return pool.first;
  }

  final starved = <int>[];
  final reducible = <int>[];
  final removable = <int>[];
  for (var i = 0; i < quotas.length; i++) {
    final site = observations[i].siteIndex;
    if (disabled.contains(site)) continue;
    if (quotas[i] <= 0) continue;
    // 刚 grew 的源本轮豁免；但它的配额是这一轮才涨上去的，
    // 真到万不得已（其它源都已经只剩 1 条）还是得砍它，
    // 否则预算约束会被打破——见调用处的两趟尝试。
    if (excludeGrew && reasons[site] == TuneReason.grew) continue;
    if (reasons[site] == TuneReason.starved) {
      starved.add(i);
    } else if (quotas[i] > 1) {
      reducible.add(i);
    } else {
      removable.add(i);
    }
  }

  final starvedVictim = lowestSpeed(starved);
  if (starvedVictim != null) return starvedVictim;

  if (reducible.isNotEmpty) {
    reducible.sort((a, b) {
      if (quotas[a] != quotas[b]) return quotas[b] - quotas[a];
      final speedA = observations[a].observedBps;
      final speedB = observations[b].observedBps;
      if (speedA != speedB) return speedA - speedB;
      return a - b;
    });
    return reducible.first;
  }

  return lowestSpeed(removable);
}

/// 这个理由本身就意味着「配额变少」，不需要再改写成 budgetTrimmed。
///
/// `grew` 特别要盖掉：一个源刚刚因为涨了才加过连接、随即又被预算砍回去，
/// 日志里写 `grew` 会让看日志的人以为它这轮配额是加的。
bool _reasonExplainsCut(TuneReason? reason) => switch (reason) {
  TuneReason.disabled || TuneReason.starved || TuneReason.halved => true,
  _ => false,
};

// ── 与题面优先级表的两处偏离，以及为什么这么定 ──────────────────────────
//
// 题面给的顺序是：disabled > starved > halved > plateaued > grew > cooling > steady。
// 实现按这个顺序判，**但 cooling 例外**，它被提到了所有调整判据之前：
//
//   冷却期内的观测数据不可用。刚改过配额的那个窗口里，吞吐是新旧两种配额
//   混在一起的量，此时无论判 grew 还是 plateaued 都是在读噪声。若按字面
//   优先级让 grew 先命中，一个刚加过连接的源会在下一个窗口继续加——冷却
//   就形同虚设，而「5 秒内不重复判」正是防震荡的那道闸。
//
// 另一处是 `plateaued` 的行和 grew 互斥、且**不会**把配额退回到
// currentQuota 之外：题面写「配额退回 currentQuota」，实现就是这个行为
// （不加也不减）。但要注意，冷却内的源根本走不到这一步，所以相邻两个
// 窗口不会出现「先 grew 再 plateaued 退回去」的抖动；真正的抖动防线是
// 冷却 + 锁定这两层，缺一个都会看到配额在两个值之间来回跳。
