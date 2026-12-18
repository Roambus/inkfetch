// 手动围栏：初始低配额、预算尚未填满时，自适应调度多快能把连接用起来。
// 运行：flutter test --no-pub tool/adaptive_fill_benchmark_test.dart --reporter expanded
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/downloader.dart';
import 'package:inkfetch/core/models.dart';
import 'package:inkfetch/core/site_parser.dart';
import 'package:inkfetch/core/steal_policy.dart';

const _fileSize = 48 * 1024 * 1024;
const _chunkSize = 1024 * 1024;
const _blockSize = 16 * 1024;
const _blockDelay = Duration(milliseconds: 28);

void main() {
  test('adaptive allocation fills idle budget', () async {
    HttpOverrides.global = null;
    final tracker = _Tracker();
    final servers = <_Server>[];
    for (var i = 0; i < 2; i++) {
      servers.add(await _Server.start(tracker));
    }
    final dir = await Directory.systemTemp.createTemp('inkfetch_adapt_bench_');
    addTearDown(() async {
      for (final s in servers) {
        await s.close();
      }
      await dir.delete(recursive: true);
    });

    final parsed = parseSiteUrl(servers.first.url);
    final sites = <SiteAllocation>[];
    for (var i = 0; i < servers.length; i++) {
      sites.add(
        SiteAllocation(
          id: 's$i',
          name: 's$i',
          url: servers[i].url,
          lane: 'direct',
          connections: 4,
          score: 1000000,
          speedBps: 1000000,
          maxConns: 8,
        ),
      );
    }
    final report = ProbeReport(
      parsed: parsed,
      sources: const [],
      testedCount: 2,
      usableCount: 2,
      rangeCount: 2,
      totalSize: _fileSize,
      baselineHash: null,
      expectedSha256: null,
      probedMs: 1,
      plan: ThreadPlan(
        totalConnections: 8,
        chunkSize: _chunkSize,
        chunkCount: _fileSize ~/ _chunkSize,
        sites: sites,
        singleStream: false,
        reason: 'adapt benchmark',
      ),
    );

    var maxQuota = 0;
    var lastQuota = -1;
    final timeline = <String>[];
    final watch = Stopwatch()..start();
    final job = DownloadJob(
      taskId: 'adapt-bench',
      parsed: parsed,
      report: report,
      destPath: '${dir.path}/out.bin',
      maxConnections: 16,
      verifySha: false,
      // 隔离变量：只测自适应配额补满，不让抢占（第 4 项）额外拆分尾部分片。
      stealPolicy: StealPolicy.conservative,
      onUpdate: (snapshot) {
        final quota = snapshot.sites.fold<int>(
          0,
          (sum, s) => sum + s.connections,
        );
        if (quota > maxQuota) maxQuota = quota;
        if (quota != lastQuota) {
          lastQuota = quota;
          timeline.add('$quota@${watch.elapsedMilliseconds}ms');
        }
      },
    );
    tracker.reset();
    final result = await job.run();
    watch.stop();
    expect(result.success, isTrue, reason: result.error);
    expect(await File('${dir.path}/out.bin').length(), _fileSize);
    stdout.writeln(
      'ADAPT_BENCH wallMs=${watch.elapsedMilliseconds} '
      'avgBps=${result.averageSpeedBps} maxQuota=$maxQuota '
      'maxActive=${tracker.maxActive} requests=${tracker.requests} '
      'timeline=${timeline.join(",")}',
    );
  }, timeout: const Timeout(Duration(minutes: 5)));
}

class _Tracker {
  int active = 0;
  int maxActive = 0;
  int requests = 0;

  void reset() {
    maxActive = active;
    requests = 0;
  }

  void enter() {
    active++;
    requests++;
    if (active > maxActive) maxActive = active;
  }

  void leave() => active = math.max(0, active - 1);
}

class _Server {
  final _Tracker tracker;
  final HttpServer _server;

  _Server._(this.tracker, this._server);
  String get url => 'http://127.0.0.1:${_server.port}/f.bin';

  static Future<_Server> start(_Tracker tracker) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final result = _Server._(tracker, server);
    server.listen(result._handle);
    return result;
  }

  Future<void> close() => _server.close(force: true);

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    final range = request.headers.value(HttpHeaders.rangeHeader);
    var start = 0;
    var end = _fileSize - 1;
    if (range != null) {
      final m = RegExp(r'^bytes=(\d+)-(\d*)$').firstMatch(range);
      if (m == null) {
        response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        await response.close();
        return;
      }
      start = int.parse(m.group(1)!);
      end = m.group(2)!.isEmpty
          ? _fileSize - 1
          : math.min(_fileSize - 1, int.parse(m.group(2)!));
      response.statusCode = HttpStatus.partialContent;
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-$end/$_fileSize',
      );
    }
    response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    response.headers.contentLength = end - start + 1;
    tracker.enter();
    try {
      await response.flush();
      final block = Uint8List(_blockSize);
      var offset = start;
      while (offset <= end) {
        await Future<void>.delayed(_blockDelay);
        final count = math.min(_blockSize, end - offset + 1);
        for (var i = 0; i < count; i++) {
          block[i] = ((offset + i) * 31) & 0xff;
        }
        response.add(block.sublist(0, count));
        await response.flush();
        offset += count;
      }
      await response.close();
    } catch (_) {
      try {
        await response.close();
      } catch (_) {}
    } finally {
      tracker.leave();
    }
  }
}
