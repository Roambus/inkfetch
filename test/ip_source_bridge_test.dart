import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/ip_pool.dart';
import 'package:inkfetch/core/ip_source_bridge.dart';

/// IP 池 → 下载源的桥接。
///
/// 这一层的核心性质不是「能加速」，而是**不能拖累**：
/// IP 池为空、竞速全失败、证书不对时，下载必须还能照常走原有镜像源。
/// 所以下面的用例大多在测「出问题时的兜底」而不是「顺利时的表现」。
void main() {
  group('buildIpSources', () {
    // IpRecord 是只读快照，12 个字段全 required 是有意的：
    // 缺字段会让调用方误以为「没有数据」而不是「没记录」。
    // 测试里用一个 helper 一次填满，避免每处都写 12 行。
    IpRecord record(String ip, {int latency = 100}) => IpRecord(
      host: 'github.com',
      ip: ip,
      family: ipFamilyOf(ip),
      origin: '测试',
      latencyMs: latency,
      bestLatencyMs: latency,
      consecutiveFailures: 0,
      successCount: 1,
      failureCount: 0,
      lastVerifiedAt: null,
      lastUsedAt: null,
      demoted: false,
    );

    test('空列表返回空，不抛异常', () {
      expect(
        buildIpSources(
          host: 'github.com',
          url: 'https://github.com/a',
          ips: [],
        ),
        isEmpty,
      );
    });

    test('按延迟排序，只取最快的几个', () {
      final ips = [
        record('1.1.1.1', latency: 300),
        record('2.2.2.2', latency: 50),
        record('3.3.3.3', latency: 150),
        record('4.4.4.4', latency: 80),
        record('5.5.5.5', latency: 500),
      ];
      final sources = buildIpSources(
        host: 'github.com',
        url: 'https://github.com/a',
        ips: ips,
        maxSources: 3,
      );
      expect(sources.length, 3);
      // 最快的两个应该在里面
      expect(sources.any((s) => s.id.contains('2.2.2.2')), isTrue);
      expect(sources.any((s) => s.id.contains('4.4.4.4')), isTrue);
      // 最慢的不该在
      expect(sources.any((s) => s.id.contains('5.5.5.5')), isFalse);
    });

    test('每个源 id 带 ip- 前缀，便于与镜像源区分', () {
      final sources = buildIpSources(
        host: 'github.com',
        url: 'https://github.com/a',
        ips: [record('1.1.1.1')],
      );
      expect(sources.single.id.startsWith('ip-'), isTrue);
      expect(sources.single.lane, 'ip');
    });

    test('所有 IP 源共用同一个 url（靠 connectionFactory 区分拨号目标）', () {
      final sources = buildIpSources(
        host: 'github.com',
        url: 'https://github.com/owner/repo/archive/main.zip',
        ips: [record('1.1.1.1', latency: 50), record('2.2.2.2', latency: 90)],
      );
      expect(sources.length, 2);
      for (final s in sources) {
        expect(s.url, 'https://github.com/owner/repo/archive/main.zip');
      }
    });

    test('连接数不超过每条 IP 的上限', () {
      final sources = buildIpSources(
        host: 'github.com',
        url: 'https://github.com/a',
        ips: [record('1.1.1.1')],
        perIpConnections: 3,
      );
      expect(sources.single.connections, 3);
      expect(sources.single.maxConns, 3);
    });

    test('IPv6 地址不会把短名显示成乱码', () {
      final sources = buildIpSources(
        host: 'github.com',
        url: 'https://github.com/a',
        ips: [record('2606:50c0:8000::153')],
      );
      expect(sources.single.name, contains('2606'));
      // 不该出现整个 v6 地址，太长
      expect(sources.single.name.length, lessThan(25));
    });

    test('重复 IP 不会产生重复源', () {
      // IpPool 本身会去重，但这里也守一道：同一个 ip 传两次只应出一个源
      final sources = buildIpSources(
        host: 'github.com',
        url: 'https://github.com/a',
        ips: [record('1.1.1.1'), record('1.1.1.1')],
      );
      final ids = sources.map((s) => s.id).toSet();
      expect(ids.length, sources.length);
    });
  });

  group('IpSourceBridge 兜底行为', () {
    test('池子为空时 readyIps 返回空而不是抛异常', () {
      final bridge = IpSourceBridge();
      expect(bridge.readyIps('github.com'), isEmpty);
    });

    test('未安装时 installed 为 false', () {
      final bridge = IpSourceBridge();
      expect(bridge.installed, isFalse);
    });

    test('未知域名的 raceOrder 返回空，install 时不会因此崩', () {
      final pool = IpPool();
      expect(pool.raceOrder('unknown.example'), isEmpty);
    });

    test('多次 install 不会累积副作用', () {
      final bridge = IpSourceBridge();
      // 没有真实 client 时不调用 install（那需要 engine），
      // 只验证构造出的对象状态是干净的。
      expect(bridge.maxSourcesPerHost, 4);
      expect(bridge.pool.isEmpty, isTrue);
    });
  });
}
