import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/mirrors.dart';
import 'package:inkfetch/core/models.dart';
import 'package:inkfetch/core/scheduler.dart';
import 'package:inkfetch/core/url_parser.dart';

SourceProbe _source(String id, int speed, int maxConns, bool range) {
  return SourceProbe(
    id: id,
    name: id,
    url: 'https://example.com/$id',
    lane: 'proxy',
    status: range ? ProbeStatus.healthy : ProbeStatus.noRange,
    httpStatus: 206,
    supportsRange: range,
    totalSize: 1000000000,
    latencyMs: 80,
    speedBps: speed,
    score: speed.toDouble(),
    maxConns: maxConns,
    experimental: false,
  );
}

void main() {
  group('调度算法', () {
    test('按文件大小决定基础连接数', () {
      expect(totalConnectionsFor(500000, 32), 4);
      expect(totalConnectionsFor(2000000, 32), 16);
      expect(totalConnectionsFor(10000000, 32), 32);
      expect(totalConnectionsFor(100000000, 32), 32);
      expect(totalConnectionsFor(100000000, 48), 40);
      expect(totalConnectionsFor(1000000000, 48), 48);
      expect(totalConnectionsFor(4000000000, 48), 48);
      expect(totalConnectionsFor(1000000000, 8), 8);
    });

    test('加权分配连接', () {
      expect(allocate(16, [3.0, 2.0, 1.0, 0.5], [8, 8, 8, 8]), [7, 5, 3, 1]);
    });

    test('分配遵守单站上限', () {
      final quotas = allocate(16, [10.0, 2.0, 1.0], [4, 6, 6]);
      expect(quotas.reduce((a, b) => a + b), 16);
      expect(quotas, [4, 6, 6]);
    });

    test('大文件多源计划', () {
      final plan = planThreads(
        [
          _source('a', 3000000, 8, true),
          _source('b', 2000000, 6, true),
          _source('c', 1000000, 4, true),
          _source('d', 500000, 4, true),
        ],
        1000000000,
        16,
      );
      expect(plan.totalConnections, 16);
      expect(plan.sites.first.connections, 7);
      expect(plan.sites.length, 4);
      expect(plan.singleStream, isFalse);
      expect(plan.chunkCount, greaterThan(0));
    });

    test('最多选择 8 个源并跑满连接', () {
      final sources = [
        for (var i = 0; i < 12; i++)
          _source('s$i', 2000000 - i * 10000, 6, true),
      ];
      final plan = planThreads(sources, 1000000000, 48);
      expect(plan.sites.length, 8);
      expect(plan.totalConnections, 48);
    });

    test('无分片源回退单流', () {
      final plan = planThreads(
        [_source('only', 2000000, 6, false)],
        100000000,
        16,
      );
      expect(plan.singleStream, isTrue);
      expect(plan.totalConnections, 1);
      expect(plan.chunkCount, 1);
    });

    test('没有可用源时计划为空', () {
      final plan = planThreads(const [], 100, 16);
      expect(plan.totalConnections, 0);
      expect(plan.sites, isEmpty);
    });

    test('分片大小落在 1MB–8MB 区间', () {
      // 每个分片请求都要先发 range 拿响应头，这段时间连接不传数据：
      // 256KB 片在 2MB/s 下损失 28.6%，1MB 片 9.1%，8MB 片只剩 1.2%。
      // 所以区间是 1MB–8MB，下面钉住几个具体档位，避免有人把下限调回去。
      const mb = 1024 * 1024;

      // 2MB 小文件：connections * 6 = 12 个目标分片算出来不到 1MB，被下限抬到 1MB。
      expect(chunkSizeFor(2000000, 2), 1 * mb);
      // 100MB / 32 连接：192 个目标分片算出来仍不足 1MB，同样落在下限。
      expect(chunkSizeFor(100000000, 32), 1 * mb);
      // 小文件分片仍然小于大文件分片。
      expect(chunkSizeFor(2000000, 2), lessThan(chunkSizeFor(2000000000, 16)));

      // 5GB / 48 连接：288 个目标分片算出来超过 8MB，被上限压到 8MB。
      expect(chunkSizeFor(5000000000, 48), 8 * mb);
      // 2GB / 16 连接：96 个目标分片，同样顶在上限。
      expect(chunkSizeFor(2000000000, 16), 8 * mb);

      // 再大的文件也不会让分片数超过 kMaxChunkCount。
      final huge = chunkSizeFor(20000000000, 16);
      expect(huge, lessThanOrEqualTo(kMaxChunk));
      expect(
        (20000000000 + huge - 1) ~/ huge,
        lessThanOrEqualTo(kMaxChunkCount),
      );
    });

    test('过滤明显过慢的源，避免拖慢尾段', () {
      final plan = planThreads(
        [
          _source('a', 10000000, 6, true),
          _source('b', 8000000, 6, true),
          _source('c', 6000000, 6, true),
          _source('d', 5000000, 6, true),
          _source('e', 3000000, 6, true),
          _source('slow', 30000, 6, true),
        ],
        1000000000,
        48,
      );
      expect(plan.sites.any((s) => s.id == 'slow'), isFalse);
      expect(plan.sites.length, 5);
    });
  });

  group('续传跨分片尺寸迁移', () {
    test('分片尺寸不变时原样返回', () {
      expect(
        migrateCompletedChunks(
          total: 1000,
          oldChunkSize: 100,
          oldChunkCount: 10,
          newChunkSize: 100,
          oldCompleted: [0, 3, 9],
        ),
        {0, 3, 9},
      );
    });

    test('分片变小：旧 [0,1] 覆盖新 [0..7]', () {
      const mb = 1024 * 1024;
      // 旧 1MB 片两块 = 2MB，新 256KB 片正好 8 块，全被完整覆盖。
      expect(
        migrateCompletedChunks(
          total: 2 * mb,
          oldChunkSize: 1 * mb,
          oldChunkCount: 2,
          newChunkSize: 256 * 1024,
          oldCompleted: [0, 1],
        ),
        {0, 1, 2, 3, 4, 5, 6, 7},
      );
    });

    test('分片变大（真实场景）：旧 [0..3] 覆盖新 [0]，旧 [0..5] 覆盖新 [0,1]', () {
      const mb = 1024 * 1024;
      // 真实场景：升级前 256KB 片，升级后 1MB 片。
      expect(
        migrateCompletedChunks(
          total: 2 * mb,
          oldChunkSize: 256 * 1024,
          oldChunkCount: 8,
          newChunkSize: 1 * mb,
          oldCompleted: [0, 1, 2, 3],
        ),
        {0},
      );
      // 1.5MB 文件在旧布局下有 6 片，全下完就是整个文件，新布局 2 片都算完成。
      expect(
        migrateCompletedChunks(
          total: 3 * 512 * 1024,
          oldChunkSize: 256 * 1024,
          oldChunkCount: 6,
          newChunkSize: 1 * mb,
          oldCompleted: [0, 1, 2, 3, 4, 5],
        ),
        {0, 1},
      );
    });

    test('部分覆盖一律不认：旧只完成 [0]，新片是旧片的两倍', () {
      const mb = 1024 * 1024;
      // 旧片 256KB 只下完了第 0 片（0..256KB），新片 512KB 需要 0..512KB。
      // 只覆盖了一半，绝对不能标成完成——那一半是文件占位的零字节。
      expect(
        migrateCompletedChunks(
          total: 2 * mb,
          oldChunkSize: 256 * 1024,
          oldChunkCount: 8,
          newChunkSize: 512 * 1024,
          oldCompleted: [0],
        ),
        isEmpty,
      );
      // 补上第 1 片后 0..512KB 完整，新片 0 才算完成。
      expect(
        migrateCompletedChunks(
          total: 2 * mb,
          oldChunkSize: 256 * 1024,
          oldChunkCount: 8,
          newChunkSize: 512 * 1024,
          oldCompleted: [0, 1],
        ),
        {0},
      );
    });

    test('末片长度不足时边界正确', () {
      // total 1000、旧片 300 → 4 片，最后一片只有 100 字节（900..999）。
      Set<int> migrate(List<int> done) => migrateCompletedChunks(
        total: 1000,
        oldChunkSize: 300,
        oldChunkCount: 4,
        newChunkSize: 400,
        oldCompleted: done,
      );
      // 新片：0=0..399、1=400..799、2=800..999。
      expect(migrate([0, 1, 2, 3]), {0, 1, 2});
      // 旧 [0,1] 只到 599，新片 1 的 600..799 没有数据。
      expect(migrate([0, 1]), {0});
      // 旧末片 [3] 只覆盖 900..999，新片 2 是 800..999，缺 800..899。
      expect(migrate([3]), isEmpty);
      // 旧 [2,3] 覆盖 600..999，新片 2 完整。
      expect(migrate([2, 3]), {2});
    });

    test('旧索引越界只忽略该索引', () {
      // total 400、旧片 100 → 4 片；-1 / 4 / 999 越界。
      expect(
        migrateCompletedChunks(
          total: 400,
          oldChunkSize: 100,
          oldChunkCount: 4,
          newChunkSize: 200,
          oldCompleted: [-1, 0, 1, 4, 999],
        ),
        {0},
      );
    });

    test('非法旧布局整体丢弃', () {
      Set<int> migrate({
        required int total,
        required int oldChunkSize,
        required int oldChunkCount,
        required int newChunkSize,
        List<int> oldCompleted = const [0],
      }) => migrateCompletedChunks(
        total: total,
        oldChunkSize: oldChunkSize,
        oldChunkCount: oldChunkCount,
        newChunkSize: newChunkSize,
        oldCompleted: oldCompleted,
      );

      // chunkSize 为 0 / 负数。
      expect(
        migrate(
          total: 400,
          oldChunkSize: 0,
          oldChunkCount: 4,
          newChunkSize: 200,
        ),
        isEmpty,
      );
      expect(
        migrate(
          total: 400,
          oldChunkSize: -100,
          oldChunkCount: 4,
          newChunkSize: 200,
        ),
        isEmpty,
      );
      // chunkCount 为 0 / 负数。
      expect(
        migrate(
          total: 400,
          oldChunkSize: 100,
          oldChunkCount: 0,
          newChunkSize: 200,
        ),
        isEmpty,
      );
      expect(
        migrate(
          total: 400,
          oldChunkSize: 100,
          oldChunkCount: -4,
          newChunkSize: 200,
        ),
        isEmpty,
      );
      // 旧布局覆盖不满 total（4 * 100 < 1000）→ 不可信。
      expect(
        migrate(
          total: 1000,
          oldChunkSize: 100,
          oldChunkCount: 4,
          newChunkSize: 200,
        ),
        isEmpty,
      );
      // 旧布局覆盖超出 total（11 * 100 >= 1000 且 10 * 100 也 >= 1000，
      // 说明最后一片的起点已经到 total 之外）→ 不可信。
      expect(
        migrate(
          total: 1000,
          oldChunkSize: 100,
          oldChunkCount: 11,
          newChunkSize: 200,
        ),
        isEmpty,
      );
      // total 本身非法。
      expect(
        migrate(
          total: 0,
          oldChunkSize: 100,
          oldChunkCount: 4,
          newChunkSize: 200,
        ),
        isEmpty,
      );
      // 新片尺寸非法。
      expect(
        migrate(
          total: 400,
          oldChunkSize: 100,
          oldChunkCount: 4,
          newChunkSize: 0,
        ),
        isEmpty,
      );
    });

    test('空 completed 返回空集', () {
      expect(
        migrateCompletedChunks(
          total: 1000,
          oldChunkSize: 100,
          oldChunkCount: 10,
          newChunkSize: 250,
          oldCompleted: const [],
        ),
        isEmpty,
      );
    });

    test('乱序与重复的旧索引不影响结果', () {
      // 旧片 100、total 400：覆盖 0..399 需要旧索引 0..3 全部完成；乱序重复也应识别。
      expect(
        migrateCompletedChunks(
          total: 400,
          oldChunkSize: 100,
          oldChunkCount: 4,
          newChunkSize: 400,
          oldCompleted: [3, 1, 1, 0, 2, 0],
        ),
        {0},
      );
    });
  });

  group('镜像候选', () {
    test('raw 文件获得官方、CDN 与代理', () {
      final parsed = parseGitHubUrl(
        'https://raw.githubusercontent.com/owner/repo/main/src/main.rs',
      );
      final list = buildCandidates(parsed, const []);
      expect(list.any((c) => c.id == 'official'), isTrue);
      expect(list.any((c) => c.id == 'jsdelivr-cdn'), isTrue);
      expect(list.any((c) => c.id == 'ghproxy'), isTrue);
      expect(
        list.any(
          (c) =>
              c.url ==
              'https://cdn.jsdelivr.net/gh/owner/repo@main/src/main.rs',
        ),
        isTrue,
      );
      expect(list.any((c) => c.id == 'official-codeload'), isFalse);
    });

    test('Release 不使用 jsDelivr', () {
      final parsed = parseGitHubUrl(
        'https://github.com/owner/repo/releases/download/v1.0/app.zip',
      );
      final list = buildCandidates(parsed, const []);
      expect(list.any((c) => c.id == 'official'), isTrue);
      expect(list.any((c) => c.id.startsWith('jsdelivr')), isFalse);
      expect(list.any((c) => c.lane == 'proxy'), isTrue);
      expect(list.any((c) => c.id == 'kkgithub'), isTrue);
    });

    test('归档获得 codeload', () {
      final parsed = parseGitHubUrl(
        'https://github.com/owner/repo/archive/refs/heads/main.zip',
      );
      final list = buildCandidates(parsed, const []);
      expect(list.any((c) => c.id == 'official-codeload'), isTrue);
      expect(
        list.any(
          (c) =>
              c.url ==
              'https://codeload.github.com/owner/repo/zip/refs/heads/main',
        ),
        isTrue,
      );
    });

    test('禁用镜像会被移除', () {
      final parsed = parseGitHubUrl(
        'https://raw.githubusercontent.com/owner/repo/main/README.md',
      );
      final list = buildCandidates(parsed, ['jsdelivr-cdn', 'ghproxy']);
      expect(list.any((c) => c.id == 'jsdelivr-cdn'), isFalse);
      expect(list.any((c) => c.id == 'ghproxy'), isFalse);
      expect(list.any((c) => c.id == 'official'), isTrue);
    });

    test('镜像目录数量充足且包含新增镜像', () {
      expect(builtinMirrors.length, greaterThanOrEqualTo(40));
      final ids = builtinMirrors.map((m) => m.id).toSet();
      expect(ids.contains('githubproxy-cc'), isTrue);
      expect(ids.contains('gh-chjina'), isTrue);
      expect(ids.contains('tvv-tw'), isTrue);
      expect(ids.contains('fastgit-cc'), isTrue);
      expect(ids.contains('githubfast'), isTrue);
    });

    test('所有镜像 URL 唯一', () {
      final parsed = parseGitHubUrl(
        'https://github.com/owner/repo/releases/download/v1/app.zip',
      );
      final list = buildCandidates(parsed, const []);
      final urls = list.map((c) => c.url).toList();
      expect(urls.toSet().length, urls.length);
    });
  });
}
