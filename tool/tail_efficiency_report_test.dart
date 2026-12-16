// 手动尾部效率取证工具，不属于默认 `flutter test` 的 test/ 目录。
//
// 运行：
//   flutter test --no-pub tool/tail_efficiency_report_test.dart \
//     --reporter expanded
//
// 固定矩阵：16/64MiB × 两组注入延迟；rttMs 是响应头前延迟，chunkDelayMs
// 是每个 64KiB 响应块写出前的延迟。单源、16 连接、不校验 SHA。
// 服务端 requests 只统计 Range 请求，responseBytes 只统计已 flush 的响应体。
// last1PercentMs 是首个 downloaded >= 99% 的下载快照到 completed 的墙钟时间；
// 下载快照每 300ms 发出一次，因此起点最多有约 300ms 的采样误差。
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/downloader.dart';
import 'package:inkfetch/core/models.dart';
import 'package:inkfetch/core/scheduler.dart';
import 'package:inkfetch/core/site_parser.dart';

const _sizes = [16 * 1024 * 1024, 64 * 1024 * 1024];
const _profiles = [
  (rttMs: 10, chunkDelayMs: 20),
  (rttMs: 40, chunkDelayMs: 50),
];
const _connections = 16;
const _ioChunkSize = 64 * 1024;

void main() {
  test('manual loopback tail efficiency report', () async {
    HttpOverrides.global = null;
    final dir = await Directory.systemTemp.createTemp('inkfetch_tail_eff_');
    try {
      for (final size in _sizes) {
        for (final profile in _profiles) {
          final server = await _RangeServer.start(
            fileSize: size,
            rtt: Duration(milliseconds: profile.rttMs),
            chunkDelay: Duration(milliseconds: profile.chunkDelayMs),
          );
          try {
            final row = await _measure(
              server: server,
              dir: dir,
              fileSize: size,
              rttMs: profile.rttMs,
              chunkDelayMs: profile.chunkDelayMs,
            );
            stdout.writeln('TAIL_JSON ${jsonEncode(row)}');
          } finally {
            await server.close();
          }
        }
      }
    } finally {
      await dir.delete(recursive: true);
    }
  }, timeout: const Timeout(Duration(minutes: 10)));
}

Future<Map<String, Object>> _measure({
  required _RangeServer server,
  required Directory dir,
  required int fileSize,
  required int rttMs,
  required int chunkDelayMs,
}) async {
  final url = 'http://127.0.0.1:${server.port}/tail.bin';
  final parsed = parseSiteUrl(url);
  final source = SourceProbe(
    id: 'loopback',
    name: 'loopback',
    url: url,
    lane: 'official',
    status: ProbeStatus.healthy,
    httpStatus: HttpStatus.partialContent,
    supportsRange: true,
    totalSize: fileSize,
    latencyMs: rttMs,
    speedBps: 4 * 1024 * 1024,
    score: 4 * 1024 * 1024,
    maxConns: _connections,
    experimental: false,
  );
  final plan = planThreads([source], fileSize, _connections);
  final report = ProbeReport(
    parsed: parsed,
    sources: [source],
    testedCount: 1,
    usableCount: 1,
    rangeCount: 1,
    totalSize: fileSize,
    baselineHash: null,
    expectedSha256: null,
    probedMs: 1,
    plan: plan,
  );
  final dest = '${dir.path}/tail-$fileSize-$rttMs-$chunkDelayMs.bin';
  final threshold = fileSize - (fileSize * 0.01).ceil();
  Stopwatch? last1Watch;
  var sawCompletion = false;

  final job = DownloadJob(
    taskId: 'tail-eff-$fileSize-$rttMs-$chunkDelayMs',
    parsed: parsed,
    report: report,
    destPath: dest,
    maxConnections: _connections,
    verifySha: false,
    availableSpaceQuery: (_) async => 1024 * 1024 * 1024,
    onUpdate: (snapshot) {
      if (snapshot.phase == DownloadPhase.downloading &&
          last1Watch == null &&
          snapshot.downloaded >= threshold) {
        last1Watch = Stopwatch()..start();
      }
      if (snapshot.phase == DownloadPhase.completed) {
        sawCompletion = true;
        last1Watch?.stop();
      }
    },
  );

  final result = await job.run();
  final actualLength = await File(dest).length();
  if (!result.success || actualLength != fileSize || result.total != fileSize) {
    throw StateError(
      'download validation failed: success=${result.success}, '
      'error=${result.error}, length=$actualLength/$fileSize, '
      'total=${result.total}',
    );
  }
  final watch = last1Watch;
  if (watch == null || !sawCompletion || watch.isRunning) {
    throw StateError(
      'last 1% was not observed completely: watch=$watch, '
      'completed=$sawCompletion; increase chunk delay or use a larger file',
    );
  }

  int metric(String key) {
    final value = result.metrics[key];
    if (value is! int) {
      throw StateError('missing integer DownloadResult.metrics[$key]: $value');
    }
    return value;
  }

  return <String, Object>{
    'fileSize': fileSize,
    'rttMs': rttMs,
    'last1PercentMs': watch.elapsedMilliseconds,
    'requests': server.rangeRequests,
    'responseBytes': server.responseBytes,
    'networkBytes': metric('networkBytes'),
    'networkAmplificationBytes': math.max(0, metric('networkBytes') - fileSize),
    'duplicateBytes': metric('duplicateBytes'),
    'writeWaitMs': metric('writeWaitMs'),
    'tailMs': metric('tailMs'),
    'tailReached': result.metrics['tailReached'] ?? false,
  };
}

class _RangeServer {
  final int fileSize;
  final Duration rtt;
  final Duration chunkDelay;
  final HttpServer _server;
  final Uint8List _pattern = Uint8List.fromList(
    List<int>.generate(256, (i) => (i * 31) & 0xff),
  );
  int rangeRequests = 0;
  int responseBytes = 0;

  _RangeServer._(this.fileSize, this.rtt, this.chunkDelay, this._server);

  int get port => _server.port;

  static Future<_RangeServer> start({
    required int fileSize,
    required Duration rtt,
    required Duration chunkDelay,
  }) async {
    final httpServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final server = _RangeServer._(fileSize, rtt, chunkDelay, httpServer);
    httpServer.listen(server._handle);
    return server;
  }

  Future<void> close() => _server.close(force: true);

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    try {
      await Future<void>.delayed(rtt);
      final range = request.headers.value(HttpHeaders.rangeHeader);
      var start = 0;
      var end = fileSize - 1;
      var partial = false;
      if (range != null) {
        final match = RegExp(r'^bytes=(\d+)-(\d*)$').firstMatch(range);
        if (match == null) {
          response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
          await response.close();
          return;
        }
        start = int.parse(match.group(1)!);
        final requestedEnd = match.group(2)!.isEmpty
            ? fileSize - 1
            : int.parse(match.group(2)!);
        end = math.min(end, requestedEnd);
        if (start >= fileSize || start > end) {
          response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
          await response.close();
          return;
        }
        partial = true;
        rangeRequests++;
      }

      final length = end - start + 1;
      response.statusCode = partial ? HttpStatus.partialContent : HttpStatus.ok;
      response.headers.contentLength = length;
      response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      if (partial) {
        response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $start-$end/$fileSize',
        );
      }
      // 先发出响应头，再计每个数据块的延迟，避免首块延迟被误认为 RTT。
      await response.flush();

      var sent = 0;
      while (sent < length) {
        await Future<void>.delayed(chunkDelay);
        final count = math.min(_ioChunkSize, length - sent);
        final absoluteStart = start + sent;
        final bytes = Uint8List(count);
        for (var i = 0; i < count; i++) {
          bytes[i] = _pattern[(absoluteStart + i) & 0xff];
        }
        response.add(bytes);
        await response.flush();
        sent += count;
        if (partial) responseBytes += count;
      }
      await response.close();
    } catch (_) {
      try {
        await response.close();
      } catch (_) {}
    }
  }
}
