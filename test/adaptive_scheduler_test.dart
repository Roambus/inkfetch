import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/adaptive_scheduler.dart';

/// 自适应调度引擎。
///
/// 这些测试守的是几条踩过坑的约束：
///   1. 只在「加了连接确实换来吞吐」时才加，否则锁住不再试
///      （没有这条会在加/减之间来回抖）
///   2. 配额变化后必须进冷却，否则同一个测量窗口里会连判两次
///   3. 预算收缩不砍到 0，也不把连接全押在一两个源上
///   4. 全局劣化要连续两个窗口才认，单窗口缺口多半是尾部收分片的空窗
void main() {
  final now = DateTime.utc(2026, 1, 1, 12);

  SourceObservation obs(
    int site, {
    int quota = 4,
    int observed = 1000,
    int previous = 1000,
    int prevQuota = 0,
    int errors = 0,
    int zeros = 0,
    int peak = 0,
    int maxConns = 8,
    bool locked = false,
    DateTime? coldUntil,
  }) => SourceObservation(
    siteIndex: site,
    currentQuota: quota,
    observedBps: observed,
    previousBps: previous,
    previousQuota: prevQuota,
    errors: errors,
    consecutiveZeroWindows: zeros,
    peakBps: peak,
    maxConns: maxConns,
    locked: locked,
    coldUntil: coldUntil,
  );

  group('边际收益：加连接', () {
    test('吞吐涨 ≥5% 时配额 +1', () {
      final d = reallocateByMarginalGain(
        observations: [obs(0, quota: 3, previous: 1000, observed: 1050)],
        totalBudget: 16,
        now: now,
      );
      expect(d.quotas, [4]);
      expect(d.reasons[0], TuneReason.grew);
      expect(d.locked, [false]);
      expect(d.disabled, isEmpty);
    });

    test('涨得再多也不越过 maxConns', () {
      final d = reallocateByMarginalGain(
        observations: [
          obs(0, quota: 8, previous: 1000, observed: 2000, maxConns: 8),
        ],
        totalBudget: 16,
        now: now,
      );
      expect(d.quotas, [8]);
      // 顶到上限时不能报 grew：配额一分没动，报 grew 会让人以为这轮加了连接
      expect(d.reasons[0], TuneReason.steady);
      // 配额没变，就不该进冷却：否则这个源会被无谓冻住一个窗口
      expect(d.coldUntil[0], isNull);
    });

    test('加过连接但吞吐涨 <5% 时退回原配额并锁定', () {
      final d = reallocateByMarginalGain(
        observations: [
          obs(0, quota: 4, prevQuota: 3, previous: 1000, observed: 1040),
        ],
        totalBudget: 16,
        now: now,
      );
      expect(d.quotas, [3]);
      expect(d.reasons[0], TuneReason.plateaued);
      expect(d.locked, [true]);
      expect(d.coldUntil[0], now.add(kProbeLockDuration));
    });

    test('没加过连接时，吞吐稳定不算停滞（不锁定）', () {
      // 这条守的是最严重的那个缺陷：曾经写成「涨幅 <5% 就 locked」，
      // 结果是任何吞吐稳定的源一个窗口后就被锁死，开局一轮把全部源
      // 锁完，自适应从此不再加连接。稳定的前提是「这一轮真的加过」。
      final d = reallocateByMarginalGain(
        observations: [
          obs(0, quota: 4, prevQuota: 4, previous: 1000, observed: 1000),
        ],
        totalBudget: 4,
        now: now,
      );
      expect(d.quotas, [4]);
      expect(d.reasons[0], TuneReason.steady);
      expect(d.locked, [false]);
    });

    test('首窗口（previousQuota=0）不锁定', () {
      final d = reallocateByMarginalGain(
        observations: [
          obs(0, quota: 4, prevQuota: 0, previous: 1000, observed: 1000),
        ],
        totalBudget: 4,
        now: now,
      );
      expect(d.reasons[0], TuneReason.steady);
      expect(d.locked, [false]);
    });

    test('首窗口涨了照样加连接', () {
      // grew 没有「必须之前加过」的前提：探测阶段基数估得准时，
      // 第一个窗口就涨了也该继续爬坡。
      final d = reallocateByMarginalGain(
        observations: [
          obs(0, quota: 4, prevQuota: 0, previous: 1000, observed: 1500),
        ],
        totalBudget: 16,
        now: now,
      );
      expect(d.quotas, [5]);
      expect(d.reasons[0], TuneReason.grew);
    });

    test('已锁定的源即使继续涨也不再加', () {
      final d = reallocateByMarginalGain(
        observations: [
          obs(0, quota: 3, previous: 1000, observed: 4000, locked: true),
        ],
        totalBudget: 16,
        now: now,
      );
      expect(d.quotas, [3]);
      expect(d.reasons[0], TuneReason.steady);
      expect(d.locked, [true]);
    });

    test('锁定只挡加连接，不挡减半', () {
      // 锁定语义是「不再押注」，不是「不许动」。一个已经烂掉的源
      // 如果因为锁定就不许减半，会一直占着配额拖尾。
      final d = reallocateByMarginalGain(
        observations: [
          obs(
            0,
            quota: 6,
            previous: 2000000,
            observed: 2000000,
            peak: 10000000,
            locked: true,
          ),
        ],
        totalBudget: 16,
        now: now,
      );
      expect(d.quotas, [3]);
      expect(d.reasons[0], TuneReason.halved);
    });
  });

  group('减配额', () {
    test('吞吐跌破自身峰值 30% 时减半', () {
      final d = reallocateByMarginalGain(
        observations: [
          obs(
            0,
            quota: 6,
            previous: 2000000,
            observed: 2000000,
            peak: 10000000,
          ),
        ],
        totalBudget: 16,
        now: now,
      );
      expect(d.quotas, [3]);
      expect(d.reasons[0], TuneReason.halved);
    });

    test('减半后不低于 1 条', () {
      final d = reallocateByMarginalGain(
        observations: [
          obs(
            0,
            quota: 1,
            previous: 2000000,
            observed: 2000000,
            peak: 10000000,
          ),
        ],
        totalBudget: 16,
        now: now,
      );
      expect(d.quotas, [1]);
      expect(d.reasons[0], TuneReason.halved);
    });

    test('低于中位数 25% 的源降到 1 条', () {
      final d = reallocateByMarginalGain(
        observations: [
          obs(0, quota: 5, previous: 1000, observed: 1000),
          obs(1, quota: 5, previous: 10000, observed: 10000),
        ],
        totalBudget: 6,
        now: now,
      );
      expect(d.quotas[0], 1);
      expect(d.reasons[0], TuneReason.starved);
      // 健康的那个不该被牵连（它这轮没加过连接，也没涨）
      expect(d.quotas[1], 5);
      expect(d.reasons[1], TuneReason.steady);
    });
  });

  group('停用', () {
    test('连续 3 个窗口零字节本轮停用', () {
      final d = reallocateByMarginalGain(
        observations: [obs(0, observed: 0, previous: 0, zeros: 3)],
        totalBudget: 16,
        now: now,
      );
      expect(d.disabled, {0});
      expect(d.quotas, [0]);
      expect(d.reasons[0], TuneReason.disabled);
    });

    test('连续 2 个窗口零字节还不停用', () {
      // 停掉一个只是卡了一下的健康源，代价比多试一个窗口大得多
      final d = reallocateByMarginalGain(
        observations: [obs(0, observed: 0, previous: 0, zeros: 2)],
        totalBudget: 16,
        now: now,
      );
      expect(d.disabled, isEmpty);
      expect(d.reasons[0], TuneReason.steady);
    });

    test('停用优先于冷却', () {
      final d = reallocateByMarginalGain(
        observations: [
          obs(
            0,
            observed: 0,
            previous: 0,
            zeros: 3,
            coldUntil: now.add(const Duration(seconds: 3)),
          ),
        ],
        totalBudget: 16,
        now: now,
      );
      expect(d.disabled, {0});
    });
  });

  group('冷却', () {
    test('冷却期内不动，理由为 cooling', () {
      final until = now.add(const Duration(seconds: 1));
      // 这份观测如果拿去判，会得到 grew（涨了 100%）；冷却必须挡住它
      final d = reallocateByMarginalGain(
        observations: [
          obs(0, quota: 3, previous: 1000, observed: 2000, coldUntil: until),
        ],
        totalBudget: 16,
        now: now,
      );
      expect(d.quotas, [3]);
      expect(d.reasons[0], TuneReason.cooling);
      // 冷却到期时间要原样传回去，不能因为「没调整」就丢掉
      expect(d.coldUntil[0], until);
    });

    test('冷却到期后立刻恢复判断', () {
      final d = reallocateByMarginalGain(
        observations: [
          obs(
            0,
            quota: 3,
            previous: 1000,
            observed: 2000,
            coldUntil: now.subtract(const Duration(seconds: 1)),
          ),
        ],
        totalBudget: 16,
        now: now,
      );
      expect(d.quotas, [4]);
      expect(d.reasons[0], TuneReason.grew);
    });

    test('配额变化后 coldUntil = now + 5s', () {
      final d = reallocateByMarginalGain(
        observations: [obs(0, quota: 3, previous: 1000, observed: 2000)],
        totalBudget: 16,
        now: now,
      );
      expect(d.quotas, [4]);
      expect(d.coldUntil[0], now.add(kAdaptiveCooldown));
      expect(
        kAdaptiveCooldown,
        lessThanOrEqualTo(const Duration(seconds: 2)),
        reason: '冷却过长会让慢源长时间攥着配额不吐出来',
      );
    });

    test('配额没变不留冷却', () {
      final d = reallocateByMarginalGain(
        observations: [obs(0, quota: 4, previous: 0, observed: 1000)],
        totalBudget: 4,
        now: now,
      );
      expect(d.reasons[0], TuneReason.steady);
      expect(d.coldUntil, isEmpty);
    });
  });

  group('预算收缩', () {
    test('超预算时收缩到预算以内', () {
      final d = reallocateByMarginalGain(
        observations: [obs(0, quota: 6), obs(1, quota: 6), obs(2, quota: 6)],
        totalBudget: 9,
        now: now,
      );
      expect(d.totalQuota, 9);
      // 每次砍配额最大的那个，最终三个源摊平
      expect(d.quotas, [3, 3, 3]);
      // 被砍过的源理由要改成 budgetTrimmed
      expect(d.reasons[0], TuneReason.budgetTrimmed);
      expect(d.reasons[1], TuneReason.budgetTrimmed);
      expect(d.reasons[2], TuneReason.budgetTrimmed);
    });

    test('先砍 starved 的源', () {
      final d = reallocateByMarginalGain(
        observations: [
          obs(0, quota: 1, previous: 100, observed: 100),
          obs(1, quota: 5, previous: 5000, observed: 5000),
          obs(2, quota: 5, previous: 5000, observed: 5000),
        ],
        totalBudget: 9,
        now: now,
      );
      // starved 的源本来就没产出，停掉它对总吞吐几乎无损
      expect(d.disabled, {0});
      expect(d.quotas[0], 0);
      expect(d.totalQuota, 9);
    });

    test('收缩不砍本窗口刚 grew 的源', () {
      // A 刚因为涨了才 +1（4→5），B 配额最大（7）但 steady。
      // 不豁免 A 的话会形成慢性削薄：每轮 A 涨、每轮砍 B，
      // 配额一路往低配额源迁移，而单看每一轮都合规。
      final d = reallocateByMarginalGain(
        observations: [
          obs(0, quota: 4, prevQuota: 3, previous: 1000, observed: 1200),
          obs(1, quota: 6, prevQuota: 6, previous: 5000, observed: 5000),
        ],
        totalBudget: 10,
        now: now,
      );
      expect(d.quotas[0], 5); // A grew 且被保住
      expect(d.reasons[0], TuneReason.grew);
      expect(d.quotas[1], 5); // 砍的是 B
      expect(d.reasons[1], TuneReason.budgetTrimmed);
      expect(d.totalQuota, 10);
    });

    test('除 grew 源外无源可砍时，仍要把预算压下来', () {
      // 两个源都刚 grew，预算却超了：豁免不能突破预算约束，
      // 否则收缩循环退不出去。第二趟放开豁免。
      final d = reallocateByMarginalGain(
        observations: [
          obs(0, quota: 4, prevQuota: 3, previous: 1000, observed: 2000),
          obs(1, quota: 4, prevQuota: 3, previous: 1000, observed: 2000),
        ],
        totalBudget: 7,
        now: now,
      );
      expect(d.totalQuota, 7);
      expect(d.quotas[0] + d.quotas[1], 7);
    });

    test('收缩不越过 maxTotalConns', () {
      final d = reallocateByMarginalGain(
        observations: [
          for (var i = 0; i < 6; i++) obs(i, quota: 10, maxConns: 20),
        ],
        totalBudget: 100,
        maxTotalConns: 48,
        now: now,
      );
      expect(d.totalQuota, 48);
    });

    test('收缩不越过各源 maxConns 之和', () {
      final d = reallocateByMarginalGain(
        observations: [
          obs(0, quota: 1, maxConns: 1),
          obs(1, quota: 1, maxConns: 1),
        ],
        totalBudget: 40,
        now: now,
      );
      expect(d.totalQuota, 2);
    });

    test('收缩不会把非停用源留成 0 条', () {
      final d = reallocateByMarginalGain(
        observations: [obs(0, quota: 6), obs(1, quota: 6), obs(2, quota: 6)],
        totalBudget: 2,
        now: now,
      );
      for (var i = 0; i < d.quotas.length; i++) {
        if (d.disabled.contains(i)) {
          expect(d.quotas[i], 0);
        } else {
          expect(d.quotas[i], greaterThanOrEqualTo(1));
        }
      }
      expect(d.totalQuota, 2);
    });
  });

  group('全局劣化检测', () {
    test('连续两个窗口缺口 ≥40% 才触发', () {
      expect(
        detectGlobalDegradation(predictedBps: 1000, recentWindows: [500, 500]),
        isTrue,
      );
    });

    test('只有一个窗口不触发', () {
      expect(
        detectGlobalDegradation(predictedBps: 1000, recentWindows: [500]),
        isFalse,
      );
      // 只有最新的那个达标，前一个没达标
      expect(
        detectGlobalDegradation(predictedBps: 1000, recentWindows: [900, 500]),
        isFalse,
      );
    });

    test('缺口不到 40% 不触发', () {
      expect(
        detectGlobalDegradation(predictedBps: 1000, recentWindows: [700, 700]),
        isFalse,
      );
    });

    test('刚好 40% 缺口触发', () {
      // 600 相对 1000 正好缺 40%，边界应当算「已劣化」
      expect(
        detectGlobalDegradation(predictedBps: 1000, recentWindows: [600, 600]),
        isTrue,
      );
    });

    test('预测值非正时返回 false', () {
      expect(
        detectGlobalDegradation(predictedBps: 0, recentWindows: [0, 0]),
        isFalse,
      );
    });

    test('空列表返回 false', () {
      expect(
        detectGlobalDegradation(predictedBps: 1000, recentWindows: const []),
        isFalse,
      );
    });
  });

  group('ETA 平滑', () {
    test('首次直接返回输入值', () {
      final s = EtaSmoother();
      expect(s.value, isNull);
      expect(s.update(120), 120);
      expect(s.value, 120);
    });

    test('按 alpha 收敛，不会被单帧抖动带跑', () {
      final s = EtaSmoother();
      s.update(100);
      // 0.3 * 200 + 0.7 * 100 = 130：跳了一倍也只走三成
      expect(s.update(200), 130);
      // 0.3 * 200 + 0.7 * 130 = 151
      expect(s.update(200), 151);
      expect(s.update(200), 166);
      expect(s.update(200), 176);
    });

    test('null 不改变当前值，也不参与平滑', () {
      final s = EtaSmoother();
      s.update(100);
      expect(s.update(null), 100);
      expect(s.value, 100);
      // 上一帧若是被当成 0 参与平滑，这里会明显偏低
      expect(s.update(100), 100);
    });

    test('reset 后回到未初始化状态', () {
      final s = EtaSmoother();
      s.update(100);
      s.update(300);
      s.reset();
      expect(s.value, isNull);
      expect(s.update(50), 50);
    });

    test('负的 ETA 被夹到 0', () {
      final s = EtaSmoother();
      expect(s.update(-5), 0);
    });
  });

  group('边界', () {
    test('空观测返回空决策', () {
      final d = reallocateByMarginalGain(
        observations: const [],
        totalBudget: 16,
        now: now,
      );
      expect(d.quotas, isEmpty);
      expect(d.locked, isEmpty);
      expect(d.reasons, isEmpty);
      expect(d.disabled, isEmpty);
      expect(d.isEmpty, isTrue);
    });

    test('单源没有可比的上一窗口时保持 steady', () {
      final d = reallocateByMarginalGain(
        observations: [obs(0, quota: 4, previous: 0, observed: 5000)],
        totalBudget: 4,
        now: now,
      );
      // 没有上一窗口就没有边际收益可谈，不能据此加或锁
      expect(d.quotas, [4]);
      expect(d.reasons[0], TuneReason.steady);
      expect(d.locked, [false]);
    });

    test('全部吞吐为 0 时不停用也不乱调', () {
      // 中位数为 0 说明大家都没数据，此时「谁比中位数低」没有意义
      final d = reallocateByMarginalGain(
        observations: [
          obs(0, quota: 3, previous: 0, observed: 0),
          obs(1, quota: 3, previous: 0, observed: 0),
        ],
        totalBudget: 16,
        now: now,
      );
      expect(d.disabled, isEmpty);
      expect(d.quotas, [3, 3]);
    });

    test('maxConns=1 时加不上去', () {
      final d = reallocateByMarginalGain(
        observations: [
          obs(0, quota: 1, previous: 1000, observed: 2000, maxConns: 1),
        ],
        totalBudget: 16,
        now: now,
      );
      expect(d.quotas, [1]);
      // 已经在上限：加不了，也不该误报 grew
      expect(d.reasons[0], TuneReason.steady);
      expect(d.coldUntil, isEmpty);
    });

    test('totalBudget=0 时全部停用且总和为 0', () {
      final d = reallocateByMarginalGain(
        observations: [
          obs(0, quota: 4, previous: 1000, observed: 1000),
          obs(1, quota: 4, previous: 1000, observed: 1000),
        ],
        totalBudget: 0,
        now: now,
      );
      expect(d.totalQuota, 0);
      expect(d.disabled, {0, 1});
      expect(d.quotas, [0, 0]);
    });

    test('峰值只增不减', () {
      final d = reallocateByMarginalGain(
        observations: [
          obs(0, quota: 4, previous: 1000, observed: 2000, peak: 5000),
        ],
        totalBudget: 16,
        now: now,
      );
      // 本轮实测没超过历史峰值，存回去的峰值仍应是 5000。
      // 若这里被写成 observed，峰值会被一次抖动拉低，减半判据就再也触发不了。
      expect(d.peakBps[0], 5000);
    });

    test('同样输入永远得到同样输出', () {
      final input = [
        obs(0, quota: 6, previous: 1000, observed: 1000),
        obs(1, quota: 6, previous: 1000, observed: 1000),
        obs(2, quota: 6, previous: 1000, observed: 1000),
      ];
      final a = reallocateByMarginalGain(
        observations: input,
        totalBudget: 11,
        now: now,
      );
      final b = reallocateByMarginalGain(
        observations: input,
        totalBudget: 11,
        now: now,
      );
      expect(a.quotas, b.quotas);
      expect(a.reasons, b.reasons);
    });
  });

  group('预算填充与试探回收', () {
    test('有实测流量且预算有余时主动探测 +2，并进入短冷却', () {
      final d = reallocateByMarginalGain(
        observations: [obs(0, quota: 4, previous: 1000, observed: 1000)],
        totalBudget: 16,
        now: now,
      );
      expect(d.quotas, [6]);
      expect(d.reasons[0], TuneReason.exploring);
      expect(d.coldUntil[0], now.add(kProbeCooldown));
      expect(d.totalQuota, lessThanOrEqualTo(16));
    });

    test('多个源每轮各探测一次，快速填满预算且不超各自上限', () {
      final d = reallocateByMarginalGain(
        observations: [
          for (var i = 0; i < 4; i++)
            obs(i, quota: 2, previous: 1000, observed: 1000 + i),
        ],
        totalBudget: 32,
        now: now,
      );
      expect(d.quotas, [4, 4, 4, 4]);
      expect(d.reasons.values.every((r) => r == TuneReason.exploring), isTrue);
      expect(d.totalQuota, 16);
    });

    test('试探失败退回增量并把省出的预算转给其它源', () {
      final d = reallocateByMarginalGain(
        observations: [
          obs(0, quota: 6, prevQuota: 4, previous: 1000, observed: 1010),
          obs(1, quota: 2, previous: 900, observed: 900),
        ],
        totalBudget: 16,
        now: now,
      );
      expect(d.quotas[0], 4);
      expect(d.reasons[0], TuneReason.plateaued);
      expect(d.locked[0], isTrue);
      expect(d.quotas[1], 4);
      expect(d.reasons[1], TuneReason.exploring);
      expect(d.totalQuota, 8);
    });

    test('试探锁定到期后可再次主动探测，永久锁定仍不可加', () {
      final expired = reallocateByMarginalGain(
        observations: [
          obs(
            0,
            quota: 4,
            previous: 1000,
            observed: 1000,
            locked: true,
            coldUntil: now.subtract(const Duration(milliseconds: 1)),
          ),
        ],
        totalBudget: 16,
        now: now,
      );
      expect(expired.locked[0], isFalse);
      expect(expired.quotas[0], 6);
      expect(expired.reasons[0], TuneReason.exploring);

      final permanent = reallocateByMarginalGain(
        observations: [
          obs(0, quota: 4, previous: 1000, observed: 1000, locked: true),
        ],
        totalBudget: 16,
        now: now,
      );
      expect(permanent.locked[0], isTrue);
      expect(permanent.quotas[0], 4);
      expect(permanent.reasons[0], TuneReason.steady);
    });

    test('全部源零流量或无余量时不发起主动探测', () {
      final zero = reallocateByMarginalGain(
        observations: [
          obs(0, quota: 4, previous: 0, observed: 0),
          obs(1, quota: 4, previous: 0, observed: 0),
        ],
        totalBudget: 16,
        now: now,
      );
      expect(zero.quotas, [4, 4]);
      expect(zero.coldUntil, isEmpty);

      final full = reallocateByMarginalGain(
        observations: [obs(0, quota: 8, previous: 1000, observed: 1000)],
        totalBudget: 8,
        now: now,
      );
      expect(full.quotas, [8]);
      expect(full.reasons[0], TuneReason.steady);
    });
  });
}
