import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/ip_pool.dart';
import 'package:inkfetch/core/ip_race.dart';

/// 竞速建连 + IP 池的测试。
///
/// 竞速逻辑本身（stagger、并发上限、取消、清理）没法用真实网络稳定测：
/// 外网时快时慢，「谁先到」不可复现，CI 里更是完全不通。
///
/// 所以「怎么发起连接」被抽成可注入的 [IpConnector]，这里用**完全可控的
/// 假 connector** 精确编排时序，逐条验证：
///   - 先到先赢，晚到/被放弃的 socket 必须被销毁（否则泄漏 fd）；
///   - 全部失败要抛带明细的异常；
///   - 取消后不再有任何 socket 存活；
///   - 同时在飞的连接数不超过上限；
///   - stagger 真的把发起时间错开了。
///
/// socket 用的是真实的 loopback 连接对（不是 mock）：这样「销毁」是可观测的
/// ——客户端 destroy 后，服务端会收到 onDone，说明连接确实被关掉了。
/// 全程不走外网。
void main() {
  group('竞速成功', () {
    test('最快的 IP 胜出，其余连接全部收干净', () async {
      final harness = _Harness();
      harness.deliverAfter('10.0.0.1', const Duration(milliseconds: 20));
      harness.deliverAfter('10.0.0.2', const Duration(milliseconds: 200));
      harness.deliverAfter('10.0.0.3', const Duration(milliseconds: 400));

      final racer = IpRacer(
        stagger: const Duration(milliseconds: 10),
        maxConcurrent: 3,
        connectTimeout: const Duration(seconds: 2),
        startConnect: harness.startConnect,
      );

      final winner = await racer.race('github.com', [
        '10.0.0.1',
        '10.0.0.2',
        '10.0.0.3',
      ]);

      expect(winner.ip, '10.0.0.1');
      expect(winner.attemptIndex, 0);
      expect(winner.family, IpFamily.v4);
      expect(winner.handshakeMs, greaterThanOrEqualTo(0));

      await harness.settle(const Duration(milliseconds: 500));

      // 关键：只有胜者那条连接还活着，其余都已关闭。
      expect(harness.liveIps, {
        '10.0.0.1',
      }, reason: '只剩胜者连接，实际存活 ${harness.liveIps}');
      expect(harness.cancelled, contains('10.0.0.2'));

      winner.socket.destroy();
      harness.dispose();
    });

    test('并发上限被遵守（同时在飞不超过 2）', () async {
      final harness = _Harness();
      for (final ip in ['10.0.0.1', '10.0.0.2', '10.0.0.3', '10.0.0.4']) {
        harness.deliverAfter(ip, const Duration(milliseconds: 50));
      }

      final racer = IpRacer(
        stagger: const Duration(milliseconds: 1),
        maxConcurrent: 2,
        connectTimeout: const Duration(seconds: 2),
        startConnect: harness.startConnect,
      );

      final winner = await racer.race('github.com', [
        '10.0.0.1',
        '10.0.0.2',
        '10.0.0.3',
        '10.0.0.4',
      ]);

      expect(winner.ip, '10.0.0.1');
      // 峰值在飞连接数由假 connector 统计（发起但尚未落定的条数）。
      expect(
        harness.maxObservedInflight,
        lessThanOrEqualTo(2),
        reason: '并发上限必须被遵守，实际峰值 ${harness.maxObservedInflight}',
      );

      await harness.settle(const Duration(milliseconds: 200));
      expect(harness.liveIps, {'10.0.0.1'});

      winner.socket.destroy();
      harness.dispose();
    });

    test('stagger 把发起时间错开（不是一次全发）', () async {
      final harness = _Harness();
      for (final ip in ['10.0.0.1', '10.0.0.2', '10.0.0.3']) {
        // 都很慢，保证观察期内没人成功、也就不会提前收口。
        harness.deliverAfter(ip, const Duration(seconds: 3));
      }

      final racer = IpRacer(
        stagger: const Duration(milliseconds: 120),
        maxConcurrent: 3,
        connectTimeout: const Duration(seconds: 5),
        startConnect: harness.startConnect,
      );

      final future = racer.race('github.com', [
        '10.0.0.1',
        '10.0.0.2',
        '10.0.0.3',
      ]);
      // 这个用例只看发起节奏，结果不重要；挂上 handler 免得到处抛未捕获异常。
      unawaited(future.then((w) => w.socket.destroy(), onError: (_) {}));

      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(harness.started.length, 1, reason: '40ms 时只该发起第一个');

      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(harness.started.length, 2, reason: '约 160ms 时应发起第二个');

      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(harness.started.length, 3, reason: '约 280ms 时应发起第三个');

      // 收尾：让挂起的候选立刻失败，释放定时器。
      harness.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });

    test('重复 IP 不会占用两个竞速名额', () async {
      final harness = _Harness();
      harness.deliverAfter('10.0.0.1', const Duration(milliseconds: 20));

      final racer = IpRacer(
        stagger: const Duration(milliseconds: 10),
        maxConcurrent: 3,
        connectTimeout: const Duration(seconds: 2),
        startConnect: harness.startConnect,
      );

      final winner = await racer.race('github.com', [
        '10.0.0.1',
        '10.0.0.1',
        '[10.0.0.1]',
      ]);

      expect(winner.ip, '10.0.0.1');
      await harness.settle(const Duration(milliseconds: 100));
      expect(harness.started.length, 1, reason: '去重后只该发起一次');

      winner.socket.destroy();
      harness.dispose();
    });
  });

  group('全部失败', () {
    test('所有连接都失败时抛出带明细的 IpRaceException', () async {
      final harness = _Harness();
      harness.failAfter('10.0.0.1', const Duration(milliseconds: 10));
      harness.failAfter('10.0.0.2', const Duration(milliseconds: 20));

      final racer = IpRacer(
        stagger: const Duration(milliseconds: 10),
        maxConcurrent: 3,
        connectTimeout: const Duration(seconds: 1),
        startConnect: harness.startConnect,
      );

      await expectLater(
        racer.race('github.com', ['10.0.0.1', '10.0.0.2']),
        throwsA(
          isA<IpRaceException>()
              .having((e) => e.host, 'host', 'github.com')
              .having((e) => e.failures.length, 'failures', 2)
              .having((e) => e.toString(), 'toString', contains('全部连接失败')),
        ),
      );

      expect(harness.liveIps, isEmpty);
      harness.dispose();
    });

    test('候选为空时立刻抛异常，而不是挂住', () async {
      final harness = _Harness();
      final racer = IpRacer(startConnect: harness.startConnect);
      await expectLater(
        racer.race('github.com', const []),
        throwsA(isA<IpRaceException>()),
      );
      harness.dispose();
    });

    test('maxConcurrent < 1 是参数错误', () async {
      final harness = _Harness();
      final racer = IpRacer(
        maxConcurrent: 0,
        startConnect: harness.startConnect,
      );
      await expectLater(
        racer.race('github.com', ['10.0.0.1']),
        throwsA(isA<IpRaceArgumentException>()),
      );
      harness.dispose();
    });

    test('某个候选同步抛错，不影响其余候选继续推进', () async {
      final harness = _Harness();
      harness.throwSync('10.0.0.1');
      harness.deliverAfter('10.0.0.2', const Duration(milliseconds: 20));

      final racer = IpRacer(
        stagger: const Duration(milliseconds: 5),
        maxConcurrent: 2,
        connectTimeout: const Duration(seconds: 2),
        startConnect: harness.startConnect,
      );

      final winner = await racer.race('github.com', ['10.0.0.1', '10.0.0.2']);
      expect(winner.ip, '10.0.0.2');

      await harness.settle(const Duration(milliseconds: 100));
      winner.socket.destroy();
      harness.dispose();
    });

    test('单条候选超时会腾出槽位，不会占着并发名额', () async {
      final harness = _Harness();
      harness.hang('10.0.0.1');
      // B 很快就能连上；A 必须先把槽位让出来，B 才有机会被发起。
      harness.deliverAfter('10.0.0.2', const Duration(milliseconds: 5));

      final racer = IpRacer(
        stagger: Duration.zero, // 不谈交错，只看槽位
        maxConcurrent: 1, // 只允许一条在飞：A 必须超时让位，B 才发得出去
        connectTimeout: const Duration(milliseconds: 150),
        startConnect: harness.startConnect,
      );

      final winner = await racer.race('github.com', ['10.0.0.1', '10.0.0.2']);
      expect(winner.ip, '10.0.0.2', reason: '黑洞 IP 超时后应让出槽位');
      expect(harness.started, [
        '10.0.0.1',
        '10.0.0.2',
      ], reason: 'B 应该在 A 超时之后才被发起');

      await harness.settle(const Duration(milliseconds: 100));
      winner.socket.destroy();
      harness.dispose();
    });
  });

  group('取消不泄漏', () {
    test('已被放弃的候选，其 socket 晚到时仍会被销毁', () async {
      final harness = _Harness();
      harness.deliverAfter('10.0.0.1', const Duration(milliseconds: 10));
      // 这条模拟「cancel 了但 socket 仍然到达」：真实 Socket.startConnect
      // 也存在这个窗口，SDK 自己也用 `.then((s) => s.destroy())` 兜底。
      harness.deliverAfter(
        '10.0.0.2',
        const Duration(milliseconds: 300),
        ignoreCancel: true,
      );

      final racer = IpRacer(
        stagger: const Duration(milliseconds: 5),
        maxConcurrent: 3,
        connectTimeout: const Duration(seconds: 3),
        startConnect: harness.startConnect,
      );

      final winner = await racer.race('github.com', ['10.0.0.1', '10.0.0.2']);
      expect(winner.ip, '10.0.0.1');

      await harness.settle(const Duration(milliseconds: 500));

      // 晚到的 socket 必须被销毁，否则就是 fd 泄漏。
      expect(harness.liveIps, {
        '10.0.0.1',
      }, reason: '晚到 socket 未销毁 = 泄漏，存活 ${harness.liveIps}');
      expect(
        harness.everCreated,
        containsAll(['10.0.0.1', '10.0.0.2']),
        reason: '两条都真的交付过 socket，才谈得上销毁',
      );

      winner.socket.destroy();
      harness.dispose();
    });

    test('连接尚未交付时被取消，也不会留下 socket', () async {
      final harness = _Harness();
      harness.hang('10.0.0.1');
      harness.hang('10.0.0.2');
      harness.deliverAfter('10.0.0.3', const Duration(milliseconds: 30));

      final racer = IpRacer(
        stagger: const Duration(milliseconds: 5),
        maxConcurrent: 3,
        connectTimeout: const Duration(seconds: 3),
        startConnect: harness.startConnect,
      );

      final winner = await racer.race('github.com', [
        '10.0.0.1',
        '10.0.0.2',
        '10.0.0.3',
      ]);
      expect(winner.ip, '10.0.0.3');

      await harness.settle(const Duration(milliseconds: 200));
      // 输掉的两条被 cancel；胜者那条不 cancel（它的 socket 已经交付，
      // 取消任务可能连带关掉连接），由调用方负责关闭。
      expect(harness.cancelled.toSet(), {'10.0.0.1', '10.0.0.2'});
      expect(harness.liveIps, {'10.0.0.3'});

      winner.socket.destroy();
      harness.dispose();
    });

    test('全部挂住时按总时长上限失败，且不留 socket', () async {
      final harness = _Harness();
      harness.hang('10.0.0.1');
      harness.hang('10.0.0.2');

      final racer = IpRacer(
        stagger: const Duration(milliseconds: 10),
        maxConcurrent: 2,
        connectTimeout: const Duration(milliseconds: 120),
        startConnect: harness.startConnect,
      );

      await expectLater(
        racer.race('github.com', ['10.0.0.1', '10.0.0.2']),
        throwsA(isA<IpRaceException>()),
      );

      await harness.settle(const Duration(milliseconds: 100));
      expect(harness.liveIps, isEmpty, reason: '失败后不该留下任何 socket');
      harness.dispose();
    });
  });

  group('IpPool', () {
    test('同一 IP 不重复入池，重复添加只刷新测速结果', () {
      final pool = IpPool();
      pool.add('github.com', '10.0.0.1', latencyMs: 100, origin: 'DoH');
      pool.add('github.com', '10.0.0.1', latencyMs: 50, origin: 'DoH');
      expect(pool.records('github.com').length, 1);
      expect(pool.records('github.com').single.latencyMs, 50);
      expect(pool.totalIps, 1);
    });

    test('IPv4 与 IPv6 分开管理', () {
      final pool = IpPool();
      pool.add('github.com', '10.0.0.1', latencyMs: 100);
      pool.add('github.com', '2606:50c0:8000::1', latencyMs: 80);

      expect(
        pool.records('github.com', family: IpFamily.v4).single.ip,
        '10.0.0.1',
      );
      expect(
        pool.records('github.com', family: IpFamily.v6).single.ip,
        '2606:50c0:8000::1',
      );
      // v6 更快 → raceOrder 交错时从更快的族起头。
      expect(pool.raceOrder('github.com').first, '2606:50c0:8000::1');
    });

    test('连续失败达到阈值后被剔除（动态更新）', () {
      final pool = IpPool(maxConsecutiveFailures: 2);
      pool.add('github.com', '10.0.0.1', latencyMs: 100);
      expect(pool.reportFailure('github.com', '10.0.0.1'), isFalse);
      expect(pool.records('github.com').length, 1);
      expect(pool.reportFailure('github.com', '10.0.0.1'), isTrue);
      expect(pool.records('github.com'), isEmpty);
    });

    test('成功会清零连续失败计数（不因偶发失败误杀）', () {
      final pool = IpPool(maxConsecutiveFailures: 2);
      pool.add('github.com', '10.0.0.1', latencyMs: 100);
      pool.reportFailure('github.com', '10.0.0.1');
      pool.reportSuccess('github.com', '10.0.0.1', 120);
      expect(pool.records('github.com').single.consecutiveFailures, 0);
      expect(pool.reportFailure('github.com', '10.0.0.1'), isFalse);
    });

    test('变慢的 IP 被降权，排在快的后面且不参与竞速', () {
      final pool = IpPool(slowRatio: 2.0);
      pool.add('github.com', '10.0.0.1', latencyMs: 50);
      pool.add('github.com', '10.0.0.2', latencyMs: 500);

      final records = pool.records('github.com');
      expect(records.first.ip, '10.0.0.1');
      expect(records.last.isSlow, isTrue, reason: '500ms > 50ms*2，应标为偏慢');
      expect(pool.raceOrder('github.com'), ['10.0.0.1']);
    });

    test('记录最近使用时间', () {
      final pool = IpPool();
      pool.add('github.com', '10.0.0.1', latencyMs: 100);
      expect(pool.records('github.com').single.lastUsedAt, isNull);
      pool.reportSuccess('github.com', '10.0.0.1', 90);
      expect(pool.records('github.com').single.lastUsedAt, isNotNull);
    });

    test('容量上限会剔除最差的', () {
      final pool = IpPool(maxPerHost: 2);
      pool.add('github.com', '10.0.0.1', latencyMs: 10);
      pool.add('github.com', '10.0.0.2', latencyMs: 20);
      pool.add('github.com', '10.0.0.3', latencyMs: 900);

      final records = pool.records('github.com');
      expect(records.length, 2);
      expect(records.map((r) => r.ip), isNot(contains('10.0.0.3')));
    });

    test('v6 归一化去方括号', () {
      final pool = IpPool();
      pool.add('github.com', '[2606:50c0:8000::1]', latencyMs: 80);
      expect(pool.records('github.com').single.ip, '2606:50c0:8000::1');
      expect(ipFamilyOf('[2606:50c0:8000::1]'), IpFamily.v6);
      expect(normalizedIp('[2606:50c0:8000::1]'), '2606:50c0:8000::1');
    });

    test('未知域名的查询返回空，不抛异常', () {
      final pool = IpPool();
      expect(pool.records('never-seen.example'), isEmpty);
      expect(pool.raceOrder('never-seen.example'), isEmpty);
      expect(pool.fastestIp('never-seen.example'), isNull);
    });

    test('网络切换使旧 IP 退出竞速但保留诊断记录', () {
      final pool = IpPool();
      pool.add('github.com', '10.0.0.1', latencyMs: 80);
      expect(pool.hasFreshVerification('github.com'), isTrue);
      pool.invalidateNetwork('wifi-to-mobile');
      expect(pool.raceOrder('github.com'), isEmpty);
      expect(pool.hasFreshVerification('github.com'), isFalse);
      expect(pool.records('github.com'), hasLength(1));
      pool.add('github.com', '10.0.0.1', latencyMs: 120);
      expect(pool.raceOrder('github.com'), ['10.0.0.1']);
    });

    test('超过 TTL 的验证结果需要重新获取', () {
      var now = DateTime.utc(2026, 12, 10, 12);
      final pool = IpPool(clock: () => now);
      pool.add('github.com', '10.0.0.1', latencyMs: 80);
      pool.verificationTtl = const Duration(minutes: 5);
      now = now.add(const Duration(minutes: 6));
      expect(pool.raceOrder('github.com'), isEmpty);
      expect(pool.hasFreshVerification('github.com'), isFalse);
    });
  });

  // ── 真实外网实测（默认跳过）────────────────────────────────────────────
  //
  // 跑法：flutter test --dart-define=IP_RACE_LIVE=1 test/ip_race_test.dart
  // 需要能访问 GitHub；国内网络下经常超时，所以默认不参与 CI。
  group('[live] 真实外网竞速', () {
    const live = bool.fromEnvironment('IP_RACE_LIVE');
    test('对 github.com 的多个真实 IP 竞速并完成 TLS 证书校验', () async {
      final pool = IpPool();
      final racer = IpRacer(
        stagger: const Duration(milliseconds: 100),
        maxConcurrent: 3,
        connectTimeout: const Duration(seconds: 8),
      );
      // GitHub 公布的常见地址，不保证当前网络可达。
      const candidates = ['140.82.112.4', '140.82.113.4', '20.205.243.166'];
      final winner = await racer.raceTls('github.com', candidates, pool: pool);
      expect(winner.handshakeMs, greaterThan(0));
      expect(pool.records('github.com'), isNotEmpty);
      winner.socket.destroy();
    }, skip: live ? false : '需要真实外网；用 --dart-define=IP_RACE_LIVE=1 启用');
  });
}

/// 可编排的假连接层。
///
/// 每个 IP 可以配置成：
///   - [deliverAfter]：N 毫秒后成功交付一条真实 socket；
///   - [failAfter]：N 毫秒后失败；
///   - [hang]：永远不落定（黑洞 IP）；
///   - [throwSync]：startConnect 同步抛错。
///
/// socket 用真实的 loopback 连接对，因此 destroy 是**真实**关闭：
/// 客户端一 destroy，服务端立刻收到 onDone，[liveIps] 随之减少。
/// 每个 IP 一个独立 ServerSocket，所以「哪条连接属于哪个 IP」是确定的。
class _Harness {
  final Map<String, ServerSocket> _servers = {};
  final Map<String, Completer<Socket>> _pending = {};
  final Map<String, Duration?> _deliverDelay = {};
  final Map<String, Duration?> _failDelay = {};
  final Map<String, Socket> _serverSide = {};
  final Map<String, bool> _ignoreCancel = {};

  /// 发起过的 IP，按顺序。
  final List<String> started = [];

  /// 被 cancel 过的 IP。
  final List<String> cancelled = [];

  /// 真正交付过 socket 的 IP。
  final Set<String> everCreated = {};

  /// 连接已关闭（客户端 destroy）的 IP。
  final Set<String> _closedByClient = {};

  final Set<String> _hang = {};
  final Set<String> _throwSync = {};

  int _inflight = 0;
  int maxObservedInflight = 0;
  bool _disposed = false;

  /// 当前仍然活着的连接（服务端视角）。
  Set<String> get liveIps => {
    for (final entry in _serverSide.entries)
      if (!_closedByClient.contains(entry.key)) entry.key,
  };

  void deliverAfter(String ip, Duration delay, {bool ignoreCancel = false}) {
    // 只登记延迟，真正计时从 startConnect 被调用时开始——否则「配置越早、
    // 越早到点」会让时序断言（尤其是 stagger 用例）变得不可控。
    _deliverDelay[ip] = delay;
    _ignoreCancel[ip] = ignoreCancel;
  }

  void failAfter(String ip, Duration delay) {
    _failDelay[ip] = delay;
  }

  /// 计时器按 IP 登记，dispose 时统一取消，避免测试结束后还有回调在跑。
  final Map<String, Timer> _timers = {};

  void hang(String ip) => _hang.add(ip);

  void throwSync(String ip) => _throwSync.add(ip);

  /// 给一个 IP 建一对真实 loopback 连接，返回客户端那端。
  Future<Socket> _dialFor(String ip) async {
    final server = await _serverFor(ip);
    final client = await Socket.connect(
      InternetAddress.loopbackIPv4,
      server.port,
    );
    everCreated.add(ip);
    return client;
  }

  Future<ServerSocket> _serverFor(String ip) async {
    final existing = _servers[ip];
    if (existing != null) return existing;
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    _servers[ip] = server;
    server.listen((socket) {
      _serverSide[ip] = socket;
      // 客户端 destroy 后这里会收到 onDone —— 这就是「真的关掉了」的证据。
      socket.listen(
        (_) {},
        onDone: () {
          _closedByClient.add(ip);
          socket.destroy();
        },
        onError: (_) {
          _closedByClient.add(ip);
        },
      );
    });
    return server;
  }

  /// 注入给 [IpRacer] 的 connector。
  ///
  /// 刻意写成**非 async** 函数：这样 [throwSync] 才能真正同步抛出，
  /// 覆盖 racer 里那条同步异常的路径。
  Future<ConnectionTask<Socket>> startConnect(
    String ip,
    int port,
    Duration timeout,
  ) {
    if (_throwSync.contains(ip)) {
      throw const SocketException('路由不可达（测试注入）');
    }

    started.add(ip);
    _inflight++;
    if (_inflight > maxObservedInflight) maxObservedInflight = _inflight;

    final completer = Completer<Socket>();
    _pending[ip] = completer;

    // 落定即减少在飞计数（成功或失败都算结束）。
    unawaited(
      completer.future.then((_) => _inflight--, onError: (_) => _inflight--),
    );

    // 静态工厂（不是命名构造），用于把已有的 future 包成可取消任务。
    final task = ConnectionTask.fromSocket<Socket>(completer.future, () {
      cancelled.add(ip);
      if (_ignoreCancel[ip] ?? false) return;
      if (!completer.isCompleted) {
        completer.completeError(
          const SocketException('连接尝试已取消', osError: null),
        );
      }
    });

    if (_hang.contains(ip)) {
      // 不落定：模拟黑洞 IP。
    } else if (_failDelay.containsKey(ip)) {
      final delay = _failDelay[ip]!;
      _timers[ip] = Timer(delay, () {
        if (_disposed || completer.isCompleted) return;
        completer.completeError(const SocketException('连接被拒绝', osError: null));
      });
    } else if (_deliverDelay.containsKey(ip)) {
      final delay = _deliverDelay[ip]!;
      _timers[ip] = Timer(delay, () async {
        if (_disposed || completer.isCompleted) return;
        try {
          final socket = await _dialFor(ip);
          if (completer.isCompleted) {
            // 取消已生效（non-ignoreCancel 路径）：future 已经 completed，
            // 这条 socket 交不出去，只能在源头销毁，否则就是测试自身的泄漏。
            // ignoreCancel 的路径不会走到这里 —— completer 仍是 pending，
            // socket 会真的交付给 racer，由它负责销毁（那才是被验证的行为）。
            socket.destroy();
            return;
          }
          completer.complete(socket);
        } catch (error) {
          if (!completer.isCompleted) completer.completeError(error);
        }
      });
    }

    return Future<ConnectionTask<Socket>>.value(task);
  }

  /// 等一段时间让回调/关闭事件跑完。
  Future<void> settle(Duration delay) async {
    await Future<void>.delayed(delay);
    // loopback 上 FIN 传播是异步的，多给一点时间让 onDone 到达。
    await Future<void>.delayed(const Duration(milliseconds: 80));
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    for (final timer in _timers.values) {
      timer.cancel();
    }
    _timers.clear();
    for (final completer in _pending.values) {
      if (!completer.isCompleted) {
        completer.completeError(
          const SocketException('harness disposed', osError: null),
        );
      }
    }
    _pending.clear();
    for (final socket in _serverSide.values) {
      try {
        socket.destroy();
      } catch (_) {}
    }
    _serverSide.clear();
    for (final server in _servers.values) {
      try {
        server.close();
      } catch (_) {}
    }
    _servers.clear();
  }
}
