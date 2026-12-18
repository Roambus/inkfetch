// 尾段抢占基准：16MB 文件（4 个 4MiB 分片），3 条快连接 + 1 条 200KB/s
// 的慢连接。慢连接拿到一个 4MiB 分片后，测后 10% 收尾耗时是否被并行抢走。
// 运行：flutter test --no-pub tool/tail_steal_benchmark_test.dart --reporter expanded
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/downloader.dart';
import 'package:inkfetch/core/models.dart';
import 'package:inkfetch/core/site_parser.dart';

const _fileSize = 16 * 1024 * 1024;
const _chunkSize = 4 * 1024 * 1024;

void main() {
  test('slow tail chunk is stolen by fast helper', () async {
    HttpOverrides.global = null;
    final bytes = Uint8List(_fileSize);
    for (var i = 0; i < _fileSize; i++) {
      bytes[i] = (i * 31 + (i >> 11)) & 0xff;
    }
    final fastTracker = _Tracker();
    final slowTracker = _Tracker();
    final fast = await _Server.start(
      bytes,
      fastTracker,
      blockSize: 64 * 1024,
      delay: const Duration(milliseconds: 16), // 约 4MB/s 每连接
    );
    final slow = await _Server.start(
      bytes,
      slowTracker,
      blockSize: 16 * 1024,
      delay: const Duration(milliseconds: 80), // 约 200KB/s 每连接
    );
    final dir = await Directory.systemTemp.createTemp('inkfetch_tail_bench_');
    addTearDown(() async {
      await fast.close();
      await slow.close();
      await dir.delete(recursive: true);
    });

    final parsed = parseSiteUrl(fast.url);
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
        totalConnections: 4,
        chunkSize: _chunkSize,
        chunkCount: 4,
        sites: [
          SiteAllocation(
            id: 'fast',
            name: 'fast',
            url: fast.url,
            lane: 'direct',
            connections: 3,
            score: 4000000,
            speedBps: 4000000,
            maxConns: 8,
          ),
          SiteAllocation(
            id: 'slow',
            name: 'slow',
            url: slow.url,
            lane: 'direct',
            connections: 1,
            score: 200000,
            speedBps: 200000,
            maxConns: 1,
          ),
        ],
        singleStream: false,
        reason: 'tail benchmark',
      ),
    );
    final watch = Stopwatch()..start();
    Duration? tailStart;
    final job = DownloadJob(
      taskId: 'tail-bench',
      parsed: parsed,
      report: report,
      destPath: '${dir.path}/out.bin',
      maxConnections: 4,
      verifySha: false,
      onUpdate: (snapshot) {
        if (tailStart == null &&
            snapshot.total > 0 &&
            snapshot.downloaded >= snapshot.total * 0.9) {
          tailStart = watch.elapsed;
        }
      },
    );
    fastTracker.reset();
    slowTracker.reset();
    final result = await job.run();
    watch.stop();
    expect(result.success, isTrue, reason: result.error);
    expect(await File('${dir.path}/out.bin').length(), _fileSize);
    final tailMs = tailStart == null
        ? -1
        : watch.elapsedMilliseconds - tailStart!.inMilliseconds;
    stdout.writeln(
      'TAIL_BENCH wallMs=${watch.elapsedMilliseconds} '
      'tailMs=$tailMs '
      'fastBytes=${fastTracker.bytesSent} slowBytes=${slowTracker.bytesSent} '
      'fastReq=${fastTracker.requests} slowReq=${slowTracker.requests} '
      'fastMaxActive=${fastTracker.maxActive} slowMaxActive=${slowTracker.maxActive} '
      'fastEvents=${fastTracker.events} slowEvents=${slowTracker.events}',
    );
  }, timeout: const Timeout(Duration(minutes: 3)));
}

class _Tracker {
  int bytesSent = 0;
  int requests = 0;
  int active = 0;
  int maxActive = 0;
  final Stopwatch clock = Stopwatch()..start();
  final List<String> events = [];

  void reset() {
    bytesSent = 0;
    requests = 0;
    maxActive = active;
    events.clear();
    clock
      ..reset()
      ..start();
  }

  void enter() {
    active++;
    requests++;
    events.add('req@${clock.elapsedMilliseconds}ms');
    if (active > maxActive) maxActive = active;
  }

  void leave() => active = math.max(0, active - 1);
}

class _Server {
  final _Tracker tracker;
  final HttpServer _server;

  _Server._(this.tracker, this._server);
  String get url => 'http://127.0.0.1:${_server.port}/f.bin';

  static Future<_Server> start(
    Uint8List bytes,
    _Tracker tracker, {
    required int blockSize,
    required Duration delay,
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final result = _Server._(tracker, server);
    server.listen(
      (request) =>
          result._handle(request, bytes, blockSize: blockSize, delay: delay),
    );
    return result;
  }

  Future<void> close() => _server.close(force: true);

  Future<void> _handle(
    HttpRequest request,
    Uint8List bytes, {
    required int blockSize,
    required Duration delay,
  }) async {
    final response = request.response;
    final range = request.headers.value(HttpHeaders.rangeHeader);
    var start = 0;
    var end = bytes.length - 1;
    if (range != null) {
      final m = RegExp(r'^bytes=(\d+)-(\d*)$').firstMatch(range);
      if (m == null) {
        response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        await response.close();
        return;
      }
      start = int.parse(m.group(1)!);
      end = m.group(2)!.isEmpty
          ? bytes.length - 1
          : math.min(bytes.length - 1, int.parse(m.group(2)!));
      response.statusCode = HttpStatus.partialContent;
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-$end/${bytes.length}',
      );
    }
    response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    response.headers.contentLength = end - start + 1;
    tracker.enter();
    try {
      await response.flush();
      var offset = start;
      while (offset <= end) {
        await Future<void>.delayed(delay);
        final count = math.min(blockSize, end - offset + 1);
        response.add(Uint8List.sublistView(bytes, offset, offset + count));
        await response.flush();
        tracker.bytesSent += count;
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
