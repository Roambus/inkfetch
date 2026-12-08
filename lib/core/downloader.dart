import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';

import 'adaptive_scheduler.dart';
import 'models.dart';
import 'resume_store.dart';
import 'scheduler.dart';
import 'steal_policy.dart';

const int _maxAttempts = 9;
const int _maxSiteErrors = 4;
// 分片可以一直拆到这么小。结尾时连接数会从几十条掉到一两条，
// 靠「抢尾」把最后几个分片继续摊给所有空闲连接。
//
// 这个值必须足够小：实测下载 82MB 文件时会卡在 99.97%（剩 25KB）。
// 当时阈值是 16KB 且要求 remaining > 32KB，25KB 不满足，抢尾失效，
// 最后 25KB 只能由一条连接慢慢走，而它一旦停滞就要等 35 秒流超时，
// 于是整体就「卡住一会儿」。
const int _minTailPart = 4 * 1024;
// 一条分片流多久没有新字节就判定为停滞，主动放弃并让别的连接接手。
// 原来只靠 35 秒的整体超时，尾部只剩几十 KB 时等 35 秒太久了。
const Duration _stallTimeout = Duration(seconds: 8);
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

  /// 已写入的字节数，从 start 起算；只有持有者会改。
  int written = 0;

  /// 当前正在下载它的源下标（用于判断该连接是否停滞）。
  int ownerSite = -1;

  /// 这个分片最后一次收到新字节的时间，用于判断它是否已经停滞。
  DateTime lastProgressAt = DateTime.now();

  _Part(this.chunk, this.start, this.end);

  int get length => end - start + 1;
  int get remaining => end - start + 1 - written;

  /// 还没写的那段是否够长，值得再对半切给空闲线程。
  bool get canSplit => remaining > 2 * _minTailPart;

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
  });
}

class _PauseSignal implements Exception {}

class _AbortSignal implements Exception {}

class _ChunkFailure implements Exception {
  final String message;
  _ChunkFailure(this.message);
  @override
  String toString() => message;
}

class AsyncMutex {
  bool _locked = false;
  final List<Completer<void>> _waiters = [];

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

  _DuplicateRun(this.target);
}

/// 一轮内的抢占状态机。
///
/// 放在独立对象里，是为了让「什么时候抢、抢几个、抢完怎么收」这三件事
/// 集中在一处，而不是散在 worker 循环里。
class _StealContext {
  final StealPolicy policy;

  /// 正在重复下载的那些分片。
  final Map<int, List<_DuplicateRun>> runs = {};

  /// 上一轮判据用的快照时间，控制检查频率。
  DateTime lastCheck = DateTime.fromMillisecondsSinceEpoch(0);

  /// 检查间隔。
  ///
  /// 原来定 3 秒，实测发现**小文件在 1 秒内就下完了**，判据一次都没跑到，
  /// 抢占等于没启用。现在改成 700ms：慢源停滞本来也要 8 秒才判定，
  /// 700ms 的检查频率足够在小文件上抓到机会，又不会密到反复空转
  /// （每次检查只是遍历在途分片，开销很小）。
  static const checkInterval = Duration(milliseconds: 700);

  _StealContext({required this.policy});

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
      candidates.add(
        StealCandidate(
          chunk: part.chunk,
          remaining: part.remaining,
          idleFor: now.difference(part.lastProgressAt),
          steals: part.stealAttempts,
          inFlight: true,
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
      (runs[chunk] ??= []).add(run);
      part.stealAttempts += 1;
      created.add(run);
    }
    return created;
  }

  /// 一份重复下载结束了，从记录里摘掉。
  void finish(int chunk, _DuplicateRun run) {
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
  bool _busy = false;

  /// 正在进行中的那一次 tick。
  ///
  /// 必须留着它，否则 [stop] 只是"以后不再发起新的抢占"，而**正在跑的那
  /// 一次可能正在写文件**。主流程随后就会 `_raf.closeSync()`，两者撞上就是
  /// `FileSystemException: An async operation is currently pending`——
  /// 实测在 64MB 文件上偶发，表现为下载明明跑完了却报失败。
  Future<void>? _inflight;

  _StealSupervisor(this._job, this._ctx);

  void start() {
    _timer?.cancel();
    _timer = Timer.periodic(_StealContext.checkInterval, (_) {
      if (_busy) return;
      _busy = true;
      _inflight = _tick().whenComplete(() {
        _busy = false;
        _inflight = null;
      });
      unawaited(_inflight);
    });
  }

  /// 停止抢占，并**等到手上的那一次真正结束**。
  ///
  /// 调用方紧接着就会关文件句柄，所以这里不能只是取消计时器。
  Future<void> stop() async {
    _timer?.cancel();
    _timer = null;
    final pending = _inflight;
    if (pending != null) {
      // 抢占失败只是少一次优化，不该让下载失败——异常在这里吃掉。
      try {
        await pending;
      } catch (_) {}
    }
    _busy = false;
    _inflight = null;
  }

  Future<void> _tick() async {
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

    try {
      // 只取一个：这一轮抢一份就够了，剩下的交给下一个 tick，
      // 避免一次涌上去把所有带宽都摊在重复下载上。
      await _job._runDuplicateFromSupervisor(runs.first);
    } finally {
      _busy = false;
    }
  }
}

class DownloadJob {
  final String taskId;
  final ParsedUrl parsed;
  final ProbeReport report;
  final String destPath;
  final int maxConnections;
  final bool verifySha;
  final void Function(DownloadSnapshot snapshot) onUpdate;

  /// 抢占策略。默认值保守，由调用方按需要换（例如命令行可以用 aggressive）。
  final StealPolicy stealPolicy;

  /// 断点续传状态写到哪里：Windows 注入注册表实现，其他平台用默认的文件实现。
  final ResumeStore resumeStore;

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
  int _sessionBytes = 0;
  List<int> _chunkMap = [];
  final Set<int> _completedChunkSet = {};
  final List<int> _chunkDoneBytes = [];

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
  //   * 决策只在 pass 边界做（_planPassWorkers）：那一刻上一批 worker 已经
  //     全部退出，配额和实际连接数必然一致。
  final Map<int, int> _windowBytes = {};
  final Map<int, int> _windowBps = {};
  final Map<int, int> _prevWindowBps = {};
  final Map<int, int> _prevQuota = {};

  /// 本轮（pass）开始时的配额。在下一个 pass 边界转存到 [_prevQuota]，
  /// 这正是 `SourceObservation.previousQuota` 要的「上一窗口**开始时**的配额」。
  /// 写反成「上一窗口结束后的配额」会让每个稳定源都被判成「加了没效果」，
  /// 开局把全部源锁死。
  final Map<int, int> _passQuota = {};
  final Map<int, int> _zeroStreak = {};
  final Map<int, int> _peakBps = {};
  final Map<int, bool> _locked = {};
  final Map<int, DateTime> _coldUntil = {};
  final List<int> _recentWindowTotals = [];
  int _windowTicks = 0;
  int _windowStartMs = 0;

  /// 引擎停用的源（跨 pass 保持）。
  ///
  /// 为什么不直接复用 `progress.disabled`：每个 pass 开头都会把它重置成
  /// false（否则上一轮被 reactively 停用的源永远回不来），引擎的判据一旦
  /// 写在那里就会被同一个重置冲掉——刚停用下一轮立刻复活，判据白做。
  /// 注意：这与 `_passErrors` 那套「本轮错误太多就停用」是两套独立机制，
  /// 两者取并集，谁也不覆盖谁。
  final Set<int> _engineDisabled = {};
  final Map<int, int> _engineDisabledAtPass = {};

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

  /// 已进入第几个 pass（从 0 起）。
  ///
  /// 用来给引擎停用的源记一个时间点：刚停用的源不该在紧接着的下一轮就被
  /// 复活，但也不该永久排除。记 pass 号比记绝对时间简单，且不受时钟回拨影响。
  int _passSeq = 0;

  /// ETA 指数平滑，只用于展示（见 _emit）。
  final EtaSmoother _etaSmoother = EtaSmoother();

  int _inflightBytes = 0;
  int _lastSampleBytes = 0;
  int _currentSpeed = 0;
  Timer? _sampleTimer;

  bool _paused = false;
  bool _abort = false;
  bool _cancelled = false;
  String? _fatalError;
  bool _verifying = false;
  bool _shaVerified = false;
  bool _resumeActive = false;
  Timer? _sidecarTimer;
  Future<void> _sidecarPending = Future<void>.value();
  DateTime _lastSidecarWrite = DateTime.fromMillisecondsSinceEpoch(0);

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
  });

  bool get isPaused => _paused;
  bool get running => _running;
  bool _running = false;

  void pause() {
    if (!_running) return;
    _paused = true;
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
    try {
      _client?.close(force: true);
    } catch (_) {}
    _emit(DownloadPhase.cancelled);
  }

  Future<DownloadResult> run() async {
    _running = true;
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
    _passQuota.clear();
    _windowBytes.clear();
    _recentWindowTotals.clear();
    _engineDisabled.clear();
    _engineDisabledAtPass.clear();
    _globalDegraded = false;
    _windowTicks = 0;
    _etaSmoother.reset();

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
    }

    _emit(DownloadPhase.downloading);

    try {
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
        _emit(DownloadPhase.verifying);
        try {
          hash = await _hashFile(destPath);
        } catch (error) {
          return _result(false, error: '校验文件失败：$error');
        }
        final expected = report.expectedSha256;
        if (expected != null && expected.isNotEmpty) {
          if (hash.toLowerCase() != expected.toLowerCase()) {
            await _deleteResume();
            return _result(
              false,
              error: 'SHA-256 校验失败：镜像文件可能被篡改',
              sha256: hash,
              shaMismatch: true,
            );
          }
          _shaVerified = true;
        }
      }
      _completedBytes = _total;
      _emit(DownloadPhase.completed, sha256: hash);
      await _deleteResume();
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
      try {
        await _raf?.close();
      } catch (_) {}
      _raf = null;
      if (_cancelled) {
        await _cleanupCancelled();
      }
      try {
        _client?.close(force: true);
      } catch (_) {}
      _client = null;
    }
  }

  Future<void> _runChunked() async {
    final file = File(destPath);
    final completed = await _loadResume();
    final resuming = completed.isNotEmpty;
    final openMode = resuming ? FileMode.append : FileMode.write;
    _raf = await file.open(mode: openMode);
    if (resuming) {
      final length = await file.length();
      if (length != _total) {
        completed.clear();
      }
    }
    await _raf!.truncate(_total);
    _resumeActive = true;

    for (var i = 0; i < _chunkCount; i++) {
      if (completed.contains(i)) {
        _chunkMap[i] = 1;
        _completedChunkSet.add(i);
        _chunkDoneBytes[i] = _chunkLength(i);
        _completedBytes += _chunkLength(i);
      } else {
        final start = i * _chunkSize;
        _queue.add(_Part(i, start, start + _chunkLength(i) - 1));
      }
    }
    if (_queue.isEmpty) {
      return;
    }

    _client = _createClient();
    _startSampling();
    _startSidecarTimer();

    final alive = <int>{for (var i = 0; i < _sites.length; i++) i};

    var pass = 0;
    // pass 上限：每一轮都在实际下载（不是重试），上限只防主循环永不退出。
    //
    // 为什么不能太小：大文件分片数可以达到几百（1GB → 576 片），一轮里只要
    // 有源因错误/限流退出，剩余分片就要靠后续轮次补。上限太小会让「其实
    // 还能下完」的任务被判「还剩 N 个分片未能完成」，用户看到的就是反复重试。
    // 4 轮对早年的「一轮=整场下载」够用，但现在一轮的边界不可预期，需要放宽。
    //
    // 同时**必须**保留 `_queue.isEmpty` 退出条件：正常情况下第一轮就会把队列
    // 下空，多出的轮数不会被用到，所以放宽上限没有副作用。
    while (pass < _maxPasses && _queue.isNotEmpty && !_abort) {
      _passSeq = pass;
      // 每轮重新启用所有源，并按本轮实测速度重新分配连接数。
      //
      // 注意这里必须遍历「全部源」而不是 alive：上一轮被停用的源已经从
      // alive 里移除了，只重置 alive 会让它们永远停在“已停用”状态——
      // 界面上一片灰色但下载还在跑，正是这个原因。
      //
      // 但引擎停用（_engineDisabled）是跨 pass 的判据，不能被这次重置复活：
      // 刚因为连续零字节被停用、下一轮立刻重开的源，等于判据白做。所以
      // 这里跳过它们（坑 A）。
      //
      // 同时给它们一个「刑满释放」的机会：隔了两个 pass 之后重新纳入试跑。
      // 永久排除是不对的——网络状况会变，一个源在开头 1.5 秒里没出数，
      // 不代表它整场都不可用。只有持续零字节（由引擎重新判定）才会再被停。
      final released = <int>[];
      for (final index in _engineDisabled) {
        final at = _engineDisabledAtPass[index] ?? 0;
        if (_passSeq - at >= 2) released.add(index);
      }
      for (final index in released) {
        _engineDisabled.remove(index);
        _engineDisabledAtPass.remove(index);
        _zeroStreak[index] = 0;
      }
      for (var index = 0; index < _sites.length; index++) {
        final progress = _progressByIndex[index];
        if (progress != null) {
          progress.disabled = _engineDisabled.contains(index);
        }
      }
      _passErrors.clear();
      alive.addAll([for (var i = 0; i < _sites.length; i++) i]);
      // 坑 B：两套停用机制取并集。错误数超限的源已在上一轮从 activeSites
      // 里移除（下一轮照旧会给它机会）；引擎停用的源在这里继续排除。
      alive.removeAll(_engineDisabled);
      final workerSites = _planPassWorkers(alive, allowReexplore: pass >= 1);
      if (workerSites.isEmpty) break;
      final workerCount = workerSites.length;
      final workers = <Future<void>>[];
      final activeSites = <int>{...alive};
      final stealCtx = _StealContext(policy: stealPolicy);
      _stealCtx = stealCtx;
      for (final siteIndex in workerSites) {
        if (_abort) break;
        workers.add(_workerLoop(siteIndex, activeSites, workerCount));
      }
      // 起一个独立的监管者：它不管分片怎么分配，只负责发现
      // 「某条连接一直很慢」然后复制那一段给空闲连接去并行抢。
      //
      // 为什么不能只靠 worker 自己发起：12 条连接对应几十个分片时，
      // worker 几乎从不空闲，`_claimDuplicate()` 永远等不到机会。
      // 而抢占的价值恰恰在于「有连接慢得离谱」这种时候——
      // 必须从一个不参与下载的视角去观察。
      final supervisor = _StealSupervisor(this, stealCtx);
      supervisor.start();

      // 等本轮所有 worker 自然退出（队列下空、或确认没活可干）。
      //
      // 这里刻意**不做**中途重规划。尝试过「下完当前分片就收手、带新配额
      // 重开一轮」的软检查点，结果与 [_takePart] 的「队列不够就二分」互相
      // 放大：每次重入都再拆一次队列里的后半段，分片被反复二分、请求数
      // 暴涨（实测 40MB 文件从应有 40 个请求涨到 106 个），表现为小文件
      // 反复重下、大文件进度到 100% 却迟迟不结束。
      //
      // 配额调整因此落在 pass 的自然边界：一个 pass 跑到队列清空。大文件
      // 中途会自然经历多轮（队列清空本身会反复发生），小文件则完全不被打断。
      await _awaitPassCompletion(workers);
      // 必须 await：停抢占之前可能还有一次 tick 正在写文件，
      // 不等它就会和后面的 closeSync 撞上（见 _StealSupervisor._inflight）。
      await supervisor.stop();
      // 本轮所有 worker 已退出，还在飞行的重复下载没有意义了。
      stealCtx.cancelAll();
      _stealCtx = null;
      if (_abort) break;
      // 队列里剩下的分片原样带进下一轮。
      //
      // 这里刻意**不**重建队列、也不动 _chunkDoneBytes：队列里的 part 都
      // 是干净的待下载区间。曾经的写法是「把未完成分片整片重排并清零进度」，
      // 那会与 _takePart 的拆分产生冲突（同一分片被拆成两段各自统计），
      // 最终算错完成度、产出空洞文件。
      alive
        ..clear()
        ..addAll(activeSites);
      pass++;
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

  /// 等本轮所有 worker 自然退出（把队列下空、或确认没活可干）。
  ///
  /// 这里**不做**中途重规划：它会和 [_takePart] 的「队列不够就二分」互相
  /// 放大，导致分片被反复拆分、同一段被重复下载。配额调整统一放在 pass
  /// 边界发生——队列清空本身就是天然的分界点，大文件会自然经历多轮。
  Future<void> _awaitPassCompletion(List<Future<void>> workers) async {
    if (workers.isEmpty) return;
    await Future.wait(workers);
  }

  Future<void> _workerLoop(
    int siteIndex,
    Set<int> activeSites,
    int workerCount,
  ) async {
    final worker = _WorkerState(siteIndex, _sites[siteIndex]);
    while (!_abort) {
      if (_paused) {
        await _idleWhilePaused();
        continue;
      }
      // 队列里没有待下的分片时先试着从别人手里抢一条尾巴，
      // 抢不到才退出——否则结尾只剩一两条连接在啃最后几百 KB。
      //
      // 注意「抢不到」不等于「没活了」：别的连接手里的分片正在不断变小，
      // 过一会儿就可能变得可拆。所以这里要短暂等待再试几次，
      // 而不是立刻 return——否则最容易在最后几十 KB 时留下一条
      // 慢连接孤独收尾，表现为进度卡在 99.x% 不动。
      var part = _queue.isNotEmpty ? _takePart(workerCount) : _stealTail();
      if (part == null) {
        var waited = 0;
        while (!_abort && !_cancelled && waited < 40 && _queue.isEmpty) {
          // 还有别的分片在下载，就再等一轮，给它变小的机会。
          if (_inFlight.isEmpty) break;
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
            await _runDuplicate(worker, dup);
            break;
          }
        }
        if (part == null) {
          // 收尾之前再看一眼有没有值得重复下载的分片：空闲连接
          // 停在这里太浪费，而慢源可能还要磨很久。
          final dup = _claimDuplicate();
          if (dup != null) {
            await _runDuplicate(worker, dup);
            continue;
          }
          return;
        }
      }
      final chunkIndex = part.chunk;
      final attempts = _attempts[chunkIndex];
      if (attempts >= _maxAttempts) {
        _fatalError = '分片 #$chunkIndex 重试次数过多，下载失败';
        _abort = true;
        return;
      }
      worker.activeChunk = chunkIndex;
      worker.activeWritten = 0;
      worker.currentStart = part.start;
      part.ownerSite = siteIndex;
      part.lastProgressAt = DateTime.now();
      _chunkMap[chunkIndex] = siteIndex + 1;
      _inFlight.add(part);
      try {
        final written = await _downloadChunk(worker, part);
        _inflightBytes = math.max(0, _inflightBytes - written);
        // 只计入「本次新增」的字节：part.written 里可能已经有上一轮的进度。
        _completedBytes += written;
        _sessionBytes += written;
        _chunkDoneBytes[chunkIndex] += written;
        _chunkMap[chunkIndex] = siteIndex + 1;
        final progress = _progressByIndex[siteIndex]!;
        progress.bytes += written;
        worker.activeChunk = -1;
        worker.activeWritten = 0;
        if (_chunkDoneBytes[chunkIndex] >= _chunkLength(chunkIndex)) {
          _completedChunkSet.add(chunkIndex);
        }
      } on _PauseSignal {
        _inflightBytes = math.max(0, _inflightBytes - worker.activeWritten);
        // 暂停前已经落盘的字节也要记账：重试/继续时会从 part.written 接着下，
        // 不再重下这一段，若不在这里入账，总进度会永远差一截。
        _creditPartial(chunkIndex, siteIndex, worker.activeWritten);
        _queue.insert(0, part);
        worker.activeChunk = -1;
        worker.activeWritten = 0;
        await _idleWhilePaused();
      } on _AbortSignal {
        return;
      } catch (error) {
        _inflightBytes = math.max(0, _inflightBytes - worker.activeWritten);
        // 同理：这次失败前写进文件的字节是有效的，要先记上。
        _creditPartial(chunkIndex, siteIndex, worker.activeWritten);
        worker.activeChunk = -1;
        worker.activeWritten = 0;
        _attempts[chunkIndex] += 1;
        _chunkMap[chunkIndex] = -1 - siteIndex;
        final progress = _progressByIndex[siteIndex]!;
        progress.errors += 1;
        progress.speedBps = 0;
        final passErrors = (_passErrors[siteIndex] ?? 0) + 1;
        _passErrors[siteIndex] = passErrors;
        // 只在本轮内停用，下一轮会重新启用并按实测速度重新配权。
        if (passErrors >= _maxSiteErrors) {
          progress.disabled = true;
          activeSites.remove(siteIndex);
          _queue.insert(0, part);
          return;
        }
        if (_attempts[chunkIndex] >= _maxAttempts) {
          _fatalError = '分片 #$chunkIndex 重试次数过多：${_friendly(error)}';
          _abort = true;
          return;
        }
        _queue.insert(0, part);
        await Future<void>.delayed(const Duration(milliseconds: 150));
      } finally {
        _inFlight.remove(part);
      }
    }
  }

  /// 把「已经写进文件、但本次请求还没成功结束」的字节计入总进度。
  /// 这些字节不会因为重试被重下（part.written 会跳过它们），
  /// 所以必须在这里入账一次。
  void _creditPartial(int chunkIndex, int siteIndex, int bytes) {
    if (bytes <= 0) return;
    _completedBytes += bytes;
    _sessionBytes += bytes;
    _chunkDoneBytes[chunkIndex] = math.min(
      _chunkLength(chunkIndex),
      _chunkDoneBytes[chunkIndex] + bytes,
    );
    final progress = _progressByIndex[siteIndex];
    if (progress != null) progress.bytes += bytes;
    if (_chunkDoneBytes[chunkIndex] >= _chunkLength(chunkIndex)) {
      _completedChunkSet.add(chunkIndex);
    }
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
    // 选当前实测速度最高的源
    var best = -1;
    var bestSpeed = -1;
    for (var i = 0; i < _sites.length; i++) {
      final progress = _progressByIndex[i];
      final speed = progress?.speedBps ?? _sites[i].speedBps;
      if (speed > bestSpeed) {
        bestSpeed = speed;
        best = i;
      }
    }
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

    try {
      final request = await _client!.getUrl(Uri.parse(worker.site.url));
      request.headers.set(HttpHeaders.rangeHeader, 'bytes=$start-$end');
      request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      request.headers.set(HttpHeaders.userAgentHeader, 'InkFetch/1.0');
      final response = await request.close().timeout(
        const Duration(seconds: 40),
      );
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

    await _writeMutex.run(() async {
      await _raf!.setPosition(start);
      await _raf!.writeFrom(bytes);
    });

    // 让原持有者立刻收手：把它的可写上界压到它已经写到的位置之前，
    // 它下一轮读 part.end 时会当作「被抢尾」正常结束。
    final holderWritten = target.start + target.written;
    target.end = holderWritten - 1;

    // 这一片现在从 start 到 end 都有数据了。完成量取「已写到的位置」
    // 与原来进度的较大者——不是相加，否则会和原持有者的进度重复计算。
    final reached = end + 1 - target.start;
    _chunkDoneBytes[target.chunk] = math.min(
      _chunkLength(target.chunk),
      math.max(_chunkDoneBytes[target.chunk], reached),
    );
    if (_chunkDoneBytes[target.chunk] >= _chunkLength(target.chunk)) {
      _completedChunkSet.add(target.chunk);
    }
    // 进度按真实新增量补记，避免总进度跳变
    final added = math.max(0, reached - holderWritten + target.start);
    if (added > 0) {
      _completedBytes += added;
      _sessionBytes += added;
      final progress = _progressByIndex[worker.siteIndex];
      if (progress != null) progress.bytes += added;
    }
  }

  _Part _takePart(int workerCount) {
    final part = _queue.removeAt(0);
    if (_queue.length < workerCount && part.canSplit) {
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
      if (!part.canSplit) continue;
      if (donor == null || part.remaining > donor.remaining) donor = part;
    }
    if (donor == null) {
      return null;
    }
    final remaining = donor.remaining;
    if (remaining <= 0) return null;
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
      if (now.difference(part.lastProgressAt) < _stallTimeout) continue;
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
    final start = part.start + part.written;
    // end 是活的：空闲线程可能在我们开始之后把后半段抢走，
    // 所以只在发请求时读一次，抢尾发生在发请求之前即可。
    final end = part.end;
    final expected = end - start + 1;
    if (expected <= 0) return 0;
    final client = _client!;
    final request = await client.getUrl(Uri.parse(worker.site.url));
    request.headers.set(HttpHeaders.rangeHeader, 'bytes=$start-$end');
    request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
    request.headers.set(HttpHeaders.userAgentHeader, 'InkFetch/1.0');
    final response = await request.close().timeout(const Duration(seconds: 40));
    if (response.statusCode != HttpStatus.partialContent) {
      await response.drain<void>().catchError((_) {});
      throw _ChunkFailure('镜像未返回分片响应（HTTP ${response.statusCode}）');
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
        parsedRange.$1 != start ||
        parsedRange.$2 != end ||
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

    var written = 0;
    try {
      // stream.timeout() 是「两次事件之间的间隔」超时，正好用来检测停滞：
      // 尾部只剩几十 KB 时，一条堵住的连接会静默挂很久，靠 35 秒的整体
      // 超时等不起。这里收紧到 8 秒，停滞就抛错、让别的连接接手。
      await for (final chunk in response.timeout(_stallTimeout)) {
        if (_abort) throw _AbortSignal();
        if (_paused) throw _PauseSignal();
        if (_cancelled) throw _AbortSignal();
        if (chunk.isEmpty) continue;
        // 每块都重新读 part.end：别的线程可能已经把尾巴抢走了。
        // 注意 remain 是「这一段还剩多少」，written 是「本次已写多少」，
        // 两者不能混用。
        final remain = (part.end - start + 1) - written;
        if (remain <= 0) break;
        final take = chunk.length <= remain ? chunk : chunk.sublist(0, remain);
        final offset = start + written;
        await _writeMutex.run(() async {
          await _raf!.setPosition(offset);
          await _raf!.writeFrom(take);
        });
        written += take.length;
        part.written = (start - part.start) + written;
        part.lastProgressAt = DateTime.now();
        worker.activeWritten = written;
        _inflightBytes += take.length;
        _chunkMap[part.chunk] = worker.siteIndex + 1;
      }
    } on TimeoutException {
      throw _ChunkFailure('连接停滞超过 ${_stallTimeout.inSeconds} 秒');
    }
    // 被抢尾时提前收手是正常结束，不算数据不完整：
    // 只要 part.end 被压下来了，少写的那部分就归抢尾的线程。
    final truncated = part.end < end;
    if (!truncated && written < expected) {
      throw _ChunkFailure('分片数据不完整（$written/$expected 字节）');
    }
    return written;
  }

  Future<void> _runSingleStream() async {
    _client = _createClient();
    final file = File(destPath);
    _raf = await file.open(mode: FileMode.write);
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

    for (final source in sources) {
      if (_abort) break;
      int written = 0;
      try {
        await _raf!.setPosition(0);
        final request = await _client!.getUrl(Uri.parse(source.url));
        request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
        request.headers.set(HttpHeaders.userAgentHeader, 'InkFetch/1.0');
        final response = await request.close().timeout(
          const Duration(seconds: 40),
        );
        if (response.statusCode != HttpStatus.ok &&
            response.statusCode != HttpStatus.partialContent) {
          await response.drain<void>().catchError((_) {});
          continue;
        }
        final encoding = response.headers.value(
          HttpHeaders.contentEncodingHeader,
        );
        // 单流下载可以接受压缩响应，分片下载不能。
        //
        //   分片：解压后字节偏移与文件位置对不上，拼出来是坏文件，绝不能用。
        //   单流：整份文件从头到尾一次写完，没有偏移问题，解压后就是原文件。
        //         实测 hf-mirror 对部分小文件即使请求了 identity 仍返回 gzip，
        //         这时若直接放弃，用户就永远下不了那个文件。
        //
        // HttpClient 的 autoUncompress 在创建时统一关掉了（分片需要原始字节），
        // 所以这里自己解压。
        final encodingName = encoding?.toLowerCase();
        final compressed = encodingName != null && encodingName != 'identity';
        if (compressed && _total != 0) {
          // 已知总大小的场景走的是分片路径，不该到这里；
          // 真到了说明源被标错，跳过更安全。
          await response.drain<void>().catchError((_) {});
          continue;
        }
        if (_total == 0 && response.contentLength > 0 && !compressed) {
          _total = response.contentLength;
        }
        // 按响应头挑解压流；未知编码只能放弃这个源。
        Stream<List<int>> body = response.timeout(const Duration(seconds: 35));
        if (compressed) {
          if (encodingName == 'gzip' || encodingName == 'x-gzip') {
            body = response
                .timeout(const Duration(seconds: 35))
                .transform(gzip.decoder);
          } else if (encodingName == 'deflate') {
            body = response
                .timeout(const Duration(seconds: 35))
                .transform(zlib.decoder);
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
          await _writeMutex.run(() => _raf!.writeFrom(chunk));
          written += chunk.length;
          _completedBytes = written;
          _sessionBytes = written;
        }
        if (_total > 0 && written < _total) {
          continue;
        }
        if (_total == 0) _total = written;
        return;
      } on _AbortSignal {
        rethrow;
      } catch (_) {
        continue;
      }
    }
    if (_abort && _cancelled) {
      throw _AbortSignal();
    }
    throw _ChunkFailure('所有下载源单流下载均失败');
  }

  HttpClient _createClient() {
    return HttpClient()
      ..connectionTimeout = const Duration(seconds: 20)
      ..idleTimeout = const Duration(seconds: 30)
      ..maxConnectionsPerHost = 48
      ..autoUncompress = false
      ..userAgent = 'InkFetch/1.0'
      ..findProxy = ((uri) => HttpClient.findProxyFromEnvironment(uri));
  }

  Future<void> _idleWhilePaused() async {
    while (_paused && !_abort) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    if (_abort) throw _AbortSignal();
  }

  /// 规划本轮每个源开几条 worker。
  ///
  /// [allowReexplore] 为 true 时，把上一轮被「加了连接没换来吞吐」锁住的源
  /// 重新放回试探。锁是用来防止在一个 pass 里反复押注的，不是给源判死刑：
  /// 一轮之后线路可能已经变了（换基站、限流窗口过去），永久锁死等于让这个
  /// 源本次下载再也拿不到新连接。所以从第二个 pass 起给它们一次机会。
  List<int> _planPassWorkers(Set<int> alive, {bool allowReexplore = false}) {
    final indexes = alive.toList()..sort();
    if (indexes.isEmpty) return const [];

    final now = DateTime.now();

    // 观测必须与 indexes 同序构造：引擎返回的 quotas 是按 observations 的
    // 位置回写的，一旦顺序错位，配额就会悄悄串到别的源上——表现是某个源
    // 莫名拿到几十条连接，而真正快的源只剩 1 条，且很难从日志看出来。
    final observations = <SourceObservation>[];
    for (final index in indexes) {
      final site = _sites[index];
      final progress = _progressByIndex[index];
      final cap = math.max(1, math.min(maxConnections, site.maxConns));
      // 本窗口没采到数据（例如整个 pass 只跑了 200ms）时，退回上一次的
      // 观测值：拿 0 去喂「连续零字节」判据会冤枉一个其实健康的源。
      final observed = _windowBps[index] ?? progress?.speedBps ?? 0;
      final previous = _prevWindowBps[index] ?? 0;
      final reexplore = allowReexplore && (_locked[index] ?? false);
      // currentQuota 必须是「本轮**开始**时实际在跑几条」，而 previousQuota
      // 是「上一轮开始时几条」。这两个值不能同源——写成同一个会让引擎
      // 永远看到 previousQuota == currentQuota，「加了连接没换来吞吐就锁定」
      // 这条保护完全失效（永远判不出「加过」）。
      //
      // 所以这里读的是两个不同的历史槽位：
      //   _passQuota  = 上一轮**结束**时定下的配额 → 也就是本轮开始时的配额
      //   _prevQuota  = 再上一轮定下的配额          → 也就是上一轮开始时的配额
      // 回写时整体向前挪一格，见循环后面的赋值。
      final currentQuota = (_passQuota[index] ?? site.connections).clamp(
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
      totalBudget: math.max(1, report.plan.totalConnections),
      now: now,
    );

    // 回写状态供下一轮使用：先把「本轮开始时的配额」挪进 previousQuota 槽，
    // 再写本轮决策结果。顺序反了就会把上面那个 bug 又写回来。
    for (var i = 0; i < indexes.length; i++) {
      final index = indexes[i];
      _prevQuota[index] = observations[i].currentQuota;
    }
    for (var i = 0; i < indexes.length; i++) {
      final index = indexes[i];
      final quota = decision.quotas[i];
      _locked[index] = decision.locked[i];
      final peak = decision.peakBps[index];
      if (peak != null) _peakBps[index] = peak;
      _passQuota[index] = quota;
      if (decision.disabled.contains(index)) {
        _engineDisabled.add(index);
        _engineDisabledAtPass[index] = _passSeq;
        final progress = _progressByIndex[index];
        if (progress != null) progress.disabled = true;
      }
      // 界面上每源「N 线程」显示的是 SiteProgress.connections，
      // 它是 final 的，所以重配后要换一个新对象，否则用户看到的
      // 一直是首次分配的数——自适应在跑，但界面像没反应。
      final progress = _progressByIndex[index];
      if (progress != null && progress.connections != quota) {
        final fresh = SiteProgress(
          id: progress.id,
          name: progress.name,
          lane: progress.lane,
          connections: quota,
          speedBps: progress.speedBps,
          bytes: progress.bytes,
          errors: progress.errors,
          disabled: progress.disabled,
        );
        _progressByIndex[index] = fresh;
        _siteProgress[index] = fresh;
      }
    }
    _coldUntil
      ..clear()
      ..addAll(decision.coldUntil);
    _globalDegraded = detectGlobalDegradation(
      predictedBps: report.plan.sites.fold<int>(
        0,
        (sum, site) => sum + site.speedBps,
      ),
      recentWindows: _recentWindowTotals,
    );

    return [
      for (var i = 0; i < indexes.length; i++)
        for (var c = 0; c < decision.quotas[i]; c++) indexes[i],
    ];
  }

  int _chunkLength(int index) {
    final start = index * _chunkSize;
    return math.min(_chunkSize, _total - start);
  }

  Future<Set<int>> _loadResume() async {
    try {
      final json = await resumeStore.load(destPath);
      if (json == null) return <int>{};
      // 不同 URL 的数据绝不能混；总长度不同则连字节坐标系都不一样。
      if (json['url'] != parsed.normalized) return <int>{};
      if (json['total'] != _total) return <int>{};
      final completed = (json['completed'] as List<dynamic>? ?? [])
          .map((e) => (e as num).toInt())
          .toList();
      if (json['chunkSize'] == _chunkSize &&
          json['chunkCount'] == _chunkCount) {
        return completed
            .where((index) => index >= 0 && index < _chunkCount)
            .toSet();
      }
      // 分片布局变了（例如 kMinChunk 从 256KB 提到 1MB，几乎所有文件的
      // plan.chunkSize 都跟着变）。这里以前直接丢弃整份状态，导致升级前
      // 没下完的几 GB 任务从头重下——用户看到的是「续传坏了」。
      //
      // 改成按字节区间迁移：chunkCount 必然随 chunkSize 一起变，所以两者
      // 一起归到这个可迁移分支，不能让 chunkCount 单独提前 return。
      // 迁移只复用「被旧已完成区间完整覆盖」的新分片，宁可多下几片也不
      // 把「一半有数据一半是零」的分片标成完成（那会让 SHA 校验失败）。
      //
      // 没有加用户可见提示：DownloadSnapshot 里的 chunkMap / progress 本身
      // 就会把恢复出来的分片显示成已完成，加文字提示需要改 models.dart 与
      // UI 通道，代价明显大于收益。migratedChunks 留作可观测的钩子。
      final oldChunkSize = json['chunkSize'];
      final oldChunkCount = json['chunkCount'];
      if (oldChunkSize is! num || oldChunkCount is! num) return <int>{};
      final migrated = migrateCompletedChunks(
        total: _total,
        oldChunkSize: oldChunkSize.toInt(),
        oldChunkCount: oldChunkCount.toInt(),
        newChunkSize: _chunkSize,
        oldCompleted: completed,
      );
      _migratedChunks = migrated.length;
      return migrated;
    } catch (_) {
      return <int>{};
    }
  }

  void _startSidecarTimer() {
    _sidecarTimer?.cancel();
    _sidecarTimer = Timer.periodic(const Duration(seconds: 3), (_) {
      unawaited(_flushAndPersist());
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
    // 只有刷盘成功后才记录分片状态，避免重启后读到“已完成但未落盘”的分片。
    _maybePersistResume(force: true);
  }

  void _maybePersistResume({bool force = false}) {
    if (!_resumeActive) return;
    final now = DateTime.now();
    if (!force && now.difference(_lastSidecarWrite).inSeconds < 2) return;
    _lastSidecarWrite = now;
    final completed = <int>[];
    for (final index in _completedChunkSet) {
      completed.add(index);
    }
    completed.sort();
    final payload = <String, dynamic>{
      'version': 1,
      'url': parsed.normalized,
      'total': _total,
      'etag': report.sources.isNotEmpty ? report.sources.first.etag : null,
      'chunkSize': _chunkSize,
      'chunkCount': _chunkCount,
      'completed': completed,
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
    _lastSampleBytes = _completedBytes;
    _windowTicks = 0;
    _windowStartMs = DateTime.now().millisecondsSinceEpoch;
    _sampleTimer?.cancel();
    _sampleTimer = Timer.periodic(_sampleInterval, (_) {
      final downloaded = _downloadedNow();
      final delta = downloaded - _lastSampleBytes;
      _lastSampleBytes = downloaded;
      _currentSpeed = math
          .max(0, (delta / _sampleInterval.inMilliseconds) * 1000)
          .round();
      for (var i = 0; i < _siteProgress.length; i++) {
        final progress = _siteProgress[i];
        if (progress.disabled) continue;
        final bytes = progress.bytes;
        final oldBytes = _siteLastSample[i] ?? bytes;
        _siteLastSample[i] = bytes;
        final delta = math.max(0, bytes - oldBytes);
        final siteSpeed = math
            .max(0, (delta / _sampleInterval.inMilliseconds) * 1000)
            .round();
        progress.speedBps = siteSpeed;
        // 自适应判据要的是「一个窗口内这个源到底传了多少」，所以必须
        // 在这里按源累加真实字节，而不是事后读 progress.speedBps：
        // 上面那个 `disabled` 的 continue 会让被停用的源 speedBps 保持旧值
        // 或 0，读它等于把「没测」误判成「真的零吞吐」，进而误停用。
        _windowBytes[i] = (_windowBytes[i] ?? 0) + delta;
      }
      _windowTicks++;
      if (_windowTicks >= _adaptiveWindowTicks) {
        _settleWindow();
      }
      if (!_verifying && !_cancelled && _fatalError == null) {
        _emit(_paused ? DownloadPhase.paused : DownloadPhase.downloading);
      }
    });
  }

  /// 结算一个观测窗口：把累计字节折成 bps，推进「上一窗口」与零字节计数。
  ///
  /// 只做**观测**，不在这里做决策：这个 timer 改不了正在跑的 worker，
  /// 在这里改配额只会让「记录的分到的连接数」和「实际在跑的连接数」
  /// 悄悄脱节。决策统一放在 pass 边界（[_planPassWorkers]）。
  void _settleWindow() {
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final elapsedMs = math.max(1, nowMs - _windowStartMs);
    for (var i = 0; i < _sites.length; i++) {
      final bytes = _windowBytes[i] ?? 0;
      final bps = (bytes * 1000 / elapsedMs).round();
      _prevWindowBps[i] = _windowBps[i] ?? 0;
      _windowBps[i] = bps;
      if (bps <= 0) {
        _zeroStreak[i] = (_zeroStreak[i] ?? 0) + 1;
      } else {
        _zeroStreak[i] = 0;
      }
      _windowBytes[i] = 0;
    }
    // 全局劣化判据用的是**总**吞吐的逐窗口序列，不是累计值。
    _recentWindowTotals.add(_currentSpeed);
    if (_recentWindowTotals.length > 6) {
      _recentWindowTotals.removeAt(0);
    }
    _windowTicks = 0;
    _windowStartMs = nowMs;
  }

  final Map<int, int> _siteLastSample = {};

  void _stopTimers() {
    _sampleTimer?.cancel();
    _sampleTimer = null;
    _sidecarTimer?.cancel();
    _sidecarTimer = null;
  }

  int _downloadedNow() {
    return (_completedBytes + _inflightBytes)
        .clamp(0, _total > 0 ? _total : 1 << 62)
        .toInt();
  }

  /// 下载阶段展示用的进度。
  ///
  /// 为什么不能直接用 [_downloadedNow]：它把 `_inflightBytes`（已经收到
  /// 但还没落盘的那部分）也算进去了。最后一片在传的时候，这个值可能刚好
  /// 等于 `_total`，于是界面上出现「进度 100% 但阶段还是下载中」——
  /// 用户看到的就是「卡在最后不动了」。
  ///
  /// 所以下载阶段刻意用 `_completedBytes` 作为分子，并在还有分片没完成时
  /// 压到 99% 以内；真正到 100% 的时刻交给 `completed` 阶段表达。
  /// 这不是「藏进度」，而是避免用一个还没兑现的数字去宣布完成。
  double _downloadPhaseProgress() {
    if (_total <= 0) return 0.0;
    if (_completedBytes >= _total) {
      // 字节都齐了，但还没走完收尾（校验/关文件）：停在 99.9%，
      // 让「校验中」「已完成」去表达最后那一步。
      return 0.999;
    }
    return (_completedBytes / _total).clamp(0.0, 0.999).toDouble();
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
        sites: _siteProgress
            .map(
              (s) => SiteProgress(
                id: s.id,
                name: s.name,
                lane: s.lane,
                connections: s.connections,
                speedBps: s.speedBps,
                bytes: s.bytes,
                errors: s.errors,
                disabled: s.disabled,
              ),
            )
            .toList(),
        chunkMap: _chunkMap,
        chunkSize: _chunkSize,
        sha256: sha256,
        error: error ?? _fatalError,
        savedUri: null,
        progress: switch (phase) {
          // 下载中只报「已落盘」的比例，且封顶 99.9%：见 _downloadPhaseProgress。
          DownloadPhase.downloading => _downloadPhaseProgress(),
          // 其余阶段（校验中/已完成/失败/取消）用真实字节占比，
          // 这里的 100% 是有依据的——字节确实都到齐了。
          _ =>
            _total > 0
                ? (downloaded / _total).clamp(0.0, 1.0).toDouble()
                : (phase == DownloadPhase.completed ? 1.0 : 0.0),
        },
        shaVerified: _shaVerified,
      ),
    );
  }

  DownloadResult _result(
    bool success, {
    bool cancelled = false,
    String? error,
    String? sha256,
    bool shaMismatch = false,
  }) {
    _clock.stop();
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
    );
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

  static Future<String> _hashFile(String path) async {
    return Isolate.run(() async {
      final sink = _DigestSink();
      final input = sha256.startChunkedConversion(sink);
      final file = File(path);
      await for (final chunk in file.openRead()) {
        input.add(chunk);
      }
      input.close();
      return sink.value?.toString() ?? '';
    });
  }
}

class _DigestSink implements Sink<Digest> {
  Digest? value;
  @override
  void add(Digest data) => value = data;
  @override
  void close() {}
}
