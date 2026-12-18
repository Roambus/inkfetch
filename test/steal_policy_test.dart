import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/steal_policy.dart';

/// 抢占判据。
///
/// 这些测试守的是三条踩过坑的约束：
///   1. 判据看分片自己的闲置时长，不看源的整体速度（误伤过一次，拖慢到 58s）
///   2. 只在剩余量小或明显停滞时抢（整段重下大分片是纯浪费）
///   3. 并发抢占有上限（否则带宽被摊薄成两份在跑同一条数据）
void main() {
  StealCandidate cand(
    int chunk, {
    int remaining = 500 * 1024,
    Duration idleFor = Duration.zero,
    int steals = 0,
    bool inFlight = true,
    int holderBps = 0,
    int helperBps = 0,
  }) => StealCandidate(
    chunk: chunk,
    remaining: remaining,
    idleFor: idleFor,
    steals: steals,
    inFlight: inFlight,
    holderBps: holderBps,
    helperBps: helperBps,
  );

  group('闲置抢占', () {
    test('没有闲连接时什么都不抢', () {
      final d = planSteals(
        candidates: [cand(1, remaining: 100)],
        idleWorkers: 0,
        activeSteals: 0,
      );
      expect(d.isEmpty, isTrue);
    });

    test('剩余量小且闲置的分片会被抢', () {
      final d = planSteals(
        candidates: [cand(7, remaining: 300 * 1024)],
        idleWorkers: 4,
        activeSteals: 0,
      );
      expect(d.targets, [7]);
      expect(d.reasons[7], StealReason.smallRemainder);
    });

    test('剩余量超过上限且没停滞的分片不抢', () {
      final d = planSteals(
        candidates: [cand(1, remaining: 8 * 1024 * 1024)],
        idleWorkers: 4,
        activeSteals: 0,
      );
      expect(d.isEmpty, isTrue);
    });

    test('停滞后即使剩余量很大也会被抢', () {
      final d = planSteals(
        candidates: [
          cand(
            2,
            remaining: 12 * 1024 * 1024,
            idleFor: const Duration(seconds: 30),
          ),
        ],
        idleWorkers: 2,
        activeSteals: 0,
      );
      expect(d.targets, [2]);
      expect(d.reasons[2], StealReason.stalled);
    });

    test('停滞优先于剩余量小', () {
      final d = planSteals(
        candidates: [
          cand(1, remaining: 200 * 1024),
          cand(2, remaining: 400 * 1024, idleFor: const Duration(seconds: 20)),
        ],
        idleWorkers: 1,
        activeSteals: 0,
      );
      // 只有一个名额时，应该给停滞的那个：它正在浪费一条连接
      expect(d.targets, [2]);
      expect(d.reasons[2], StealReason.stalled);
    });
  });

  group('并发上限', () {
    test('已有抢占在跑时按剩余预算限额', () {
      final d = planSteals(
        candidates: [
          cand(1, remaining: 100),
          cand(2, remaining: 100),
          cand(3, remaining: 100),
        ],
        idleWorkers: 8,
        activeSteals: 1,
        policy: const StealPolicy(maxConcurrentSteals: 2),
      );
      // 上限 2，已有 1 个在跑，只能再开 1 个
      expect(d.targets.length, 1);
    });

    test('预算用完后不再抢', () {
      final d = planSteals(
        candidates: [cand(1, remaining: 100)],
        idleWorkers: 8,
        activeSteals: 2,
        policy: const StealPolicy(maxConcurrentSteals: 2),
      );
      expect(d.isEmpty, isTrue);
    });

    test('闲连接少时以闲连接数为上限', () {
      final d = planSteals(
        candidates: [
          cand(1, remaining: 100),
          cand(2, remaining: 100),
          cand(3, remaining: 100),
        ],
        idleWorkers: 1,
        activeSteals: 0,
        policy: const StealPolicy(maxConcurrentSteals: 5),
      );
      expect(d.targets.length, 1);
    });
  });

  group('防重复抢占', () {
    test('被抢满次数后不再抢', () {
      final d = planSteals(
        candidates: [cand(1, remaining: 100, steals: 2)],
        idleWorkers: 4,
        activeSteals: 0,
        policy: const StealPolicy(maxStealsPerChunk: 2),
      );
      expect(d.isEmpty, isTrue);
    });

    test('不在下载中的分片不走抢占（应该走正常队列）', () {
      final d = planSteals(
        candidates: [cand(1, remaining: 100, inFlight: false)],
        idleWorkers: 4,
        activeSteals: 0,
      );
      expect(d.isEmpty, isTrue);
    });

    test('剩余为 0 的分片不抢', () {
      final d = planSteals(
        candidates: [cand(1, remaining: 0)],
        idleWorkers: 4,
        activeSteals: 0,
      );
      expect(d.isEmpty, isTrue);
    });
  });

  group('保守策略', () {
    test('保守策略下闲置不抢，只抢停滞的', () {
      final small = planSteals(
        candidates: [cand(1, remaining: 100 * 1024)],
        idleWorkers: 4,
        activeSteals: 0,
        policy: StealPolicy.conservative,
      );
      expect(small.isEmpty, isTrue);

      final stalled = planSteals(
        candidates: [
          cand(2, remaining: 100 * 1024, idleFor: const Duration(seconds: 30)),
        ],
        idleWorkers: 4,
        activeSteals: 0,
        policy: StealPolicy.conservative,
      );
      expect(stalled.targets, [2]);
    });
  });

  group('源降权判据', () {
    test('明显低于中位数时降权', () {
      expect(
        shouldDownweight(sourceSpeedBps: 100, medianSpeedBps: 1000),
        isTrue,
      );
    });

    test('接近中位数时不降权', () {
      expect(
        shouldDownweight(sourceSpeedBps: 800, medianSpeedBps: 1000),
        isFalse,
      );
    });

    test('速度归零视为该降权', () {
      expect(shouldDownweight(sourceSpeedBps: 0, medianSpeedBps: 1000), isTrue);
    });

    test('中位数为 0 时不做判断（数据不足）', () {
      expect(shouldDownweight(sourceSpeedBps: 0, medianSpeedBps: 0), isFalse);
    });
  });

  group('中位数', () {
    test('奇数个取中间', () {
      expect(medianSpeed([3, 1, 2]), 2);
    });

    test('偶数个取中间两个的平均', () {
      expect(medianSpeed([1, 2, 3, 4]), 2);
      expect(medianSpeed([1, 2, 3, 10]), 2);
    });

    test('抗离群值：一个极快的不该把中位数拉高', () {
      expect(medianSpeed([1, 1, 1, 1, 100000]), 1);
    });

    test('空列表返回 0', () {
      expect(medianSpeed([]), 0);
    });
  });

  group('按预计节省时间挑选目标', () {
    test('剩余 4MB 但持有者慢 40 倍时允许抢，并给出收益分', () {
      final d = planSteals(
        candidates: [
          cand(
            1,
            remaining: 4 * 1024 * 1024,
            holderBps: 100 * 1024,
            helperBps: 4 * 1024 * 1024,
          ),
        ],
        idleWorkers: 2,
        activeSteals: 0,
      );
      expect(d.targets, [1]);
      expect(d.reasons[1], StealReason.slowHolder);
    });

    test('速度差不足 3 倍的大尾片不抢', () {
      final d = planSteals(
        candidates: [
          cand(
            1,
            remaining: 4 * 1024 * 1024,
            holderBps: 2 * 1024 * 1024,
            helperBps: 4 * 1024 * 1024,
          ),
        ],
        idleWorkers: 2,
        activeSteals: 0,
      );
      expect(d.isEmpty, isTrue);
    });

    test('两个候选按省下的秒数排序，而非剩余字节大小', () {
      final d = planSteals(
        candidates: [
          // 剩余更大，但只省约 1.4 秒
          cand(
            1,
            remaining: 2 * 1024 * 1024,
            holderBps: 1024 * 1024,
            helperBps: 3 * 1024 * 1024,
          ),
          // 剩余更小，但持有者极慢，能省约 39 秒
          cand(
            2,
            remaining: 4 * 1024 * 1024,
            holderBps: 100 * 1024,
            helperBps: 4 * 1024 * 1024,
          ),
        ],
        idleWorkers: 1,
        activeSteals: 0,
      );
      expect(d.targets, [2]);
      expect(d.reasons[2], StealReason.slowHolder);
    });

    test('已知辅助连接更慢时，小尾片也不重复下载', () {
      final d = planSteals(
        candidates: [
          cand(
            1,
            remaining: 300 * 1024,
            holderBps: 2 * 1024 * 1024,
            helperBps: 512 * 1024,
          ),
        ],
        idleWorkers: 2,
        activeSteals: 0,
      );
      expect(d.isEmpty, isTrue);
    });

    test('停滞片（即使持有者速度未知）仍排在慢持有者之前', () {
      final d = planSteals(
        candidates: [
          cand(
            1,
            remaining: 4 * 1024 * 1024,
            holderBps: 100 * 1024,
            helperBps: 4 * 1024 * 1024,
          ),
          cand(
            2,
            remaining: 4 * 1024 * 1024,
            idleFor: const Duration(seconds: 12),
            holderBps: 0,
            helperBps: 4 * 1024 * 1024,
          ),
        ],
        idleWorkers: 1,
        activeSteals: 0,
      );
      expect(d.targets, [2]);
      expect(d.reasons[2], StealReason.stalled);
    });

    test('预计节省秒数按剩余/持有速度减剩余/辅助速度计算', () {
      final save = estimatedStealSaveSeconds(
        remainingBytes: 4 * 1024 * 1024,
        holderBps: 100 * 1024,
        helperBps: 4 * 1024 * 1024,
      );
      expect(save, closeTo(39.96, 0.1));
      expect(
        estimatedStealSaveSeconds(
          remainingBytes: 4 * 1024 * 1024,
          holderBps: 0,
          helperBps: 4 * 1024 * 1024,
        ),
        isNull,
      );
    });
  });
}
