// 手动性能对照工具，不在默认 `flutter test` 的 test/ 目录中。
//
// 运行：
//   flutter test tool/download_benchmark_test.dart --reporter expanded \
//     --dart-define=INKFETCH_HAS_METRICS=true
//
// 仅测量本机 loopback、固定 64KiB/20ms 延迟、两个等价 Range 源、8 连接场景。
// 结果不能代表公网、真实镜像、物理磁盘或旧版本整体体验。
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/downloader.dart';
import 'package:inkfetch/core/models.dart';
import 'package:inkfetch/core/scheduler.dart';
import 'package:inkfetch/core/url_parser.dart';

const _fileSize = 64 * 1024 * 1024;
const _chunkSize = 64 * 1024;
const _chunkDelay = Duration(milliseconds: 20);
const _hasMetrics = bool.fromEnvironment('INKFETCH_HAS_METRICS');

void main() {
  test('manual loopback download benchmark', () async {
    final requests = <String, int>{'count': 0};
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) => _serve(request, requests));
    final baseUrl = 'http://127.0.0.1:${server.port}/bench.bin';
    final dir = await Directory.systemTemp.createTemp('inkfetch_perf_');

    try {
      await _download(
        baseUrl: baseUrl,
        dir: dir,
        requests: requests,
        label: 'warmup',
        fileSize: 8 * 1024 * 1024,
      );
      final result = await _download(
        baseUrl: baseUrl,
        dir: dir,
        requests: requests,
        label: 'measured',
        fileSize: _fileSize,
      );
      // 单行 JSON，便于外部脚本提取；不输出 URL 查询参数或用户数据。
      stdout.writeln('BENCH_JSON ${result.join('|')}');
    } finally {
      await server.close(force: true);
      await dir.delete(recursive: true);
    }
  }, timeout: const Timeout(Duration(minutes: 10)));
}

Future<List<String>> _download({
  required String baseUrl,
  required Directory dir,
  required Map<String, int> requests,
  required String label,
  required int fileSize,
}) async {
  final parsed = parseGitHubUrl(
    'https://raw.githubusercontent.com/owner/repo/main/bench.bin',
  );
  SourceProbe source(String id) => SourceProbe(
    id: id,
    name: id,
    url: '$baseUrl?size=$fileSize',
    lane: 'proxy',
    status: ProbeStatus.healthy,
    httpStatus: 206,
    supportsRange: true,
    totalSize: fileSize,
    latencyMs: 1,
    speedBps: 4 * 1024 * 1024,
    score: 4 * 1024 * 1024,
    maxConns: 4,
    experimental: false,
  );
  final sources = [source('a'), source('b')];
  final plan = planThreads(sources, fileSize, 8);
  final report = ProbeReport(
    parsed: parsed,
    sources: sources,
    testedCount: 2,
    usableCount: 2,
    rangeCount: 2,
    totalSize: fileSize,
    baselineHash: 'benchmark',
    plan: plan,
    expectedSha256: null,
    probedMs: 1,
  );
  final dest =
      '${dir.path}/$label-${DateTime.now().microsecondsSinceEpoch}.bin';
  var events = 0;
  var firstEventMs = -1;
  final watch = Stopwatch()..start();
  final job = DownloadJob(
    taskId: label,
    parsed: parsed,
    report: report,
    destPath: dest,
    maxConnections: 8,
    verifySha: false,
    onUpdate: (_) {
      events++;
      if (firstEventMs < 0) firstEventMs = watch.elapsedMilliseconds;
    },
  );
  requests['count'] = 0;
  final dynamic result = await job.run();
  watch.stop();
  final file = File(dest);
  final actualLength = await file.length();
  if (!result.success || actualLength != fileSize) {
    throw StateError(
      '$label failed: success=${result.success}, cancelled=${result.cancelled}, '
      'error=${result.error}, length=$actualLength/$fileSize',
    );
  }
  await file.delete();
  final values = <String>[
    'label=$label',
    'wallMs=${watch.elapsedMilliseconds}',
    'engineMs=${result.elapsedMs}',
    'requests=${requests['count']}',
    'events=$events',
    'firstEventMs=$firstEventMs',
    'avgBps=${result.averageSpeedBps}',
    if (_hasMetrics)
      ...?(result.metrics as Map?)?.entries.map((e) => '${e.key}=${e.value}'),
  ];
  return values;
}

Future<void> _serve(HttpRequest request, Map<String, int> requests) async {
  final response = request.response;
  requests['count'] = (requests['count'] ?? 0) + 1;
  final fileSize =
      int.tryParse(request.uri.queryParameters['size'] ?? '') ?? _fileSize;
  try {
    var start = 0;
    var end = fileSize - 1;
    final range = request.headers.value(HttpHeaders.rangeHeader);
    if (range != null && range.startsWith('bytes=')) {
      final spec = range.substring(6).split(',').first;
      final dash = spec.indexOf('-');
      start = int.parse(spec.substring(0, dash));
      final requestedEnd = int.tryParse(spec.substring(dash + 1));
      if (requestedEnd != null) end = min(end, requestedEnd);
      response.statusCode = HttpStatus.partialContent;
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-$end/$fileSize',
      );
    } else {
      response.statusCode = HttpStatus.ok;
    }
    response.headers.contentLength = end - start + 1;
    final length = end - start + 1;
    final bytes = Uint8List(_chunkSize);
    for (var offset = 0; offset < length; offset += _chunkSize) {
      await Future<void>.delayed(_chunkDelay);
      final count = min(_chunkSize, length - offset);
      final begin = start + offset;
      for (var i = 0; i < count; i++) {
        bytes[i] = ((begin + i) * 31) & 0xff;
      }
      response.add(bytes.sublist(0, count));
      await response.flush();
    }
    await response.close();
  } catch (_) {
    try {
      await response.close();
    } catch (_) {}
  }
}
