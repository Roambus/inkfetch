import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/downloader.dart';
import 'package:inkfetch/core/models.dart';
import 'package:inkfetch/core/scheduler.dart';
import 'package:inkfetch/core/steal_policy.dart';

/// 重复下载（抢占）的端到端行为。
///
/// 这条路径的风险很具体：
///   1. 两个连接同时写同一段 → 数据互相覆盖，最终文件是坏的
///   2. 两边都记进度 → 总进度超过 100%，界面跳变
///   3. 抢了还是慢，反复复制同一个分片 → 带宽被摊薄
///
/// 所以这里要守的不是「能变快」，而是**变快不能弄坏文件**。
/// 环回网络没有真实的慢源，无法复现线上「某个 IP 被限速」的场景，
/// 这个测试用「每第 N 个请求刻意变慢」来近似。
void main() {
  late HttpServer server;
  late List<int> payload;
  var requestCount = 0;
  var slowMode = false;
  // setUp 里重置，避免用例之间串味
  final rangeHits = <String, int>{};

  setUp(() async {
    payload = List<int>.generate(24 * 1024 * 1024 + 777, (i) => (i * 7) % 253);
    requestCount = 0;
    slowMode = false;
    rangeHits.clear();

    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      requestCount++;
      final response = request.response;
      final header = request.headers.value(HttpHeaders.rangeHeader);
      if (header == null || !header.startsWith('bytes=')) {
        response.statusCode = 200;
        response.headers.contentLength = payload.length;
        response.add(payload);
        await response.close();
        return;
      }
      final spec = header.substring('bytes='.length);
      final dash = spec.indexOf('-');
      final start = int.parse(spec.substring(0, dash));
      final end = min(int.parse(spec.substring(dash + 1)), payload.length - 1);
      if (start > end) {
        response.statusCode = 416;
        await response.close();
        return;
      }
      rangeHits[header] = (rangeHits[header] ?? 0) + 1;

      final body = payload.sublist(start, end + 1);
      response.statusCode = 206;
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-$end/${payload.length}',
      );
      response.headers.contentLength = body.length;

      // 每三个请求有一个变慢，制造「有的源快有的源慢」。
      // 慢的那条会长时间攥着分片，正好给抢占制造机会。
      // slowMode 打开时全部变慢，用来给监管者足够的观察窗口。
      final slow = slowMode || requestCount % 3 == 0;
      const blockSize = 16 * 1024;
      for (var offset = 0; offset < body.length; offset += blockSize) {
        final chunk = body.sublist(
          offset,
          min(offset + blockSize, body.length),
        );
        response.add(chunk);
        await response.flush();
        if (slow) {
          await Future<void>.delayed(
            Duration(milliseconds: slowMode ? 90 : 45),
          );
        }
      }
      await response.close();
    });
  });

  tearDown(() async {
    await server.close(force: true);
  });

  /// 构造一个单源的下载任务。源数少才能让抢占成为唯一能提速的手段。
  ///
  /// [slow] 会让服务端整体变慢（而不只是每三个请求慢一次），
  /// 用来给监管者制造足够的观察窗口。
  Future<DownloadJob> makeJob({
    required String dest,
    required StealPolicy policy,
    void Function(DownloadSnapshot)? onUpdate,
    bool slow = false,
  }) async {
    slowMode = slow;
    final base = 'http://127.0.0.1:${server.port}';
    final url = '$base/octocat/Spoon-Knife/archive/main.zip';
    // 不走 parseGitHubUrl：那会拒绝 127.0.0.1（它只认公开域名）。
    // 这里直接构造一个等价的 ParsedUrl，测的是下载器而不是解析器。
    const parsed = ParsedUrl(
      original: 'https://github.com/octocat/Spoon-Knife/archive/main.zip',
      normalized: 'https://github.com/octocat/Spoon-Knife/archive/main.zip',
      kind: UrlKind.archive,
      owner: 'octocat',
      repo: 'Spoon-Knife',
      gitRef: 'main',
      filename: 'Spoon-Knife-main.zip',
      archiveFormat: 'zip',
    );

    final probe = SourceProbe(
      id: 'local',
      name: '本地测试源',
      url: url,
      lane: 'official',
      status: ProbeStatus.healthy,
      supportsRange: true,
      totalSize: payload.length,
      latencyMs: 1,
      speedBps: 2 * 1024 * 1024,
      score: 1.0,
      maxConns: 12,
      experimental: false,
    );
    final plan = planThreads([probe], payload.length, 12);
    final report = ProbeReport(
      parsed: parsed,
      sources: [probe],
      testedCount: 1,
      usableCount: 1,
      rangeCount: 1,
      totalSize: payload.length,
      baselineHash: null,
      plan: plan,
      expectedSha256: null,
      probedMs: 1,
    );

    return DownloadJob(
      taskId: 'steal-test',
      parsed: parsed,
      report: report,
      destPath: dest,
      maxConnections: 12,
      verifySha: false,
      onUpdate: onUpdate ?? (_) {},
      stealPolicy: policy,
    );
  }

  group('抢占不弄坏文件', () {
    test('开启抢滞后最终文件仍逐字节正确', () async {
      final dir = await Directory.systemTemp.createTemp('inkfetch-steal');
      addTearDown(() => dir.delete(recursive: true));
      final dest = '${dir.path}${Platform.pathSeparator}out.bin';

      final job = await makeJob(
        dest: dest,
        // 环回网络太快，默认阈值等不到，这里调紧让抢占在测试里真能触发
        policy: const StealPolicy(
          maxStealBytes: 1024 * 1024,
          stalledAfter: Duration(milliseconds: 100),
          maxConcurrentSteals: 3,
          maxStealsPerChunk: 4,
        ),
      );
      final result = await job.run();

      expect(result.success, isTrue, reason: result.error);
      final actual = await File(dest).readAsBytes();
      expect(actual.length, payload.length, reason: '长度必须一致');
      expect(
        sha256.convert(actual).toString(),
        sha256.convert(payload).toString(),
        reason: '内容必须逐字节一致——重复下载不能写坏数据',
      );
    });

    test('进度不会超过文件总大小', () async {
      final dir = await Directory.systemTemp.createTemp('inkfetch-steal2');
      addTearDown(() => dir.delete(recursive: true));
      final dest = '${dir.path}${Platform.pathSeparator}out.bin';

      var maxSeen = 0;
      final job = await makeJob(
        dest: dest,
        policy: const StealPolicy(
          maxStealBytes: 1024 * 1024,
          stalledAfter: Duration(milliseconds: 100),
          maxConcurrentSteals: 3,
          maxStealsPerChunk: 4,
        ),
        onUpdate: (snap) {
          if (snap.downloaded > maxSeen) maxSeen = snap.downloaded;
        },
      );
      await job.run();

      expect(
        maxSeen,
        lessThanOrEqualTo(payload.length),
        reason: '进度不能超过总大小，否则界面会显示 100% 以上',
      );
    });

    test('关闭抢占时也正确（对照组）', () async {
      final dir = await Directory.systemTemp.createTemp('inkfetch-steal-off');
      addTearDown(() => dir.delete(recursive: true));
      final dest = '${dir.path}${Platform.pathSeparator}out.bin';

      final job = await makeJob(
        dest: dest,
        // 预算为 0 等于关掉闲置抢占，只留停滞兜底
        policy: const StealPolicy(
          maxStealBytes: 0,
          stalledAfter: Duration(seconds: 30),
          maxConcurrentSteals: 0,
        ),
      );
      final result = await job.run();
      expect(result.success, isTrue, reason: result.error);

      final actual = await File(dest).readAsBytes();
      expect(
        sha256.convert(actual).toString(),
        sha256.convert(payload).toString(),
      );
    });
  });

  group('抢占确实会触发', () {
    test('慢到足以让监管者出手时，会出现重复请求', () async {
      final dir = await Directory.systemTemp.createTemp('inkfetch-steal3');
      addTearDown(() => dir.delete(recursive: true));
      final dest = '${dir.path}${Platform.pathSeparator}out.bin';

      // 这条断言依赖真实的时序竞争，必须让下载足够慢才有稳定窗口。
      // 本地环回太快（24MB 只跑 2 秒），所以这里用 60MB + 更慢的分块，
      // 让监管者有多个 700ms 周期可以观察。
      //
      // 注意：即使这样它仍是概率性的。这条测试的价值在于**发现回归**
      // ——如果哪天监管者被误删或判据写死，它会稳定失败。
      // 判据本身的确定性由 steal_policy_test.dart 覆盖。
      payload = List<int>.generate(
        60 * 1024 * 1024 + 777,
        (i) => (i * 7) % 253,
      );
      var stealRuns = 0;
      final job = await makeJob(
        dest: dest,
        slow: true,
        policy: const StealPolicy(
          maxStealBytes: 4 * 1024 * 1024,
          stalledAfter: Duration(milliseconds: 60),
          maxConcurrentSteals: 3,
          maxStealsPerChunk: 6,
        ),
        onUpdate: (snap) => stealRuns = snap.stealRuns,
      );
      final result = await job.run();
      expect(result.success, isTrue, reason: result.error);

      // 判据用下载器自己报出来的「抢占出手次数」，不去数重复的 HTTP
      // 请求：重复下载请求的是持有者**还没下到**的那一段，Range 头本来
      // 就与持有者的不完全相同，靠 Range 头判重既脆弱又会误判。
      //
      // 这条断言的价值在于**发现回归**——如果哪天监管者被误删或判据写死，
      // 它会稳定失败。
      for (var attempt = 0; attempt < 2 && stealRuns == 0; attempt++) {
        rangeHits.clear();
        requestCount = 0;
        final retryDest = '${dir.path}${Platform.pathSeparator}r$attempt.bin';
        final retryJob = await makeJob(
          dest: retryDest,
          slow: true,
          policy: const StealPolicy(
            maxStealBytes: 4 * 1024 * 1024,
            stalledAfter: Duration(milliseconds: 60),
            maxConcurrentSteals: 3,
            maxStealsPerChunk: 6,
          ),
          onUpdate: (snap) => stealRuns = snap.stealRuns,
        );
        final r = await retryJob.run();
        expect(r.success, isTrue, reason: r.error);
      }
      expect(
        stealRuns,
        greaterThan(0),
        reason:
            '慢源长时间不传数据时，抢占（重复下载）必须出手。'
            '共 ${rangeHits.length} 个不同 Range，'
            '总请求 ${rangeHits.values.fold<int>(0, (a, b) => a + b)} 次。'
            '若这里失败，先确认监管者 _StealSupervisor 是否还在启动。',
      );
      // 关键：抢占不能弄坏文件
      final actual = await File(dest).readAsBytes();
      expect(
        sha256.convert(actual).toString(),
        sha256.convert(payload).toString(),
      );
    }, timeout: const Timeout(Duration(minutes: 3)));
  });
}
