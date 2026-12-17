import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/source_health.dart';

void main() {
  setUp(SourceHealthRegistry.instance.clear);
  tearDown(SourceHealthRegistry.instance.clear);

  group('SourceHealthRegistry', () {
    test('按 host:port 聚合，成功记录速度并可在 TTL 内复用', () {
      final registry = SourceHealthRegistry.instance;
      final now = DateTime(2026, 12, 17, 12);
      registry.recordSuccess(
        'https://a.example.com/file?x=1',
        speedBps: 2048 * 1024,
        now: now,
      );

      expect(
        registry.cachedSpeedBps(
          'https://a.example.com/other',
          now: now.add(const Duration(minutes: 5)),
        ),
        2048 * 1024,
      );
      expect(
        registry.cachedSpeedBps(
          'https://a.example.com/other',
          now: now.add(const Duration(minutes: 13)),
        ),
        isNull,
      );
      expect(SourceHealthRegistry.keyOf('https://a.example.com:443/x'), 'a.example.com');
      expect(SourceHealthRegistry.keyOf('https://a.example.com:8443/x'), 'a.example.com:8443');
    });

    test('失败冷却降权，限流冷却更久，404/403 不算健康问题', () {
      final registry = SourceHealthRegistry.instance;
      final now = DateTime(2026, 12, 17, 12);
      const url = 'https://mirror.example.com/asset';

      registry.recordSuccess(url, speedBps: 500000, now: now);
      expect(registry.rankScore(url, now: now), greaterThan(0));

      registry.recordFailure(url, httpStatus: 500, now: now);
      expect(registry.isCoolingDown(url, now: now.add(const Duration(seconds: 5))), isTrue);
      expect(registry.rankScore(url, now: now), lessThan(0));
      expect(registry.cachedSpeedBps(url, now: now.add(const Duration(seconds: 5))), isNull);
      expect(registry.isCoolingDown(url, now: now.add(const Duration(seconds: 16))), isFalse);

      final throttled = 'https://limit.example.com/asset';
      registry.recordFailure(throttled, httpStatus: 429, now: now);
      expect(registry.isCoolingDown(throttled, now: now.add(const Duration(seconds: 20))), isTrue);
      expect(registry.isCoolingDown(throttled, now: now.add(const Duration(seconds: 26))), isFalse);

      const notFound = 'https://missing.example.com/asset';
      registry.recordFailure(notFound, httpStatus: 404, now: now);
      registry.recordFailure(notFound, httpStatus: 403, now: now);
      expect(registry.isCoolingDown(notFound, now: now), isFalse);
      expect(registry.rankScore(notFound, now: now), 0);
    });

    test('连续失败冷却时间递增且有上限', () {
      final registry = SourceHealthRegistry.instance;
      final now = DateTime(2026, 12, 17, 12);
      const url = 'https://flaky.example.com/asset';
      for (var i = 0; i < 6; i++) {
        registry.recordFailure(url, httpStatus: 500, now: now);
      }
      // 基础 15s，连续失败最多放大 4 倍：60s 内仍冷却，61s 后恢复。
      expect(registry.isCoolingDown(url, now: now.add(const Duration(seconds: 59))), isTrue);
      expect(registry.isCoolingDown(url, now: now.add(const Duration(seconds: 61))), isFalse);
    });
  });
}
