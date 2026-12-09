import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/downloader.dart';
import 'package:inkfetch/core/models.dart';
import 'package:inkfetch/core/probe.dart';
import 'package:inkfetch/core/site_parser.dart';

/// 候选池机制的测试。
///
/// 候选池回答的是「开局没被启用的源，等会儿能不能顶上」。这里覆盖三段：
///
///   1. 模型层：什么才算「可启用」（测过 + 首段校验通过）；
///   2. 探测层：按需补测能识别出「内容对不上」的源；
///   3. 下载层：源退位后候选能不能真的顶上来，以及配额会不会在下载途中变。
void main() {
  group('候选池模型', () {
    test('没测过的候选不算可启用', () {
      const candidate = PoolCandidate(
        id: 'x',
        name: 'x',
        url: 'http://x',
        lane: 'direct',
        maxConns: 4,
        priority: 10,
        experimental: false,
      );
      expect(candidate.ready, isFalse, reason: '没测过就没有可用结论');
    });

    test('测过但没通过一致性校验的不算可启用', () {
      final probe = SourceProbe(
        id: 'x',
        name: 'x',
        url: 'http://x',
        lane: 'direct',
        status: ProbeStatus.healthy,
        supportsRange: true,
        latencyMs: 1,
        speedBps: 1024,
        firstHash: 'aaa',
        identityOk: false,
        score: 1,
        maxConns: 4,
        experimental: false,
      );
      final candidate = PoolCandidate(
        id: 'x',
        name: 'x',
        url: 'http://x',
        lane: 'direct',
        maxConns: 4,
        priority: 10,
        experimental: false,
        probe: probe,
      );
      expect(candidate.ready, isFalse, reason: '内容对不上就不能进池');
    });

    test('测过且校验通过的可启用，并保留探测信息', () {
      final probe = SourceProbe(
        id: 'x',
        name: 'x',
        url: 'http://x',
        lane: 'direct',
        status: ProbeStatus.healthy,
        supportsRange: true,
        latencyMs: 1,
        speedBps: 1024,
        firstHash: 'aaa',
        identityOk: true,
        score: 1,
        maxConns: 4,
        experimental: false,
      );
      final candidate = PoolCandidate(
        id: 'x',
        name: 'x',
        url: 'http://x',
        lane: 'direct',
        maxConns: 4,
        priority: 10,
        experimental: false,
        probe: probe,
      );
      expect(candidate.ready, isTrue);
      expect(candidate.toCandidate().id, 'x');
    });

    test('候选池能完整序列化，持久化后信息不丢', () {
      final pool = CandidatePool(
        ready: [
          PoolCandidate(
            id: 'a',
            name: 'a',
            url: 'http://a',
            lane: 'direct',
            maxConns: 4,
            priority: 1,
            experimental: false,
          ),
        ],
        standby: [
          PoolCandidate(
            id: 'b',
            name: 'b',
            url: 'http://b',
            lane: 'direct',
            maxConns: 2,
            priority: 9,
            experimental: true,
          ),
        ],
        rejected: const [],
      );
      final restored = CandidatePool.fromJson(pool.toJson());
      expect(restored.ready.single.id, 'a');
      expect(restored.standby.single.id, 'b');
      expect(restored.standby.single.experimental, isTrue);
      expect(restored.size, 2);
    });
  });

  group('探测层的按需补测', () {
    test('内容一致的源通过校验，内容不同的被隔离', () async {
      const size = 512 * 1024;
      final good = _pseudoRandom(size);
      final bad = _pseudoRandom(size, seed: 99);

      final goodServer = await _serve(good);
      final badServer = await _serve(bad);
      addTearDown(() => goodServer.close(force: true));
      addTearDown(() => badServer.close(force: true));

      final parsed = parseSiteUrl('http://127.0.0.1:${goodServer.port}/f.bin');
      final options = ProbeOptions(probeBytes: 128 * 1024);

      final first = await probeCandidateBatch(
        [
          _candidate('good', 'http://127.0.0.1:${goodServer.port}/f.bin'),
        ],
        parsed,
        options,
      );
      expect(first.single.identityOk, isNull, reason: '没有基准时不做判定');
      final baseline = first.single.firstHash;
      expect(baseline, isNotNull);

      // 用同一个基准去校验第二个源：内容不同必须被隔离。
      final second = await probeCandidateBatch(
        [
          _candidate('bad', 'http://127.0.0.1:${badServer.port}/f.bin'),
        ],
        parsed,
        options,
        baselineHash: baseline,
        baselineSize: size,
      );
      expect(second.single.identityOk, isFalse);
      expect(second.single.status, ProbeStatus.failed);
      expect(second.single.error, contains('不一致'));

      // 内容相同的源必须通过——这是候选池能用的前提。
      final third = await probeCandidateBatch(
        [
          _candidate('good2', 'http://127.0.0.1:${goodServer.port}/f.bin'),
        ],
        parsed,
        options,
        baselineHash: baseline,
        baselineSize: size,
      );
      expect(third.single.identityOk, isTrue);
      expect(third.single.status, ProbeStatus.healthy);
    });
  });

  group('下载过程中的候选顶替', () {
    test('计划里的源坏掉后，候选池里的源能顶上并把文件下完', () async {
      const size = 4 * 1024 * 1024;
      final payload = _pseudoRandom(size);

      final bad = await _serve(payload, failRanges: true);
      final good = await _serve(payload);
      addTearDown(() => bad.close(force: true));
      addTearDown(() => good.close(force: true));

      final parsed = parseSiteUrl('http://127.0.0.1:${bad.port}/f.bin');
      final badProbe = _probeFor(parsed, 'http://127.0.0.1:${bad.port}/f.bin');
      final goodProbe = _probeFor(parsed, 'http://127.0.0.1:${good.port}/f.bin');

      final report = ProbeReport(
        parsed: parsed,
        sources: [badProbe],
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
              id: badProbe.id,
              name: badProbe.name,
              url: badProbe.url,
              lane: badProbe.lane,
              connections: 4,
              score: 100,
              speedBps: 1024 * 1024,
              maxConns: 4,
            ),
          ],
          singleStream: false,
          reason: '测试用',
        ),
        pool: CandidatePool(
          ready: [
            PoolCandidate(
              id: goodProbe.id,
              name: goodProbe.name,
              url: goodProbe.url,
              lane: goodProbe.lane,
              maxConns: 4,
              priority: 10,
              experimental: false,
              probe: goodProbe,
            ),
          ],
        ),
      );

      final tmp = await Directory.systemTemp.createTemp('inkfetch_pool_');
      addTearDown(() => tmp.delete(recursive: true));
      final dest = '${tmp.path}${Platform.pathSeparator}out.bin';

      var promoted = 0;
      var sawPromotedSite = false;
      final job = DownloadJob(
        taskId: 'pool',
        parsed: parsed,
        report: report,
        destPath: dest,
        maxConnections: 4,
        verifySha: false,
        onUpdate: (snapshot) {
          promoted = snapshot.promotedSites;
          if (snapshot.sites.any((s) => s.promoted)) sawPromotedSite = true;
        },
      );
      final result = await job.run();

      expect(result.success, isTrue, reason: result.error);
      expect(await File(dest).readAsBytes(), orderedEquals(payload));
      expect(promoted, greaterThan(0), reason: '坏源退位后候选必须被启用');
      expect(sawPromotedSite, isTrue, reason: '界面上应能看到被顶替的源');
    });
  });

  group('窗口级动态配权', () {
    test('下载途中配额会跟着实测速度变，而不是全程冻结在开局那一份', () async {
      // 文件要足够大、源要足够慢，让下载持续超过一个观测窗口（1.5 秒）。
      // 否则文件在第一次重配之前就下完了，测不到「途中重配」这件事。
      const size = 48 * 1024 * 1024;
      final payload = _pseudoRandom(size);

      final fast = await _serve(payload, bytesPerSecond: 4 * 1024 * 1024);
      final slow = await _serve(payload, bytesPerSecond: 128 * 1024);
      addTearDown(() => fast.close(force: true));
      addTearDown(() => slow.close(force: true));

      final parsed = parseSiteUrl('http://127.0.0.1:${fast.port}/f.bin');
      final fastProbe = _probeFor(parsed, 'http://127.0.0.1:${fast.port}/f.bin');
      final slowProbe = _probeFor(parsed, 'http://127.0.0.1:${slow.port}/f.bin');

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
          chunkSize: 4 * 1024 * 1024,
          chunkCount: 12,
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
              speedBps: 128 * 1024,
              maxConns: 6,
            ),
          ],
          singleStream: false,
          reason: '测试用',
        ),
      );

      final tmp = await Directory.systemTemp.createTemp('inkfetch_win_');
      addTearDown(() => tmp.delete(recursive: true));
      final dest = '${tmp.path}${Platform.pathSeparator}out.bin';

      // 记录每一帧的「已下载字节 + 各源配额」，用来判断配权发生在
      // 下载途中还是只在结尾。
      final frames = <(int, List<int>)>[];
      final job = DownloadJob(
        taskId: 'window',
        parsed: parsed,
        report: report,
        destPath: dest,
        maxConnections: 8,
        verifySha: false,
        onUpdate: (snapshot) {
          frames.add((
            snapshot.downloaded,
            [for (final s in snapshot.sites) s.connections],
          ));
        },
      );
      final result = await job.run();
      expect(result.success, isTrue, reason: result.error);
      expect(await File(dest).readAsBytes(), orderedEquals(payload));

      // 找一次「配额真的变了」的瞬间，并且要求那一刻下载还没接近完成。
      //
      // 只在结尾变一次是不够的——那正是旧实现（轮次边界才重配）的行为：
      // 整场下载都冻在开局那份配额上，慢源一直占着连接不撒手。
      var changedMidway = false;
      for (var i = 1; i < frames.length; i++) {
        final before = frames[i - 1];
        final after = frames[i];
        var same = before.$2.length == after.$2.length;
        if (same) {
          for (var k = 0; k < before.$2.length; k++) {
            if (before.$2[k] != after.$2[k]) {
              same = false;
              break;
            }
          }
        }
        if (!same && after.$1 < size * 0.9) {
          changedMidway = true;
          break;
        }
      }
      expect(
        changedMidway,
        isTrue,
        reason: '配额必须在下载途中就重新分配，而不是只在结尾',
      );

      final last = frames.last.$2;
      expect(last.length, 2);
      expect(
        last[0],
        greaterThan(last[1]),
        reason: '实测更快的源最终应该拿到更多连接',
      );
    });
  });
}

Uint8List _pseudoRandom(int size, {int seed = 7}) {
  final data = Uint8List(size);
  final rng = math.Random(seed);
  for (var i = 0; i < size; i++) {
    data[i] = rng.nextInt(256);
  }
  return data;
}

SourceCandidate _candidate(String id, String url) => SourceCandidate(
  id: id,
  name: id,
  url: url,
  lane: 'direct',
  maxConns: 4,
  priority: 10,
  experimental: false,
);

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

/// 支持 Range 的本地服务，可选限速；[failRanges] 让所有 Range 请求返回 500。
Future<HttpServer> _serve(
  Uint8List payload, {
  int? bytesPerSecond,
  bool failRanges = false,
}) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((request) async {
    try {
      final range = request.headers.value(HttpHeaders.rangeHeader);
      if (failRanges && range != null) {
        request.response.statusCode = HttpStatus.internalServerError;
        await request.response.close();
        return;
      }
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
