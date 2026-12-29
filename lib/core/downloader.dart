import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;

import 'adaptive_scheduler.dart';
import 'adaptive_timeout.dart';
import 'byte_range_set.dart';
import 'models.dart';
import 'probe.dart';
import 'request_coordinator.dart';
import 'resume_identity.dart';
import 'resume_store.dart';
import 'retry_policy.dart';
import 'scheduler.dart';
import 'storage_guard.dart';
import 'source_health.dart';
import 'steal_policy.dart';
import 'tail_policy.dart';

const int _maxAttempts = 9;
const int _maxSiteErrors = 4;
// 同一分片在同一个源上重试多少次后才换源。
//
// 旧实现只有一个「分片全局重试次数」（9 次），失败的分片又插回队首，
// 于是同一个坏源能反复抢到同一片，把 9 次机会全耗光，最后整场下载
// 直接失败。记下「谁在这片上失败过」并优先换源之后，单个坏源就拖不
// 垮整场下载了。
const int _maxSiteChunkAttempts = 3;
// 源退位后多久可以重新上场。
//
// 不立刻放回来是因为坏源往往还在限流/超时，立刻重试只是再失败一次；
// 但也不能太久，否则线路明明恢复了却白白空着名额。
const Duration _siteRetryDelay = Duration(seconds: 8);
// 候选池一次补测几个储备源。
const int _poolProbeBatch = 8;
// 两次后台补测之间的最小间隔。首批立即启动，后续轮次快速接上。
const Duration _poolProbeInterval = Duration(milliseconds: 250);
// 候选池里攒够几个「随时能顶」的源就停止补测。
const int _poolReadyTarget = 3;
// 储备源补测的样本大小：刚好够算出身份哈希。
const int _poolProbeBytes = 64 * 1024;
// 最多同时在跑的源数（初始计划 8 个，加上候选池顶上来的一些）。
const int _maxActiveSites = 12;
// 分片可以一直拆到这么小。结尾时连接数会从几十条掉到一两条，
// 靠「抢尾」把最后几个分片继续摊给所有空闲连接。
//
// 这个值必须足够小：实测下载 82MB 文件时会卡在 99.97%（剩 25KB）。
// 当时阈值是 16KB 且要求 remaining > 32KB，25KB 不满足，抢尾失效，
// 最后 25KB 只能由一条连接慢慢走，而它一旦停滞就要等 35 秒流超时，
// 于是整体就「卡住一会儿」。
const int _minTailPart = 4 * 1024;
const Duration _stallTimeout = Duration(seconds: 6);

// 一般路径上分片不再往下拆的下限。
//
// 拆分的意义是「把一份活分给更多连接并行下」。但每个分片都要先付一次
// RTT 拿响应头，这段时间连接不传数据：10MB 的片几乎无感，100KB 的片
// 要损失掉大半个请求时间。
//
// 旧实现没有这个下限，队列长度又被拆分本身喂满（取走一片、插回半片，
// 长度不变），于是「队列比连接数短」这个条件几乎永远成立，每个分片
// 都被反复对半切，一路切到几 KB。请求数因此翻十几倍、尾段全是碎请求
// ——正是「下载到最后越来越慢」的根源。
//
// 现在这个下限只在「活不够分」时才会被用到（见 [_takePart]）：那时把
// 分片切细确实能换来并行度，值这个请求往返。
const int _splitFloor = 16 * 1024;

/// 尾段预切分：进度到 90%（最后 10%）后，把剩余的大块切成 1MiB 段，
/// 让空闲连接直接从队列消费，不必等一条慢流慢慢磨完或等抢占 tick。
const int _tailPresplitSegment = 1024 * 1024;
// 一条分片流多久没有新字节就判定为停滞，主动放弃并让别的连接接手。
// 原来只靠 35 秒的整体超时，尾部只剩几十 KB 时等 35 秒太久了。
const Duration _sampleInterval = Duration(milliseconds: 300);

// 自适应调度的观测窗口长度：5 个采样 tick ≈ 1.5 秒。
//
// 窗口太短会被建连 RTT 与尾部收分片的空窗带偏（一条新连接要 50ms~1s 才
// 真正开始出数），太长则慢源要等到很久之后才被降权。1.5 秒是这两者的折中。
const int _adaptiveWindowTicks = 5;

/// 最多重规划多少轮。
///
/// 每一轮都在实际下载（不是重试），正常情况下第一轮就把队列下空，所以
/// 放大上限几乎没有副作用；它的作用只是防止主循环永不退出，以及给「某轮
/// 有源退出、剩余分片要后续轮次补」的大文件留足补救机会。
///
/// 曾经回到 4：那对「一轮=整场下载」的旧模型够用，但现在一轮的边界不再
/// 可预期（源可能中途被停用），4 轮会让几百片的大文件在源抖动时直接判失败。
const int _maxPasses = 64;

class _Part {
  final int chunk;
  final int start;

  /// 本片可写到哪个字节（含）。结尾时会被别的线程「抢尾」往下压。
  int end;

  /// 已连续落盘的字节数，从 start 起算；只有 writeFrom 成功后才推进。
  int written = 0;

  /// 当前正在下载它的源下标（用于判断该连接是否停滞）。
  int ownerSite = -1;

  /// 这个分片最后一次收到新字节的时间，用于判断它是否已经停滞。
  DateTime lastProgressAt = DateTime.now();

  /// 当前请求开始时的位置与时间，用于估算这条连接的真实吞吐。
  DateTime requestStartedAt = DateTime.now();
  int requestStartWritten = 0;
  int requestReceived = 0;

  /// 当前这次请求是否已经收到响应头。用来区分「连响应头都没有的
  /// 黑洞请求」和「响应头已到、首包体较慢但健康的请求」。
  bool gotResponseHeaders = false;

  _Part(this.chunk, this.start, this.end);

  int get length => end - start + 1;
  int get remaining => end - start - written + 1;

  /// 还没写的那段是否够长，值得再对半切给空闲线程。
  ///
  /// 下限是 [_splitFloor] 而不是「越小越好」：切得太碎之后，每个分片
  /// 都要重新付一次请求往返，尾段会因此反而更慢。
  bool get canSplit => remaining > 2 * _splitFloor;

  /// 抢尾时的可拆阈值，比 [canSplit] 宽松得多。
  ///
  /// 走到抢尾这一步说明已经没有别的活可干了，剩下的字节宁可切碎一点，
  /// 也要让所有空闲连接一起下——多发几个请求，总比一条连接慢慢磨强。
  bool get canStealTail => remaining > 2 * _minTailPart;

  /// 这一片被「重复下载」抢过几次。
  ///
  /// 与 canSplit 抢尾不同：抢尾是把 [end] 压下来、各自下不同的段，
  /// 两边不重叠。这里记的是**同一段被两个连接同时下**的次数，
  /// 用来防止反复复制同一个卡住的分片。
  int stealAttempts = 0;
}

class DownloadResult {
  final bool success;
  final bool cancelled;
  final String? error;
  final String destPath;
  final String filename;
  final int total;
  final int elapsedMs;
  final String? sha256;
  final String? expectedSha256;
  final int averageSpeedBps;
  final List<SiteProgress> sites;

  /// 是否与 GitHub 官方 digest 比对通过。
  final bool shaVerified;

  /// 本地算出的 SHA-256 与官方 digest 不一致。
  ///
  /// 单独标出来是给命令行用的：这种情况要返回「校验失败」的退出码，
  /// 与普通的网络 / 分片失败区分开，脚本才能决定是重试还是报警。
  final bool shaMismatch;

  /// 用户主动跳过最终哈希；文件完整保留，但不能标记为已校验。
  final bool verificationSkipped;

  /// SHA 不匹配后保留下来的证据文件；正式目标路径不再指向它。
  final String? isolatedPath;

  /// 实际计算出的摘要（与 [sha256] 相同），便于结果消费者直接展示。
  String? get actualSha256 => sha256;

  /// 本次任务实际使用过的来源 id，而不只是显示名称（含 ip-* 源）。
  final List<String> sourceIds;

  /// 下载前空间/权限预检结果；null 表示未执行或无法查询。
  final StorageCheck? storageCheck;

  /// 有来源忽略 Range、只能整份顺序读取时为 true。
  final bool rangeResumeUnsupported;

  /// 可直接 JSON 编码的轻量运行指标；只包含数量、字节和毫秒数。
  final Map<String, Object?> metrics;

  const DownloadResult({
    required this.success,
    required this.cancelled,
    this.error,
    required this.destPath,
    required this.filename,
    required this.total,
    required this.elapsedMs,
    this.sha256,
    this.expectedSha256,
    required this.averageSpeedBps,
    required this.sites,
    this.shaVerified = false,
    this.shaMismatch = false,
    this.verificationSkipped = false,
    this.isolatedPath,
    this.sourceIds = const [],
    this.storageCheck,
    this.rangeResumeUnsupported = false,
    this.metrics = const {},
  });
}

class _PauseSignal implements Exception {}

class _AbortSignal implements Exception {}

class _ChunkFailure implements Exception {
  final String message;
  final DownloadFailureKind kind;
  final Duration? retryAfter;
  final bool fatalTask;

  _ChunkFailure(
    this.message, {
    this.kind = DownloadFailureKind.unknown,
    this.retryAfter,
    this.fatalTask = false,
  });
  @override
  String toString() => message;
}

class AsyncMutex {
  bool _locked = false;
  final List<Completer<void>> _waiters = [];

  int get waitingLength => _waiters.length;

  Future<T> run<T>(Future<T> Function() action) async {
    if (_locked) {
      final waiter = Completer<void>();
      _waiters.add(waiter);
      await waiter.future;
    }
    _locked = true;
    try {
      return await action();
    } finally {
      if (_waiters.isNotEmpty) {
        _waiters.removeAt(0).complete();
      } else {
        _locked = false;
      }
    }
  }
}

class _WorkerState {
  final int siteIndex;
  final SiteAllocation site;
  int activeChunk = -1;
  int activeWritten = 0;
  int currentStart = 0;

  _WorkerState(this.siteIndex, this.site);

  int get written => activeWritten;
}

/// 一个连接槽位。
///
/// 槽位与「源」是解耦的：槽位长期存在，绑定到哪个源由当前配额决定。
///
/// 旧模型是「每个源起 N 个 worker」，配额一变就得把 worker 全部拆掉
/// 重建，于是配额调整只能落在轮次边界（队列排空）——整场下载里几乎
/// 只生效一次，「后期降速」正是在这段冻结期里发生的。槽位模型让配额
/// 可以随时调整：正在下分片的槽位下完这一片就换绑定。
class _Slot {
  final int index;

  /// 当前绑定的源下标，-1 表示未绑定。
  int siteIndex = -1;

  /// 正在下载中。重新分配绑定时不能动正在跑的槽位。
  bool busy = false;

  _Slot(this.index);
}

/// 一次「重复下载」：某个连接正在把一段数据重新下一遍。
///
/// 与抢尾的区别：抢尾是把 [end] 压下来、两边下**不同**的段；
/// 这里是两边下**同一**段，谁先完成算谁的，输的一方丢缓冲。
class _DuplicateRun {
  final _Part target;

  /// 输掉/取消时置为 true，下载循环看到就立刻收手。
  bool cancelled = false;

  /// 这一份已经下了多少字节。
  int written = 0;

  /// 发起时预留的请求流量，防止多个异步复制同时越过预算。
  int reservedBytes = 0;

  _DuplicateRun(this.target);
}

/// 一轮内的抢占状态机。
///
/// 放在独立对象里，是为了让「什么时候抢、抢几个、抢完怎么收」这三件事
/// 集中在一处，而不是散在 worker 循环里。
class _StealContext {
  final StealPolicy policy;
  final TailCostPolicy tailCostPolicy;
  final int Function() totalMissingBytes;

  /// 给定持有者所在源，返回另一条源上当前可用的最快速度；没有其它源时为 0。
  final int Function(int ownerSite) helperSpeedFor;

  /// 正在重复下载的那些分片。
  final Map<int, List<_DuplicateRun>> runs = {};

  /// 已发起、尚未结束的复制请求所预留的流量。
  int reservedDuplicateBytes = 0;

  /// 上一轮判据用的快照时间，控制检查频率。
  DateTime lastCheck = DateTime.fromMillisecondsSinceEpoch(0);

  /// 检查间隔。
  ///
  /// 原来定 3 秒，实测发现**小文件在 1 秒内就下完了**，判据一次都没跑到，
  /// 抢占等于没启用。现在改成 700ms：慢源停滞本来也要 8 秒才判定，
  /// 700ms 的检查频率足够在小文件上抓到机会，又不会密到反复空转
  /// （每次检查只是遍历在途分片，开销很小）。
  static const checkInterval = Duration(milliseconds: 700);

  _StealContext({
    required this.policy,
    required this.tailCostPolicy,
    required this.totalMissingBytes,
    required this.helperSpeedFor,
  });

  int duplicateCountFor(int chunk) => runs[chunk]?.length ?? 0;

  /// 这个分片是否已经有正在跑的重复下载。
  ///
  /// 抢尾（[_stealTail]）与重复下载写的是同一段数据：重复下载在飞时再让
  /// 空闲连接把同一片对半切走，只会把同一段带宽传两三遍，还把收尾拖到
  /// 最后一份重复请求结束。有此标记时抢尾直接跳过这片。
  bool hasActiveRun(int chunk) {
    final list = runs[chunk];
    return list != null && list.any((r) => !r.cancelled);
  }

  bool reserve(_DuplicateRun run, {bool urgent = false}) {
    final remaining = math.max(0, run.target.remaining);
    if (!tailCostPolicy.canSpendDuplicate(
      remainingBytes: remaining,
      duplicateCount: duplicateCountFor(run.target.chunk),
      outstandingDuplicateBytes: reservedDuplicateBytes,
      totalMissingBytes: totalMissingBytes(),
      urgentSlowHolder: urgent,
      maxUrgentBytes: policy.maxSlowStealBytes,
    )) {
      return false;
    }
    run.reservedBytes = remaining;
    reservedDuplicateBytes += remaining;
    return true;
  }

  void release(_DuplicateRun run) {
    if (run.reservedBytes <= 0) return;
    reservedDuplicateBytes = math.max(
      0,
      reservedDuplicateBytes - run.reservedBytes,
    );
    run.reservedBytes = 0;
  }

  int get activeCount {
    var n = 0;
    for (final list in runs.values) {
      n += list.where((r) => !r.cancelled).length;
    }
    return n;
  }

  /// 取消所有还在跑的重复下载，返回仍然活跃的数量（0）。
  int cancelAll() {
    for (final list in runs.values) {
      for (final run in list) {
        run.cancelled = true;
      }
    }
    runs.clear();
    return 0;
  }

  /// 从候选里挑出这次该抢的分片。
  ///
  /// [inFlight] 是当前正在下载的分片，[now] 用来算闲置时长。
  List<_DuplicateRun> pick(
    Iterable<_Part> inFlight, {
    required int idleWorkers,
    required DateTime now,
  }) {
    if (now.difference(lastCheck) < checkInterval) return const [];
    lastCheck = now;

    final candidates = <StealCandidate>[];
    for (final part in inFlight) {
      if (part.remaining <= 0) continue;
      final elapsedMs = now.difference(part.requestStartedAt).inMilliseconds;
      final holderBps = elapsedMs >= 250 && part.requestReceived > 0
          ? (part.requestReceived * 1000 / elapsedMs).round()
          : 0;
      candidates.add(
        StealCandidate(
          chunk: part.chunk,
          remaining: part.remaining,
          idleFor: now.difference(part.lastProgressAt),
          steals: part.stealAttempts,
          inFlight: true,
          holderBps: holderBps,
          helperBps: helperSpeedFor(part.ownerSite),
        ),
      );
    }
    if (candidates.isEmpty) return const [];

    final decision = planSteals(
      candidates: candidates,
      idleWorkers: idleWorkers,
      activeSteals: activeCount,
      policy: policy,
    );
    if (decision.isEmpty) return const [];

    final byChunk = {for (final p in inFlight) p.chunk: p};
    final created = <_DuplicateRun>[];
    for (final chunk in decision.targets) {
      final part = byChunk[chunk];
      if (part == null) continue;
      // 同一个分片已经在被抢了，不再叠一份
      final existing = runs[chunk];
      if (existing != null && existing.any((r) => !r.cancelled)) continue;
      final run = _DuplicateRun(part);
      final reason = decision.reasons[chunk];
      final urgent =
          reason == StealReason.slowHolder ||
          (reason == StealReason.stalled &&
              part.remaining > policy.maxStealBytes);
      if (!reserve(run, urgent: urgent)) continue;
      (runs[chunk] ??= []).add(run);
      part.stealAttempts += 1;
      created.add(run);
    }
    return created;
  }

  /// 一份重复下载结束了，从记录里摘掉。
  void finish(int chunk, _DuplicateRun run) {
    release(run);
    final list = runs[chunk];
    if (list == null) return;
    list.remove(run);
    if (list.isEmpty) runs.remove(chunk);
  }
}

/// 抢占监管者。
///
/// 存在的理由是实测暴露的一个设计缺陷：如果抢占只由「闲着的 worker」
/// 发起，那么在 12 条连接对应几十个分片的正常场景里，worker 几乎从不
/// 空闲——`_claimDuplicate()` 一次都等不到机会，整个抢占机制等于没启用
/// （端到端测试里 24MB 文件跑完，重复下载 0 次）。
///
/// 所以改成一个独立的定时器：它不参与分片分配，只负责周期性地看
/// 「谁一直慢」，然后用**自己新开的连接**把那段重复拉一遍。
/// 这样即使所有 worker 都在忙，慢源那一小段也有人来帮。
class _StealSupervisor {
  final DownloadJob _job;
  final _StealContext _ctx;
  Timer? _timer;

  /// 所有仍在飞的重复下载。[stop] 必须逐个等待它们结束，否则主流程随后
  /// `_raf.closeSync()` 会和正在进行的写入撞上
  /// `FileSystemException: An async operation is currently pending`。
  final Set<Future<void>> _inflight = {};

  _StealSupervisor(this._job, this._ctx);

  void start() {
    _timer?.cancel();
    _timer = Timer.periodic(_StealContext.checkInterval, (_) => _tick());
  }

  /// 停止抢占，并等到所有在手的重复下载真正结束。
  ///
  /// 调用方紧接着就会关文件句柄，所以这里不能只是取消计时器。先把所有
  /// run 标成 cancelled，让等待响应/流的任务在下一个数据块就收手，再统一
  /// 等待；不然已完成的 pass 会被一个慢重复下载多拖十几秒。
  Future<void> stop() async {
    _timer?.cancel();
    _timer = null;
    _ctx.cancelAll();
    final pending = List<Future<void>>.of(_inflight);
    for (final future in pending) {
      try {
        await future;
      } catch (_) {}
    }
    _inflight.clear();
  }

  void _tick() {
    if (_job._abort || _job._cancelled || _job._paused) return;
    if (_job._client == null || _job._raf == null) return;

    final idle = _job._idleDuplicateSlots();
    if (idle <= 0) return;

    final runs = _ctx.pick(
      _job._inFlight,
      idleWorkers: idle,
      now: DateTime.now(),
    );
    if (runs.isEmpty) return;

    // 并发启动到 maxConcurrentSteals：每个 run 自己独立执行，不再串行等待
    // 上一份整段下完；完成一个就释放一个名额，由后续 tick 继续补位。
    for (final run in runs) {
      late final Future<void> future;
      future = _job
          ._runDuplicateFromSupervisor(run)
          .whenComplete(() => _inflight.remove(future))
          .catchError((Object _) {});
      _inflight.add(future);
    }
  }
}

/// 最终 SHA 计算的可注入签名；实现需通过 [onCancelReady] 注册取消动作。
typedef DownloadVerifier = Future<String> Function(
  String path, {
  required void Function(int bytes, int speedBps, int? etaSecs) onProgress,
  required void Function(void Function() cancel) onCancelReady,
});

/// 测试 verifier 可用它模拟真实 SHA Isolate 被取消的终态。
@visibleForTesting
Exception verificationCancelledException() => const _VerificationCancelled();

class DownloadJob {
  final String taskId;
  final ParsedUrl parsed;
  final ProbeReport report;
  final String destPath;

  /// 本任务当前分到的连接配额。控制器会在任务增减/暂停时动态再分配，
  /// 通过 [updateMaxConnections] 热更新，不必重建任务。
  int maxConnections;
  final bool verifySha;
  final void Function(DownloadSnapshot snapshot) onUpdate;

  /// 抢占策略。默认值保守，由调用方按需要换（例如命令行可以用 aggressive）。
  final StealPolicy stealPolicy;
  final TailCostPolicy tailCostPolicy;

  /// 断点续传状态写到哪里：Windows 注入注册表实现，其他平台用默认的文件实现。
  final ResumeStore resumeStore;

  /// 可选的任务级 HTTP 客户端工厂。IP 桥接可在每个新建 client 上安装
  /// connectionFactory；client 的生命周期仍归本任务，关闭它不会关闭桥接。
  final HttpClient Function()? clientFactory;

  /// 空间查询可注入，便于纯逻辑和下载前预检测试。
  final Future<int?> Function(String path)? availableSpaceQuery;

  /// 仅用于确定性校验取消/异常测试。
  @visibleForTesting
  final DownloadVerifier? verifierOverride;

  final Stopwatch _clock = Stopwatch();
  HttpClient? _client;
  RandomAccessFile? _raf;
  final AsyncMutex _writeMutex = AsyncMutex();

  /// 当前这一轮的抢占执行器；轮次之间为 null。
  _StealContext? _stealCtx;

  int _total = 0;
  int _chunkSize = 0;
  int _chunkCount = 0;
  int _completedBytes = 0;

  /// 已从网络收到、已进入写缓冲但还没落盘的字节数。
  ///
  /// 展示用的进度/速度 = [_completedBytes] + [_bufferedBytes]，与网络接收
  /// 口径一致，不会因为 1MB 写缓冲而阶梯跳变；断点续传仍只认 [_completedBytes]。
  int _bufferedBytes = 0;
  int _instantSpeed = 0;
  final List<int> _speedDeltas = [];
  int _initialCompletedBytes = 0;
  int _sessionBytes = 0;
  List<int> _chunkMap = [];
  final Set<int> _completedChunkSet = {};
  final List<int> _chunkDoneBytes = [];

  /// 已成功写入目标文件的绝对字节区间。
  ///
  /// 与 [_completedBytes] 不同，这里保存的是可恢复的实际位置，不受界面
  /// 进度累计口径影响。定时刷盘后，这些区间会进入续传 JSON 的 `ranges`。
  final ByteRangeSet _committedRanges = ByteRangeSet();

  /// 已经完成 flush、可以安全写入 sidecar 的区间副本。
  ByteRangeSet _flushedRanges = ByteRangeSet();

  /// 本次启动从旧状态恢复的覆盖字节数，用于诊断重复下载量。
  int _resumedBytes = 0;
  int get resumedBytes => _resumedBytes;

  /// 恢复时无法取得足够的远端版本证据。仅用于提示，不代表文件已损坏。
  String? _resumeWarning;
  String? get resumeWarning => _resumeWarning;

  /// 上一轮 [_loadResume] 因分片尺寸变化而迁移出的已完成分片数。
  ///
  /// 只在迁移路径上被赋值，用来给调用方留一个可观测的痕迹：大于 0 就说明
  /// 这次下载确实复用了旧布局下已下完的数据，而不是从头开始。要显示给用户
  /// 还得改 DownloadSnapshot（models.dart），那一层的代价大于收益，所以这里
  /// 只暴露一个只读计数。
  int _migratedChunks = 0;
  int get migratedChunks => _migratedChunks;

  final List<_Part> _queue = [];

  /// 正在被某个线程下载的分片，结尾时供空闲线程「抢尾」。
  final Set<_Part> _inFlight = {};
  final List<int> _attempts = [];

  /// 每个源累计写入的字节数（连续计数，不是分片完成时才更新）。
  ///
  /// 为什么不能直接用 SiteProgress.bytes：那个数只在**一个分片下完**时才
  /// 增长。一个 1MB 的分片在慢镜像上要好几秒，采样窗口只有 1.5 秒——
  /// 于是源看起来「整整三个窗口零吞吐」，被判成死源停用掉。
  ///
  /// 这不是理论问题：自适应配权改成窗口级之后，这个误判会真实发生，
  /// 表现是慢源被反复停用 10 秒、下载速度掉到只剩一条连接。
  ///
  /// 按写入块连续计数才是真实吞吐：窗口里有字节就有字节。
  final Map<int, int> _siteBytes = {};

  /// 每个源从网络实际收到的字节数（每读到一块就累加）。
  ///
  /// 自适应窗口只有 1.5 秒，而 [_siteBytes] 是在 [_writeAt] 里累加的；
  /// 分片写入以 1MB 为缓冲阈值，分片本身通常就有 1MB 甚至更大，所以一个
  /// 新加的连接要等整片下完才会反映到 [_siteBytes]。若拿它做窗口观测，
  /// 试探加连接后的第一个窗口看到的仍是旧吞吐，会被误判成 plateau 并
  /// 立刻回退。这里按网络读取连续计数，让窗口看到真实吞吐。
  final Map<int, int> _siteRecvBytes = {};

  /// 每个源当前在途的分片数。
  ///
  /// 用来区分「这个源不传数据」和「这个源根本没活干」。尾段时分片
  /// 不够分，所有源都会闲着——把「闲着」当成「停滞」，于是最后几十
  /// KB 之前所有源就被判停用，下载再也收不了尾。
  final Map<int, int> _siteInFlight = {};

  /// 本窗口内每个源拿到过分片的次数（窗口结算后清零）。
  ///
  /// 窗口里一次都没拿到过分片的源，说明它这一窗没有活干，而不是它
  /// 传不出数据。
  final Map<int, int> _siteAssigned = {};

  final List<SiteAllocation> _sites = [];
  final List<SiteProgress> _siteProgress = [];
  final Map<int, SiteProgress> _progressByIndex = {};
  final Map<int, int> _passErrors = {};

  // ── 自适应调度（lib/core/adaptive_scheduler.dart）的状态 ────────────────
  //
  // 引擎本身不持有跨窗口记忆（纯函数）：locked / peakBps / coldUntil 都必须
  // 由调用方存回去。这里的分工是：
  //
  //   * 采样 timer 只**采集**观测（窗口字节数、窗口吞吐、连续零字节窗口数），
  //     **不做决策**——timer 改不了正在跑的 worker，在那里改配额只会让
  //     「账面上的配额」和「实际在跑的连接数」脱节。
  //   * 决策在每个观测窗口结算之后做（[_replan]）：槽位在分片边界换绑定，
  //     所以「账面配额」与「实际连接数」最多差一个分片的距离。
  final Map<int, int> _windowBytes = {};
  final Map<int, int> _windowBps = {};
  final Map<int, int> _prevWindowBps = {};
  final Map<int, int> _prevQuota = {};

  final Map<int, int> _zeroStreak = {};
  final Map<int, int> _peakBps = {};
  final Map<int, bool> _locked = {};
  final Map<int, DateTime> _coldUntil = {};
  final List<int> _recentWindowTotals = [];
  int _windowTicks = 0;
  int _windowStartMs = 0;

  /// 全局劣化标志：只观测、不自动处理。
  ///
  /// 连续两个窗口总吞吐都只有探测预测的 60% 以下，说明是「整体网络不行」
  /// 而不是某个源慢。这时候逐源降权是错的动作（把每个源都削一遍总吞吐
  /// 只会更低），正确反应是重规划（换源 / 换线路）。但重探测是真正的网络
  /// IO（数秒、要换站点列表），属于上层（AppController / CLI）的决策，
  /// 下载器只把信号吐出来，不自己发起。
  bool _globalDegraded = false;

  /// 只读观测：上层可据此提示「网络整体变慢，建议重新探测」。
  bool get globalDegraded => _globalDegraded;

  // ── 槽位池（连接名额与源解耦） ──────────────────────────────────────
  //
  // 槽位数量 = 本场的连接预算。每个槽位在每一轮「找活 → 绑源 → 下分片」
  // 之间自由流动，绑定哪个源由 [_targetQuota] 决定。
  //
  // 这样配额就能在运行期随时改：引擎算出新配额 → 槽位下完当前分片就
  // 换绑定。旧模型必须等整轮队列排空才能重配，等于整场下载都在用开局的
  // 那份配额，源之间的速度差在后期会被固化下来。
  List<_Slot> _slots = [];
  int _slotBudget = 1;
  bool _passActive = false;
  List<Future<void>> _passWorkers = [];

  /// 动态调整本任务的连接配额。
  ///
  /// 增加时补建空闲槽位并立即重新分配；减少时只收缩配额，正在传输的
  /// 分片不打断，它们结束后槽位自然闲置或改绑到别的源。
  void updateMaxConnections(int quota) {
    final next = math.max(1, quota);
    if (next == maxConnections) return;
    maxConnections = next;
    if (!_running || report.plan.singleStream) return;
    _slotBudget = next;
    if (_passActive && next > _slots.length) {
      _spawnSlotsTo(next);
    }
    _replan();
    if (_workScarce) {
      // 尾段沿用旧总配额时，新增的配额也要分下去，否则新槽位没源可绑。
      var assigned = _targetQuota.values.fold<int>(0, (a, b) => a + b);
      if (assigned < next) {
        final live = <int>[
          for (var i = 0; i < _sites.length; i++)
            if (!_siteDisabled.contains(i)) i,
        ]..sort((a, b) => _siteRank(b).compareTo(_siteRank(a)));
        var cursor = 0;
        while (assigned < next && live.isNotEmpty) {
          final index = live[cursor % live.length];
          _targetQuota[index] = (_targetQuota[index] ?? 0) + 1;
          assigned++;
          cursor++;
        }
      }
      _rebindSlots();
    }
  }

  void _spawnSlotsTo(int target) {
    while (_slots.length < target) {
      final slot = _Slot(_slots.length);
      _slots.add(slot);
      if (_passActive) {
        _passWorkers.add(_slotLoop(slot));
      }
    }
  }

  /// 每个源当前应该分到的连接数（源下标 → 连接数）。
  final Map<int, int> _targetQuota = {};

  /// 每个源当前已经绑定的槽位数。
  final Map<int, int> _siteBound = {};

  /// 当前被停用的源（错误退位或引擎停用）。
  final Set<int> _siteDisabled = {};

  /// 停用解除的时间。源退位不是永久的：线路会恢复，永久排除等于让这个
  /// 源本次下载再也上不了场。
  final Map<int, DateTime> _siteDisabledUntil = {};

  /// 分片 → 源 → 在这个分片上失败过几次。用于错源回避。
  ///
  /// 既是「谁在这片上不行」的名单，也是次数统计：同一个源失败够多次
  /// 之后就不再往它身上派这片了。
  final Map<int, Map<int, int>> _chunkSiteFailures = {};

  /// 已经被判定为「当前所有源都下不动」的分片。
  ///
  /// 这些分片不立刻让整场下载失败：候选池里可能还有没试过的源，换一个
  /// 说不定就成了。真的没有替补时才在收尾阶段报错。
  final Set<int> _poisonedChunks = {};

  /// 毒化分片被救回时的候选池启用计数（用来判断「有没有新源进来过」）。
  int _poisonRescueMark = 0;

  // ── 候选池 ─────────────────────────────────────────────────────────
  //
  // 「开局没被启用的那一部分」在这里变成可执行的东西：
  //   * ready：已测且通过首段校验，启用不需要任何额外网络往返；
  //   * standby：没测过的长尾 / 实验源，下载过程中后台补测；
  //   * rejected：测过但失败或内容对不上，永远不再考虑。
  final List<PoolCandidate> _poolReady = [];
  final List<PoolCandidate> _poolStandby = [];
  final List<PoolCandidate> _poolRejected = [];

  /// 本次下载期间由候选池顶上来的次数。
  int _promotedCount = 0;

  /// 后台补测是否正在进行。
  bool _poolProbeRunning = false;

  /// 上一次后台补测的时间。
  DateTime _lastPoolProbe = DateTime.fromMillisecondsSinceEpoch(0);

  /// 本次下载已经发起过多少次「重复下载」（抢占）。
  int _stealRuns = 0;

  /// 已经重配过多少个窗口。
  ///
  /// 用来定期给「被锁定」的源一次重新试探的机会：锁定是「加了连接没换来
  /// 吞吐就别再加」的临时结论，不是判死刑。线路、限流策略、时段都可能
  /// 变了，隔一阵再试一次才不至于让一个其实已经变快的源永远缩在一条
  /// 连接上。
  int _replanCount = 0;

  /// ETA 指数平滑，只用于展示（见 _emit）。
  final EtaSmoother _etaSmoother = EtaSmoother();

  int _duplicateBytes = 0;
  int _networkBytes = 0;
  int _writeWaitMs = 0;
  int _retryCount = 0;
  int _sourceSwitchCount = 0;
  int _rangeRequests = 0;
  int _hashVerifyMs = 0;
  int _tailMs = 0;
  int _writeDepthMax = 0;
  final Stopwatch _tailWatch = Stopwatch();
  bool _tailStarted = false;
  StorageCheck? _storageCheck;
  int _lastSampleBytes = 0;
  int _currentSpeed = 0;
  Timer? _sampleTimer;

  bool _paused = false;
  bool _abort = false;
  bool _cancelled = false;
  String? _fatalError;
  bool _verifying = false;
  bool _verifyCancelled = false;
  int _verifiedBytes = 0;
  int _verifySpeedBps = 0;
  int? _verifyEtaSecs;
  void Function()? _cancelHashOperation;
  bool _shaVerified = false;
  bool _resumeActive = false;
  final RetryPolicy _retryPolicy = RetryPolicy();
  final RequestCoordinator _requestCoordinator = sharedRequestCoordinator;
  final StorageGuard _storageGuard = const StorageGuard();
  final Map<int, AdaptiveTimeoutPolicy> _timeoutsBySite = {};
  final Set<String> _usedSourceIds = {};
  String? _isolatedPath;
  Timer? _sidecarTimer;
  Future<void> _sidecarPending = Future<void>.value();
  DateTime _lastSidecarWrite = DateTime.fromMillisecondsSinceEpoch(0);
  _PipelineHasher? _hashPipeline;

  void _startPipelineHash() {
    if (!verifySha || verifierOverride != null || _total <= 0) return;
    if (_hashPipeline != null) return;
    final pipeline = _PipelineHasher(destPath, _total);
    _hashPipeline = pipeline;
    unawaited(pipeline.start());
    pipeline.updateRanges(_committedRanges);
  }

  DownloadJob({
    required this.taskId,
    required this.parsed,
    required this.report,
    required this.destPath,
    required this.maxConnections,
    required this.verifySha,
    required this.onUpdate,
    this.resumeStore = const FileResumeStore(),
    this.stealPolicy = const StealPolicy(),
    this.tailCostPolicy = const TailCostPolicy(),
    this.clientFactory,
    this.availableSpaceQuery,
    @visibleForTesting this.verifierOverride,
  });

  bool get isPaused => _paused;
  bool get running => _running;
  bool _running = false;

  void pause() {
    if (!_running) return;
    _paused = true;
    // 暂停时一定要把数据真正刷盘，保证用户关掉应用后还能稳定续传。
    unawaited(_flushAndPersist());
    _emit(DownloadPhase.paused);
  }

  void resume() {
    if (!_running || !_paused) return;
    _paused = false;
    _emit(DownloadPhase.downloading);
  }

  void cancel() {
    if (!_running) return;
    _cancelled = true;
    _abort = true;
    _verifyCancelled = true;
    _cancelHashOperation?.call();
    try {
      _client?.close(force: true);
    } catch (_) {}
    _emit(DownloadPhase.cancelled);
  }

  /// 只停止最终哈希读取，不删除已经完整下载的文件。
  void cancelVerification() {
    if (!_running || !_verifying) return;
    _verifyCancelled = true;
    _cancelHashOperation?.call();
    _emit(DownloadPhase.verifying);
  }

  Future<DownloadResult> run() async {
    _running = true;
    _verifyCancelled = false;
    _verifying = false;
    _verifiedBytes = 0;
    _verifySpeedBps = 0;
    _verifyEtaSecs = null;
    _cancelHashOperation = null;
    _shaVerified = false;
    _clock.start();
    // 每次新 job 都清空自适应引擎的跨窗口记忆。
    //
    // 尤其是 `_locked`：引擎文档写明「一旦置真就一直保留，解除是调用方的
    // 责任」。上一次下载把某个源锁死（加了连接没换来吞吐）不该影响这一次——
    // 线路、限流策略、时间段可能全变了。不清空的话该源永久退出探索，
    // 之后只会被减半/降权，不会再加连接。
    _locked.clear();
    _peakBps.clear();
    _coldUntil.clear();
    _zeroStreak.clear();
    _windowBps.clear();
    _prevWindowBps.clear();
    _prevQuota.clear();
    _windowBytes.clear();
    _siteBytes.clear();
    _siteRecvBytes.clear();
    _siteInFlight.clear();
    _siteAssigned.clear();
    _recentWindowTotals.clear();
    _stealRuns = 0;
    _globalDegraded = false;
    _windowTicks = 0;
    _etaSmoother.reset();
    _usedSourceIds.clear();
    _timeoutsBySite.clear();
    _isolatedPath = null;
    _networkBytes = 0;
    _bufferedBytes = 0;
    _instantSpeed = 0;
    _speedDeltas.clear();
    _duplicateBytes = 0;
    _writeWaitMs = 0;
    _retryCount = 0;
    _sourceSwitchCount = 0;
    _rangeRequests = 0;
    _hashVerifyMs = 0;
    _tailMs = 0;
    _writeDepthMax = 0;
    _tailWatch.reset();
    _tailStarted = false;
    _usedSourceIds.clear();

    // 槽位与候选池是每场下载独有的，不能跨场沿用。
    _slots = [];
    _passWorkers = [];
    _passActive = false;
    _targetQuota.clear();
    _siteBound.clear();
    _siteDisabled.clear();
    _siteDisabledUntil.clear();
    _chunkSiteFailures.clear();
    _poisonedChunks.clear();
    _poisonRescueMark = 0;
    _poolReady.clear();
    _poolStandby.clear();
    _poolRejected.clear();
    _promotedCount = 0;
    _poolProbeRunning = false;
    _lastPoolProbe = DateTime.fromMillisecondsSinceEpoch(0);
    _replanCount = 0;

    final plan = report.plan;
    _total = report.totalSize ?? 0;
    _chunkSize = plan.chunkSize;
    _chunkCount = plan.chunkCount;
    _sites.addAll(plan.sites);
    _chunkMap = List<int>.filled(_chunkCount, 0);
    _chunkDoneBytes
      ..clear()
      ..addAll(List<int>.filled(_chunkCount, 0));
    _attempts.addAll(List<int>.filled(_chunkCount, 0));
    for (var i = 0; i < _sites.length; i++) {
      final progress = SiteProgress(
        id: _sites[i].id,
        name: _sites[i].name,
        lane: _sites[i].lane,
        connections: _sites[i].connections,
      );
      _siteProgress.add(progress);
      _progressByIndex[i] = progress;
      // 开局的配额就是探测阶段算出来的那一份，之后由自适应引擎随时改。
      _targetQuota[i] = _sites[i].connections;
    }
    _initPool();

    _emit(DownloadPhase.downloading);

    try {
      if (_total > 0) {
        var existingBytes = 0;
        final existing = File(destPath);
        if (await existing.exists()) {
          existingBytes = await existing.length();
        }
        _storageCheck = await _storageGuard.preflightDownload(
          destinationPath: destPath,
          requiredBytes: math.max(0, _total - existingBytes),
          query: availableSpaceQuery,
        );
        if (_storageCheck!.issue == StorageIssue.insufficientSpace) {
          final message = _storageCheck!.userMessage;
          _fatalError = message;
          _emit(DownloadPhase.failed, error: message);
          return _result(false, error: message);
        }
      }
      if (_sites.isEmpty || plan.totalConnections == 0) {
        throw _ChunkFailure('没有可用下载源，无法开始下载');
      }
      if (report.plan.singleStream || _total == 0) {
        await _runSingleStream();
      } else {
        await _runChunked();
      }
      if (_cancelled) {
        return _result(false, cancelled: true, error: '下载已取消');
      }
      if (_fatalError != null) {
        return _result(false, error: _fatalError);
      }
      if (_completedBytes < _total && _total > 0) {
        return _result(false, error: '部分分片下载失败，请重试');
      }

      // 关文件前必须把写入队列排空。
      //
      // 所有落盘都经过 _writeMutex（普通分片、抢尾、重复下载、单流分块），
      // 而 closeSync 是同步的：只要队列里还挂着一次 writeFrom，就会抛
      // `FileSystemException: An async operation is currently pending`。
      // 实测在 64MB / 多源场景下偶发，表现为「文件其实下完了却报失败」——
      // 比慢更糟，因为用户会重下一次。
      //
      // 用一个空操作挤进队列：AsyncMutex 保证前序任务都完成后才轮到它。
      await _writeMutex.run(() async {});
      _raf?.closeSync();
      _raf = null;
      _stopTimers();
      await _sidecarPending;

      String? hash;
      if (verifySha) {
        _verifying = true;
        final hashWatch = Stopwatch()..start();
        _emit(DownloadPhase.verifying);
        try {
          void onProgress(int done, int speedBps, int? etaSecs) {
            _verifiedBytes = done;
            _verifySpeedBps = speedBps;
            _verifyEtaSecs = etaSecs;
            if (!_verifyCancelled) _emit(DownloadPhase.verifying);
          }

          final override = verifierOverride;
          if (override != null) {
            hash = await override(
              destPath,
              onCancelReady: (cancel) => _cancelHashOperation = cancel,
              onProgress: onProgress,
            );
          } else {
            final pipeline = _hashPipeline;
            if (pipeline != null) {
              try {
                pipeline.updateRanges(_committedRanges);
                hash = await pipeline.finishAndDigest(
                  onCancelReady: (cancel) => _cancelHashOperation = cancel,
                  onProgress: onProgress,
                );
              } catch (error) {
                if (error is _VerificationCancelled) rethrow;
                // 流水线哈希进程异常时回退到独立整文件校验，结果必须可靠。
                pipeline.dispose();
                _hashPipeline = null;
                hash = await _hashFile(
                  destPath,
                  onCancelReady: (cancel) => _cancelHashOperation = cancel,
                  onProgress: onProgress,
                );
              }
            } else {
              hash = await _hashFile(
                destPath,
                onCancelReady: (cancel) => _cancelHashOperation = cancel,
                onProgress: onProgress,
              );
            }
          }
        } on _VerificationCancelled {
          _verifying = false;
          if (_cancelled) {
            return _result(false, cancelled: true, error: '下载已取消');
          }
          await _deleteResume();
          if (_cancelled) {
            return _result(false, cancelled: true, error: '下载已取消');
          }
          _completedBytes = _total;
          _emit(DownloadPhase.completed, error: null);
          return _result(
            true,
            error: '已跳过 SHA-256 校验；完整文件已保留，可稍后重新校验',
            verificationSkipped: true,
          );
        } catch (error) {
          if (_cancelled) {
            return _result(false, cancelled: true, error: '下载已取消');
          }
          return _result(false, error: '校验文件失败：$error');
        } finally {
          hashWatch.stop();
          _hashVerifyMs = hashWatch.elapsedMilliseconds;
        }
        if (_cancelled) {
          return _result(false, cancelled: true, error: '下载已取消');
        }
        final expected = report.expectedSha256;
        if (expected != null && expected.isNotEmpty) {
          if (!_isValidSha256(hash)) {
            return _result(false, error: '校验文件失败：未取得有效的 SHA-256');
          }
          if (hash.toLowerCase() != expected.toLowerCase()) {
            if (_cancelled) {
              return _result(false, cancelled: true, error: '下载已取消');
            }
            await _deleteResume();
            if (_cancelled) {
              return _result(false, cancelled: true, error: '下载已取消');
            }
            final isolated = await _isolateMismatchFile(hash);
            if (_cancelled) {
              // 隔离是重命名操作，可能在等待期间收到取消；仍把实际隔离
              // 路径返回给控制器，删除任务时才能清理它。
              _isolatedPath = isolated;
              return _result(
                false,
                cancelled: true,
                error: '下载已取消',
                sha256: hash,
                shaMismatch: true,
                isolatedPath: isolated,
              );
            }
            _isolatedPath = isolated;
            return _result(
              false,
              error: isolated == null
                  ? 'SHA-256 校验失败：镜像文件可能被篡改，且问题文件无法隔离；'
                        '为避免误用，目标文件不会显示为完成'
                  : 'SHA-256 校验失败：文件已隔离为 $isolated，未保留为完成文件',
              sha256: hash,
              shaMismatch: true,
              isolatedPath: isolated,
            );
          }
          _shaVerified = true;
        }
      }
      if (_cancelled) {
        return _result(false, cancelled: true, error: '下载已取消');
      }
      _completedBytes = _total;
      await _deleteResume();
      if (_cancelled) {
        return _result(false, cancelled: true, error: '下载已取消');
      }
      _emit(DownloadPhase.completed, sha256: hash);
      return _result(true, sha256: hash);
    } catch (error) {
      if (_cancelled) {
        return _result(false, cancelled: true, error: '下载已取消');
      }
      final message = _friendly(error);
      _fatalError = message;
      _emit(DownloadPhase.failed, error: message);
      return _result(false, error: message);
    } finally {
      _running = false;
      _stopTimers();
      _hashPipeline?.dispose();
      _hashPipeline = null;
      try {
        await _raf?.close();
      } catch (_) {}
      _raf = null;
      if (_cancelled) {
        await _cleanupCancelled();
      } else if (_total > 0 && _completedBytes >= _total) {
        // 字节已经齐了（校验失败、隔离、跳过校验等收尾分支）：断点不再
        // 有任何可续的内容，留着它只会让下一次运行以为还有活要干。
        // 开头那次「预分配后立刻落盘」的记录也在这里一起收掉。
        await _deleteResume();
      }
      try {
        _client?.close(force: true);
      } catch (_) {}
      _client = null;
    }
  }

  Future<void> _runChunked() async {
    final file = File(destPath);
    final resumeRanges = await _loadResume();
    final hasResumeData = resumeRanges.isNotEmpty;
    if (!await file.exists()) await file.create();
    final previousLength = await file.length();
    // append 不会像 FileMode.write 那样先截断文件；RandomAccessFile 仍可
    // 通过 setPosition 定位到任意缺失区间。无可靠复用状态时再显式清空旧内容。
    _raf = await file.open(mode: FileMode.append);
    if (!hasResumeData && previousLength > 0) {
      await _raf!.truncate(0);
    }
    var usableRanges = resumeRanges;
    if (hasResumeData) {
      if (previousLength < _total) {
        // 状态声称某些区间存在，但文件比预期短：裁剪到实际文件长度，
        // 缺失部分会自然重新进入队列。
        usableRanges = resumeRanges.intersect(
          0,
          previousLength > 0 ? previousLength - 1 : -1,
        );
      } else if (previousLength > _total) {
        // 文件比远端更大，无法可靠判断尾部是否仍属于同一对象。
        usableRanges = ByteRangeSet();
      }
    }
    await _raf!.truncate(_total);
    _resumeActive = true;

    _resumedBytes = usableRanges.length;
    _initialCompletedBytes = usableRanges.length;
    _restoreCommittedRanges(usableRanges);
    _startPipelineHash();

    for (var i = 0; i < _chunkCount; i++) {
      final start = i * _chunkSize;
      final end = start + _chunkLength(i) - 1;
      final done = usableRanges.intersect(start, end).length;
      _chunkDoneBytes[i] = done;
      _completedBytes += done;
      if (done >= _chunkLength(i)) {
        _chunkMap[i] = 1;
        _completedChunkSet.add(i);
      } else {
        for (final missing in usableRanges.missing(start, end)) {
          _queue.add(_Part(i, missing.$1, missing.$2));
        }
      }
    }
    if (_queue.isEmpty) {
      return;
    }

    // 预分配之后立刻落一次断点记录，不等 3 秒的定时器。
    //
    // 文件在这一步已经是「满尺寸」的空壳；如果这时进程被强杀（任务管理器、
    // 断电、崩溃），没有记录的满尺寸文件会被下一次运行当成「同名文件已存在」
    // 而另存成 `xxx (1).exe`——用户看到的是一份看起来完整、实际全是零的
    // 文件，外加一份重复的下载。先写记录，重启就能按断点续上。
    _maybePersistResume(force: true);

    _client = _createClient();
    // 槽位要先于采样定时器建好：定时器一开就可能结算第一个窗口并重配配额，
    // 那时槽位必须已经存在，否则配额无处安放。
    // 槽位预算始终等于任务配额，不能用“初始计划已分配数”封顶：
    // 早停时计划可能只有 1 个源、先分到 4~8 条，其余槽位必须留给
    // 候选源晋升后立即接管，而不是永远闲置。
    _slotBudget = math.max(1, maxConnections);
    _slots = List.generate(_slotBudget, (index) => _Slot(index));
    _passWorkers = [];
    _passActive = false;
    _startSampling();
    _startSidecarTimer();

    var pass = 0;
    // pass 上限：每一轮都在实际下载（不是重试），上限只防主循环永不退出。
    //
    // 正常情况下第一轮就把队列下空，多出的轮数不会被用到。这个上限真正
    // 兜住的是「毒化分片等新源来救」的场景：候选池每送来一个新源，才
    // 多给那些分片一次机会。
    while (pass < _maxPasses && _queue.isNotEmpty && !_abort) {
      _passErrors.clear();
      // 注意这里**不能**清 _siteBound：槽位在轮次之间是同一个对象，
      // 它们的绑定要延续下去。清了计数却留着绑定，两者就对不上了，
      // 配额也就没法正确落到实际连接数上。

      // 开局的配额来自探测阶段；之后每个观测窗口都会重算一次。
      _replan(allowReexplore: pass >= 1);

      final stealCtx = _StealContext(
        policy: stealPolicy,
        tailCostPolicy: tailCostPolicy,
        totalMissingBytes: () => math.max(1, _total - _initialCompletedBytes),
        helperSpeedFor: _fastestOtherSiteSpeed,
      );
      _stealCtx = stealCtx;
      _spawnSlotsTo(math.max(1, _slotBudget));
      _passWorkers = [];
      _passActive = true;
      for (final slot in _slots) {
        if (_abort) break;
        _passWorkers.add(_slotLoop(slot));
      }
      // 首批探测可能只拿到一个源就早停了；不要等 1.5s 窗口结算再慢慢
      // 补测候选池。下载一开始就让备用源并行接受校验，测通后立刻补进
      // 配额并接管空闲槽位。
      unawaited(_probeStandbyCandidates());

      // 起一个独立的监管者：它不管分片怎么分配，只负责发现
      // 「某条连接一直很慢」然后复制那一段给空闲连接去并行抢。
      //
      // 为什么不能只靠 worker 自己发起：12 条连接对应几十个分片时，
      // worker 几乎从不空闲，_claimDuplicate() 永远等不到机会。
      // 而抢占的价值恰恰在于「有连接慢得离谱」这种时候——
      // 必须从一个不参与下载的视角去观察。
      final supervisor = _StealSupervisor(this, stealCtx);
      supervisor.start();

      // 等本轮所有 worker 自然退出（队列下空、或确认没活可干）。
      await _awaitPassCompletion();
      _passActive = false;
      // 必须 await：停抢占之前可能还有一次 tick 正在写文件，
      // 不等它就会和后面的 closeSync 撞上（见 _StealSupervisor._inflight）。
      await supervisor.stop();
      // 本轮所有 worker 已退出，还在飞行的重复下载没有意义了。
      stealCtx.cancelAll();
      _stealCtx = null;
      if (_abort) break;
      pass++;

      // 被毒化的分片：候选池里如果来了新源，就再给它们一次机会。
      //
      // 「所有源都在这上面失败过」不等于「这个分片下不下来」——新源可能
      // 就是那个能下的人。所以这里不直接判失败，而是等候选池补人。
      if (_poisonedChunks.isNotEmpty) {
        if (_promotedCount > _poisonRescueMark) {
          _poisonRescueMark = _promotedCount;
          _rescuePoisonedChunks();
          continue;
        }
        break;
      }
    }

    // 收尾 flush 也要排进写入队列。
    //
    // 直接 `_raf.flush()` 是错的：队列里可能还压着一次 writeFrom，
    // 两个异步操作同时作用在同一个 RandomAccessFile 上会抛
    // `FileSystemException: An async operation is currently pending`。
    // 走 mutex 既能保证顺序（先写完再 flush），也能顺带把队列排空，
    // 让随后那句 closeSync 安全。
    await _writeMutex.run(() => _raf?.flush() ?? Future<void>.value());
    // 收尾判据沿用「队列空 + 进度足够」，**不要**用 _completedChunkSet 的
    // 完整性来判。
    //
    // 原因：抢尾（_stealTail）会把一个分片的 end 压下来，把后半段交给别的
    // 连接。于是原持有者永远达不到该分片的原始 _chunkLength，那个分片的
    // index 也就永远不会进 _completedChunkSet——但**数据其实是完整的**，
    // 因为后半段由接手者写满了。用完成集合判会误报「还有 N 个分片没下完」，
    // 而文件内容是对的（实测 same=true）。
    //
    // 所以唯一可靠的判据还是「队列空了 + 总进度达标」，与改造前一致。
    if (_poisonedChunks.isNotEmpty) {
      throw _ChunkFailure(
        _fatalError ??
            '有 ${_poisonedChunks.length} 个分片在所有可用下载源上都失败了'
                '（可能是镜像限流或文件损坏），请稍后重试',
      );
    }
    if (_queue.isNotEmpty && !_cancelled) {
      throw _ChunkFailure(
        _fatalError ?? '还剩 ${_queue.length} 个分片未能完成，可能是镜像限流，请稍后重试',
      );
    }
    if (!_cancelled && _total > 0 && _completedBytes < _total) {
      throw _ChunkFailure(
        _fatalError ?? '下载不完整（$_completedBytes/$_total 字节），可能是镜像限流，请稍后重试',
      );
    }
  }

  /// 等本轮所有槽位自然退出（把队列下空、或确认没活可干）。
  ///
  /// 配额调整不在这里做，也不该在这里做：槽位在分片边界换绑定，所以
  /// 窗口结算后重算的配额会在下一个分片边界生效，不需要打断下载。
  Future<void> _awaitPassCompletion() async {
    while (true) {
      final pending = List<Future<void>>.of(_passWorkers);
      if (pending.isEmpty) return;
      final count = pending.length;
      await Future.wait(pending);
      // 等待期间可能因为动态提高配额新增了槽位，新 worker 也要等完。
      if (_passWorkers.length == count) return;
    }
  }

  /// 槽位主循环：找活 → 认领源 → 下分片 → 继续。
  ///
  /// 与旧版的 worker 循环相比，槽位不跟某个源绑死：绑定由当前配额决定，
  /// 于是配额可以在任意时刻调整——引擎算出新配额，解绑 / 绑定的槽位在
  /// 下一个分片边界就换到新的源上。
  ///
  /// 绑定是持久的：槽位空闲时也不释放它的源，这样它在需要抢尾、接管
  /// 停滞分片时随时有路可走。配额降下来时才解除绑定。
  // 只有真正绑定到源的槽位才会并发下载；候选源补位让槽位总数可能大于
  // 当前可用连接数（maxConns 较小），若用槽位总数判断“活不够分”，普通
  // 高速下载也会被提前对半切，请求数成倍放大。
  int get _boundSlotCount {
    var count = 0;
    for (final slot in _slots) {
      if (slot.siteIndex >= 0) count++;
    }
    return math.max(1, count);
  }

  Future<void> _slotLoop(_Slot slot) async {
    while (!_abort) {
      if (_paused) {
        await _idleWhilePaused();
        continue;
      }

      _Part? part;
      if (_queue.isNotEmpty) {
        // 先确保自己有源，再取分片。反过来的话，「取了分片却拿不到源」
        // 会把分片放回队列，下一轮再取一次、再二分一次，分片会被切碎
        // （旧实现踩过这个坑：请求数从应有 40 个涨到 106 个）。
        if (slot.siteIndex < 0 && !_claimSourceFor(slot)) {
          await Future<void>.delayed(const Duration(milliseconds: 250));
          continue;
        }
        part = _takePart(_boundSlotCount);
      } else {
        if (_inFlight.isEmpty) {
          // 队列空、在途也空：这一场真的没有活可干了。
          return;
        }
        // 抢之前同样要确保自己有源：抢尾会把持有者的可写上界压下来，
        // 抢来的那一段**必须**有人下，否则那段就永远缺了。
        if (slot.siteIndex < 0 && !_claimSourceFor(slot)) {
          await Future<void>.delayed(const Duration(milliseconds: 250));
          continue;
        }
        // 队列空但在途还有分片：等它们变小或停滞，抢一段下来。
        //
        // 注意「抢不到」不等于「没活了」：别的连接手里的分片正在不断变小，
        // 过一会儿就可能变得可拆。所以这里要短暂等待再试几次，而不是立刻
        // return——否则最容易在最后几十 KB 时留下一条慢连接孤独收尾，
        // 表现为进度卡在 99.x% 不动。
        var waited = 0;
        while (!_abort && !_cancelled && waited < 40 && _queue.isEmpty) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
          waited++;
          part = _stealTail();
          if (part != null) break;
          // 抢不到可拆的，就看看有没有停滞的连接值得整段接管。
          // 最后几十 KB 卡住的根源就在这里：守着它的连接已经不传数据，
          // 但分片又小到不够拆，只能干等它超时。
          if (waited % 4 == 0) {
            part = _takeoverStalled(DateTime.now());
            if (part != null) break;
          }
          // 以上都是「把不同的一段分给我」。如果还是没活，就考虑
          // **重复下载**某一段：慢源攥着它不动，我这边同时下一份，
          // 谁先完成算谁的。
          //
          // 注意这里不等 waited 攒够——能走到这一轮说明我确实闲着，
          // 那就有资格去抢。等太久只会让闲连接空转。
          final dup = _claimDuplicate();
          if (dup != null) {
            await _runDuplicateFor(slot, dup);
            break;
          }
        }
        if (part == null) {
          // 收尾之前再看一眼有没有值得重复下载的分片：空闲连接
          // 停在这里太浪费，而慢源可能还要磨很久。
          final dup = _claimDuplicate();
          if (dup != null) {
            await _runDuplicateFor(slot, dup);
            continue;
          }
          // 抢不到就再等一轮：别的槽位可能刚好失败，把分片放回了队列。
          await Future<void>.delayed(const Duration(milliseconds: 100));
          continue;
        }
      }

      await _runPart(slot, part);
    }
  }

  /// 用一个槽位把一个分片下完。
  ///
  /// 源的选择放在这里而不是取分片之前：分片级错源回避要知道「这个分片上
  /// 谁失败过」，而那要等分片到手才清楚。所以先看绑定的源在这片上是不是
  /// 已经失败过，是的话就换一个。
  Future<void> _runPart(_Slot slot, _Part part) async {
    final chunkIndex = part.chunk;
    // 绑定的源可能刚被判退位：那就先换人。
    if (slot.siteIndex >= 0 && _siteDisabled.contains(slot.siteIndex)) {
      _bindSlot(slot, -1);
    }
    if (slot.siteIndex < 0) {
      final picked = _claimSource(-1, requireHeadroom: true);
      if (picked >= 0) _bindSlot(slot, picked);
    }
    // 错源回避：绑定的源在这片上失败过，就换一个没失败过的。
    final failedTimes = _chunkSiteFailures[chunkIndex]?[slot.siteIndex] ?? 0;
    if (failedTimes > 0) {
      final alt = _claimSource(chunkIndex, exclude: {slot.siteIndex});
      if (alt >= 0) {
        _bindSlot(slot, alt);
      } else {
        // 没有别的源有空位时，宁可继续用这个源，也不要把分片晾着——
        // 晾着只会被挂起，整场下载作废。
        final any = _claimSource(chunkIndex);
        if (any >= 0 && any != slot.siteIndex) {
          _bindSlot(slot, any);
        }
      }
    }
    final siteIndex = slot.siteIndex;
    if (siteIndex < 0) {
      // 实在没有源可用：把分片放回去，等配权重算。
      _queue.insert(0, part);
      await Future<void>.delayed(const Duration(milliseconds: 250));
      return;
    }
    final worker = _WorkerState(siteIndex, _sites[siteIndex]);
    slot.busy = true;
    try {
      await _downloadPart(worker, part);
    } finally {
      slot.busy = false;
    }
  }

  /// 下载一个分片并记账。
  Future<void> _downloadPart(_WorkerState worker, _Part part) async {
    final chunkIndex = part.chunk;
    final siteIndex = worker.siteIndex;
    if (_attempts[chunkIndex] >= _maxAttempts) {
      // 这个分片已经耗尽重试次数：挂起它，等候选池送来新源再救。
      _poisonChunk(chunkIndex);
      return;
    }
    worker.activeChunk = chunkIndex;
    worker.activeWritten = 0;
    worker.currentStart = part.start;
    part.ownerSite = siteIndex;
    part.lastProgressAt = DateTime.now();
    _chunkMap[chunkIndex] = siteIndex + 1;
    _inFlight.add(part);
    // 记账：这个源这一窗拿到过分片、在途也有一片。
    // 窗口结算时靠它区分「真停滞」与「没活干」。
    _siteInFlight[siteIndex] = (_siteInFlight[siteIndex] ?? 0) + 1;
    _siteAssigned[siteIndex] = (_siteAssigned[siteIndex] ?? 0) + 1;
    try {
      await _downloadChunk(worker, part);
      _chunkMap[chunkIndex] = siteIndex + 1;
      worker.activeChunk = -1;
    } on _PauseSignal {
      _queue.insert(0, part);
      worker.activeChunk = -1;
      await _idleWhilePaused();
    } on _AbortSignal {
      return;
    } catch (error) {
      if (error is _ChunkFailure && error.fatalTask) {
        _abort = true;
        _fatalError = error.message;
        _queue.clear();
        rethrow;
      }
      worker.activeChunk = -1;
      _attempts[chunkIndex] += 1;
      _retryCount += 1;
      _chunkMap[chunkIndex] = -1 - siteIndex;
      final progress = _progressByIndex[siteIndex]!;
      progress.errors += 1;
      progress.speedBps = 0;
      // 记下「谁在这片上失败过」：重派时优先换源。
      //
      // 旧实现只记分片的全局重试次数，失败的分片又插回队首，于是同一个
      // 坏源能反复抢到同一片，把次数全耗光后整场下载直接失败。
      final failures = _chunkSiteFailures.putIfAbsent(chunkIndex, () => {});
      failures[siteIndex] = (failures[siteIndex] ?? 0) + 1;
      final passErrors = (_passErrors[siteIndex] ?? 0) + 1;
      _passErrors[siteIndex] = passErrors;
      if (passErrors >= _maxSiteErrors) {
        // 这个源连续出错：让它退位，把名额让给别的源。
        _disableSite(siteIndex, _siteRetryDelay, fatalIfLast: true);
        // 立刻从候选池补一个上来，不要等下一个观测窗口。
        //
        // 等窗口是有代价的：窗口是 1.5 秒，而坏源在这 1.5 秒里会把
        // 分片的重试次数（9 次）耗光，分片被挂起、整场下载直接判失败。
        // 「源一挂就换人」必须即时发生，候选池的价值才体现得出来。
        _topUpFromPool();
        _rebindSlots();
      }
      final failureKind = error is _ChunkFailure
          ? error.kind
          : DownloadFailureKind.transientNetwork;
      final decision = _retryPolicy.decide(
        kind: failureKind,
        attempt: _attempts[chunkIndex],
        retryAfterDelay: error is _ChunkFailure ? error.retryAfter : null,
      );
      if (decision.sourceCooldown != null) {
        _disableSite(siteIndex, decision.sourceCooldown!, fatalIfLast: false);
      }
      if (!decision.retry || _attempts[chunkIndex] >= _maxAttempts) {
        _poisonChunk(chunkIndex);
      } else {
        _queue.insert(0, part);
        await _waitBeforeRetry(decision.delay);
        if (_abort) return;
        if (_paused) await _idleWhilePaused();
      }
    } finally {
      _inFlight.remove(part);
      _siteInFlight[siteIndex] = math.max(
        0,
        (_siteInFlight[siteIndex] ?? 1) - 1,
      );
    }
  }

  /// 挑一个源。
  ///
  /// 偏好：配额还有缺口的源 > 实测更快的源 > 在这个分片上没失败过的源。
  ///
  /// [chunkIndex] 传 -1 表示还不知道是哪个分片（此时不考虑错源回避）。
  /// [exclude] 里的源被排除，用于「绑定的源在这片上失败过，换一个」。
  /// [requireHeadroom] 为 true 时只挑还有名额的源（用于给空闲槽位派活）；
  /// 为 false 时允许挑「名额已满」的源（用于换源）。
  ///
  /// 换源为什么不要求有空位：换源不增加连接总数——槽位是从一个源挪到另一个
  /// 源，原来的源正好空出一个名额。所以「没有空位」不是不能换的理由，
  /// 只是「不如有空位的那个」。
  int _claimSource(
    int chunkIndex, {
    Set<int> exclude = const {},
    bool requireHeadroom = false,
  }) {
    int? best;
    int bestRank = -1 << 30;
    for (final entry in _targetQuota.entries) {
      final site = entry.key;
      if (entry.value <= 0) continue;
      if (_siteDisabled.contains(site)) continue;
      if (exclude.contains(site)) continue;
      final bound = _siteBound[site] ?? 0;
      if (requireHeadroom && bound >= entry.value) continue;
      final failures = chunkIndex >= 0 ? _chunkSiteFailures[chunkIndex] : null;
      final failedTimes = failures?[site] ?? 0;
      if (failedTimes >= _maxSiteChunkAttempts) {
        // 在这个分片上已经失败够多次了，再派它过去只是浪费一轮。
        continue;
      }
      var rank = _siteRank(site);
      if (bound >= entry.value) {
        // 名额已满：降权但仍可被选中。
        rank -= 1 << 10;
      }
      if (failedTimes > 0) {
        // 失败过的源排到最后，但不直接排除：所有源都失败过时还是得挑一个。
        rank -= 1 << 20;
      }
      if (rank > bestRank) {
        bestRank = rank;
        best = site;
      }
    }
    return best ?? -1;
  }

  /// 给槽位认领一个源并绑定。
  bool _claimSourceFor(_Slot slot) {
    final site = _claimSource(-1, requireHeadroom: true);
    if (site < 0) return false;
    _bindSlot(slot, site);
    return true;
  }

  /// 改槽位的绑定，并维护每个源已绑定的槽位数。
  void _bindSlot(_Slot slot, int site) {
    if (slot.siteIndex == site) return;
    if (slot.siteIndex >= 0 && site >= 0) _sourceSwitchCount++;
    if (site >= 0 && site < _sites.length) {
      _usedSourceIds.add(_sites[site].id);
    }
    if (slot.siteIndex >= 0) {
      final n = (_siteBound[slot.siteIndex] ?? 1) - 1;
      _siteBound[slot.siteIndex] = n < 0 ? 0 : n;
    }
    slot.siteIndex = site;
    if (site >= 0) {
      _siteBound[site] = (_siteBound[site] ?? 0) + 1;
    }
  }

  /// 让槽位的绑定跟上新的配额。
  ///
  /// 配额降下来的源，多绑的槽位解绑（下一个分片边界就会去别处）；
  /// 配额升上去的源，把空闲槽位绑过去。
  ///
  /// 正在下载的槽位不动：换绑定会让「账面配额」和「实际在跑的连接数」
  /// 对不上，还可能打断正在传输的那一片。差一个分片的距离是可以接受的
  /// ——分片本身只有几秒。
  void _rebindSlots() {
    for (final site in _siteBound.keys.toList()) {
      final keep = _targetQuota[site] ?? 0;
      var over = (_siteBound[site] ?? 0) - keep;
      if (over <= 0) continue;
      for (final slot in _slots) {
        if (over <= 0) break;
        if (slot.siteIndex == site && !slot.busy) {
          _bindSlot(slot, -1);
          over--;
        }
      }
    }
    final wanted =
        _targetQuota.entries
            .where((e) => e.value > 0 && !_siteDisabled.contains(e.key))
            .toList()
          ..sort((a, b) => _siteRank(b.key).compareTo(_siteRank(a.key)));
    for (final entry in wanted) {
      final site = entry.key;
      var have = _siteBound[site] ?? 0;
      if (have >= entry.value) continue;
      for (final slot in _slots) {
        if (have >= entry.value) break;
        if (slot.siteIndex < 0 && !slot.busy) {
          _bindSlot(slot, site);
          have++;
        }
      }
    }
  }

  /// 源的排名分：实测窗口吞吐优先，没有数据时用探测阶段的速度兜底。
  ///
  /// 兜底值乘 0.4 是刻意的：它得比「有实测数据的源」低，否则刚顶上来
  /// 的源永远抢不到连接（它还没产出第一个窗口的数据）；但也不能等于探测
  /// 值，否则一个已经停摆的源会一直占着名额。
  int _siteRank(int site) {
    final observed = _windowBps[site] ?? 0;
    if (observed > 0) return observed;
    return (_sites[site].speedBps * 0.4).round();
  }

  /// 当前实测最快的可用源（不占配额名额）。
  ///
  /// 用于抢占：目的就是「换条更快的路」，沿用原来的源等于什么都没改变。
  int _fastestEnabledSite() => _fastestSiteExcluding(-1);

  int _siteSpeedBps(int site) {
    final observed = _windowBps[site] ?? 0;
    if (observed > 0) return observed;
    return _progressByIndex[site]?.speedBps ?? _sites[site].speedBps;
  }

  int _fastestSiteExcluding(int exclude) {
    var best = -1;
    var bestSpeed = -1;
    for (var i = 0; i < _sites.length; i++) {
      if (i == exclude || _siteDisabled.contains(i)) continue;
      final speed = _siteSpeedBps(i);
      if (speed > bestSpeed) {
        bestSpeed = speed;
        best = i;
      }
    }
    return best;
  }

  /// 给某条慢连接找另一条源的最快速度。只有一条源时返回 0：同源再开
  /// 重复连接不吃速度差，交给旧的停滞/小尾片规则兜底即可。
  int _fastestOtherSiteSpeed(int ownerSite) {
    final best = _fastestSiteExcluding(ownerSite);
    if (best < 0) return 0;
    return math.max(0, _siteSpeedBps(best));
  }

  /// 用空闲槽位重复下载某一段。
  Future<void> _runDuplicateFor(_Slot slot, _DuplicateRun run) async {
    var site = slot.siteIndex;
    if (site < 0 || _siteDisabled.contains(site)) {
      site = _fastestEnabledSite();
    }
    if (site < 0) {
      _stealCtx?.finish(run.target.chunk, run);
      return;
    }
    final worker = _WorkerState(site, _sites[site]);
    await _runDuplicate(worker, run);
  }

  /// 还能再开几个「重复下载」。
  ///
  /// 与 worker 是否空闲无关——监管者用自己新开的连接，
  /// 所以这里只受策略里的并发上限约束。
  int _idleDuplicateSlots() {
    final ctx = _stealCtx;
    if (ctx == null) return 0;
    return math.max(0, ctx.policy.maxConcurrentSteals - ctx.activeCount);
  }

  /// 由监管者发起的重复下载。
  ///
  /// 挑一个吞吐最高的源来拉这一段：抢的目的就是「换条更快的路」，
  /// 如果还用那个慢源去抢，等于什么也没改变。
  Future<void> _runDuplicateFromSupervisor(_DuplicateRun run) async {
    if (_sites.isEmpty) return;
    // 优先选持有者以外的当前最快源；只有一条源时才退回全源最快。
    var best = _fastestSiteExcluding(run.target.ownerSite);
    if (best < 0) best = _fastestSiteExcluding(-1);
    if (best < 0) return;
    final worker = _WorkerState(best, _sites[best]);
    await _runDuplicate(worker, run);
  }

  /// 认领一份「重复下载」。没有可抢的就返回 null。
  ///
  /// 「闲连接」的定义是本条的难点。最初写成「计划连接数 - 正在下载的分片数」，
  /// 结果是**永远为 0**：正常下载时每个 worker 都攥着一个分片，
  /// 两个数字必然相等，抢占逻辑等于从来没被启用过。
  ///
  /// 正确的判断依据是**调用它的这个 worker 自己闲着**——能走到这里，
  /// 就说明它没有分片可下、也抢不到尾巴。此时它就是那个"闲置源"，
  /// 让它去重复下载某一段是纯增量，不会减少任何正在进行的下载。
  _DuplicateRun? _claimDuplicate() {
    final ctx = _stealCtx;
    if (ctx == null) return null;
    if (_paused || _abort || _cancelled) return null;
    final runs = ctx.pick(_inFlight, idleWorkers: 1, now: DateTime.now());
    return runs.isEmpty ? null : runs.first;
  }

  /// 把一段数据重新下一遍，下到内存缓冲里。
  ///
  /// 三个关键点：
  ///
  /// **一、必须用缓冲，不能直接写文件。** 同一段有两个连接在写，
  /// 直接写会互相覆盖出坏数据。缓冲下来、确认完整，再一次性落到
  /// 正式位置——这样赢的那份是原子的，输的那份碰不到文件。
  ///
  /// **二、记账只记「真正新增的字节」。** 重复下载的字节在结果上会
  /// 和原持有者的进度重叠，两边都记会让总进度超过 100%。所以这里
  /// 落盘后重新按文件真实状态校正该分片已完成量，而不是简单相加。
  ///
  /// **三、允许失败。** 原持有者还在下，重复下载失败不影响最终结果，
  /// 所以这里任何异常都静默放弃，不抛给上层。
  Future<void> _runDuplicate(_WorkerState worker, _DuplicateRun run) async {
    final target = run.target;
    final start = target.start + target.written;
    final end = target.end;
    final expected = end - start + 1;
    if (expected <= 0) {
      _stealCtx?.finish(target.chunk, run);
      return;
    }

    final buffer = BytesBuilder(copy: false);
    var written = 0;
    var complete = false;
    // 记一次「抢占出手」，让「抢占到底有没有生效」可观测。
    _stealRuns++;
    final dupTimeout = _timeoutForSite(worker.siteIndex);
    final dupHeaderTimeout = Duration(
      milliseconds: (dupTimeout.rttEwmaMs * 2).clamp(1200, 3000).toInt(),
    );

    try {
      final request = await _client!.getUrl(Uri.parse(worker.site.url));
      request.persistentConnection = true;
      request.headers.set(HttpHeaders.rangeHeader, 'bytes=$start-$end');
      request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      request.headers.set(HttpHeaders.userAgentHeader, 'InkFetch/1.0');
      final response = await request.close().timeout(dupHeaderTimeout);
      if (response.statusCode != HttpStatus.partialContent) {
        await response.drain<void>().catchError((_) {});
        return;
      }
      final contentRange = response.headers.value(
        HttpHeaders.contentRangeHeader,
      );
      final parsedRange = contentRange == null
          ? null
          : parseContentRange(contentRange);
      if (parsedRange == null ||
          parsedRange.$1 != start ||
          parsedRange.$2 != end) {
        await response.drain<void>().catchError((_) {});
        return;
      }

      await for (final chunk in response.timeout(_stallTimeout)) {
        if (_abort || _cancelled || run.cancelled) break;
        if (_paused) break;
        if (chunk.isEmpty) continue;
        final remain = expected - written;
        buffer.add(chunk.length <= remain ? chunk : chunk.sublist(0, remain));
        written += chunk.length;
        run.written = written;
        if (written >= expected) break;
      }
      complete = written >= expected;
    } catch (_) {
      complete = false;
    } finally {
      _stealCtx?.finish(target.chunk, run);
    }

    if (!complete || _abort || _cancelled) return;
    // 到我写文件时可能原持有者已经把这片做完了，别白写。
    if (_completedChunkSet.contains(target.chunk)) return;

    final bytes = buffer.takeBytes();
    if (bytes.length != expected) return;

    await _writeAt(
      start,
      bytes,
      chunkIndex: target.chunk,
      siteIndex: worker.siteIndex,
      duplicate: true,
    );

    // 让原持有者立刻收手：把它的可写上界压到它已经写到的位置之前，
    // 它下一轮读 part.end 时会当作「被抢尾」正常结束。
    final holderWritten = target.start + target.written;
    target.end = holderWritten - 1;
    // 新增字节、chunk 完成量、会话与源吞吐均由 _writeAt 统一记账。
  }

  /// 从队列里取一片。
  ///
  /// 拆分的条件是「活不够分」——待分配 + 在途的分片总数少于连接数，
  /// 说明有连接闲着，再切一半出来能让它也上工。
  ///
  /// 旧判据是「队列长度 < 连接数」，可队列长度会被拆分本身喂满
  /// （取走一片、插回半片，长度不变），于是这个条件几乎永远成立，
  /// 每个分片都被反复对半切，一路切到几 KB：请求数翻十几倍，尾段
  /// 全是碎请求。这正是「下载到最后越来越慢」的根源。
  ///
  /// 现在判据换成「分片总数够不够连接数用」：够用就别拆，拆了只会把
  /// 请求数翻倍却换不来并行度——闲着的连接本来就能从队列里直接取活。
  _Part _takePart(int workerCount) {
    final part = _queue.removeAt(0);
    final outstanding = _queue.length + _inFlight.length + 1;
    if (outstanding < workerCount && part.canSplit) {
      final mid = part.start + part.written + (part.remaining ~/ 2);
      _queue.insert(0, _Part(part.chunk, mid, part.end));
      // 收窄自己而不是另建一个：这样 part.written 的进度不会丢，
      // 否则重试过的分片会被从头再写一遍、字节数也会重复统计。
      part.end = mid - 1;
    }
    return part;
  }

  /// 从正在下载的分片里挑最长的一条，把它的后半段抢过来自己下。
  /// 结尾阶段队列是空的，但还有几十条连接闲着——让它们去抢尾巴，
  /// 最后那点数据才能并行收口。
  ///
  /// 按「剩余最多」挑而不是「最停滞」，是经过实测的：改成按停滞程度排序
  /// 会让同一个分片被反复拆给不同连接，拆分点不断移动，`_chunkDoneBytes`
  /// 的累计口径对不上实际写入区间，最终产出「数据全对但报告分片未完成」
  /// 或真实的空洞。分片拆分/抢尾这套记账对拆分顺序很敏感，不宜再动。
  _Part? _stealTail() {
    _Part? donor;
    for (final part in _inFlight) {
      if (!part.canStealTail) continue;
      // 已经有重复下载在飞的片不再拆：两套机制写同一段会重复传、重复写。
      if (_stealCtx?.hasActiveRun(part.chunk) ?? false) continue;
      if (donor == null || part.remaining > donor.remaining) donor = part;
    }
    if (donor == null) {
      return null;
    }
    final remaining = donor.remaining;
    if (remaining <= 0) return null;
    final siteIndex = donor.ownerSite >= 0
        ? donor.ownerSite
        : (_chunkMap[donor.chunk] - 1);
    final elapsed = math.max(
      1,
      DateTime.now().difference(donor.requestStartedAt).inMilliseconds,
    );
    final requestBytes = math.max(0, donor.requestReceived);
    final speed = requestBytes * 1000 ~/ elapsed;
    final timeout = siteIndex >= 0 && siteIndex < _timeoutsBySite.length
        ? _timeoutForSite(siteIndex)
        : const AdaptiveTimeoutPolicy();
    final helperSite = _fastestEnabledSite();
    final helperSpeed = helperSite >= 0
        ? (_windowBps[helperSite] ?? _sites[helperSite].speedBps)
        : speed;
    final missing = math.max(1, _total - _initialCompletedBytes);
    if (!tailCostPolicy.shouldSplit(
      remainingBytes: remaining,
      rttMs: timeout.rttEwmaMs,
      currentSpeedBps: speed,
      helperSpeedBps: helperSpeed,
      outstandingDuplicateBytes:
          _stealCtx?.reservedDuplicateBytes ?? _duplicateBytes,
      totalMissingBytes: missing,
    )) {
      return null;
    }
    final mid = donor.start + donor.written + (remaining ~/ 2);
    if (mid <= donor.start + donor.written || mid > donor.end) return null;
    final tail = _Part(donor.chunk, mid, donor.end);
    // 持有者写到这里就会停手，把后半段彻底让出来。
    donor.end = mid - 1;
    return tail;
  }

  /// 结尾兜底：把「正在下载但迟迟没有进展」的分片整段放弃，
  /// 交给空闲连接重新拉。
  ///
  /// 判断依据必须是**这个分片本身**多久没有新字节，而不是源的整体速度——
  /// 一个源可能在为别的分片正常传输，用源速度判断会误伤，
  /// 导致健康的分片被反复抢走重下（实测把总耗时从 16s 拖到 58s）。
  _Part? _takeoverStalled(DateTime now) {
    _Part? target;
    for (final part in _inFlight) {
      if (part.remaining <= 0) continue;
      // 队列已经空了才进入尾部接管；这时不再固定等 8 秒，
      // 而是按该源的 RTT 给一个更紧的停滞阈值（1.2～4 秒）。
      final siteIndex = part.ownerSite >= 0
          ? part.ownerSite
          : (_chunkMap[part.chunk] - 1);
      final rttMs = siteIndex >= 0 && siteIndex < _timeoutsBySite.length
          ? _timeoutForSite(siteIndex).rttEwmaMs
          : 60;
      if (part.written <= 0 && part.requestReceived <= 0) {
        // 已收到响应头说明连接是通的，首包体可能只是服务端缓冲/慢速生成；
        // 贸然接管会把健康请求反复打断，交给流超时兜底。
        if (part.gotResponseHeaders) continue;
        // 连响应头都还没收到（建连/代理黑洞/服务端排队）的分片在尾部
        // 也必须被接管：其余连接都闲着，干等 4–20 秒响应头超时就是
        // 99.x% 卡住的根源。尾部给更紧的首字节阈值（1.2～2.5 秒）。
        final zeroWaitMs = math.max(1200, math.min(2500, rttMs * 2));
        if (now.difference(part.requestStartedAt).inMilliseconds <
            zeroWaitMs) {
          continue;
        }
      } else {
        // 小尾巴（<=512KB）尤其等不起：空闲连接很多，早接管早结束。
        final thresholdMs = part.remaining <= 512 * 1024
            ? math.max(1000, math.min(2500, rttMs * 2))
            : math.max(1500, math.min(4000, rttMs * 3));
        if (now.difference(part.lastProgressAt).inMilliseconds < thresholdMs) {
          continue;
        }
      }
      if (target == null || part.remaining > target.remaining) target = part;
    }
    if (target == null) return null;
    final takeover = _Part(
      target.chunk,
      target.start + target.written,
      target.end,
    )..lastProgressAt = now;
    // 让原持有者立即收手：把 end 压到已写位置之前，它会当作被抢尾正常结束。
    target.end = target.start + target.written - 1;
    return takeover;
  }

  Future<int> _downloadChunk(_WorkerState worker, _Part part) async {
    final requestStart = part.start + part.written;
    final requestEnd = part.end;
    final expected = requestEnd - requestStart + 1;
    if (expected <= 0) return 0;
    part.requestStartedAt = DateTime.now();
    part.requestStartWritten = part.written;
    part.requestReceived = 0;
    part.gotResponseHeaders = false;
    part.lastProgressAt = part.requestStartedAt;
    final host = _requestCoordinator.hostForUrl(worker.site.url);
    if (!await _requestCoordinator.waitForHost(
      host,
      cancelled: () => _abort || _cancelled || _paused,
    )) {
      throw _PauseSignal();
    }
    final timeout = _timeoutForSite(worker.siteIndex);
    final headersWatch = Stopwatch()..start();
    final request = await _client!.getUrl(Uri.parse(worker.site.url));
    request.persistentConnection = true;
    request.headers.set(
      HttpHeaders.rangeHeader,
      'bytes=$requestStart-$requestEnd',
    );
    request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
    request.headers.set(HttpHeaders.userAgentHeader, 'InkFetch/1.0');
    _rangeRequests++;
    // 尾段（队列已空）里空闲槽位发起的补位请求，不再等 4–20 秒的常规
    // 响应头超时：按该源 RTT 收紧到 1.5～2.5 秒，失手就让别的槽位接管。
    final headerWait = _queue.isEmpty
        ? Duration(
            milliseconds: (timeout.rttEwmaMs * 2).clamp(1500, 2500).toInt(),
          )
        : timeout.responseHeaders;
    final response = await request.close().timeout(headerWait);
    part.gotResponseHeaders = true;
    headersWatch.stop();
    _recordResponseRtt(worker.siteIndex, headersWatch.elapsedMilliseconds);
    part.lastProgressAt = DateTime.now();
    if (response.statusCode != HttpStatus.partialContent) {
      final status = response.statusCode;
      final kind = RetryPolicy.classifyHttp(status);
      final retryAfter = RetryPolicy.retryAfter(
        response.headers.value(HttpHeaders.retryAfterHeader),
      );
      _requestCoordinator.recordFailure(host, kind, retryAfter: retryAfter);
      await response.drain<void>().catchError((_) {});
      throw _ChunkFailure(
        '镜像未返回分片响应（HTTP $status）',
        kind: kind == DownloadFailureKind.unknown
            ? DownloadFailureKind.rangeMismatch
            : kind,
        retryAfter: retryAfter,
      );
    }
    final encoding = response.headers.value(HttpHeaders.contentEncodingHeader);
    if (encoding != null && encoding.toLowerCase() != 'identity') {
      await response.drain<void>().catchError((_) {});
      throw _ChunkFailure('镜像返回了压缩响应，分片数据不可信');
    }
    final contentRange = response.headers.value(HttpHeaders.contentRangeHeader);
    final parsedRange = contentRange == null
        ? null
        : parseContentRange(contentRange);
    if (parsedRange == null ||
        parsedRange.$1 != requestStart ||
        parsedRange.$2 != requestEnd ||
        (parsedRange.$3 != null && parsedRange.$3 != _total)) {
      await response.drain<void>().catchError((_) {});
      throw _ChunkFailure('分片范围不匹配');
    }
    final contentLength = int.tryParse(
      response.headers.value(HttpHeaders.contentLengthHeader) ?? '',
    );
    if (contentLength != null && contentLength != expected) {
      await response.drain<void>().catchError((_) {});
      throw _ChunkFailure('镜像返回了错误的响应长度');
    }

    var received = 0;
    var written = 0;
    var writeOffset = requestStart;
    final pending = BytesBuilder(copy: false);
    // 256KB 落盘一次：既让暂停/取消更快生效，也让写缓冲占用的内存更小。
    const flushThreshold = 256 * 1024;

    Future<void> flushPending() async {
      if (pending.isEmpty) return;
      final taken = pending.length;
      var bytes = pending.takeBytes();
      // 先扣掉缓冲计数，避免 _writeAt 成功后 completed 与 buffered 双算；
      // 即使下面因为抢尾/异常没写成，这些字节也不再属于“待落盘”。
      _bufferedBytes = math.max(0, _bufferedBytes - taken);
      final allowedEnd = math.min(requestEnd, part.end);
      final allowed = allowedEnd - writeOffset + 1;
      if (allowed <= 0) return;
      if (bytes.length > allowed) bytes = bytes.sublist(0, allowed);
      if (bytes.isEmpty) return;
      await _writeAt(
        writeOffset,
        bytes,
        chunkIndex: part.chunk,
        siteIndex: worker.siteIndex,
      );
      writeOffset += bytes.length;
      written += bytes.length;
      part.written += bytes.length;
      worker.activeWritten = written;
    }

    try {
      await for (final chunk in response.timeout(timeout.stall)) {
        if (_abort || _cancelled) throw _AbortSignal();
        if (_paused) throw _PauseSignal();
        if (chunk.isEmpty) continue;
        // received 是网络接收游标，written 是实际落盘游标；抢尾时只提交
        // 当前仍归本连接负责的前缀，超出部分交给新持有者重新请求。
        final remain = math.min(
          expected - received,
          part.end - requestStart + 1 - received,
        );
        if (remain <= 0) break;
        final take = chunk.length <= remain ? chunk : chunk.sublist(0, remain);
        pending.add(take);
        _bufferedBytes += take.length;
        received += take.length;
        part.requestReceived += take.length;
        _networkBytes += take.length;
        _siteRecvBytes[worker.siteIndex] =
            (_siteRecvBytes[worker.siteIndex] ?? 0) + take.length;
        final chunkAt = DateTime.now();
        final chunkInterval = chunkAt.difference(part.lastProgressAt);
        part.lastProgressAt = chunkAt;
        _recordChunkSample(worker.siteIndex, chunkInterval, receiving: true);
        _chunkMap[part.chunk] = worker.siteIndex + 1;
        if (pending.length >= flushThreshold) await flushPending();
      }
      await flushPending();
    } on TimeoutException {
      try {
        await flushPending();
      } catch (_) {}
      throw _ChunkFailure('连接停滞超过 ${timeout.stall.inSeconds} 秒');
    } catch (_) {
      try {
        await flushPending();
      } catch (_) {}
      rethrow;
    }
    final truncated = part.end < requestEnd;
    if (!truncated && written < expected) {
      throw _ChunkFailure('分片数据不完整（$written/$expected 字节）');
    }
    _requestCoordinator.recordSuccess(host);
    return written;
  }

  Future<void> _runSingleStream() async {
    _client = _createClient();
    final file = File(destPath);
    final savedRanges = await _loadResume();
    var resumeOffset = 0;
    if (savedRanges.ranges.isNotEmpty && savedRanges.ranges.first.$1 == 0) {
      final savedEnd = savedRanges.ranges.first.$2;
      if (await file.exists()) {
        final length = await file.length();
        resumeOffset = math.min(savedEnd + 1, length);
      }
    }
    if (!await file.exists()) await file.create();
    _raf = await file.open(mode: FileMode.append);
    if (resumeOffset == 0 && await file.length() > 0) {
      await _raf!.truncate(0);
    } else if (resumeOffset > 0) {
      await _raf!.truncate(resumeOffset);
    }
    _restoreCommittedRanges(
      resumeOffset > 0
          ? (ByteRangeSet()..add(0, resumeOffset - 1))
          : ByteRangeSet(),
    );
    _resumeActive = true;
    _completedBytes = resumeOffset;
    _initialCompletedBytes = resumeOffset;
    _startPipelineHash();
    _startSidecarTimer();
    _startSampling();
    _emit(DownloadPhase.downloading);

    final sources =
        report.sources
            .where((s) => s.usable && s.status != ProbeStatus.failed)
            .toList()
          ..sort((a, b) => b.score.compareTo(a.score));
    if (sources.isEmpty) {
      throw _ChunkFailure('没有可用下载源');
    }

    var fullRestarts = 0;
    // 每轮允许所有来源各试一次；只有上一轮确实写入了新字节才进入下一轮，
    // 因此“传到一半断开”可续传，而 404/连接失败不会空转三轮。
    for (var round = 0; round < 3 && !_abort; round++) {
      final bytesAtRoundStart = _completedBytes;
      for (final source in sources) {
        if (_abort) break;
        var requestOffset = resumeOffset;
        var written = 0;
        try {
          final request = await _client!.getUrl(Uri.parse(source.url));
          request.persistentConnection = true;
          request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
          request.headers.set(HttpHeaders.userAgentHeader, 'InkFetch/1.0');
          if (requestOffset > 0) {
            request.headers.set(
              HttpHeaders.rangeHeader,
              'bytes=$requestOffset-',
            );
          }
          final response = await request.close().timeout(
            const Duration(seconds: 6),
          );
          final status = response.statusCode;
          if (requestOffset > 0 && status == HttpStatus.ok) {
            // 源忽略了 Range。只允许整场任务发生一次安全的整份重启，避免每个
            // 镜像、每次重试都从头下载。当前 200 响应仍可直接使用。
            if (fullRestarts >= 1) {
              await response.drain<void>().catchError((_) {});
              continue;
            }
            fullRestarts++;
            requestOffset = 0;
            written = 0;
            resumeOffset = 0;
            _completedBytes = 0;
            _committedRanges.clear();
            _flushedRanges.clear();
            await _writeMutex.run(() => _raf!.truncate(0));
            _resumeWarning = '当前来源不支持断点，已从头下载一次';
          } else if (status != HttpStatus.ok &&
              status != HttpStatus.partialContent) {
            await response.drain<void>().catchError((_) {});
            continue;
          }

          final encoding = response.headers.value(
            HttpHeaders.contentEncodingHeader,
          );
          final encodingName = encoding?.toLowerCase();
          final compressed = encodingName != null && encodingName != 'identity';
          if (requestOffset > 0 &&
              (compressed || status != HttpStatus.partialContent)) {
            await response.drain<void>().catchError((_) {});
            throw _ChunkFailure('来源无法从已有偏移继续');
          }
          if (status == HttpStatus.partialContent) {
            final rawRange = response.headers.value(
              HttpHeaders.contentRangeHeader,
            );
            final range = rawRange == null ? null : parseContentRange(rawRange);
            if (range == null ||
                range.$1 != requestOffset ||
                (range.$3 != null && _total > 0 && range.$3 != _total)) {
              await response.drain<void>().catchError((_) {});
              throw _ChunkFailure('单流续传的 Content-Range 不匹配');
            }
            if (range.$3 != null && range.$3! > 0) _total = range.$3!;
          }

          // 单流可以整份解码；但压缩流的“已解码字节偏移”不等于远端偏移，
          // 中断后不能拿它请求 Range，只能从头再来。
          if (compressed && requestOffset == 0) {
            if (_total > 0) {
              await response.drain<void>().catchError((_) {});
              continue;
            }
            _committedRanges.clear();
          }
          if (_total == 0 && response.contentLength > 0 && !compressed) {
            _total = response.contentLength + requestOffset;
          }
          Stream<List<int>> body = response.timeout(_stallTimeout);
          if (compressed) {
            if (encodingName == 'gzip' || encodingName == 'x-gzip') {
              body = response.timeout(_stallTimeout).transform(gzip.decoder);
            } else if (encodingName == 'deflate') {
              body = response.timeout(_stallTimeout).transform(zlib.decoder);
            } else {
              await response.drain<void>().catchError((_) {});
              continue;
            }
          }
          await for (final chunk in body) {
            if (_abort) throw _AbortSignal();
            if (_paused) {
              await _idleWhilePaused();
            }
            if (chunk.isEmpty) continue;
            final offset = requestOffset + written;
            if (compressed) {
              try {
                await _writeMutex.run(() async {
                  await _raf!.setPosition(offset);
                  await _raf!.writeFrom(chunk);
                });
              } catch (error) {
                final kind = _storageFailureKind(error);
                if (kind != null) {
                  throw _ChunkFailure(
                    _storageFailureMessage(kind),
                    kind: kind,
                    fatalTask: true,
                  );
                }
                rethrow;
              }
            } else {
              await _writeAt(offset, chunk);
            }
            written += chunk.length;
            _completedBytes = offset + chunk.length;
            _sessionBytes += chunk.length;
          }
          if (_total > 0 && _completedBytes < _total) {
            await _flushAndPersist();
            resumeOffset = compressed ? 0 : _completedBytes;
            if (compressed) await _raf!.truncate(0);
            continue;
          }
          if (_total == 0) _total = _completedBytes;
          return;
        } on _AbortSignal {
          rethrow;
        } catch (_) {
          await _flushAndPersist();
          if (written > 0 &&
              resumeOffset == 0 &&
              !_committedRanges.isNotEmpty) {
            // 压缩流或无法确认偏移的响应不留下虚假前缀。
            resumeOffset = 0;
          } else {
            resumeOffset = math.max(resumeOffset, _completedBytes);
          }
          continue;
        }
      }
      // 一整轮都没有新增落盘字节：继续重试只会重复同一个错误。
      if (_completedBytes <= bytesAtRoundStart) break;
    }
    if (_abort && _cancelled) {
      throw _AbortSignal();
    }
    throw _ChunkFailure('所有下载源单流下载均失败');
  }

  AdaptiveTimeoutPolicy _timeoutForSite(int siteIndex) {
    return _timeoutsBySite.putIfAbsent(
      siteIndex,
      () => AdaptiveTimeoutPolicy(
        rttEwmaMs: math.max(20, _sites[siteIndex].latencyMs),
      ),
    );
  }

  void _recordResponseRtt(int siteIndex, int sampleMs) {
    final current = _timeoutForSite(siteIndex);
    _timeoutsBySite[siteIndex] = current.recordRtt(sampleMs);
  }

  void _recordChunkSample(
    int siteIndex,
    Duration elapsed, {
    required bool receiving,
  }) {
    final current = _timeoutForSite(siteIndex);
    _timeoutsBySite[siteIndex] = current.recordChunk(
      elapsed,
      receiving: receiving,
    );
  }

  HttpClient _createClient() {
    return (clientFactory?.call() ?? HttpClient())
      ..connectionTimeout = const Duration(seconds: 20)
      ..idleTimeout = const Duration(seconds: 30)
      ..maxConnectionsPerHost = 48
      ..autoUncompress = false
      ..userAgent = 'InkFetch/1.0'
      ..findProxy = ((uri) => HttpClient.findProxyFromEnvironment(uri));
  }

  Future<void> _waitBeforeRetry(Duration delay) async {
    var remaining = delay;
    while (remaining > Duration.zero && !_abort && !_paused) {
      final step = remaining > const Duration(milliseconds: 100)
          ? const Duration(milliseconds: 100)
          : remaining;
      await Future<void>.delayed(step);
      remaining -= step;
    }
  }

  Future<void> _idleWhilePaused() async {
    while (_paused && !_abort) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    if (_abort) throw _AbortSignal();
  }

  /// 重新计算每个源应该分到几条连接。
  ///
  /// 这是自适应调度的唯一决策点，也是「后期降速」的解药。
  ///
  /// 旧版本只能在轮次边界调用它，而轮次要等队列排空才结束——于是整场
  /// 下载几乎都在用开局的配额跑，中途出现的「某源限流 / 某源变慢」既
  /// 不会让它少拿连接，也不会让空闲的连接挪给别人。源与源之间的速度差
  /// 在开局那几秒之后就彻底固化了。
  ///
  /// 现在它在每个观测窗口结算之后被调用（[_settleWindow]），配额因此能
  /// 跟着实测速度随时变。
  /// 尾段预切分：进度进入最后 10% 后，把未完成大分片切成 ≤1MiB 的小段。
  ///
  /// 只切队列里和在途的「剩余 >2MiB」大段，已经不足 1.25MiB 的尾部不动。
  /// 在途段沿用 `_stealTail` 的同一套记账：压低持有者的 `end`，把后半段
  /// 插进队列由别的空闲槽位正常领取。这样不打断当前连接，也不会产生空洞。
  // 仅在尾段确实有在途大块、且有空闲槽位时由 _stealTail 按成本策略拆分；
  // 不再预先批量切碎队列分片（那会在正常高速下载上把请求数放大数倍）。
  void _presplitTail() {
    if (_total <= 0 || report.plan.singleStream) return;
    if (_completedBytes * 10 < _total * 9) return;

    // 队列分片保持原粒度；这里只处理真正在途且剩余仍很大的分片，
    // 且最多切出 4 个尾巴，避免把 2MiB 的普通分片也预切碎。
    var splits = 0;
    for (final part in List<_Part>.of(_inFlight)) {
      if (splits >= 4) break;
      if (part.remaining <= 2 * _tailPresplitSegment) continue;
      final cut = part.start + part.written + _tailPresplitSegment;
      if (cut <= part.start + part.written || cut > part.end) continue;
      final tail = _Part(part.chunk, cut, part.end);
      part.end = cut - 1;
      _queue.insert(0, tail);
      splits++;
    }
  }

  void _replan({bool allowReexplore = false}) {
    final now = DateTime.now();
    _releaseExpiredSites(now);

    final indexes = <int>[
      for (var i = 0; i < _sites.length; i++)
        if (!_siteDisabled.contains(i)) i,
    ];
    if (indexes.isEmpty) {
      for (final key in _targetQuota.keys.toList()) {
        _targetQuota[key] = 0;
      }
      // 所有源都退位了也不能就此放弃：候选池正是为这一刻准备的。
      // 这里必须继续往下走（而不是直接 return），否则「源一挂就整场
      // 失败」的老毛病会原样复现——补源的机会恰恰在最需要的时候。
      _reviveBestSite();
      _topUpFromPool();
      _rebindSlots();
      return;
    }

    _presplitTail();

    // 尾段：剩下的活已经不够每条连接都分到一份。
    //
    // 队列排空、在途分片又少于连接数时，剩下那点字节不够分的。此时
    // 各源的窗口吞吐不再反映「谁更快」——它只反映「谁分到了多少活」。
    // 拿这种数字去降权、停用源，等于把收尾仅剩的帮手全停掉：进度越
    // 到后面越慢，最后所有源都停掉。
    //
    // 所以尾段配额原样保留，让所有连接都留着去抢尾。
    if (_workScarce) {
      _topUpFromPool();
      _rebindSlots();
      return;
    }

    // 观测必须与 indexes 同序构造：引擎返回的 quotas 是按 observations 的
    // 位置回写的，一旦顺序错位，配额就会悄悄串到别的源上——表现是某个源
    // 莫名拿到几十条连接，而真正快的源只剩 1 条，且很难从日志看出来。
    final observations = <SourceObservation>[];
    for (final index in indexes) {
      final site = _sites[index];
      final progress = _progressByIndex[index];
      final cap = math.max(
        1,
        math.min(math.max(1, _slotBudget), site.maxConns),
      );
      // 本窗口没采到数据（例如整个 pass 只跑了 200ms）时，退回上一次的
      // 观测值：拿 0 去喂「连续零字节」判据会冤枉一个其实健康的源。
      final observed = _windowBps[index] ?? progress?.speedBps ?? 0;
      final previous = _prevWindowBps[index] ?? 0;
      final reexplore = allowReexplore && (_locked[index] ?? false);
      // currentQuota 必须是「本窗口**开始**时实际在跑几条」，previousQuota
      // 是「上一窗口开始时几条」。这两个值不能同源——写成同一个会让引擎
      // 永远看到 previousQuota == currentQuota，「加了连接没换来吞吐就锁定」
      // 这条保护完全失效（永远判不出「加过」）。
      final currentQuota = (_targetQuota[index] ?? site.connections).clamp(
        1,
        cap,
      );
      observations.add(
        SourceObservation(
          siteIndex: index,
          currentQuota: currentQuota,
          observedBps: observed,
          previousBps: previous,
          maxConns: cap,
          errors: _passErrors[index] ?? 0,
          consecutiveZeroWindows: _zeroStreak[index] ?? 0,
          peakBps: _peakBps[index] ?? 0,
          locked: reexplore ? false : (_locked[index] ?? false),
          previousQuota: _prevQuota[index] ?? 0,
          coldUntil: _coldUntil[index],
        ),
      );
    }

    final decision = reallocateByMarginalGain(
      observations: observations,
      totalBudget: math.max(1, _slotBudget),
      now: now,
    );

    // 回写状态供下一窗口使用：先把「本窗口开始时的配额」挪进 previousQuota
    // 槽，再写本轮决策结果。顺序反了就会把上面那个 bug 又写回来。
    for (var i = 0; i < indexes.length; i++) {
      _prevQuota[indexes[i]] = observations[i].currentQuota;
    }
    for (var i = 0; i < indexes.length; i++) {
      final index = indexes[i];
      final quota = decision.quotas[i];
      _locked[index] = decision.locked[i];
      final peak = decision.peakBps[index];
      if (peak != null) _peakBps[index] = peak;
      _targetQuota[index] = quota;
      _syncProgress(index, quota, decision.reasons[index]);
      if (decision.disabled.contains(index)) {
        _disableSite(index, const Duration(seconds: 10));
      }
    }
    _coldUntil
      ..clear()
      ..addAll(decision.coldUntil);

    _globalDegraded = detectGlobalDegradation(
      predictedBps: _sites.fold<int>(0, (sum, site) => sum + site.speedBps),
      recentWindows: _recentWindowTotals,
    );

    // 名额空着就补源：把退位的源腾出来的连接用起来。
    _topUpFromPool();

    // 配额变了，槽位的绑定也要跟着变。
    _rebindSlots();
  }

  /// 剩下的活是不是已经不够每条连接都分到一份。
  ///
  /// 队列排空、在途分片又少于连接数，就是尾段：剩下那点字节不够分的，
  /// 空闲连接只能靠抢尾来帮忙。
  bool get _workScarce {
    if (_slots.isEmpty) return false;
    final scarce = _queue.isEmpty && _inFlight.length < _slots.length;
    if (scarce && !_tailStarted && _inFlight.isNotEmpty) {
      _tailStarted = true;
      _tailWatch.start();
    }
    return scarce;
  }

  /// 这个源是不是当前唯一活着的源。
  bool _isLastLiveSource(int index) {
    for (var i = 0; i < _sites.length; i++) {
      if (i == index) continue;
      if (!_siteDisabled.contains(i)) return false;
    }
    return true;
  }

  /// 所有源都退位时，把之前表现最好的那个放回来。
  ///
  /// 退位的冷却期是 8~10 秒，而尾段往往只剩几秒——干等冷却到期等于让
  /// 下载停在那儿。所有源都退位时，正确做法是立刻放一个回来：它多半
  /// 只是刚被限流，再试一次常常就通了。
  void _reviveBestSite() {
    if (_sites.isEmpty) return;
    var best = -1;
    var bestBytes = -1;
    for (var i = 0; i < _sites.length; i++) {
      if (!_siteDisabled.contains(i)) continue;
      final bytes = _siteBytes[i] ?? 0;
      if (bytes > bestBytes) {
        bestBytes = bytes;
        best = i;
      }
    }
    if (best < 0) return;
    _siteDisabled.remove(best);
    _siteDisabledUntil.remove(best);
    _passErrors.remove(best);
    _zeroStreak[best] = 0;
    _targetQuota[best] = math.max(1, _targetQuota[best] ?? 1);
    _syncProgress(best, _targetQuota[best]!, null);
  }

  /// 让一个源退位。
  ///
  /// 退位不是永久的：[_siteDisabledUntil] 记着解禁时间，线路恢复后它还能
  /// 回来。永久排除等于让这个源本次下载再也上不了场，哪怕线路早就好了——
  /// 而限流、镜像抽风都是会恢复的。
  void _disableSite(int index, Duration cooldown, {bool fatalIfLast = false}) {
    // 最后一个活着的源不能停。
    //
    // 停掉它就没人能下这单了：分片级的重试还能再试它几轮——慢，但
    // 不是死；而候选池里此刻也未必有测通过的替补。宁可慢下来，也不能
    // 把整场下载直接作废。
    if (_isLastLiveSource(index) && _poolReady.isEmpty) {
      _targetQuota[index] = math.max(1, _targetQuota[index] ?? 1);
      _syncProgress(index, _targetQuota[index]!, null);
      return;
    }
    _siteDisabled.add(index);
    final until = DateTime.now().add(cooldown);
    final existing = _siteDisabledUntil[index];
    if (existing == null || existing.isBefore(until)) {
      _siteDisabledUntil[index] = until;
    }
    _targetQuota[index] = 0;
    _syncProgress(index, 0, TuneReason.disabled);

    // 立刻解绑：还绑在这个源上的槽位必须马上换人。
    //
    // 不解绑的话，它们会继续往一个刚被判定为「坏了」的源上派活，
    // 把分片的重试次数耗光，最后分片被挂起、整场下载作废——而候选池
    // 里明明还有能用的源。解绑不影响正在传输的那一片：请求的地址在
    // 发起时就固定了。
    for (final slot in _slots) {
      if (slot.siteIndex == index) {
        _bindSlot(slot, -1);
      }
    }

    // 所有源都退位、候选池也空了：这场下载没有指望了，立刻失败。
    //
    // 为什么不等冷却结束再试：刚退位的源是**连续失败**才退的，等它冷却
    // 完再试大概率还是失败，而每个分片都要为此耗掉 9 次重试 × 150ms
    // 退避——用户看到的是一场漫长的无效重试。直接报错至少让人知道该
    // 重试了（断点续传会保住已下载的部分）。
    //
    // 候选池里还有货就另说：那才是真正的希望，后台补测会把可用源送上来。
    if (!fatalIfLast) return;
    if (_hasLiveSource()) return;
    if (_poolReady.isNotEmpty || _poolStandby.isNotEmpty) return;
    _fatalError = '所有下载源都已失效，没有可用的替补';
    _abort = true;
  }

  /// 还有没有活着的源。
  bool _hasLiveSource() {
    for (var i = 0; i < _sites.length; i++) {
      if (!_siteDisabled.contains(i)) return true;
    }
    return false;
  }

  /// 解禁到期的源。
  void _releaseExpiredSites(DateTime now) {
    if (_siteDisabledUntil.isEmpty) return;
    final expired = <int>[
      for (final entry in _siteDisabledUntil.entries)
        if (!now.isBefore(entry.value)) entry.key,
    ];
    for (final index in expired) {
      _siteDisabledUntil.remove(index);
      _siteDisabled.remove(index);
      _passErrors.remove(index);
      _zeroStreak[index] = 0;
      _syncProgress(index, _targetQuota[index] ?? 0, null);
    }
  }

  /// 把新的配额同步到界面上用的 SiteProgress。
  ///
  /// SiteProgress.connections 是 final 的，重配后要换一个新对象，否则
  /// 用户看到的永远是首次分配的数——自适应在跑，但界面像没反应。
  void _syncProgress(int index, int quota, TuneReason? reason) {
    final progress = _progressByIndex[index];
    if (progress == null) return;
    final disabled = _siteDisabled.contains(index);
    final throttled =
        reason == TuneReason.starved || reason == TuneReason.halved;
    if (progress.connections == quota &&
        progress.disabled == disabled &&
        progress.throttled == throttled) {
      return;
    }
    final fresh = SiteProgress(
      id: progress.id,
      name: progress.name,
      lane: progress.lane,
      connections: quota,
      speedBps: progress.speedBps,
      bytes: progress.bytes,
      errors: progress.errors,
      disabled: disabled,
      promoted: progress.promoted,
      throttled: throttled,
    );
    _progressByIndex[index] = fresh;
    _siteProgress[index] = fresh;
  }

  // ── 候选池 ─────────────────────────────────────────────────────────

  /// 把探测阶段攒下的候选装进池子。
  void _initPool() {
    _poolReady
      ..clear()
      ..addAll(report.pool.ready);
    _poolStandby
      ..clear()
      ..addAll(report.pool.standby);
    _poolRejected
      ..clear()
      ..addAll(report.pool.rejected);
  }

  /// 名额空着就补源。
  ///
  /// 这就是「连接数回收再利用」：某个源退位之后，它的名额不能白放着——
  /// 空着的名额就是白白浪费掉的带宽上限。从候选池补一个源进来，名额立刻
  /// 有人用；它要是真不行，下一轮会被降权或退位，届时再补下一个。
  ///
  /// 引擎把配额发得比预算少，只可能是「所有源的连接上限加起来还不够」，
  /// 这正是需要更多源的时候——所以这个条件不会误触发。
  void _topUpFromPool() {
    if (_poolReady.isEmpty) return;
    final budget = math.max(1, _slotBudget);
    var guard = 0;
    while (guard < 3 &&
        _sites.length < _maxActiveSites &&
        _poolReady.isNotEmpty) {
      var assigned = 0;
      for (final quota in _targetQuota.values) {
        assigned += quota;
      }
      if (assigned >= budget) {
        // 整体网络劣化时，名额已经分满也不算数：这时候需要的是**换源**
        // 而不是把每个源都削一遍——后者只会让总吞吐更低。
        //
        // 所以这里允许最多超出预算 2 条连接去换源，代价可控，收益是
        // 「所有镜像一起变慢」时不至于彻底卡住。
        if (!_globalDegraded) break;
        if (assigned >= budget + 2) break;
        if (!_promoteCandidate(1)) break;
        guard++;
        continue;
      }
      final idle = budget - assigned;
      if (idle <= 0) break;
      if (!_promoteCandidate(math.min(idle, 4))) break;
      guard++;
    }
  }

  /// 从候选池启用一个新源。
  ///
  /// 前提是「已经测过且通过首段校验」——储备源要先补测。这条铁律不能松：
  /// 把错误页或旧版本拼进结果，比慢更糟。
  bool _promoteCandidate(int connections) {
    if (_poolReady.isEmpty) return false;
    final candidate = _poolReady.removeAt(0);
    final probe = candidate.probe;
    if (probe == null ||
        probe.identityOk != true ||
        probe.status == ProbeStatus.failed ||
        !probe.supportsRange) {
      _poolRejected.add(candidate);
      return false;
    }
    final index = _sites.length;
    final quota = math.max(1, connections);
    _sites.add(
      SiteAllocation(
        id: candidate.id,
        name: candidate.name,
        url: candidate.url,
        lane: candidate.lane,
        connections: quota,
        score: probe.score,
        speedBps: probe.speedBps,
        maxConns: candidate.maxConns,
      ),
    );
    final progress = SiteProgress(
      id: candidate.id,
      name: candidate.name,
      lane: candidate.lane,
      connections: quota,
      promoted: true,
    );
    _siteProgress.add(progress);
    _progressByIndex[index] = progress;
    _targetQuota[index] = quota;
    _siteBound[index] = 0;
    _promotedCount++;
    return true;
  }

  /// 在后台补测储备源，把候选池填起来。
  ///
  /// 为什么要后台做：储备源大多没测过，开局就测会拖慢「开始下载」的等待
  /// 时间——那是最不该让人等的地方。但下载过程中一旦有源退位，替补必须
  /// 「现成」，所以趁还在下载的时候悄悄测好，等真需要时立刻能用。
  ///
  /// 补测用独立客户端，不占用下载的连接池；样本也只用 64KB（刚好够算出
  /// 身份哈希），对下载带宽的影响可以忽略。
  Future<void> _probeStandbyCandidates() async {
    if (_poolProbeRunning) return;
    if (_poolStandby.isEmpty) return;
    if (_poolReady.length >= _poolReadyTarget) return;
    final now = DateTime.now();
    if (now.difference(_lastPoolProbe) < _poolProbeInterval) return;
    _lastPoolProbe = now;
    _poolProbeRunning = true;
    try {
      final batch = _poolStandby.take(_poolProbeBatch).toList();
      _poolStandby.removeRange(0, batch.length);
      final candidatePriority = {for (final c in batch) c.id: c.priority};
      final results = await probeCandidateBatch(
        batch.map((c) => c.toCandidate()).toList(),
        parsed,
        ProbeOptions(
          probeBytes: _poolProbeBytes,
          timeout: const Duration(seconds: 5),
        ),
        baselineHash: report.baselineHash,
        baselineSize: report.totalSize,
      );
      for (final probe in results) {
        final candidate = PoolCandidate(
          id: probe.id,
          name: probe.name,
          url: probe.url,
          lane: probe.lane,
          maxConns: probe.maxConns,
          priority: candidatePriority[probe.id] ?? 100,
          experimental: probe.experimental,
          probe: probe,
        );
        if (probe.identityOk == true &&
            probe.status == ProbeStatus.healthy &&
            probe.supportsRange) {
          _poolReady.add(candidate);
        } else {
          _poolRejected.add(candidate);
        }
      }
      _poolReady.sort(
        (a, b) => (b.probe?.score ?? 0).compareTo(a.probe?.score ?? 0),
      );
    } catch (_) {
      // 补测失败不影响下载：储备源本来就是增强项，不是必需项。
    } finally {
      _poolProbeRunning = false;
    }
    // 补测完成后立刻把 ready 候选换成连接配额，不等下一次窗口结算。
    // 这里与 _replan 一样只在同步段内改配额与绑定，不跨 await。
    if (_running && _passActive && !_abort && !_cancelled) {
      _topUpFromPool();
      _rebindSlots();
    }
  }

  /// 给毒化的分片一次重新分配的机会。
  ///
  /// 触发条件是「候选池里有新源进来了」——新源意味着之前失败的那些未必是
  /// 唯一的选择。换一个源再试一次，比直接宣告失败划算。
  void _rescuePoisonedChunks() {
    if (_poisonedChunks.isEmpty) return;
    final rescued = <int>[];
    for (final chunkIndex in _poisonedChunks.toList()) {
      final start = chunkIndex * _chunkSize;
      final end = start + _chunkLength(chunkIndex) - 1;
      // 抢尾 / 拆分 / 重复下载会让同一分片里的完成区间不再是「从头连续」，
      // 例如尾部先完成、中间仍有空洞。只按已完成字节数当作前缀续下会跳过
      // 空洞，队列清空后表现为「下载不完整（X/Y 字节）」。
      // 因此以真实提交区间为准，把分片内所有缺失段逐段重新入队。
      final missing = _committedRanges.missing(start, end);
      if (missing.isEmpty) {
        _poisonedChunks.remove(chunkIndex);
        continue;
      }
      for (final range in missing) {
        _queue.add(_Part(chunkIndex, range.$1, range.$2));
      }
      rescued.add(chunkIndex);
    }
    for (final chunkIndex in rescued) {
      _poisonedChunks.remove(chunkIndex);
      _attempts[chunkIndex] = 0;
      _chunkSiteFailures.remove(chunkIndex);
    }
  }

  /// 把一个「所有源都下不动」的分片挂起。
  ///
  /// 挂起的前提是**真有替补可等**：别的活着的源，或者候选池里的备用源。
  /// 没有的话必须立刻失败——继续挂着只会让剩下的分片一个一个耗完重试
  /// 次数（每片 9 次 × 150ms 退避），用户等到的不是「换个源再试」，
  /// 而是一场漫长的无效重试。那比直接报错糟糕得多：报错至少让人知道
  /// 该重试了。
  ///
  /// 有替补可等时就不立刻失败：旧实现一旦某个分片重试超次数就直接
  /// abort，把整场已经下到 90% 的下载全部作废。现在只是把它挂起，
  /// 等候选池送来新源再救，那时失败范围已经小到可以单独重试。
  void _poisonChunk(int chunkIndex) {
    _poisonedChunks.add(chunkIndex);
    if (_hasRescueCandidate(chunkIndex)) return;
    _fatalError = '分片 #$chunkIndex 在所有可用下载源上都失败了';
    _abort = true;
  }

  /// 还有没有可能接手的源。
  bool _hasRescueCandidate(int chunkIndex) {
    if (_poolReady.isNotEmpty) return true;
    for (var i = 0; i < _sites.length; i++) {
      if (_siteDisabled.contains(i)) continue;
      if ((_targetQuota[i] ?? 0) <= 0) continue;
      final failures = _chunkSiteFailures[chunkIndex]?[i] ?? 0;
      if (failures < _maxSiteChunkAttempts) return true;
    }
    return false;
  }

  int _chunkLength(int index) {
    final start = index * _chunkSize;
    return math.min(_chunkSize, _total - start);
  }

  Future<ByteRangeSet> _loadResume() async {
    final empty = ByteRangeSet();
    try {
      final json = await resumeStore.load(destPath);
      if (json == null) return empty;
      // 不同 URL 的数据绝不能混；总长度不同则连字节坐标系都不一样。
      if (json['url'] != parsed.normalized) return empty;
      if (json['total'] != _total) return empty;

      final savedSourceId = json['sourceId'] as String?;
      SourceProbe? sameSource;
      for (final source in report.sources) {
        if (source.id == savedSourceId) {
          sameSource = source;
          break;
        }
      }
      final identity = ResumeIdentity.compare(
        saved: json,
        currentEtag: sameSource?.etag,
        currentLastModified: () {
          for (final source in report.sources) {
            final value = source.lastModified;
            if (value != null && value.isNotEmpty) return value;
          }
          return null;
        }(),
        currentExpectedSha256: report.expectedSha256,
        currentReleaseIdentity: parsed.releaseResumeIdentity,
      );
      if (identity.changed) {
        _resumeWarning = '远端文件已变化，旧断点已作废，将重新下载';
        return empty;
      }
      if (identity.decision == ResumeIdentityDecision.unverifiable) {
        _resumeWarning = report.expectedSha256 != null
            ? '无法确认远端文件是否更新，将继续恢复并在完成后核对官方摘要'
            : '无法确认远端文件是否更新，将保守恢复；如有疑问请重新下载';
      }

      // 新格式：绝对字节区间。它不依赖当前分片边界，因此布局变化、抢尾
      // 和一个分片被拆成多个缺失段时都能恢复。
      if (json['ranges'] is List) {
        final ranges = ByteRangeSet.fromJson(json['ranges'], total: _total);
        _resumedBytes = ranges.length;
        return ranges;
      }

      final completed = (json['completed'] as List<dynamic>? ?? [])
          .whereType<num>()
          .map((e) => e.toInt())
          .toList();
      if (json['chunkSize'] == _chunkSize &&
          json['chunkCount'] == _chunkCount) {
        final ranges = ByteRangeSet();
        for (final index in completed) {
          if (index < 0 || index >= _chunkCount) continue;
          final start = index * _chunkSize;
          ranges.add(start, start + _chunkLength(index) - 1);
        }
        _resumedBytes = ranges.length;
        return ranges;
      }
      // 旧格式布局变化时仍走保守迁移：只复用被旧完整分片完全覆盖的新分片。
      // 不能把旧分片的部分前缀当成完整数据，因为旧 sidecar 根本没有记录
      // 那些字节的位置。
      final oldChunkSize = json['chunkSize'];
      final oldChunkCount = json['chunkCount'];
      if (oldChunkSize is! num || oldChunkCount is! num) return empty;
      final migrated = migrateCompletedChunks(
        total: _total,
        oldChunkSize: oldChunkSize.toInt(),
        oldChunkCount: oldChunkCount.toInt(),
        newChunkSize: _chunkSize,
        oldCompleted: completed,
      );
      _migratedChunks = migrated.length;
      final ranges = ByteRangeSet();
      for (final index in migrated) {
        final start = index * _chunkSize;
        ranges.add(start, start + _chunkLength(index) - 1);
      }
      _resumedBytes = ranges.length;
      return ranges;
    } catch (_) {
      return empty;
    }
  }

  void _restoreCommittedRanges(ByteRangeSet ranges) {
    _committedRanges.clear();
    for (final range in ranges.ranges) {
      _committedRanges.add(range.$1, range.$2);
    }
    _flushedRanges = _committedRanges.clone();
  }

  /// 只有 [offset, offset+length) 的 writeFrom 成功返回后才调用。
  DownloadFailureKind? _storageFailureKind(Object error) {
    final issue = _storageGuard.classifyFileSystemError(error);
    return switch (issue) {
      StorageIssue.insufficientSpace => DownloadFailureKind.diskFull,
      StorageIssue.permissionDenied => DownloadFailureKind.permission,
      StorageIssue.readOnly => DownloadFailureKind.readOnly,
      StorageIssue.fileLocked => DownloadFailureKind.fileLocked,
      StorageIssue.fileTooLarge => DownloadFailureKind.fileTooLarge,
      _ => null,
    };
  }

  String _storageFailureMessage(DownloadFailureKind kind) {
    return switch (kind) {
      DownloadFailureKind.diskFull => '磁盘空间不足，下载已停止；请清理空间或更换保存目录',
      DownloadFailureKind.permission => '没有写入权限，请重新选择保存目录',
      DownloadFailureKind.readOnly => '保存位置为只读，请更换目录',
      DownloadFailureKind.fileLocked => '目标文件被其他程序占用，请关闭后重试',
      DownloadFailureKind.fileTooLarge => '当前文件系统不支持这么大的文件，请更换磁盘',
      _ => '写入本地文件失败',
    };
  }

  Future<int> _writeAt(
    int offset,
    List<int> bytes, {
    int? chunkIndex,
    int? siteIndex,
    bool duplicate = false,
  }) async {
    if (bytes.isEmpty) return 0;
    final watch = Stopwatch()..start();
    _writeDepthMax = math.max(_writeDepthMax, _writeMutex.waitingLength + 1);
    try {
      return await _writeMutex.run(() async {
        final before = _committedRanges.length;
        final index = chunkIndex;
        final chunkStart = index == null || index < 0
            ? null
            : index * _chunkSize;
        await _raf!.setPosition(offset);
        await _raf!.writeFrom(bytes);
        _recordCommittedWrite(offset, bytes.length);
        final added = math.max(0, _committedRanges.length - before);
        if (index != null && chunkStart != null) {
          final afterChunk = _committedRanges
              .intersect(chunkStart, chunkStart + _chunkLength(index) - 1)
              .length;
          _chunkDoneBytes[index] = afterChunk;
          if (afterChunk >= _chunkLength(index)) {
            _completedChunkSet.add(index);
          }
        }
        if (added > 0) {
          _completedBytes += added;
          _sessionBytes += added;
        }
        if (siteIndex != null && siteIndex >= 0) {
          _siteBytes[siteIndex] = (_siteBytes[siteIndex] ?? 0) + bytes.length;
        }
        if (duplicate) _duplicateBytes += bytes.length;
        return added;
      });
    } catch (error) {
      final kind = _storageFailureKind(error);
      if (kind != null) {
        throw _ChunkFailure(
          _storageFailureMessage(kind),
          kind: kind,
          fatalTask: true,
        );
      }
      rethrow;
    } finally {
      watch.stop();
      _writeWaitMs += watch.elapsedMilliseconds;
    }
  }

  void _recordCommittedWrite(int offset, int length) {
    if (length <= 0 || offset < 0) return;
    final proposedEnd = offset + length - 1;
    final end = _total > 0 ? math.min(_total - 1, proposedEnd) : proposedEnd;
    if (end >= offset) _committedRanges.add(offset, end);
  }

  int _sidecarTicks = 0;

  void _startSidecarTimer() {
    _sidecarTimer?.cancel();
    _sidecarTicks = 0;
    _sidecarTimer = Timer.periodic(const Duration(seconds: 3), (_) {
      _sidecarTicks++;
      // 每 3 秒只把已经写入页缓存的分片区间记入 sidecar，不再对整文件
      // 做 fsync；整文件 flush 每 30 秒一次，暂停/结束时再强制落盘。
      // 这样不会让一次全文件 fsync 卡住所有分片写入（进而反压 TCP）。
      if (_sidecarTicks % 10 == 0) {
        unawaited(_flushAndPersist());
      } else {
        _maybePersistResume(force: true);
      }
    });
  }

  Future<void> _flushAndPersist() async {
    final raf = _raf;
    if (raf == null) return;
    try {
      await _writeMutex.run(() => raf.flush());
    } catch (_) {
      return;
    }
    // 只有刷盘成功后才推进可持久化区间，避免重启后读到“已保存但未落盘”的数据。
    _flushedRanges = _committedRanges.clone();
    _maybePersistResume(force: true);
  }

  void _maybePersistResume({bool force = false}) {
    if (!_resumeActive) return;
    final now = DateTime.now();
    if (!force && now.difference(_lastSidecarWrite).inSeconds < 2) return;
    _lastSidecarWrite = now;
    // 常规进度记录使用已经 writeFrom 成功的区间（页缓存中可见，
    // 进程崩溃/被杀后可以恢复）；强制 flush 只用于定期与暂停/结束时的
    // 持久性加固，避免每 3 秒阻塞写锁。
    final ranges = _committedRanges;
    final completed = <int>[];
    for (var i = 0; i < _chunkCount; i++) {
      final start = i * _chunkSize;
      final length = _chunkLength(i);
      if (ranges.intersect(start, start + length - 1).length >= length) {
        completed.add(i);
      }
    }
    SourceProbe? identitySource;
    for (final site in _sites) {
      for (final source in report.sources) {
        if (source.id == site.id) {
          identitySource = source;
          break;
        }
      }
      if (identitySource != null) break;
    }
    final payload = <String, dynamic>{
      'version': 2,
      'url': parsed.normalized,
      'total': _total,
      'sourceId': identitySource?.id,
      'etag': identitySource?.etag,
      'lastModified': identitySource?.lastModified,
      'expectedSha256': report.expectedSha256,
      'releaseIdentity': parsed.releaseResumeIdentity,
      'chunkSize': _chunkSize,
      'chunkCount': _chunkCount,
      'completed': completed,
      'ranges': ranges.toJson(),
    };
    try {
      _sidecarPending = _sidecarPending.then((_) async {
        try {
          await resumeStore.save(destPath, payload);
        } catch (_) {}
      });
    } catch (_) {}
  }

  void _startSampling() {
    _lastSampleBytes = _downloadedNow();
    _speedDeltas.clear();
    _instantSpeed = 0;
    _windowTicks = 0;
    _windowStartMs = DateTime.now().millisecondsSinceEpoch;
    _siteLastSample.clear();
    _siteLastRecvSample
      ..clear()
      ..addAll(Map<int, int>.of(_siteRecvBytes));
    _sampleTimer?.cancel();
    _sampleTimer = Timer.periodic(_sampleInterval, (_) {
      final downloaded = _downloadedNow();
      final delta = downloaded - _lastSampleBytes;
      _lastSampleBytes = downloaded;
      _instantSpeed = math
          .max(0, (delta / _sampleInterval.inMilliseconds) * 1000)
          .round();
      // 最近 8 个样本（约 2.4 秒）滚动平均，速度数字不再每 300ms 抖动。
      _speedDeltas.add(math.max(0, delta));
      while (_speedDeltas.length > 8) {
        _speedDeltas.removeAt(0);
      }
      final speedSum = _speedDeltas.fold<int>(0, (a, b) => a + b);
      _currentSpeed =
          (speedSum / (_speedDeltas.length * _sampleInterval.inMilliseconds) *
                  1000)
              .round();
      for (var i = 0; i < _siteProgress.length; i++) {
        final progress = _siteProgress[i];
        if (progress.disabled) continue;
        // 用连续计数而不是分片完成时的字节数：见 [_siteBytes] 的说明。
        final bytes = _siteBytes[i] ?? 0;
        final oldBytes = _siteLastSample[i] ?? bytes;
        _siteLastSample[i] = bytes;
        final delta = math.max(0, bytes - oldBytes);
        final siteSpeed = math
            .max(0, (delta / _sampleInterval.inMilliseconds) * 1000)
            .round();
        progress.speedBps = siteSpeed;
        // 自适应判据要的是「一个窗口内这个源到底传了多少」。用网络接收
        // 连续计数，而不是等分片写完才累加的 _siteBytes：1MB 的写入缓冲
        // 会让 1.5s 窗口里的试探加连接看不到任何增量，随即被误判回退。
        // 同时累加时也顺便把每个源的即时速度刷成真实网络吞吐。
        final recvBytes = _siteRecvBytes[i] ?? 0;
        final oldRecv = _siteLastRecvSample[i] ?? recvBytes;
        _siteLastRecvSample[i] = recvBytes;
        final recvDelta = math.max(0, recvBytes - oldRecv);
        _windowBytes[i] = (_windowBytes[i] ?? 0) + recvDelta;
        progress.speedBps = math
            .max(0, (recvDelta / _sampleInterval.inMilliseconds) * 1000)
            .round();
      }
      _windowTicks++;
      if (_windowTicks >= _adaptiveWindowTicks) {
        _settleWindow();
      }
      _hashPipeline?.updateRanges(_committedRanges);
      if (!_verifying && !_cancelled && _fatalError == null) {
        _emit(_paused ? DownloadPhase.paused : DownloadPhase.downloading);
      }
    });
  }

  /// 结算一个观测窗口：把累计字节折成 bps，推进「上一窗口」与零字节计数。
  ///
  /// 结算完立刻重算配额。这里改配额不会让「账面配额」和「实际连接数」
  /// 脱节——槽位在分片边界换绑定，差最多一个分片的距离（几秒），
  /// 而这正是「后期降速」需要被消掉的那段时间。
  ///
  /// 旧版本把决策放在轮次边界，等于整场下载都在用开局的配额跑。
  void _settleWindow() {
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final elapsedMs = math.max(1, nowMs - _windowStartMs);
    for (var i = 0; i < _sites.length; i++) {
      final bytes = _windowBytes[i] ?? 0;
      final bps = (bytes * 1000 / elapsedMs).round();
      _prevWindowBps[i] = _windowBps[i] ?? 0;
      _windowBps[i] = bps;
      if (bps > 0 && i < _sites.length) {
        // 跨任务记住这个 host 的近期实测速度，下一次探测直接优先用它。
        SourceHealthRegistry.instance.recordSuccess(
          _sites[i].url,
          speedBps: bps,
          supportsRange: true,
        );
      }
      if (bps <= 0) {
        // 「这个窗口零字节」有两种完全不同的含义：
        //   * 源拿到过分片却一个字节都没传 → 真停滞，该罚；
        //   * 源这一窗根本没拿到分片 → 尾段没活干，不该罚。
        //
        // 混为一谈的话，尾段所有源都会因为「闲着」被判成停滞、接连被
        // 停用，最后几十 KB 只能由一条连接慢慢磨——表现为越到后面越慢，
        // 最后所有源都停掉。
        final hadWork =
            (_siteAssigned[i] ?? 0) > 0 || (_siteInFlight[i] ?? 0) > 0;
        _zeroStreak[i] = hadWork ? (_zeroStreak[i] ?? 0) + 1 : 0;
      } else {
        _zeroStreak[i] = 0;
      }
      _windowBytes[i] = 0;
    }
    // 「这一窗有没有活干」是按窗口记的，结算完就清零。
    _siteAssigned.clear();
    // 全局劣化判据用的是**总**吞吐的逐窗口序列，不是累计值；这里使用
    // 未平滑的瞬时速度，避免滚动平均拖慢劣化判据的反应。
    _recentWindowTotals.add(_instantSpeed);
    if (_recentWindowTotals.length > 6) {
      _recentWindowTotals.removeAt(0);
    }
    _windowTicks = 0;
    _windowStartMs = nowMs;

    // 窗口结算完就重算配额：这是「运行期动态配权」的落点。
    //
    // 慢了立刻降权，快了立刻加连接，退位的源留下的名额也能立刻给候选池
    // 顶上来的新源。
    _replanCount++;
    _replan(allowReexplore: _replanCount % 10 == 0);

    // 顺手把储备源补测掉，等真需要时立刻能用。
    unawaited(_probeStandbyCandidates());
  }

  final Map<int, int> _siteLastSample = {};
  final Map<int, int> _siteLastRecvSample = {};

  void _stopTimers() {
    _sampleTimer?.cancel();
    _sampleTimer = null;
    _sidecarTimer?.cancel();
    _sidecarTimer = null;
  }

  int _downloadedNow() {
    // 展示口径包含已收到但仍在写缓冲里的字节；持久化只使用 _completedBytes。
    final received = _completedBytes + _bufferedBytes;
    return math.max(_completedBytes, received)
        .clamp(0, _total > 0 ? _total : 1 << 62)
        .toInt();
  }

  /// 下载阶段展示用的进度。
  ///
  /// 分子与界面上的「已下载字节数」共用 [_downloadedNow]（包含已收到但
  /// 还没落盘的字节），这样百分比文字、字节数和进度条始终指向同一个值；
  /// 下载阶段仍封顶 99.9%，把 100% 留给 completed 阶段，避免出现
  /// 「100% 但还卡在下载中」的观感。
  double _downloadPhaseProgress(int downloaded) {
    if (_total <= 0) return 0.0;
    return (downloaded / _total).clamp(0.0, 0.999).toDouble();
  }

  void _emit(DownloadPhase phase, {String? error, String? sha256}) {
    final downloaded = _total > 0 ? _downloadedNow() : _sessionBytes;
    final elapsedMs = _clock.elapsedMilliseconds;
    final speed = _currentSpeed;
    final remaining = math.max(0, _total - downloaded);
    int? eta;
    if (speed > 0 && _total > 0) {
      eta = remaining ~/ speed;
    }
    // ETA 做指数平滑后再给界面。300ms 采样下瞬时 ETA 抖动可达 ±40%，
    // 界面上那行「剩余时间」会每秒乱跳，看着像程序在慌。
    // 注意：**只影响展示**，控制决策用的是窗口吞吐（见 _settleWindow），
    // 绝不能拿这个平滑值去判断要不要降线程——它滞后于真实变化。
    final smoothedEta = _etaSmoother.update(eta);
    onUpdate(
      DownloadSnapshot(
        taskId: taskId,
        phase: phase,
        filename: parsed.filename,
        destPath: destPath,
        downloaded: downloaded,
        total: _total,
        speedBps: speed,
        etaSecs: smoothedEta,
        elapsedMs: elapsedMs,
        sites: [
          for (var i = 0; i < _siteProgress.length; i++)
            SiteProgress(
              id: _siteProgress[i].id,
              name: _siteProgress[i].name,
              lane: _siteProgress[i].lane,
              connections: _siteProgress[i].connections,
              speedBps: _siteProgress[i].speedBps,
              // 分源字节取连续计数的值：它是真实落盘量，不是「分片下完」
              // 那一刻才跳一下的粗粒度数字。
              bytes: _siteBytes[i] ?? _siteProgress[i].bytes,
              errors: _siteProgress[i].errors,
              disabled: _siteProgress[i].disabled,
              promoted: _siteProgress[i].promoted,
              throttled: _siteProgress[i].throttled,
            ),
        ],
        chunkMap: _chunkMap,
        chunkSize: _chunkSize,
        sha256: sha256,
        error: error ?? _fatalError,
        savedUri: null,
        progress: switch (phase) {
          // 下载中和界面上的已下载字节使用同一个分子，封顶 99.9%：
          // 见 _downloadPhaseProgress。
          DownloadPhase.downloading => _downloadPhaseProgress(downloaded),
          // 其余阶段（校验中/已完成/失败/取消）用真实字节占比，
          // 这里的 100% 是有依据的——字节确实都到齐了。
          _ =>
            _total > 0
                ? (downloaded / _total).clamp(0.0, 1.0).toDouble()
                : (phase == DownloadPhase.completed ? 1.0 : 0.0),
        },
        shaVerified: _shaVerified,
        globalDegraded: _globalDegraded,
        poolReady: _poolReady.length,
        poolStandby: _poolStandby.length,
        promotedSites: _promotedCount,
        stealRuns: _stealRuns,
        notice: _resumeWarning,
        verifiedBytes: _verifying ? _verifiedBytes : null,
        verifyTotalBytes: _verifying && _total > 0 ? _total : null,
        verifySpeedBps: _verifying && _verifySpeedBps > 0
            ? _verifySpeedBps
            : null,
        verifyEtaSecs: _verifying ? _verifyEtaSecs : null,
      ),
    );
  }

  DownloadResult _result(
    bool success, {
    bool cancelled = false,
    String? error,
    String? sha256,
    bool shaMismatch = false,
    bool verificationSkipped = false,
    String? isolatedPath,
  }) {
    _clock.stop();
    _tailWatch.stop();
    _tailMs = _tailWatch.elapsedMilliseconds;
    final elapsed = _clock.elapsedMilliseconds;
    final avg = success && elapsed > 0
        ? (_total / math.max(0.001, elapsed / 1000.0)).round()
        : (_sessionBytes / math.max(0.001, elapsed / 1000.0)).round();
    return DownloadResult(
      success: success,
      cancelled: cancelled,
      error: error,
      destPath: destPath,
      filename: parsed.filename,
      total: _total,
      elapsedMs: elapsed,
      sha256: sha256,
      expectedSha256: report.expectedSha256,
      averageSpeedBps: success ? avg : 0,
      sites: _siteProgress,
      shaVerified: _shaVerified,
      shaMismatch: shaMismatch,
      verificationSkipped: verificationSkipped,
      isolatedPath: isolatedPath ?? _isolatedPath,
      metrics: <String, Object?>{
        'networkBytes': _networkBytes,
        'duplicateBytes': _duplicateBytes,
        'writeWaitMs': _writeWaitMs,
        'writeDepth': _writeDepthMax,
        'retryCount': _retryCount,
        'sourceSwitchCount': _sourceSwitchCount,
        'rangeRequests': _rangeRequests,
        'hashVerifyMs': _hashVerifyMs,
        'storageIssue': _storageCheck?.issue?.name,
        'sourceIds': _usedSourceIds.toList(growable: false),
        'resumedBytes': _resumedBytes,
        'tailMs': _tailMs,
        'tailReached': _tailStarted,
        'adaptiveDecisions': _replanCount,
      },
    );
  }

  static bool _isValidSha256(String value) =>
      RegExp(r'^[a-fA-F0-9]{64}$').hasMatch(value);

  Future<String?> _isolateMismatchFile(String actualHash) async {
    final stamp = DateTime.now().microsecondsSinceEpoch;
    final shortHash = actualHash.toLowerCase().substring(0, 12);
    final isolated = '$destPath.invalid-$stamp-$shortHash';
    try {
      await File(destPath).rename(isolated);
      return isolated;
    } catch (_) {
      return null;
    }
  }

  Future<void> _deleteResume() async {
    // 完成或校验失败都要清干净：顺带清掉上一轮留在同一个目标路径上的旧状态。
    try {
      await resumeStore.remove(destPath);
    } catch (_) {}
  }

  /// 取消或失败后仍在磁盘上的部分文件与状态由用户显式清理。
  Future<void> _cleanupCancelled() async {
    _stopTimers();
    try {
      await _writeMutex.run(() => _raf?.flush() ?? Future<void>.value());
    } catch (_) {}
    _maybePersistResume(force: true);
    await _sidecarPending;
  }

  String _friendly(Object error) {
    if (error is _ChunkFailure) return error.message;
    if (error is SocketException) return '网络连接中断';
    if (error is TimeoutException) return '下载超时';
    if (error is _AbortSignal) return '下载已中止';
    if (error is HttpException) return '镜像请求失败';
    return '下载失败：$error';
  }

  static Future<String> _hashFile(
    String path, {
    required void Function(void Function() cancel) onCancelReady,
    required void Function(int bytes, int speedBps, int? etaSecs) onProgress,
  }) async {
    final receive = ReceivePort();
    final errorPort = ReceivePort();
    final exitPort = ReceivePort();
    Isolate? isolate;
    var cancelled = false;
    var lastReport = DateTime.fromMillisecondsSinceEpoch(0);
    var doneBytes = 0;
    onCancelReady(() {
      cancelled = true;
      isolate?.kill(priority: Isolate.immediate);
    });
    final completer = Completer<String>();
    late StreamSubscription<dynamic> subscription;
    subscription = receive.listen((message) {
      if (message is int) {
        doneBytes = message;
        final now = DateTime.now();
        if (now.difference(lastReport).inMilliseconds >= 120) {
          lastReport = now;
          onProgress(doneBytes, 0, null);
        }
      } else if (message is Map && message['done'] is int) {
        doneBytes = message['done'] as int;
        final now = DateTime.now();
        if (now.difference(lastReport).inMilliseconds >= 120) {
          lastReport = now;
          onProgress(
            doneBytes,
            (message['speed'] as num?)?.toInt() ?? 0,
            (message['eta'] as num?)?.toInt(),
          );
        }
      } else if (message is Map && message['error'] != null) {
        if (!completer.isCompleted) {
          completer.completeError(
            FileSystemException('校验进程读取文件失败：${message['error']}'),
          );
        }
      } else if (message is String &&
          message.length == 64 &&
          !completer.isCompleted) {
        onProgress(doneBytes, 0, null);
        completer.complete(message);
      }
    });
    errorPort.listen((error) {
      if (!completer.isCompleted) {
        completer.completeError(StateError('校验进程失败：$error'));
      }
    });
    try {
      isolate = await Isolate.spawn<_HashRequest>(
        _hashIsolateEntry,
        _HashRequest(path, receive.sendPort),
        onError: errorPort.sendPort,
        onExit: exitPort.sendPort,
      );
      if (cancelled) isolate.kill(priority: Isolate.immediate);
      exitPort.listen((_) {
        if (!completer.isCompleted) {
          if (cancelled) {
            completer.completeError(const _VerificationCancelled());
          } else {
            completer.completeError(StateError('校验进程意外退出'));
          }
        }
      });
      return await completer.future;
    } finally {
      await subscription.cancel();
      receive.close();
      errorPort.close();
      exitPort.close();
      isolate?.kill(priority: Isolate.beforeNextEvent);
    }
  }
}

class _VerificationCancelled implements Exception {
  const _VerificationCancelled();
}

class _HashRequest {
  final String path;
  final SendPort sendPort;
  const _HashRequest(this.path, this.sendPort);
}

void _hashIsolateEntry(_HashRequest request) {
  final sink = _DigestSink();
  final input = sha256.startChunkedConversion(sink);
  var total = 0;
  var lastReport = DateTime.fromMillisecondsSinceEpoch(0);
  final started = DateTime.now();
  final fileLength = File(request.path).lengthSync();
  void report() {
    final elapsedMs = DateTime.now().difference(started).inMilliseconds;
    final speed = elapsedMs > 0 ? total * 1000 ~/ elapsedMs : 0;
    final remaining = fileLength > total ? fileLength - total : 0;
    final eta = speed > 0 ? (remaining / speed).ceil() : null;
    request.sendPort.send(<String, int?>{
      'done': total,
      'speed': speed,
      'eta': eta,
    });
  }

  try {
    final file = File(request.path);
    // 同步顺序读取比 openRead 的异步流更少调度开销；每 8MB 报告一次，
    // 并按时间兜底，使小文件密集读取时也能看到进度。
    final access = file.openSync();
    try {
      final buffer = Uint8List(1024 * 1024);
      while (true) {
        final read = access.readIntoSync(buffer);
        if (read == 0) break;
        input.add(buffer.sublist(0, read));
        total += read;
        final now = DateTime.now();
        if (total % (8 * 1024 * 1024) < 1024 * 1024 ||
            now.difference(lastReport).inMilliseconds >= 120) {
          lastReport = now;
          report();
        }
      }
    } finally {
      access.closeSync();
    }
    input.close();
    report();
    request.sendPort.send(sink.value?.toString() ?? '');
  } catch (error) {
    request.sendPort.send(<String, String>{'error': error.toString()});
    Isolate.exit();
  }
}

class _DigestSink implements Sink<Digest> {
  Digest? value;
  @override
  void add(Digest data) => value = data;
  @override
  void close() {}
}

/// 下载过程中后台增量计算 SHA-256 的流水线。
///
/// 已写入的连续前缀一旦就绪，后台 isolate 立刻读盘哈希，和剩余分片的
/// 下载并行；下载结束时只需补算尚未覆盖的尾部，把原来「下完后整文件
/// 从头读一遍」的等待压缩到最小。即使区间更新有缺口，结束时也会把
/// 整个文件剩余部分补齐，最终结果与一次性 `_hashFile` 完全一致。
class _PipelineHasher {
  final String path;
  final int totalLength;
  final ReceivePort _receive = ReceivePort();
  final ReceivePort _errorPort = ReceivePort();
  final ReceivePort _exitPort = ReceivePort();
  final Completer<String> _result = Completer<String>();
  Isolate? _isolate;
  SendPort? _command;
  List<List<int>>? _pendingRanges;
  bool _finishRequested = false;
  bool _cancelled = false;
  bool _disposed = false;
  void Function(int bytes, int speedBps, int? etaSecs)? _onProgress;
  StreamSubscription<dynamic>? _receiveSub;
  StreamSubscription<dynamic>? _exitSub;

  _PipelineHasher(this.path, this.totalLength) {
    // 下载取消/失败时没有调用方等待结果，提前挂一个空错误监听避免未处理异常。
    unawaited(_result.future.then<void>((_) {}, onError: (_) {}));
  }

  Future<void> start() async {
    _receiveSub = _receive.listen((message) {
      if (message is SendPort) {
        _command = message;
        final ranges = _pendingRanges;
        if (ranges != null) message.send(ranges);
        if (_finishRequested) message.send('finish');
      } else if (message is String && message.length == 64) {
        if (!_result.isCompleted) _result.complete(message);
      } else if (message is Map && message['error'] != null) {
        if (!_result.isCompleted) {
          _result.completeError(
            FileSystemException('流水线校验进程读取文件失败：${message['error']}'),
          );
        }
      } else if (message is Map && message['done'] is int) {
        _onProgress?.call(
          message['done'] as int,
          (message['speed'] as num?)?.toInt() ?? 0,
          (message['eta'] as num?)?.toInt(),
        );
      }
    });
    _errorPort.listen((error) {
      if (!_result.isCompleted) {
        _result.completeError(StateError('流水线校验进程失败：$error'));
      }
    });
    _exitSub = _exitPort.listen((_) {
      if (!_result.isCompleted && !_disposed) {
        if (_cancelled) {
          _result.completeError(const _VerificationCancelled());
        } else if (_finishRequested) {
          _result.completeError(StateError('流水线校验进程意外退出'));
        }
      }
    });
    try {
      final isolate = await Isolate.spawn<_PipelineHashRequest>(
        _pipelineHashIsolateEntry,
        _PipelineHashRequest(path, totalLength, _receive.sendPort),
        onError: _errorPort.sendPort,
        onExit: _exitPort.sendPort,
      );
      if (_disposed || _cancelled) {
        isolate.kill(priority: Isolate.immediate);
        return;
      }
      _isolate = isolate;
    } catch (error, stack) {
      if (!_result.isCompleted) _result.completeError(error, stack);
    }
  }

  void updateRanges(ByteRangeSet ranges) {
    if (_disposed || _cancelled) return;
    final json = ranges.toJson();
    _pendingRanges = json;
    _command?.send(json);
  }

  Future<String> finishAndDigest({
    required void Function(void Function() cancel) onCancelReady,
    required void Function(int bytes, int speedBps, int? etaSecs) onProgress,
  }) async {
    _onProgress = onProgress;
    onCancelReady(_cancel);
    if (_cancelled || _disposed) {
      throw const _VerificationCancelled();
    }
    _finishRequested = true;
    _command?.send('finish');
    return _result.future;
  }

  void _cancel() {
    if (_cancelled || _disposed) return;
    _cancelled = true;
    if (!_result.isCompleted) {
      _result.completeError(const _VerificationCancelled());
    }
    dispose();
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    try {
      _isolate?.kill(priority: Isolate.immediate);
    } catch (_) {}
    _isolate = null;
    unawaited(_receiveSub?.cancel());
    unawaited(_exitSub?.cancel());
    _receive.close();
    _errorPort.close();
    _exitPort.close();
    if (!_result.isCompleted) {
      _result.completeError(const _VerificationCancelled());
    }
  }
}

class _PipelineHashRequest {
  final String path;
  final int length;
  final SendPort sendPort;
  const _PipelineHashRequest(this.path, this.length, this.sendPort);
}

void _pipelineHashIsolateEntry(_PipelineHashRequest request) {
  final command = ReceivePort();
  request.sendPort.send(command.sendPort);
  // 必须使用任务声明的总长度而不是启动瞬间的文件长度：下载刚开始时
  // 稀疏文件/续传文件还没扩展到最终大小，按当时长度哈希会漏掉尾部。
  final length = request.length;
  if (length <= 0) {
    command.close();
    request.sendPort.send(sha256.convert(const <int>[]).toString());
    Isolate.exit();
  }
  final sink = _DigestSink();
  final input = sha256.startChunkedConversion(sink);
  RandomAccessFile? raf;
  final buffer = Uint8List(1024 * 1024);
  final known = ByteRangeSet();
  final started = DateTime.now();
  var lastReport = DateTime.fromMillisecondsSinceEpoch(0);
  var cursor = 0;
  var availableEnd = -1;
  var finish = false;
  var pumping = false;
  var finished = false;

  void report() {
    final elapsedMs = DateTime.now().difference(started).inMilliseconds;
    final speed = elapsedMs > 0 ? cursor * 1000 ~/ elapsedMs : 0;
    final remaining = length > cursor ? length - cursor : 0;
    final eta = speed > 0 ? (remaining / speed).ceil() : null;
    request.sendPort.send(<String, int?>{
      'done': cursor,
      'speed': speed,
      'eta': eta,
    });
  }

  Future<void> pump() async {
    if (pumping || finished) return;
    pumping = true;
    try {
      while (!finished) {
        final target = finish ? length - 1 : math.min(availableEnd, length - 1);
        if (cursor <= target) {
          final want = math.min(buffer.length, target - cursor + 1);
          raf!.setPositionSync(cursor);
          final read = raf!.readIntoSync(
            Uint8List.sublistView(buffer, 0, want),
          );
          if (read <= 0) {
            if (finish) throw StateError('文件在读取过程中变短');
            break;
          }
          input.add(buffer.sublist(0, read));
          cursor += read;
          final now = DateTime.now();
          if (now.difference(lastReport).inMilliseconds >= 120) {
            lastReport = now;
            report();
          }
          if (read >= 1024 * 1024 && !finish) {
            // 让出事件循环，及时收到主 isolate 发来的新区间或结束指令。
            await Future<void>.delayed(Duration.zero);
          }
          continue;
        }
        if (finish && cursor >= length) {
          input.close();
          report();
          request.sendPort.send(sink.value?.toString() ?? '');
          finished = true;
          raf?.closeSync();
          raf = null;
          command.close();
          Isolate.exit();
        }
        break;
      }
    } catch (error) {
      request.sendPort.send(<String, String>{'error': error.toString()});
      try {
        raf?.closeSync();
      } catch (_) {}
      command.close();
      Isolate.exit();
    }
    pumping = false;
  }

  try {
    raf = File(request.path).openSync();
  } catch (error) {
    request.sendPort.send(<String, String>{'error': error.toString()});
    command.close();
    Isolate.exit();
  }

  command.listen((message) {
    if (message is List) {
      known.clear();
      for (final item in message) {
        if (item is List && item.length >= 2) {
          final start = item[0];
          final end = item[1];
          if (start is num && end is num) {
            known.add(start.toInt(), end.toInt());
          }
        }
      }
      var end = -1;
      for (final range in known.ranges) {
        if (range.$1 <= end + 1) {
          if (range.$2 > end) end = range.$2;
        } else {
          break;
        }
      }
      final clipped = math.min(end, length - 1);
      if (clipped > availableEnd) availableEnd = clipped;
      // 即使区间没推进，也要在等待 finish 后能继续处理后续指令；这里只在
      // 有新增可读前缀时唤醒哈希循环。
      if (availableEnd >= cursor) unawaited(pump());
    } else if (message is String && message == 'finish') {
      finish = true;
      unawaited(pump());
    }
  });
}
