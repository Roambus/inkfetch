import 'dart:async';
import 'dart:io';

// 域名 → 一组已验证 IP 的池子。
//
// 为什么需要它：`github_accel.dart` 每次加速都要重新取列表、重新验证一整批
// IP，一次要十几秒。而实际使用中，一个网络的可用 IP 在几分钟到几小时内是
// 稳定的——重复验证纯属浪费。池子把「验证过的结论」留下来：
//   - 第一次连某个域名时验证一批候选，通过的入池；
//   - 之后建连直接按池内排名取前几个（见 ip_race.dart 的竞速）；
//   - 用坏了（连不上/变慢）就降权或剔除，池子自我修复。
//
// 三条硬性约束，代码里逐条对待：
//   1. **只收 TLS + 证书都过的 IP**。TCP 通不代表能服务这个域名——中间设备
//      也可能接受连接然后给你一个假证书。证书对得上（SNI 用域名、校验证书
//      SAN/CN 是否覆盖该域名）才算可用；
//   2. **v4/v6 分池**。同一网络里两者的可达性常常截然不同，混在一起排序会
//      出现「每次挑到的都是那条连不上的 v6」；
//   3. **同一 IP 不重复入池**。重复条目会让排名与剔除逻辑互相打架。

/// IP 属于哪个协议族。
enum IpFamily { v4, v6 }

/// 去掉方括号与首尾空白，得到能直接交给 [Socket.connect] 的地址字面量。
///
/// URL 里的 v6 写作 `[2606:50c0::1]`，而 `Socket.connect` 要的是裸地址。
/// 统一在入口处归一化，池内保存、对外返回的都是裸地址。
String normalizedIp(String ip) {
  var value = ip.trim();
  if (value.startsWith('[') && value.endsWith(']')) {
    value = value.substring(1, value.length - 1);
  }
  return value;
}

/// 从字面量判断协议族：带冒号就是 v6。
IpFamily ipFamilyOf(String ip) {
  final bare = normalizedIp(ip);
  return bare.contains(':') ? IpFamily.v6 : IpFamily.v4;
}

/// 连到指定 IP、但用 [host] 做 SNI 与证书校验，返回握手耗时（毫秒）。
///
/// 这是整个 IP 池的**准入门槛**，思路同 `github_accel.dart` 的
/// `verifyHostEntry`：`SecureSocket.secure(raw, host: host)` 里的 [host]
/// 既用于 TLS 的 SNI，也用于校验服务端证书的 SAN/CN 是否覆盖该域名。
/// 因此握手成功本身就等价于「这条 IP 真的在服务这个域名，且证书合法」。
///
/// 失败返回 null（不抛异常）：调用方通常一次验证一批，个别失败是常态。
Future<int?> verifyIp(
  String host,
  String ip, {
  int port = 443,
  Duration timeout = const Duration(seconds: 6),
}) async {
  Socket? raw;
  SecureSocket? tls;
  final stopwatch = Stopwatch()..start();
  try {
    raw = await Socket.connect(
      normalizedIp(ip),
      port,
      timeout: timeout,
    ).timeout(timeout);
    tls = await SecureSocket.secure(raw, host: host).timeout(timeout);
    stopwatch.stop();
    return stopwatch.elapsedMilliseconds;
  } catch (_) {
    return null;
  } finally {
    try {
      await tls?.close();
    } catch (_) {
      // 关闭失败不影响结论，最多是这一条连接被系统回收。
    }
    try {
      raw?.destroy();
    } catch (_) {}
  }
}

/// 池子里一条 IP 的只读快照。
///
/// 对外暴露快照而不是内部可变对象，是为了让排序/剔除只有池子自己说了算：
/// 调用方拿到的东西不会在背后被改掉。
class IpRecord {
  /// 这条记录属于哪个域名。
  final String host;

  /// 裸 IP 地址（v6 不带方括号）。
  final String ip;

  /// 协议族，用于分池展示与排序。
  final IpFamily family;

  /// 这条 IP 的出处（系统 DNS / 某 DoH / 第三方列表 / GitHub 官方…）。
  final String origin;

  /// 最近一次测得的握手耗时（毫秒），带指数滑动平均，避免单次抖动定生死。
  final int latencyMs;

  /// 历史上最快的一次握手耗时。
  final int? bestLatencyMs;

  /// 连续失败次数。达到阈值会被剔除。
  final int consecutiveFailures;

  final int successCount;
  final int failureCount;

  /// 最近一次通过 TLS 校验的时间。
  final DateTime? lastVerifiedAt;

  /// 当前网络环境下的验证世代；变化后旧结论必须重新验证。
  final String networkGeneration;

  /// 最近一次真正被用来建连的时间。
  final DateTime? lastUsedAt;

  /// 是否被判定为「明显偏慢」而排在后面。
  final bool demoted;

  const IpRecord({
    required this.host,
    required this.ip,
    required this.family,
    required this.origin,
    required this.latencyMs,
    required this.bestLatencyMs,
    required this.consecutiveFailures,
    required this.successCount,
    required this.failureCount,
    required this.lastVerifiedAt,
    this.networkGeneration = '',
    required this.lastUsedAt,
    required this.demoted,
  });

  /// 排序权重：越小越优先。失败过的会被抬权，等价于降权。
  double get score => latencyMs * (1 + consecutiveFailures * 1.5);

  /// 是否已经慢到该被剔除（由池子在超出容量时使用）。
  bool get isSlow => demoted;

  @override
  String toString() =>
      '$ip(${family.name}, ${latencyMs}ms${demoted ? ', 偏慢' : ''})';
}

/// 内部可变条目。
class _Entry {
  _Entry({
    required this.ip,
    required this.origin,
    required this.latencyMs,
    this.lastVerifiedAt,
  }) : bestLatencyMs = latencyMs,
       family = ipFamilyOf(ip);

  final String ip;
  final IpFamily family;
  String origin;
  int latencyMs;
  int? bestLatencyMs;
  int consecutiveFailures = 0;
  String networkGeneration = '';
  int successCount = 0;
  int failureCount = 0;
  DateTime? lastVerifiedAt;
  DateTime? lastUsedAt;

  double get score => latencyMs * (1 + consecutiveFailures * 1.5);

  IpRecord snapshot(String host, {required bool demoted}) => IpRecord(
    host: host,
    ip: ip,
    family: family,
    origin: origin,
    latencyMs: latencyMs,
    bestLatencyMs: bestLatencyMs,
    consecutiveFailures: consecutiveFailures,
    successCount: successCount,
    failureCount: failureCount,
    lastVerifiedAt: lastVerifiedAt,
    networkGeneration: networkGeneration,
    lastUsedAt: lastUsedAt,
    demoted: demoted,
  );
}

/// 域名 → 已验证 IP 的池子。
///
/// 用法（竞速建连的典型调用路径）：
/// ```dart
/// final pool = IpPool();
/// // 首次：验证一批候选，通过的入池
/// await pool.verifyAll('github.com', ['140.82.113.4', '20.205.243.166']);
/// // 之后：按排名取前几个去竞速
/// final ips = pool.raceOrder('github.com');
/// ```
class IpPool {
  IpPool({
    this.maxPerHost = 8,
    this.maxConsecutiveFailures = 2,
    this.slowRatio = 2.5,
    this.ewmaAlpha = 0.4,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  /// 每个域名最多留几条。超出时按权重从最差的开始剔除。
  final int maxPerHost;

  /// 连续失败多少次就剔除。定 2 而不是 1：单次失败可能只是瞬时丢包，
  /// 但连着两次连不上，基本可以认为这条 IP 对当前网络已经不可用了。
  final int maxConsecutiveFailures;

  /// 超过「最快那条的多少倍」就标记为偏慢。偏慢的仍留在池里（万一别人也慢），
  /// 但排序垫底，且在超出容量时优先被剔除。
  final double slowRatio;

  /// 握手耗时的指数滑动平均系数（0~1，越大越看重最近一次）。
  final double ewmaAlpha;

  final DateTime Function() _clock;

  /// 当前网络世代。网络切换后调用 [invalidateNetwork]，旧记录不会再被
  /// [raceOrder] 使用，但仍保留在界面快照中供诊断。
  String _networkGeneration = 'default';
  Duration verificationTtl = const Duration(minutes: 30);

  final Map<String, Map<String, _Entry>> _byHost = {};

  /// 已管理的域名数量。
  int get hostCount => _byHost.length;

  /// 池内 IP 总数（含各域名）。
  int get totalIps =>
      _byHost.values.fold(0, (sum, entries) => sum + entries.length);

  bool get isEmpty => totalIps == 0;

  /// 记录一条**已验证**的 IP。
  ///
  /// [latencyMs] 必须来自 [verifyIp]（或 [verifyAndAdd]）——即 TLS 与证书
  /// 都已经过。池子不再重复验证，所以这个前置条件是调用方的责任，写在这里
  /// 是为了不让人误以为 `add` 会顺手校验。
  ///
  /// 同一域名下重复添加同一 IP 不会产生第二条记录，而是刷新它的测速结果。
  IpRecord add(
    String host,
    String ip, {
    required int latencyMs,
    String origin = '未知',
    DateTime? verifiedAt,
  }) {
    final normalizedHost = host.toLowerCase();
    final bare = normalizedIp(ip);
    final entries = _byHost.putIfAbsent(
      normalizedHost,
      () => <String, _Entry>{},
    );
    final existing = entries[bare];
    if (existing != null) {
      // 同一 IP 重复入池：只更新测速结论，不新增条目。
      existing.latencyMs = latencyMs;
      existing.origin = origin;
      existing.bestLatencyMs = _minOrNull(existing.bestLatencyMs, latencyMs);
      existing.consecutiveFailures = 0;
      existing.networkGeneration = _networkGeneration;
      existing.lastVerifiedAt = verifiedAt ?? _clock();
      _trim(normalizedHost);
      return _snapshotOf(normalizedHost, existing);
    }
    final entry = _Entry(
      ip: bare,
      origin: origin,
      latencyMs: latencyMs,
      lastVerifiedAt: verifiedAt ?? _clock(),
    );
    entry.networkGeneration = _networkGeneration;
    entries[bare] = entry;
    _trim(normalizedHost);
    return _snapshotOf(normalizedHost, entry);
  }

  /// 验证后再入池。证书/握手不通过返回 null，且不会污染池子。
  Future<int?> verifyAndAdd(
    String host,
    String ip, {
    int port = 443,
    Duration timeout = const Duration(seconds: 6),
    String origin = '验证加入',
  }) async {
    final latency = await verifyIp(host, ip, port: port, timeout: timeout);
    if (latency == null) return null;
    add(host, ip, latencyMs: latency, origin: origin);
    return latency;
  }

  /// 批量验证并发入池，返回实际入库的条数。
  ///
  /// 串行验证 9 个候选要几十秒，用户等不了；这里默认并发 3。
  /// 并发过高会让「谁的握手更快」被本机带宽/事件循环噪声污染。
  Future<int> verifyAll(
    String host,
    Iterable<String> ips, {
    int port = 443,
    Duration timeout = const Duration(seconds: 6),
    int concurrency = 3,
    String origin = '验证加入',
  }) async {
    final unique = <String>[];
    final seen = <String>{};
    for (final ip in ips) {
      if (seen.add(normalizedIp(ip))) unique.add(ip);
    }
    if (unique.isEmpty) return 0;

    final limit = concurrency < 1 ? 1 : concurrency;
    var index = 0;
    var added = 0;

    Future<void> worker() async {
      while (true) {
        final i = index++;
        if (i >= unique.length) return;
        final latency = await verifyIp(
          host,
          unique[i],
          port: port,
          timeout: timeout,
        );
        if (latency == null) continue;
        add(host, unique[i], latencyMs: latency, origin: origin);
        added++;
      }
    }

    await Future.wait([for (var i = 0; i < limit; i++) worker()]);
    return added;
  }

  /// 重新验证某个域名下已有的 IP，把已经不可用的剔掉。
  ///
  /// 这是「动态更新」的另一半：新 IP 靠 [verifyAll] 进来，旧 IP 靠这里淘汰。
  /// 返回剔除条数。
  Future<int> refreshHost(
    String host, {
    int port = 443,
    Duration timeout = const Duration(seconds: 6),
    int concurrency = 3,
  }) async {
    final normalizedHost = host.toLowerCase();
    final entries = _byHost[normalizedHost];
    if (entries == null || entries.isEmpty) return 0;

    final ips = entries.keys.toList();
    final dead = <String>[];
    final limit = concurrency < 1 ? 1 : concurrency;
    var index = 0;

    Future<void> worker() async {
      while (true) {
        final i = index++;
        if (i >= ips.length) return;
        final latency = await verifyIp(
          host,
          ips[i],
          port: port,
          timeout: timeout,
        );
        if (latency == null) {
          dead.add(ips[i]);
        } else {
          add(
            host,
            ips[i],
            latencyMs: latency,
            origin: entries[ips[i]]!.origin,
          );
        }
      }
    }

    await Future.wait([for (var i = 0; i < limit; i++) worker()]);
    for (final ip in dead) {
      entries.remove(ip);
    }
    if (entries.isEmpty) _byHost.remove(normalizedHost);
    return dead.length;
  }

  /// 某个域名下的全部记录，按从快到慢排列。
  List<IpRecord> records(
    String host, {
    IpFamily? family,
    bool includeDemoted = true,
  }) {
    final normalizedHost = host.toLowerCase();
    final entries = _byHost[normalizedHost];
    if (entries == null) return const [];
    final fastest = _fastestLatency(entries);
    final result = <IpRecord>[
      for (final entry in entries.values)
        if (family == null || entry.family == family)
          _snapshotOf(normalizedHost, entry, fastest: fastest),
    ];
    result.sort((a, b) => a.score.compareTo(b.score));
    return [
      for (final record in result)
        if (includeDemoted || !record.demoted) record,
    ];
  }

  /// 拿来竞速的候选，已经按优先级排好。
  ///
  /// v4 与 v6 各排一列，然后**交错**输出：起点取两边更快的那个家族，
  /// 之后轮流。原因是 v6 在部分网络里完全不可达，若一次把 3 条 v6 全排在
  /// 前面，竞速的前 100ms 就全浪费在打不通的地址上；交错能让另一族的
  /// 好 IP 尽早进入竞速。
  List<String> raceOrder(String host, {int limit = 6}) {
    if (limit <= 0) return const [];
    final now = _clock();
    bool usable(IpRecord record) =>
        record.networkGeneration == _networkGeneration &&
        record.lastVerifiedAt != null &&
        now.difference(record.lastVerifiedAt!) <= verificationTtl;
    final v4 = records(
      host,
      family: IpFamily.v4,
      includeDemoted: false,
    ).where(usable).toList();
    final v6 = records(
      host,
      family: IpFamily.v6,
      includeDemoted: false,
    ).where(usable).toList();

    // 只有一族有货就直接返回，省掉交错逻辑。
    if (v4.isEmpty || v6.isEmpty) {
      final only = v4.isEmpty ? v6 : v4;
      return only.take(limit).map((r) => r.ip).toList();
    }

    final preferV6 = v6.first.score <= v4.first.score;
    final first = preferV6 ? v6 : v4;
    final second = preferV6 ? v4 : v6;
    final ordered = <String>[];
    var i = 0;
    var j = 0;
    while (ordered.length < limit && (i < first.length || j < second.length)) {
      if (i < first.length) ordered.add(first[i++].ip);
      if (ordered.length >= limit) break;
      if (j < second.length) ordered.add(second[j++].ip);
    }
    return ordered;
  }

  /// 某个域名下最快的 IP（没有则为 null）。
  String? fastestIp(String host, {IpFamily? family}) {
    final list = records(host, family: family, includeDemoted: false);
    return list.isEmpty ? null : list.first.ip;
  }

  /// 连接成功：刷新耗时（指数滑动平均）并记下使用时间。
  ///
  /// 用滑动平均而不是直接覆盖：单次握手很容易被 TCP 慢启动、瞬时抖动影响，
  /// 直接覆盖会让排名在两条差不多的 IP 之间反复横跳。
  void reportSuccess(String host, String ip, int latencyMs) {
    final normalizedHost = host.toLowerCase();
    final entry = _byHost[normalizedHost]?[normalizedIp(ip)];
    if (entry == null) {
      // 没见过的 IP 说明是池外候选（例如刚由 DoH 拿到），顺手收进来。
      add(host, ip, latencyMs: latencyMs, origin: '运行时发现');
      _byHost[normalizedHost]?[normalizedIp(ip)]
        ?..successCount = 1
        ..lastUsedAt = _clock();
      return;
    }
    final rounded = (entry.latencyMs * (1 - ewmaAlpha) + latencyMs * ewmaAlpha)
        .round();
    entry.latencyMs = rounded;
    entry.bestLatencyMs = _minOrNull(entry.bestLatencyMs, latencyMs);
    entry.consecutiveFailures = 0;
    entry.successCount++;
    entry.lastUsedAt = _clock();
  }

  /// 连接失败：累加失败次数，达到阈值就从池里剔除。
  ///
  /// 返回 true 表示这条 IP 已被剔除。
  bool reportFailure(String host, String ip) {
    final normalizedHost = host.toLowerCase();
    final entries = _byHost[normalizedHost];
    if (entries == null) return false;
    final entry = entries[normalizedIp(ip)];
    if (entry == null) return false;
    entry.consecutiveFailures++;
    entry.failureCount++;
    entry.lastUsedAt = _clock();
    if (entry.consecutiveFailures >= maxConsecutiveFailures) {
      entries.remove(entry.ip);
      if (entries.isEmpty) _byHost.remove(normalizedHost);
      return true;
    }
    return false;
  }

  /// 标记某条 IP 刚被使用过（用于统计「最近使用时间」）。
  void markUsed(String host, String ip) {
    final entry = _byHost[host.toLowerCase()]?[normalizedIp(ip)];
    entry?.lastUsedAt = _clock();
  }

  /// 手动移除一条 IP。
  bool remove(String host, String ip) {
    final normalizedHost = host.toLowerCase();
    final entries = _byHost[normalizedHost];
    if (entries == null) return false;
    final removed = entries.remove(normalizedIp(ip)) != null;
    if (entries.isEmpty) _byHost.remove(normalizedHost);
    return removed;
  }

  void removeHost(String host) => _byHost.remove(host.toLowerCase());

  void clear() => _byHost.clear();

  /// 网络切换后使旧 IP 的竞速排名立即失效；不删除诊断快照。
  void invalidateNetwork([String? generation]) {
    _networkGeneration =
        generation ?? DateTime.now().microsecondsSinceEpoch.toString();
  }

  /// 当前世代是否已有可用验证记录；false 时才值得按需扫描。
  bool hasFreshVerification(String host) {
    final now = _clock();
    return records(host).any(
      (record) =>
          record.networkGeneration == _networkGeneration &&
          record.lastVerifiedAt != null &&
          now.difference(record.lastVerifiedAt!) <= verificationTtl,
    );
  }

  /// 全部内容（域名 → 记录）的快照，给界面展示用。
  Map<String, List<IpRecord>> snapshot() {
    final result = <String, List<IpRecord>>{};
    for (final host in _byHost.keys) {
      result[host] = records(host);
    }
    return result;
  }

  // ── 内部 ──────────────────────────────────────────────────────────────

  /// 超出容量时按权重剔除最差的。
  ///
  /// 先保证「偏慢」的优先走，再按权重排。永远保留至少一条：
  /// 全删光会让调用方以为从没验证过，重新走一遍十几秒的流程。
  void _trim(String host) {
    final entries = _byHost[host];
    if (entries == null) return;
    if (entries.length <= maxPerHost) return;
    final fastest = _fastestLatency(entries);
    final sorted = entries.values.toList()
      ..sort((a, b) {
        // 排到**最差在前**：先偏慢的，再按权重从大到小。
        // 这样下面「从头删到不超容量」删掉的正是最该走的。
        final aDemoted = _isDemoted(a, fastest);
        final bDemoted = _isDemoted(b, fastest);
        if (aDemoted != bDemoted) return aDemoted ? -1 : 1;
        return b.score.compareTo(a.score);
      });
    for (final entry in sorted) {
      if (entries.length <= maxPerHost) break;
      entries.remove(entry.ip);
    }
  }

  int? _fastestLatency(Map<String, _Entry> entries) {
    int? fastest;
    for (final entry in entries.values) {
      if (fastest == null || entry.latencyMs < fastest) {
        fastest = entry.latencyMs;
      }
    }
    return fastest;
  }

  bool _isDemoted(_Entry entry, int? fastest) {
    if (fastest == null || fastest <= 0) return false;
    return entry.latencyMs > fastest * slowRatio;
  }

  IpRecord _snapshotOf(String host, _Entry entry, {int? fastest}) {
    final base = fastest ?? _fastestLatency(_byHost[host] ?? const {});
    return entry.snapshot(host, demoted: _isDemoted(entry, base));
  }

  static int? _minOrNull(int? current, int value) =>
      current == null || value < current ? value : current;
}

/// 进程内共享的默认池子。
///
/// 加速功能是全局的（一个进程一套网络），用共享实例避免每个页面各建一个池、
/// 互相不知道对方验证过什么。测试里请自建 [IpPool]，不要碰这个。
final IpPool sharedIpPool = IpPool();
