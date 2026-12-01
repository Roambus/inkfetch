import 'dart:async';
import 'dart:io';

import 'ip_pool.dart';

// Happy Eyeballs 风格的竞速建连：同一个域名同时向多个 IP 发起连接，
// 谁先握手成功用谁，其余立即取消。
//
// 场景很具体：GitHub 的多个 IP 在不同运营商/时段表现差别巨大——同一次测试里
// 140.82.113.10 要 1186ms，20.247.166.65 只要 559ms，而某个 v6 地址可能
// 整个网络都不通。系统 DNS 只会给你一条路，走错了就一直慢。
//
// 所以不猜、也不靠历史排名赌一条：**同时试，先到先用**。
//
// 三个容易做错的地方，这里都显式处理：
//   1. **取消要真的关掉 socket**。`ConnectionTask.cancel()` 只在「还没连上」
//      时把 future 置为 SocketException；**如果 socket 已经交付，它不会替你
//      销毁**（SDK 自己在 `_ConnectionTarget.connect` 的 error 分支里也只调
//      cancel 就完事）。所以每个候选都走「已放弃 ? destroy : 交付」的判定。
//   2. **黑洞 IP 不能占着并发槽**。连不通又不断开是最常见的情况，
//      所以每个候选有自己的 attempt 超时，超时后立刻腾出槽位给下一个。
//   3. **stagger**。同时发 3 个握手在 v6 不可达的网络里纯属浪费，也会让
//      「最快」那条的测量被本机出包节奏干扰。每 100ms 发起下一个更接近
//      Happy Eyeballs（RFC 8305）。

/// 建一个到 [ip] 的 TCP [Socket]（TLS/SNI 与证书校验在 raceTls 里另做）。
///
/// 这是唯一需要真实网络的一层，抽成 typedef 是为了测试能注入假实现。
typedef IpConnector =
    Future<ConnectionTask<Socket>> Function(
      String ip,
      int port,
      Duration timeout,
    );

/// 通过 [Socket.startConnect] 触达某个 IP，返回可取消的 [ConnectionTask]。
///
/// 默认实现。测试里会被替换掉：竞速逻辑（stagger、上限、取消、清理）
/// 没法用真实网络稳定测——外网时快时慢、「谁先到」不可复现，
/// CI 里更是完全不通。注入假 connector 才能把每条路径都测到。
Future<ConnectionTask<Socket>> defaultStartConnect(
  String ip,
  int port,
  Duration timeout,
) {
  return Socket.startConnect(normalizedIp(ip), port);
}

/// 一次竞速的胜者。
class RaceWinner {
  /// 实际连上的 IP（裸地址，v6 不带方括号）。
  final String ip;

  /// 从「发起第一个连接」到「这条完成握手」的耗时（毫秒）。
  ///
  /// 注意这是**含排队/交错延迟**的端到端耗时，不是纯 TCP 握手时间：
  /// 用户体感就是「点了之后多久连上」，中间那段 stagger 等待也是成本。
  final int handshakeMs;

  /// 这条 IP 自己是第几个被发起的（0 表示第一批）。
  final int attemptIndex;

  /// 建立好的 socket。**调用方负责关闭**；不关就是泄漏。
  ///
  /// [IpRacer.race] 返回的是裸 TCP socket；[IpRacer.raceTls] 返回的是
  /// 已完成 TLS 握手的 [SecureSocket]（同样是 Socket 的子类型）。
  final Socket socket;

  /// 实际采用的协议族。
  final IpFamily family;

  const RaceWinner({
    required this.ip,
    required this.handshakeMs,
    required this.attemptIndex,
    required this.socket,
    required this.family,
  });

  @override
  String toString() => '$ip(${family.name}, ${handshakeMs}ms)';
}

/// 单个候选的失败记录，用于在全部失败时给出有意义的错误。
class RaceFailure {
  final String ip;
  final Object error;

  const RaceFailure(this.ip, this.error);

  @override
  String toString() => '$ip: ${_brief(error)}';
}

/// 全部候选都失败时抛出。
class IpRaceException implements Exception {
  final String host;
  final List<RaceFailure> failures;

  IpRaceException(this.host, List<RaceFailure> failures)
    : failures = List<RaceFailure>.unmodifiable(failures);

  @override
  String toString() {
    if (failures.isEmpty) {
      return 'IpRaceException: 没有可用的候选 IP（$host）';
    }
    final detail = failures.take(4).join('；');
    final more = failures.length > 4 ? '；另有 ${failures.length - 4} 条失败' : '';
    return 'IpRaceException: $host 的 ${failures.length} 个候选 IP 全部连接失败'
        '（$detail$more）';
  }
}

/// 参数不合法时抛出。
class IpRaceArgumentException implements Exception {
  final String message;

  const IpRaceArgumentException(this.message);

  @override
  String toString() => 'IpRaceArgumentException: $message';
}

String _brief(Object error) {
  String text;
  if (error is SocketException) {
    text = error.message.trim();
    if (text.isEmpty) text = 'SocketException';
  } else if (error is TimeoutException) {
    text = '超时';
  } else if (error is HandshakeException) {
    text = 'TLS 握手失败';
  } else {
    text = error.toString();
  }
  text = text.replaceAll('\n', ' ').trim();
  return text.length <= 80 ? text : '${text.substring(0, 80)}…';
}

/// 竞速建连器。
///
/// 典型用法（接到 `HttpClient.connectionFactory` 上）：
/// ```dart
/// final racer = IpRacer();
/// client
///   ..findProxy = (uri) => 'DIRECT'
///   ..connectionFactory = (uri, proxyHost, proxyPort) async {
///       final winner = await racer.raceTls(
///         uri.host,
///         pool.raceOrder(uri.host),
///         pool: pool,
///       );
///       return ConnectionTask.fromSocket<Socket>(
///         Future<Socket>.value(winner.socket),
///         () => winner.socket.destroy(),
///       );
///     };
/// ```
///
/// **为什么要自己完成 TLS**（已实测确认，不是推测）：`HttpClient` 在
/// `connectionFactory == null` 时用 `SecureSocket.startConnect(host, port)`
/// 自己加密；一旦设置了 connectionFactory，它**不再为人做 TLS 升级**
/// （只有走 HTTP 代理隧道的分支才会在 `createProxyTunnel` 里补一次）。
///
/// 实测证据：用 factory 交还一个裸 socket 去请求 `https://localhost:port/`，
/// 服务端收到的是 `GET / HTTP/1.1`（明文），不是 TLS ClientHello，请求最终
/// 以 HttpException 结束。
///
/// 这恰好是本方案的机会：factory 交还一个**已经完成 TLS 的 socket**，
/// 而握手里的 `host` 用域名——于是 TCP 连到我们选的 IP，证书校验仍针对域名，
/// 强度与直连一致。该链路已用本地 TLS 服务器端到端验证：
/// TCP 连 IP、SNI 用域名、peer 证书 `/CN=localhost`、响应 200 且正文正确。
class IpRacer {
  IpRacer({
    this.stagger = const Duration(milliseconds: 100),
    this.maxConcurrent = 3,
    this.connectTimeout = const Duration(seconds: 6),
    this.port = 443,
    IpConnector? startConnect,
  }) : _startConnect = startConnect ?? defaultStartConnect;

  /// 每发起一个连接后等待多久再发下一个。
  ///
  /// 100ms 是 RFC 8305 的推荐值：既让最快的 IP 独占先机，
  /// 又不至于在它失败时让用户干等。
  final Duration stagger;

  /// 同时在飞的连接上限。
  ///
  /// 定 3 的理由：再高对「最先连上」几乎没有帮助（局域网内差别在个位数
  /// 毫秒），却会成倍放大被运营商 QoS 干扰的概率，也让「哪个更快」的测量
  /// 被本机出包节奏污染。
  final int maxConcurrent;

  /// 单条连接的失败判定时间。
  final Duration connectTimeout;

  final int port;

  final IpConnector _startConnect;

  /// 向 [ips] 里的多个地址竞速，返回最先连上的那个。
  ///
  /// [host] 只用于错误信息与统计（这一层只做 TCP，不做 TLS）。
  ///
  /// 执行顺序：按序发起、每个之间隔 [stagger]、在飞数不超过 [maxConcurrent]；
  /// 一旦有人成功，立刻取消所有在飞的、销毁所有已到手的 socket。
  ///
  /// 全部失败抛 [IpRaceException]；[ips] 为空或 [maxConcurrent] < 1 也是异常
  /// （后者是编程错误，用 [IpRaceArgumentException] 区分开）。
  Future<RaceWinner> race(
    String host,
    List<String> ips, {
    Duration? timeout,
  }) {
    if (maxConcurrent < 1) {
      return Future.error(
        const IpRaceArgumentException('maxConcurrent 必须 ≥ 1'),
      );
    }
    // 去重 + 归一化：同一个 IP 不该占两个竞速名额。
    final unique = <String>[];
    final seen = <String>{};
    for (final raw in ips) {
      final bare = normalizedIp(raw);
      if (bare.isEmpty) continue;
      if (seen.add(bare)) unique.add(bare);
    }
    if (unique.isEmpty) {
      return Future.error(IpRaceException(host, const []));
    }
    return _race(host, unique, timeout ?? connectTimeout);
  }

  Future<RaceWinner> _race(
    String host,
    List<String> unique,
    Duration attemptTimeout,
  ) {
    return _RaceRun(
      host: host,
      ips: unique,
      port: port,
      stagger: stagger,
      maxConcurrent: maxConcurrent,
      attemptTimeout: attemptTimeout,
      startConnect: _startConnect,
    ).run();
  }

  /// 竞速并完成 TLS 握手：返回「TCP 连到某个 IP、但证书按 [host] 校验」
  /// 的已加密连接。
  ///
  /// 这是 IP 池 + 竞速真正对外的用法，也是接 `connectionFactory` 的那一层。
  ///
  /// **为什么 TCP 竞速后还要再校验一次**：TCP 先到的那条，证书不一定过得去
  /// ——可能是中间设备接住了连接、也可能该 IP 根本不服务这个域名。
  /// 所以握手失败就把这条从池里剔除，换下一个候选重来（最多 [maxRounds] 轮）。
  ///
  /// 返回的 [RaceWinner.handshakeMs] 是 TCP + TLS 两段的总耗时。
  Future<RaceWinner> raceTls(
    String host,
    List<String> ips, {
    IpPool? pool,
    Duration? timeout,
    int maxRounds = 3,
  }) async {
    if (maxConcurrent < 1) {
      throw const IpRaceArgumentException('maxConcurrent 必须 ≥ 1');
    }
    final effectiveTimeout = timeout ?? connectTimeout;
    final remaining = <String>[];
    final seen = <String>{};
    for (final raw in ips) {
      final bare = normalizedIp(raw);
      if (bare.isEmpty) continue;
      if (seen.add(bare)) remaining.add(bare);
    }
    if (remaining.isEmpty) {
      throw IpRaceException(host, const []);
    }

    final allFailures = <RaceFailure>[];
    final rounds = maxRounds < 1 ? 1 : maxRounds;

    for (var round = 0; round < rounds; round++) {
      if (remaining.isEmpty) break;

      RaceWinner winner;
      try {
        // 每轮只看剩下的候选，避免刚被证书淘汰的那条又赢一次。
        winner = await _race(host, [...remaining], effectiveTimeout);
        remaining.remove(winner.ip);
      } on IpRaceException catch (error) {
        allFailures.addAll(error.failures);
        break;
      }

      // TCP 到手了，现在按域名校验证书。
      Socket? tls;
      final tlsWatch = Stopwatch()..start();
      try {
        // 关键一行：socket 已经连到 IP，host 只用于 SNI + 证书校验，
        // 不会触发 DNS 查询（`SecureSocket.secure` 的文档明确写了这一点）。
        tls = await SecureSocket.secure(
          winner.socket,
          host: host,
        ).timeout(effectiveTimeout);
      } catch (error) {
        // 证书不过：这条 IP 对这个域名不可用，剔除并换下一个。
        try {
          winner.socket.destroy();
        } catch (_) {
          // 已经关掉了，忽略。
        }
        pool?.reportFailure(host, winner.ip);
        allFailures.add(RaceFailure(winner.ip, error));
        continue;
      }
      tlsWatch.stop();

      final total = winner.handshakeMs + tlsWatch.elapsedMilliseconds;
      pool?.reportSuccess(host, winner.ip, total);
      return RaceWinner(
        ip: winner.ip,
        handshakeMs: total,
        attemptIndex: winner.attemptIndex,
        socket: tls,
        family: winner.family,
      );
    }

    throw IpRaceException(host, allFailures);
  }

  /// 生成一个可以直接赋给 `HttpClient.connectionFactory` 的函数。
  ///
  /// 这是接入 `HttpClient` 推荐的姿势：省掉每个调用点重复写
  /// 「竞速 → 按域名做 TLS → 包成 ConnectionTask」这套容易写错的胶水。
  ///
  /// 用法：
  /// ```dart
  /// final pool = IpPool();
  /// final racer = IpRacer();
  /// final client = HttpClient();
  /// client.findProxy = (uri) => 'DIRECT';   // 直连时替换系统代理设置
  /// client.connectionFactory = racer.connectionFactoryFor(pool);
  ///
  /// // 首次使用前把候选 IP 验证入池（不然池子是空的）：
  /// await pool.verifyAll('github.com', candidates);
  /// ```
  ///
  /// [fallbackIps] 在池子里没有该域名的记录时用来兜底（例如首次运行、
  /// 或换了个域名）。为空则直接抛 [IpRaceException]，错误里会说明
  /// 「没有候选 IP」，方便上层决定要不要先跑一遍候选收集。
  ///
  /// 抛出的异常会被 `HttpClient` 原样传给发起请求的那一方；
  /// 单条连接的失败不会拖住整个客户端（竞速内部有单条超时与整体上限）。
  Future<ConnectionTask<Socket>> Function(
    Uri url,
    String? proxyHost,
    int? proxyPort,
  )
  connectionFactoryFor(
    IpPool pool, {
    List<String> fallbackIps = const [],
    Duration? timeout,
  }) {
    return (Uri url, String? proxyHost, int? proxyPort) async {
      final host = url.host;
      // 池子里该域名下有可用 IP 就用池子（已按测速排序）；
      // 池子是空的才退到调用方给的兜底候选。
      final candidates = pool.raceOrder(host);
      final ips = candidates.isNotEmpty ? candidates : fallbackIps;
      if (ips.isEmpty) {
        throw IpRaceException(host, const []);
      }
      final winner = await raceTls(
        host,
        ips,
        pool: pool,
        // 没显式给 timeout 时沿用 connectTimeout。
        timeout: timeout ?? connectTimeout,
      );
      return ConnectionTask.fromSocket<Socket>(
        Future<Socket>.value(winner.socket),
        // HttpClient 放弃这条连接时会调这里；必须真的关掉，否则泄漏。
        winner.socket.destroy,
      );
    };
  }
}

/// 一条候选在竞速过程中的可变状态。
class _Attempt {
  _Attempt({required this.ip, required this.index});

  final String ip;
  final int index;
  ConnectionTask<Socket>? task;
  Socket? socket;
  Timer? timer;
  bool done = false;
}

/// 一次竞速的全部可变状态。
///
/// 单独抽成一个类、而不是写成一堆局部闭包，是因为 `_pump()` 与 `_fail()`
/// 互相调用：Dart 的局部函数不能前向引用，用闭包变量又会丢掉「必须先赋值」
/// 的静态保证（`late` 变量在赋值前被读到就直接抛 LateInitializationError）。
/// 拆成对象后一切状态都显式，也更容易逐条对着测试看。
class _RaceRun {
  _RaceRun({
    required this.host,
    required this.ips,
    required this.port,
    required this.stagger,
    required this.maxConcurrent,
    required this.attemptTimeout,
    required this.startConnect,
  });

  final String host;
  final List<String> ips;
  final int port;
  final Duration stagger;
  final int maxConcurrent;
  final Duration attemptTimeout;
  final IpConnector startConnect;

  /// 从「发起第一个连接」开始计时，胜者的 handshakeMs 取它的读数。
  final Stopwatch _watch = Stopwatch();
  final Completer<RaceWinner> _completer = Completer<RaceWinner>();
  final List<RaceFailure> _failures = <RaceFailure>[];

  /// 在飞的候选，按发起序号索引（IP 可能重复，序号不会）。
  final Map<int, _Attempt> _inflight = <int, _Attempt>{};

  int _nextIndex = 0;
  bool _settled = false;
  Timer? _staggerTimer;
  Timer? _overallTimer;

  Future<RaceWinner> run() {
    _watch.start();
    // 整体兜底：即使某条路径没按预期收口，也不会让调用方永远挂着。
    // 上界 = 每轮都排满的最坏耗时 + 全部 stagger 间隔。
    _overallTimer = Timer(
      attemptTimeout * (ips.length + 1) + stagger * ips.length,
      _onOverallTimeout,
    );
    _pump();
    return _completer.future.whenComplete(_stopTimers);
  }

  bool get _finished => _settled || _completer.isCompleted;

  void _stopTimers() {
    _staggerTimer?.cancel();
    _staggerTimer = null;
    _overallTimer?.cancel();
    _overallTimer = null;
  }

  /// 放弃一条候选：停计时、取消连接、销毁已经到手的 socket。
  ///
  /// 三件事都要做。`cancel()` 只覆盖「还没交付 socket」的情况；一旦 socket
  /// 交付了，它不会替我们关闭（见文件头注释第 1 条）。
  void _discard(_Attempt attempt) {
    attempt.done = true;
    attempt.timer?.cancel();
    attempt.timer = null;
    final task = attempt.task;
    attempt.task = null;
    if (task != null) {
      try {
        task.cancel();
      } catch (_) {
        // 已完成或已取消，忽略。
      }
    }
    final socket = attempt.socket;
    attempt.socket = null;
    if (socket != null) {
      try {
        socket.destroy();
      } catch (_) {}
    }
  }

  /// 结束竞速：取消并清理所有在飞连接，释放定时器。
  void _finish() {
    _settled = true;
    _stopTimers();
    for (final attempt in _inflight.values.toList()) {
      _discard(attempt);
    }
    _inflight.clear();
  }

  /// 尝试再发起一个连接，直到槽位满或候选用完。
  void _pump() {
    if (_finished) return;
    _staggerTimer?.cancel();
    _staggerTimer = null;

    while (_nextIndex < ips.length && _inflight.length < maxConcurrent) {
      final attempt = _Attempt(ip: ips[_nextIndex], index: _nextIndex);
      _nextIndex++;
      _inflight[attempt.index] = attempt;
      _guard(attempt);
      if (!_start(attempt)) {
        // 同步抛错（例如非法地址字面量）：这条已记账，槽位没被占用，
        // 接着起下一条就行。
        continue;
      }
      // 刚发起一个，按 stagger 等一会儿再发下一个（RFC 8305 的节奏）。
      if (_nextIndex < ips.length &&
          _inflight.length < maxConcurrent &&
          stagger > Duration.zero) {
        _staggerTimer = Timer(stagger, _pump);
        return;
      }
    }

    // 走到这里说明没有可发的了；若一条在飞的都不剩，就是全败。
    if (_inflight.isEmpty && _nextIndex >= ips.length) {
      _failAll();
    }
  }

  /// 单条候选的超时守卫。
  ///
  /// 黑洞 IP 连不通又不断开是最常见的情况；没有它，一条挂住的候选会一直
  /// 占着并发槽，直到整轮超时。
  void _guard(_Attempt attempt) {
    attempt.timer = Timer(attemptTimeout, () {
      if (attempt.done || _finished) return;
      _fail(attempt, TimeoutException('连接超时', attemptTimeout));
    });
  }

  /// 发起一条候选。返回 false 表示同步失败（已记账）。
  bool _start(_Attempt attempt) {
    Future<ConnectionTask<Socket>> starting;
    try {
      starting = startConnect(attempt.ip, port, attemptTimeout);
    } catch (error) {
      _inflight.remove(attempt.index);
      _discard(attempt);
      _failures.add(RaceFailure(attempt.ip, error));
      return false;
    }
    unawaited(
      starting.then(
        (task) => _onTask(attempt, task),
        onError: (Object error) => _fail(attempt, error),
      ),
    );
    return true;
  }

  void _onTask(_Attempt attempt, ConnectionTask<Socket> task) {
    if (attempt.done || _finished) {
      // 竞速已结束或这条已被放弃：绝不把它留给进程。
      _discardTask(task);
      return;
    }
    attempt.task = task;
    unawaited(
      task.socket.then(
        (socket) => _onSocket(attempt, socket),
        onError: (Object error) => _fail(attempt, error),
      ),
    );
  }

  void _onSocket(_Attempt attempt, Socket socket) {
    if (attempt.done || _finished) {
      // 取消与交付之间的竞态窗口：socket 晚到了，必须自己销毁，
      // 否则就是一个泄漏的 fd（SDK 自己也用 `.then((s) => s.destroy())` 兜底）。
      try {
        socket.destroy();
      } catch (_) {}
      return;
    }
    attempt.timer?.cancel();
    attempt.timer = null;
    attempt.socket = socket;
    _succeed(attempt, socket);
  }

  void _succeed(_Attempt attempt, Socket socket) {
    _watch.stop();
    final winner = RaceWinner(
      ip: attempt.ip,
      handshakeMs: _watch.elapsedMilliseconds,
      attemptIndex: attempt.index,
      socket: socket,
      family: ipFamilyOf(attempt.ip),
    );
    // 先把胜者的 socket 从待清理集合里摘出来，再清理其余——
    // 否则 _finish() 会把胜者的 socket 一起销毁。
    attempt.socket = null;
    attempt.done = true;
    attempt.task = null;
    _inflight.remove(attempt.index);
    _finish();
    if (!_completer.isCompleted) _completer.complete(winner);
  }

  void _fail(_Attempt attempt, Object error) {
    if (attempt.done) return;
    _inflight.remove(attempt.index);
    _discard(attempt);
    _failures.add(RaceFailure(attempt.ip, error));
    if (_finished) return;
    _pump();
  }

  void _failAll() {
    if (_completer.isCompleted) return;
    _finish();
    _completer.completeError(IpRaceException(host, _failures));
  }

  void _onOverallTimeout() {
    if (_finished) return;
    // 把还没落定的候选也记成超时，错误里才解释得清「卡在哪」。
    for (final ip in ips) {
      if (_failures.any((f) => f.ip == ip)) continue;
      _failures.add(RaceFailure(ip, TimeoutException('竞速总时长超限')));
    }
    _failAll();
  }

  /// 取消一条连接任务，并销毁它可能迟到的 socket。
  void _discardTask(ConnectionTask<Socket> task) {
    try {
      task.cancel();
    } catch (_) {
      // 已完成或已取消，忽略。
    }
    unawaited(
      task.socket.then(
        (socket) {
          try {
            socket.destroy();
          } catch (_) {}
        },
        onError: (Object _) {},
      ),
    );
  }
}
