import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/retry_policy.dart';

void main() {
  final policy = RetryPolicy(random: Random(1));

  test('确定性 HTTP 错误分类正确', () {
    expect(RetryPolicy.classifyHttp(404), DownloadFailureKind.notFound);
    expect(RetryPolicy.classifyHttp(403), DownloadFailureKind.forbidden);
    expect(
      RetryPolicy.classifyHttp(416),
      DownloadFailureKind.rangeNotSatisfiable,
    );
    expect(RetryPolicy.classifyHttp(429), DownloadFailureKind.rateLimited);
    expect(RetryPolicy.classifyHttp(503), DownloadFailureKind.unavailableHttp);
  });

  test('404、416 和本地磁盘错误不重试', () {
    for (final kind in [
      DownloadFailureKind.notFound,
      DownloadFailureKind.rangeNotSatisfiable,
      DownloadFailureKind.diskFull,
      DownloadFailureKind.permission,
      DownloadFailureKind.fileLocked,
    ]) {
      final decision = policy.decide(kind: kind, attempt: 1);
      expect(decision.retry, isFalse, reason: kind.name);
      expect(decision.userAction, isNotNull, reason: kind.name);
    }
  });

  test('429 优先采用 Retry-After，并冷却来源', () {
    final decision = policy.decide(
      kind: DownloadFailureKind.rateLimited,
      attempt: 1,
      retryAfterDelay: const Duration(seconds: 17),
    );
    expect(decision.retry, isTrue);
    expect(decision.delay, const Duration(seconds: 17));
    expect(decision.sourceCooldown, const Duration(seconds: 17));
    expect(decision.switchSource, isTrue);
  });

  test('网络错误指数退避并受最大时长限制', () {
    final first = policy.decide(
      kind: DownloadFailureKind.transientNetwork,
      attempt: 1,
      base: const Duration(milliseconds: 250),
    );
    final later = policy.decide(
      kind: DownloadFailureKind.transientNetwork,
      attempt: 8,
    );
    expect(first.delay.inMilliseconds, greaterThanOrEqualTo(250));
    expect(later.delay.inMilliseconds, lessThanOrEqualTo(15180));
  });

  test('达到最大尝试次数后停止', () {
    final decision = policy.decide(
      kind: DownloadFailureKind.transientNetwork,
      attempt: 9,
    );
    expect(decision.retry, isFalse);
  });

  test('解析秒数形式的 Retry-After', () {
    expect(RetryPolicy.retryAfter('12'), const Duration(seconds: 12));
    expect(RetryPolicy.retryAfter('not-a-date'), isNull);
  });

  test('解析标准 HTTP-date 形式的 Retry-After', () {
    final now = DateTime.utc(2026, 12, 10, 12, 0, 0);
    expect(
      RetryPolicy.retryAfter('Thu, 10 Dec 2026 12:00:17 GMT', now: now),
      const Duration(seconds: 17),
    );
    expect(
      RetryPolicy.retryAfter('Thu, 10 Dec 2026 11:59:00 GMT', now: now),
      isNull,
    );
  });
}
