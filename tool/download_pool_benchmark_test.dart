// 手动围栏：单源早停后的候选补测与空闲槽位利用。
// 运行：flutter test --no-pub tool/download_pool_benchmark_test.dart --reporter expanded
import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/downloader.dart';
import 'package:inkfetch/core/models.dart';
import 'package:inkfetch/core/probe.dart';
import 'package:inkfetch/core/site_parser.dart';

const _fileSize = 24 * 1024 * 1024;
const _chunkSize = 512 * 1024;
const _blockSize = 32 * 1024;
const _blockDelay = Duration(milliseconds: 25);

void main() {
  test('pool top-up keeps idle slots busy', () async {
    HttpOverrides.global = null;
    final tracker = _ConcurrencyTracker();
    final servers = <_RangeServer>[];
    for (var i = 0; i < 4; i++) {
      servers.add(await _RangeServer.start(tracker));
    }
    final dir = await Directory.systemTemp.createTemp('inkfetch_pool_bench_');
    addTearDown(() async {
      for (final s in servers) {
        await s.close();
      }
      await dir.delete(recursive: true);
    });

    final parsed = parseSiteUrl(servers.first.url);
    final options = const ProbeOptions(probeBytes: 128 * 1024);
    final firstProbe = await probeCandidateBatch(
      [
        SourceCandidate(
          id: 's0',
          name: 's0',
          url: servers[0].url,
          lane: 'direct',
          maxConns: 4,
          priority: 1,
          experimental: false,
        ),
      ],
      parsed,
      options,
    );
    final baseline = firstProbe.single;
    expect(baseline.status, ProbeStatus.healthy);
    expect(baseline.supportsRange, isTrue);
    expect(baseline.firstHash, isNotNull);

    final standby = <PoolCandidate>[];
    for (var i = 1; i < servers.length; i++) {
      standby.add(
        PoolCandidate(
          id: 's$i',
          name: 's$i',
          url: servers[i].url,
          lane: 'direct',
          maxConns: 4,
          priority: 10 + i,
          experimental: false,
        ),
      );
    }
    final site = SiteAllocation(
      id: 's0',
      name: 's0',
      url: servers[0].url,
      lane: 'direct',
      connections: 4,
      score: baseline.score,
      speedBps: baseline.speedBps,
      maxConns: 4,
    );
    final report = ProbeReport(
      parsed: parsed,
      sources: [baseline],
      testedCount: 1,
      usableCount: 1,
      rangeCount: 1,
      totalSize: _fileSize,
      baselineHash: baseline.firstHash,
      expectedSha256: null,
      probedMs: 1,
      plan: ThreadPlan(
        totalConnections: 4,
        chunkSize: _chunkSize,
        chunkCount: _fileSize ~/ _chunkSize,
        sites: [site],
        singleStream: false,
        reason: 'benchmark single early source',
      ),
      pool: CandidatePool(standby: standby),
    );

    final dest = '${dir.path}/out.bin';
    var maxQuota = 0;
    var lastQuota = -1;
    var peakSites = 1;
    final quotaTimeline = <String>[];
    final watch = Stopwatch()..start();
    final job = DownloadJob(
      taskId: 'pool-bench',
      parsed: parsed,
      report: report,
      destPath: dest,
      maxConnections: 12,
      verifySha: false,
      onUpdate: (snapshot) {
        final quota = snapshot.sites.fold<int>(
          0,
          (sum, s) => sum + s.connections,
        );
        if (quota > maxQuota) maxQuota = quota;
        if (snapshot.sites.length > peakSites) {
          peakSites = snapshot.sites.length;
        }
        final elapsed = watch.elapsedMilliseconds;
        if (lastQuota != quota) {
          lastQuota = quota;
          quotaTimeline.add('$quota@${elapsed}ms');
        }
      },
    );
    tracker.reset();
    final result = await job.run();
    watch.stop();

    final output = await File(dest);
    expect(result.success, isTrue, reason: result.error);
    expect(await output.length(), _fileSize);
    final bytes = await output.openRead(0, 256).expand((e) => e).toList();
    for (var i = 0; i < bytes.length; i++) {
      expect(bytes[i], (i * 31) & 0xff);
    }

    stdout.writeln(
      'POOL_BENCH wallMs=${watch.elapsedMilliseconds} '
      'avgBps=${result.averageSpeedBps} maxQuota=$maxQuota '
      'peakSites=$peakSites maxActive=${tracker.maxActive} '
      'requests=${tracker.requests} '
      'timeline=${quotaTimeline.join(",")}',
    );
  }, timeout: const Timeout(Duration(minutes: 5)));
}

class _ConcurrencyTracker {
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

  void leave() {
    active = math.max(0, active - 1);
  }
}

class _RangeServer {
  final _ConcurrencyTracker tracker;
  final HttpServer _server;

  _RangeServer._(this.tracker, this._server);

  String get url => 'http://127.0.0.1:${_server.port}/f.bin';

  static Future<_RangeServer> start(_ConcurrencyTracker tracker) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final result = _RangeServer._(tracker, server);
    server.listen(result._handle);
    return result;
  }

  Future<void> close() => _server.close(force: true);

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    var start = 0;
    var end = _fileSize - 1;
    var partial = false;
    final range = request.headers.value(HttpHeaders.rangeHeader);
    if (range != null) {
      final match = RegExp(r'^bytes=(\d+)-(\d*)$').firstMatch(range);
      if (match == null) {
        response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        await response.close();
        return;
      }
      start = int.parse(match.group(1)!);
      end = match.group(2)!.isEmpty
          ? _fileSize - 1
          : math.min(_fileSize - 1, int.parse(match.group(2)!));
      partial = true;
      response.statusCode = HttpStatus.partialContent;
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-$end/$_fileSize',
      );
    } else {
      response.statusCode = HttpStatus.ok;
    }
    response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    response.headers.contentLength = end - start + 1;
    tracker.enter();
    try {
      await response.flush();
      var offset = start;
      final block = Uint8List(_blockSize);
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
