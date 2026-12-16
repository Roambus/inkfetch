import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/request_coordinator.dart';
import 'package:inkfetch/core/retry_policy.dart';

void main() {
  test('429 的 Retry-After 对同主机生效，冷却后的成功响应可清除', () async {
    final coordinator = RequestCoordinator();
    final now = DateTime.now().toUtc();
    coordinator.recordFailure(
      'example.test',
      DownloadFailureKind.rateLimited,
      retryAfter: const Duration(seconds: 30),
      now: now,
    );
    final until = coordinator.cooldownUntil('example.test');
    expect(until, now.add(const Duration(seconds: 30)));
    expect(coordinator.rateLimitedCount('example.test'), 1);

    coordinator.recordSuccess(
      'example.test',
      now: now.add(const Duration(seconds: 31)),
    );
    expect(coordinator.cooldownUntil('example.test'), isNull);
    expect(coordinator.rateLimitedCount('example.test'), 0);
  });

  test('冷却期间旧请求成功不会解除 429 冷却', () {
    final coordinator = RequestCoordinator();
    final now = DateTime.now().toUtc();
    coordinator.recordFailure(
      'example.test',
      DownloadFailureKind.rateLimited,
      retryAfter: const Duration(seconds: 30),
      now: now,
    );

    coordinator.recordSuccess(
      'example.test',
      now: now.add(const Duration(seconds: 2)),
    );

    expect(
      coordinator.cooldownUntil('example.test'),
      now.add(const Duration(seconds: 30)),
    );
    expect(coordinator.rateLimitedCount('example.test'), 1);
  });

  test('冷却等待可被取消，不同主机互不影响', () async {
    final coordinator = RequestCoordinator();
    coordinator.recordFailure(
      'a.test',
      DownloadFailureKind.rateLimited,
      retryAfter: const Duration(seconds: 30),
    );
    expect(
      await coordinator.waitForHost('b.test', cancelled: () => false),
      isTrue,
    );
    var cancelled = false;
    final waiting = coordinator.waitForHost(
      'a.test',
      cancelled: () => cancelled,
      pollInterval: const Duration(milliseconds: 5),
    );
    cancelled = true;
    expect(await waiting, isFalse);
  });
}
