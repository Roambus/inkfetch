import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'ip_pool.dart';
import 'ip_race.dart';
import 'github_accel.dart';
import 'ip_sources.dart';
import 'models.dart';

/// 把「同一域名的不同 IP」变成可以各自持有分片的下载源。
///
/// ## 为什么这么做是有意义的
///
/// 同域名的多个 IP 背后往往是同一份文件、同一批后端，所以多 IP **不会**
/// 让你拿到更多不同的数据。它的作用是绕开单 IP 的配额：GitHub 的 CDN
/// 对单连接吞吐和单 IP 并发都有限制，一个 IP 被限速时，换一个 IP 就能
/// 另开一条不受影响的路。所以「不同 IP = 不同源」这个类比成立。
///
/// ## 收益的前提
///
/// 瓶颈必须在对端，不能在本地。本地带宽已经跑满时，加 IP 没有意义。
/// 这一点判断不了，只能靠实测对比，所以这个模块默认**不启用**，
/// 由调用方显式打开。
///
/// ## 关键约束
///
/// IP 池是「增强」而不是「依赖」：池子为空、竞速全失败、证书不对，
/// 都必须静默退回原有镜像源，绝不能让下载失败或卡住。
/// 这是整个模块最重要的性质，也是它最容易写错的地方。
class IpSourceBridge {
  final IpPool pool;
  final IpRacer racer;

  /// 每个域名最多建几个 IP 源。
  ///
  /// 太多会让连接数被分散到大量低质量 IP 上，反而不如集中在少数几个快 IP。
  /// 4 个是折中：够覆盖「一个被限速就换一个」的场景，又不会摊薄并发。
  final int maxSourcesPerHost;

  /// 是否已经为本实例装好 connectionFactory。
  bool _factoryInstalled = false;

  IpSourceBridge({IpPool? pool, IpRacer? racer, this.maxSourcesPerHost = 4})
    : pool = pool ?? IpPool(),
      racer = racer ?? IpRacer();

  /// 为某个域名准备 IP 池。失败时返回 0，不抛异常。
  ///
  /// 候选来源复用加速模块已有的收集逻辑（系统 DNS + DoH + GitHub Meta），
  /// 保持两条路径用的是同一套可信度判断。
  ///
  /// [listedEntries] 是第三方 hosts 列表里的条目（加速模块那边会拉），
  /// 不传就只用系统 DNS 与 DoH——仍然可能拿到可用 IP。
  Future<int> prepareHost(
    String host, {
    List<HostEntry> listedEntries = const [],
    int limit = 8,
  }) async {
    try {
      final candidates = await collectCandidates(
        host: host,
        listedEntries: listedEntries,
      );
      if (candidates.isEmpty) return 0;
      final added = await pool.verifyAll(
        host,
        candidates.map((c) => c.ip),
        concurrency: limit,
        origin: '下载前验证',
      );
      return added;
    } catch (_) {
      return 0;
    }
  }

  /// 已就绪的 IP。
  List<IpRecord> readyIps(String host) {
    try {
      return pool.records(host);
    } catch (_) {
      return const [];
    }
  }

  /// 把竞速建连装到 [client] 上。
  ///
  /// 装过之后，这个 client 发出的所有请求都会走「多 IP 竞速 + 指定 IP 拨号」，
  /// 但 Host 头与 TLS SNI 仍是原域名，所以服务端看到的还是同一个站点。
  ///
  /// **失败时的行为**：池子里没有该域名的记录且没给 fallback 时，
  /// 竞速会抛错。所以调用方必须保证「要么池子有货，要么给了 fallback」，
  /// 否则整个客户端的请求都会失败。这里默认要求显式传 fallback。
  void install(
    HttpClient client, {
    Map<String, List<String>> fallback = const {},
  }) {
    client.connectionFactory =
        (Uri url, String? proxyHost, int? proxyPort) async {
          final host = url.host;
          final fallbackIps = fallback[host] ?? const <String>[];
          try {
            final candidates = pool.raceOrder(host);
            final ips = candidates.isNotEmpty ? candidates : fallbackIps;
            if (ips.isEmpty) {
              // 没有任何可用 IP：不能抛错，否则这个 client 就废了。
              // 退回让 HttpClient 用系统 DNS 自己连。
              final socket = await Socket.connect(
                host,
                url.port,
                timeout: connectTimeout,
              );
              return ConnectionTask.fromSocket<Socket>(
                Future<Socket>.value(socket),
                socket.destroy,
              );
            }
            final winner = await racer.raceTls(host, ips, pool: pool);
            return ConnectionTask.fromSocket<Socket>(
              Future<Socket>.value(winner.socket),
              winner.socket.destroy,
            );
          } catch (_) {
            // 竞速整体失败时同样退回系统解析，保证请求还能走。
            final socket = await Socket.connect(
              host,
              url.port,
              timeout: connectTimeout,
            );
            return ConnectionTask.fromSocket<Socket>(
              Future<Socket>.value(socket),
              socket.destroy,
            );
          }
        };
    _factoryInstalled = true;
  }

  bool get installed => _factoryInstalled;

  static const connectTimeout = Duration(seconds: 8);
}

/// 把一个域名下的每个可用 IP 展开成独立的 [SiteAllocation]。
///
/// 每条 IP 源共用一个原始 URL：区别只在「拨号到哪个 IP」，
/// 由 [IpSourceBridge.install] 装的 connectionFactory 在底层决定。
/// 所以这里的 url 与镜像源完全一样，只是 id/name 标明它代表某个 IP。
///
/// [perIpConnections] 是每条 IP 分到的连接数。宁可少给几条：
/// 单 IP 的并发配额有限，给多了会互相挤。
List<SiteAllocation> buildIpSources({
  required String host,
  required String url,
  required List<IpRecord> ips,
  int perIpConnections = 3,
  int maxSources = 4,
}) {
  if (ips.isEmpty) return const [];
  // 按延迟排序，只取最快的几个
  final sorted = ips.toList()
    ..sort((a, b) => a.latencyMs.compareTo(b.latencyMs));
  final picked = sorted.take(maxSources).toList();

  return [
    for (var i = 0; i < picked.length; i++)
      SiteAllocation(
        // 前缀 `ip-` 让上层能把 IP 源与镜像源区分开（例如界面上分组显示）
        id: 'ip-$i-${picked[i].ip}',
        name: 'IP ${_shortIp(picked[i].ip)}',
        url: url,
        lane: 'ip',
        connections: perIpConnections,
        // 分数用延迟反过来算：越快分越高，供分配器按比例给连接
        score: 1.0 / (1 + picked[i].latencyMs / 100.0),
        speedBps: 0,
        maxConns: perIpConnections,
      ),
  ];
}

String _shortIp(String ip) {
  // IPv4 显示最后两段，IPv6 显示前两组，够辨认又不占地方
  if (ip.contains(':')) {
    final parts = ip.split(':');
    return parts.take(2).join(':');
  }
  final parts = ip.split('.');
  if (parts.length == 4) return '${parts[2]}.${parts[3]}';
  return ip;
}

/// 把 IP 池里的可用 IP 做成可以交给 [probeSources] 的额外源。
///
/// 这些源要真的被探测过才算「可用」：TCP 通不代表能拿数据。
/// 所以这里对每条 IP 拉一小段真实字节，拿到大小与首段哈希，
/// 上层再拿基准源比对——不同 IP 偶尔会返回错误页或旧版本。
///
/// 任何一条 IP 失败都只是跳过它，不影响其它 IP，也不抛异常：
/// IP 源是增强项，不是必需项。
Future<List<SourceProbe>> probeIpSources({
  required String host,
  required String url,
  required List<IpRecord> ips,
  required IpSourceBridge bridge,
  int maxSources = 4,
  int sampleBytes = 64 * 1024,
  Duration timeout = const Duration(seconds: 8),
}) async {
  if (ips.isEmpty) return const [];

  final sorted = ips.toList()
    ..sort((a, b) => a.latencyMs.compareTo(b.latencyMs));
  final picked = sorted.take(maxSources).toList();

  final results = <SourceProbe>[];
  for (var i = 0; i < picked.length; i++) {
    final record = picked[i];
    final started = DateTime.now();
    final client = HttpClient()
      ..connectionTimeout = timeout
      ..autoUncompress = false
      ..idleTimeout = timeout;
    var ok = false;
    var latencyMs = 0;
    int? totalSize;
    String? firstHash;
    String? error;

    try {
      // 每条 IP 单独建一个 racer，而不是复用 bridge.racer：
      // racer 的端口是构造时固定的（默认 443），而这里要按目标 URL
      // 的实际端口来连——否则测试服务、非标准端口、明文 http 全都连不上。
      final target = Uri.parse(url);
      final port = target.hasPort
          ? target.port
          : (target.scheme == 'https' ? 443 : 80);
      final racer = IpRacer(port: port, connectTimeout: timeout);
      final single = IpPool()
        ..add(host, record.ip, latencyMs: record.latencyMs, origin: 'IP 源探测');
      client.connectionFactory = (Uri u, String? ph, int? pp) async {
        final winner = await racer.raceTls(
          u.host,
          single.raceOrder(u.host),
          pool: single,
          timeout: timeout,
        );
        return ConnectionTask.fromSocket<Socket>(
          Future<Socket>.value(winner.socket),
          winner.socket.destroy,
        );
      };

      final request = await client.getUrl(Uri.parse(url)).timeout(timeout);
      // 只要一小段：既验证能拿数据，又验证支持 Range
      request.headers.set(
        HttpHeaders.rangeHeader,
        'bytes=0-${sampleBytes - 1}',
      );
      request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      request.headers.set(HttpHeaders.userAgentHeader, 'InkFetch/2.0');
      final response = await request.close().timeout(timeout);
      latencyMs = DateTime.now().difference(started).inMilliseconds;

      if (response.statusCode == HttpStatus.partialContent ||
          response.statusCode == HttpStatus.ok) {
        final range = response.headers.value(HttpHeaders.contentRangeHeader);
        if (range != null) {
          final parsed = parseContentRangeHeader(range);
          totalSize = parsed?.$3;
        }
        totalSize ??= int.tryParse(
          response.headers.value(HttpHeaders.contentLengthHeader) ?? '',
        );
        final bytes = <int>[];
        await for (final chunk in response.timeout(timeout)) {
          bytes.addAll(chunk);
          if (bytes.length >= sampleBytes) break;
        }
        if (bytes.isNotEmpty) {
          // 必须与镜像源用同一套哈希算法、同一段前缀，否则 IP 源永远比不上
          // 基准源：镜像源算的是 sha256，IP 源这里原本算的是 FNV-1a，
          // 两者既不同算法也不同长度，结果必然对不上——于是 IP 源每次都被
          // 判成「内容与基准源不一致」而隔离，IP 多路下载实际上从未生效。
          firstHash = sha256
              .convert(bytes.take(kIdentityPrefixBytes).toList())
              .toString();
          ok = true;
        } else {
          error = '没有返回数据';
        }
      } else {
        error = 'HTTP ${response.statusCode}';
        await response.drain<void>().catchError((_) {});
      }
    } catch (e) {
      error = '$e';
    } finally {
      client.close(force: true);
    }

    // 成功就回报给池子（更新 EWMA 延迟），失败记一次失败
    if (ok) {
      bridge.pool.reportSuccess(host, record.ip, latencyMs);
    } else {
      bridge.pool.reportFailure(host, record.ip);
    }

    results.add(
      SourceProbe(
        id: 'ip-${record.ip}',
        name: 'IP ${_shortIp(record.ip)}',
        url: url,
        lane: 'ip',
        status: ok ? ProbeStatus.healthy : ProbeStatus.failed,
        supportsRange: ok,
        totalSize: totalSize,
        latencyMs: latencyMs,
        speedBps: ok && latencyMs > 0 ? (sampleBytes * 1000 ~/ latencyMs) : 0,
        firstHash: firstHash,
        score: ok ? (1.0 / (1 + latencyMs / 100.0)) : 0.0,
        maxConns: 3,
        error: error,
        experimental: false,
      ),
    );
  }
  return results;
}

/// 解析 `Content-Range: bytes 0-1023/12345`，返回 (start, end, total)。
(int, int, int?)? parseContentRangeHeader(String value) {
  // 允许 bytes 与数字之间、数字与斜杠之间有任意空白
  final match = RegExp(r'bytes\s+(\d+)\s*-\s*(\d+)\s*/\s*(\d+|\*)')
      .firstMatch(value);
  if (match == null) return null;
  final start = int.tryParse(match.group(1)!);
  final end = int.tryParse(match.group(2)!);
  if (start == null || end == null) return null;
  final totalText = match.group(3);
  final total = totalText == '*' ? null : int.tryParse(totalText ?? '');
  return (start, end, total);
}

/// 首段内容哈希：用 64-bit FNV-1a，够用来判断「是不是同一份数据」。
///
/// 不直接用 SHA-256 是因为这里只做一致性比对，不要求抗碰撞；
/// 每次探测都算加密哈希会让大批量探测变慢。
///
/// Dart 的 int 在 VM 上是 64 位有符号，乘法的溢出会变成负数，
/// 而 `toRadixString` 会带出负号。所以必须每步都掩回无符号位域，
/// 最后再按位拼十六进制——直接在负数上截断字符串会得到错的哈希。
String fastHashHex(List<int> bytes) {
  var hash = 0xcbf29ce484222325;
  for (final b in bytes) {
    hash ^= b;
    // 每步都截到 64 位无符号范围，避免累成负数
    hash = (hash * 0x100000001b3) & 0xFFFFFFFFFFFFFFFF;
  }
  // 分成高低两个 32 位分别转十六进制：任何一段都不会是负数，
  // 拼起来一定是 16 位，不依赖字符串截断。
  final hi = (hash >> 32) & 0xFFFFFFFF;
  final lo = hash & 0xFFFFFFFF;
  return hi.toRadixString(16).padLeft(8, '0') +
      lo.toRadixString(16).padLeft(8, '0');
}
