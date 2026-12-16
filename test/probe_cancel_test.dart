import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/downloader.dart';
import 'package:inkfetch/core/models.dart';
import 'package:inkfetch/core/probe.dart';

void main() {
  late HttpServer server;
  var slowBatchRequests = 0;

  setUp(() async {
    slowBatchRequests = 0;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      if (request.uri.path == '/slow.bin' &&
          request.headers.value(HttpHeaders.rangeHeader) == 'bytes=0-4095') {
        slowBatchRequests++;
      }
      // 不立即响应；取消时 client.close(force) 会断开请求。
      request.response.headers.contentLength = 1024;
      await Future<void>.delayed(const Duration(seconds: 5));
      try {
        request.response.add(const [0]);
        await request.response.close();
      } catch (_) {}
    });
  });

  tearDown(() async {
    await server.close(force: true);
  });

  ParsedUrl parsed() => ParsedUrl(
    original: 'http://127.0.0.1:${server.port}/a.bin',
    normalized: 'http://127.0.0.1:${server.port}/a.bin',
    kind: UrlKind.generic,
    filename: 'a.bin',
  );

  SourceCandidate candidate(String id) => SourceCandidate(
    id: id,
    name: id,
    url: 'http://127.0.0.1:${server.port}/$id.bin',
    lane: 'test',
    maxConns: 1,
    priority: 10,
    experimental: false,
  );

  test('取消候选池补测后快速结束且不返回迟到结果', () async {
    final token = ProbeCancelToken();
    final results = <SourceProbe>[];
    final future = probeCandidateBatch(
      [candidate('a'), candidate('b'), candidate('c')],
      parsed(),
      const ProbeOptions(timeout: Duration(seconds: 8), concurrency: 1),
      cancelToken: token,
    );
    // 等第一个请求真正到达服务器后再取消。
    await Future<void>.delayed(const Duration(milliseconds: 250));
    token.cancel();
    await expectLater(future, throwsA(isA<ProbeCancelled>()));
    expect(results, isEmpty);
    // 重复取消必须安全。
    token.cancel();
  });

  test('单个快源就绪后首文件请求不等待慢候选超时', () async {
    final earlyServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    const total = 256 * 1024;
    final earlyBytes = Uint8List.fromList(List.generate(total, (i) => i % 251));
    final firstFileRequest = Completer<Duration>();
    final downloadWatch = Stopwatch();
    var downloadPhase = false;
    earlyServer.listen((request) async {
      final response = request.response;
      final range = request.headers.value(HttpHeaders.rangeHeader);
      final isProbeRange = range == 'bytes=0-0' || range == 'bytes=0-4095';
      if (downloadPhase && !isProbeRange && !firstFileRequest.isCompleted) {
        downloadWatch.stop();
        firstFileRequest.complete(downloadWatch.elapsed);
      }
      var start = 0;
      var end = total - 1;
      if (range != null && range.startsWith('bytes=')) {
        final parts = range.substring(6).split('-');
        start = int.parse(parts[0]);
        final requestedEnd = int.tryParse(parts[1]);
        if (requestedEnd != null && requestedEnd < end) end = requestedEnd;
        response.statusCode = HttpStatus.partialContent;
        response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $start-$end/$total',
        );
      }
      final length = end - start + 1;
      response.headers.contentLength = length;
      response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      final bytes = Uint8List(length);
      for (var i = 0; i < length; i++) {
        bytes[i] = earlyBytes[(start + i) % earlyBytes.length];
      }
      response.add(bytes);
      await response.close();
    });
    addTearDown(() => earlyServer.close(force: true));

    SourceCandidate early(String id, int port) => SourceCandidate(
      id: id,
      name: id,
      url: 'http://127.0.0.1:$port/$id.bin',
      lane: 'test',
      maxConns: 1,
      priority: 10,
      experimental: false,
    );
    final slow = candidate('slow');
    final watch = Stopwatch()..start();
    final report = await probeSources(
      parsed(),
      const ProbeOptions(
        timeout: Duration(seconds: 20),
        concurrency: 3,
        probeBytes: 4096,
      ),
      candidatesOverrideForTest: [early('fast-a', earlyServer.port), slow],
    ).timeout(const Duration(seconds: 10));
    watch.stop();
    expect(watch.elapsed, lessThan(const Duration(seconds: 10)));
    expect(
      report.sources.where((s) => s.status == ProbeStatus.healthy),
      hasLength(1),
    );
    expect(report.sources.any((s) => s.id == 'slow'), isFalse);
    expect(slowBatchRequests, 1);

    final temp = Directory.systemTemp.createTempSync('inkfetch-early-start-');
    final destination = File('${temp.path}/a.bin');
    DownloadJob? job;
    Future<DownloadResult>? run;
    try {
      downloadPhase = true;
      downloadWatch.start();
      job = DownloadJob(
        taskId: 'early-start',
        parsed: parsed(),
        report: report,
        destPath: destination.path,
        maxConnections: 4,
        verifySha: false,
        onUpdate: (_) {},
        availableSpaceQuery: (_) async => 1024 * 1024 * 1024,
      );
      run = job.run();
      final firstRequestMs = await firstFileRequest.future.timeout(
        const Duration(seconds: 10),
      );
      expect(firstRequestMs, lessThan(const Duration(seconds: 10)));
      final result = await run.timeout(const Duration(seconds: 10));
      expect(result.success, isTrue, reason: result.error);
      expect(await destination.length(), total);
    } finally {
      job?.cancel();
      if (run != null) await run;
      if (temp.existsSync()) temp.deleteSync(recursive: true);
    }
  });

  test('首批无可用源时仍用长超时保守重试并成功', () async {
    final retryServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => retryServer.close(force: true));
    const total = 1024 * 1024;
    final payload = Uint8List.fromList(List.generate(4096, (i) => i % 251));
    var batchRequests = 0;
    retryServer.listen((request) async {
      final response = request.response;
      final range = request.headers.value(HttpHeaders.rangeHeader);
      if (range == 'bytes=0-0') {
        response.statusCode = HttpStatus.partialContent;
        response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes 0-0/$total',
        );
        response.headers.contentLength = 1;
        response.add(const [1]);
        await response.close();
        return;
      }
      if (range != 'bytes=0-4095') {
        response.statusCode = HttpStatus.notFound;
        await response.close();
        return;
      }
      batchRequests++;
      response.statusCode = HttpStatus.partialContent;
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes 0-4095/$total',
      );
      response.headers.contentLength = payload.length;
      response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      if (batchRequests == 1) {
        // 响应头及时到达但正文停滞，确保走的是首批读取超时，而非连接拒绝。
        await response.flush();
        await Future<void>.delayed(const Duration(seconds: 10));
      }
      response.add(payload);
      await response.close();
    });
    final candidate = SourceCandidate(
      id: 'slow-first-then-ok',
      name: 'slow-first-then-ok',
      url: 'http://127.0.0.1:${retryServer.port}/retry.bin',
      lane: 'test',
      maxConns: 1,
      priority: 10,
      experimental: false,
    );
    final watch = Stopwatch()..start();
    final report = await probeSources(
      parsed(),
      const ProbeOptions(
        timeout: Duration(seconds: 6),
        concurrency: 1,
        probeBytes: 4096,
      ),
      candidatesOverrideForTest: [candidate],
    ).timeout(const Duration(seconds: 12));
    watch.stop();
    expect(batchRequests, 2);
    expect(watch.elapsed, greaterThanOrEqualTo(const Duration(seconds: 3)));
    expect(watch.elapsed, lessThan(const Duration(seconds: 10)));
    expect(report.sources.single.status, ProbeStatus.healthy);
    expect(report.totalSize, total);
  });

  test('已取消的会话不再发起网络请求', () async {
    final token = ProbeCancelToken()..cancel();
    await expectLater(
      probeCandidateBatch(
        [candidate('a')],
        parsed(),
        const ProbeOptions(),
        cancelToken: token,
      ),
      throwsA(isA<ProbeCancelled>()),
    );
  });
}
