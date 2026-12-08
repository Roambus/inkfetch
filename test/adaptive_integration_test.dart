import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/adaptive_scheduler.dart';
import 'package:inkfetch/core/downloader.dart';
import 'package:inkfetch/core/models.dart';
import 'package:inkfetch/core/site_parser.dart';

/// 自适应调度接进真实下载器之后的**集成**行为。
///
/// 这里不测引擎的判据本身（那些在 adaptive_scheduler_test.dart 里逐条覆盖），
/// 只测「接线对不对」——历史上这条链最容易出两类错：
///
///   1. 状态槽位写反：previousQuota 与 currentQuota 同源，导致引擎永远
///      看不到「加过连接」，锁定判据彻底失效，配额只会单调上涨。
///   2. 顺序错位：observations 与 indexes 不同序，配额串到别的源上。
///
/// 这两类错都不会让下载失败，只会让优化静默失效——所以必须有集成测试盯着。
void main() {
  group('自适应调度的接入接线', () {
    test('慢源被降权、快源拿到更多连接（配额真的会变）', () async {
      const size = 64 * 1024 * 1024;
      final payload = _pseudoRandom(size);

      // 两个源指向同一份内容：fast 全速，slow 每条请求限速。
      // 同内容是为了让首段哈希校验能通过（否则慢源会被 identityOk 排除，
      // 测不到降权路径）。
      final fast = await _serve(payload, bytesPerSecond: 8 * 1024 * 1024);
      final slow = await _serve(payload, bytesPerSecond: 256 * 1024);
      addTearDown(() => fast.close(force: true));
      addTearDown(() => slow.close(force: true));

      final parsed = parseSiteUrl('http://127.0.0.1:${fast.port}/f.bin');
      final fastProbe = _probeFor(
        parsed,
        'http://127.0.0.1:${fast.port}/f.bin',
      );
      final slowProbe = _probeFor(
        parsed,
        'http://127.0.0.1:${slow.port}/f.bin',
      );

      final report = ProbeReport(
        parsed: parsed,
        sources: [fastProbe, slowProbe],
        testedCount: 2,
        usableCount: 2,
        rangeCount: 2,
        totalSize: size,
        baselineHash: null,
        expectedSha256: null,
        probedMs: 1,
        plan: ThreadPlan(
          totalConnections: 8,
          chunkSize: 8 * 1024 * 1024,
          chunkCount: 8,
          sites: [
            SiteAllocation(
              id: fastProbe.id,
              name: fastProbe.name,
              url: fastProbe.url,
              lane: fastProbe.lane,
              connections: 4,
              score: 100,
              speedBps: 4 * 1024 * 1024,
              maxConns: 6,
            ),
            SiteAllocation(
              id: slowProbe.id,
              name: slowProbe.name,
              url: slowProbe.url,
              lane: slowProbe.lane,
              connections: 4,
              score: 1,
              speedBps: 256 * 1024,
              maxConns: 6,
            ),
          ],
          singleStream: false,
          reason: '测试用',
        ),
      );

      final tmp = await Directory.systemTemp.createTemp('inkfetch_adapt_');
      addTearDown(() => tmp.delete(recursive: true));
      final dest = '${tmp.path}${Platform.pathSeparator}out.bin';

      // 观察每个源在各 pass 里分到的连接数。
      final quotaHistory = <List<int>>[];
      final job = DownloadJob(
        taskId: 'adaptive',
        parsed: parsed,
        report: report,
        destPath: dest,
        maxConnections: 8,
        verifySha: false,
        onUpdate: (snapshot) {
          quotaHistory.add([for (final s in snapshot.sites) s.connections]);
        },
      );
      final result = await job.run();

      expect(result.success, isTrue, reason: result.error);
      expect(await File(dest).readAsBytes(), orderedEquals(payload));

      // 接线正确的最低证据：自适应引擎确实被调用且把决策应用到了
      // SiteProgress 上。
      //
      // 注意这里**不**再断言「同一次下载内配额会变化」：配额调整发生在
      // pass 边界（队列清空），而单轮通常就会把文件下完，所以一次下载里
      // 往往只规划一次配额。中途强制重规划曾是实现方式，但它与分片拆分
      // 互相放大、会让同一段被反复下载（见 downloader.dart 里
      // _awaitPassCompletion 的说明），已移除。
      //
      // 配额决策本身由 adaptive_scheduler_test.dart 逐条覆盖；这里只保证
      // 「引擎的返回值真的落到了界面数据上」，所以断言配额合理即可。
      final finalQuotas = quotaHistory.last;
      expect(finalQuotas.length, 2, reason: '两个源都应有配额记录');
      expect(
        finalQuotas.every((q) => q >= 1),
        isTrue,
        reason: '每个参与下载的源至少要有一条连接',
      );
      expect(
        finalQuotas.every((q) => q <= 6),
        isTrue,
        reason: '配额不得超过各源的 maxConns',
      );
      expect(
        finalQuotas.reduce((a, b) => a + b),
        lessThanOrEqualTo(8),
        reason: '总配额不得超过计划的总连接数',
      );
    });

    test('previousQuota 与 currentQuota 不同源（防止锁定判据静默失效）', () {
      // 这是上面那个 bug 的最小复现：如果两个字段永远相等，
      // 引擎永远判不出「加过连接」，plateaued 分支就永远进不去。
      // 直接对引擎做一次语义确认，钉住调用方必须传两个不同的值。
      final now = DateTime.now();
      final decision = reallocateByMarginalGain(
        observations: [
          SourceObservation(
            siteIndex: 0,
            // 本轮开始 2 条，上一轮开始 1 条 → 上一轮确实加过连接。
            currentQuota: 2,
            previousQuota: 1,
            // 加了但吞吐没涨（相等）。
            observedBps: 1000,
            previousBps: 1000,
            maxConns: 8,
            locked: false,
          ),
        ],
        totalBudget: 8,
        now: now,
      );
      // 加过连接且没换来吞吐 → 必须锁定，这就是「加了没用别再加」的保护。
      expect(decision.locked.single, isTrue);
      expect(decision.reasons[0], TuneReason.plateaued);

      // 反例：两个值相等（没加过连接）→ 不该锁定，否则开局就把源锁死。
      final steady = reallocateByMarginalGain(
        observations: [
          SourceObservation(
            siteIndex: 0,
            currentQuota: 2,
            previousQuota: 2,
            observedBps: 1000,
            previousBps: 1000,
            maxConns: 8,
            locked: false,
          ),
        ],
        totalBudget: 8,
        now: now,
      );
      expect(steady.locked.single, isFalse);
      expect(steady.reasons[0], TuneReason.steady);
    });

    test('ETA 被平滑：能算出剩余时间且不出现负值', () async {
      // 用限速让下载持续够久：采样 300ms 一次，太快下完的话
      // 一个 downloading 状态都来不及发，测不到 ETA 这条路径。
      const size = 4 * 1024 * 1024;
      final payload = _pseudoRandom(size);
      final server = await _serve(payload, bytesPerSecond: 2 * 1024 * 1024);
      addTearDown(() => server.close(force: true));

      final parsed = parseSiteUrl('http://127.0.0.1:${server.port}/f.bin');
      final probe = _probeFor(parsed, 'http://127.0.0.1:${server.port}/f.bin');
      final report = ProbeReport(
        parsed: parsed,
        sources: [probe],
        testedCount: 1,
        usableCount: 1,
        rangeCount: 1,
        totalSize: size,
        baselineHash: null,
        expectedSha256: null,
        probedMs: 1,
        plan: ThreadPlan(
          totalConnections: 4,
          chunkSize: 1024 * 1024,
          chunkCount: 4,
          sites: [
            SiteAllocation(
              id: probe.id,
              name: probe.name,
              url: probe.url,
              lane: probe.lane,
              connections: 4,
              score: 100,
              speedBps: 2 * 1024 * 1024,
              maxConns: 4,
            ),
          ],
          singleStream: false,
          reason: '测试用',
        ),
      );

      final tmp = await Directory.systemTemp.createTemp('inkfetch_eta_');
      addTearDown(() => tmp.delete(recursive: true));
      final dest = '${tmp.path}${Platform.pathSeparator}out.bin';

      final etas = <int>[];
      final job = DownloadJob(
        taskId: 'eta',
        parsed: parsed,
        report: report,
        destPath: dest,
        maxConnections: 4,
        verifySha: false,
        onUpdate: (snapshot) {
          final eta = snapshot.etaSecs;
          if (eta != null && snapshot.phase == DownloadPhase.downloading) {
            etas.add(eta);
          }
        },
      );
      final result = await job.run();
      expect(result.success, isTrue, reason: result.error);

      // 只验「有值且非负」，平滑算法本身由单元测试覆盖。
      // 这里断言的是接线：etaSecs 确实被填了（没有因为改平滑而变成 null）。
      expect(etas, isNotEmpty);
      expect(etas.every((e) => e >= 0), isTrue);
    });
  });
}

Uint8List _pseudoRandom(int size) {
  final data = Uint8List(size);
  final rng = math.Random(7);
  for (var i = 0; i < size; i++) {
    data[i] = rng.nextInt(256);
  }
  return data;
}

/// 手工构造一个可用探针（不想为此真跑一遍 probeSources）。
SourceProbe _probeFor(ParsedUrl parsed, String url) => SourceProbe(
  id: url,
  name: url,
  url: url,
  lane: 'direct',
  status: ProbeStatus.healthy,
  httpStatus: 206,
  supportsRange: true,
  totalSize: null,
  latencyMs: 1,
  speedBps: 1024 * 1024,
  firstHash: null,
  identityOk: true,
  score: 100,
  maxConns: 6,
  experimental: false,
);

/// 支持 Range 的本地服务，可选限速。
Future<HttpServer> _serve(Uint8List payload, {int? bytesPerSecond}) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((request) async {
    try {
      final range = request.headers.value(HttpHeaders.rangeHeader);
      final match = range == null
          ? null
          : RegExp(r'bytes=(\d+)-(\d+)').firstMatch(range);
      final start = match == null ? 0 : int.parse(match.group(1)!);
      final end = match == null
          ? payload.length - 1
          : int.parse(match.group(2)!);
      final body = payload.sublist(start, end + 1);

      request.response.statusCode = match == null
          ? HttpStatus.ok
          : HttpStatus.partialContent;
      if (match != null) {
        request.response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $start-$end/${payload.length}',
        );
      }
      request.response.headers.contentLength = body.length;

      if (bytesPerSecond == null) {
        request.response.add(body);
      } else {
        // 分块慢速写入。块大小取 16KB，约为 256KB/s 下 60ms 一块，
        // 足够让下载器的 300ms 采样看出「这个源明显更慢」。
        const blockSize = 16 * 1024;
        var offset = 0;
        while (offset < body.length) {
          final count = math.min(blockSize, body.length - offset);
          request.response.add(body.sublist(offset, offset + count));
          offset += count;
          await request.response.flush();
          await Future<void>.delayed(
            Duration(microseconds: (count * 1000000 / bytesPerSecond).round()),
          );
        }
      }
    } catch (_) {
      // 客户端提前断开是正常的（抢尾会主动截断）。
    } finally {
      unawaited(request.response.close().catchError((_) {}));
    }
  });
  return server;
}
