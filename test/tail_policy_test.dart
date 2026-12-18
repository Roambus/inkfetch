import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/tail_policy.dart';

void main() {
  const policy = TailCostPolicy();

  test('高 RTT 下极小尾段不新建请求', () {
    expect(
      policy.shouldSplit(
        remainingBytes: 4 * 1024,
        rttMs: 600,
        currentSpeedBps: 1024 * 1024,
        helperSpeedBps: 1024 * 1024,
        outstandingDuplicateBytes: 0,
        totalMissingBytes: 1024 * 1024,
      ),
      isFalse,
    );
  });

  test('大段慢速尾段允许接管', () {
    expect(
      policy.shouldSplit(
        remainingBytes: 2 * 1024 * 1024,
        rttMs: 200,
        currentSpeedBps: 20 * 1024,
        helperSpeedBps: 1024 * 1024,
        outstandingDuplicateBytes: 0,
        totalMissingBytes: 2 * 1024 * 1024,
      ),
      isTrue,
    );
  });

  test('重复次数和总放大流量均受预算限制', () {
    expect(
      policy.shouldDuplicate(
        remainingBytes: 1024 * 1024,
        rttMs: 100,
        currentSpeedBps: 10 * 1024,
        bestAlternativeBps: 1024 * 1024,
        duplicateCount: 2,
        outstandingDuplicateBytes: 0,
        totalMissingBytes: 10 * 1024 * 1024,
      ),
      isFalse,
    );
    expect(
      policy.shouldDuplicate(
        remainingBytes: 1024 * 1024,
        rttMs: 100,
        currentSpeedBps: 10 * 1024,
        bestAlternativeBps: 1024 * 1024,
        duplicateCount: 0,
        outstandingDuplicateBytes: 900 * 1024,
        totalMissingBytes: 10 * 1024 * 1024,
      ),
      isFalse,
      reason: '再复制 1MB 会超过 8% 的额外流量预算',
    );
  });

  test('慢持有者的大尾片可突破 8% 预算，但受 8MB 上限约束', () {
    expect(
      policy.canSpendDuplicate(
        remainingBytes: 4 * 1024 * 1024,
        duplicateCount: 0,
        outstandingDuplicateBytes: 0,
        totalMissingBytes: 6 * 1024 * 1024,
      ),
      isFalse,
    );
    expect(
      policy.canSpendDuplicate(
        remainingBytes: 4 * 1024 * 1024,
        duplicateCount: 0,
        outstandingDuplicateBytes: 0,
        totalMissingBytes: 6 * 1024 * 1024,
        urgentSlowHolder: true,
      ),
      isTrue,
    );
    expect(
      policy.canSpendDuplicate(
        remainingBytes: 9 * 1024 * 1024,
        duplicateCount: 0,
        outstandingDuplicateBytes: 0,
        totalMissingBytes: 12 * 1024 * 1024,
        urgentSlowHolder: true,
      ),
      isFalse,
    );
  });
}
