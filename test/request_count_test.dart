import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/downloader.dart';
import 'package:inkfetch/core/models.dart';
import 'package:inkfetch/core/scheduler.dart';
import 'package:inkfetch/core/site_parser.dart';

/// 请求数的回归测试。
///
/// 症状：下载越到后面越慢。成因是分片被反复对半切——队列长度会被
/// 拆分本身喂满（取走一片、插回半片，长度不变），于是「队列比连接数
/// 短」这个条件几乎永远成立，每个分片都被切到几 KB。
///
/// 结果是 32MB 的文件能发出上千个请求：每个请求都要重新建连、重新
/// 付一次响应头往返，尾段全是碎请求，越到后面越慢。
///
/// 这里把「请求数」钉住：它必须与分片数同一量级，不能被拆分放大。
void main() {
  test('下载大文件时请求数与分片数同一量级，不会被拆分放大', () async {
    const size = 32 * 1024 * 1024;
    final payload = List<int>.generate(size, (i) => i % 251);

    var rangeRequests = 0;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final response = request.response;
      final header = request.headers.value(HttpHeaders.rangeHeader);
      if (header == null || !header.startsWith('bytes=')) {
        response.statusCode = HttpStatus.ok;
        response.headers.contentLength = payload.length;
        response.add(payload);
        await response.close();
        return;
      }
      rangeRequests++;
      final spec = header.substring(6);
      final dash = spec.indexOf('-');
      final start = int.parse(spec.substring(0, dash));
      final end = int.parse(spec.substring(dash + 1));
      final clamped = end < payload.length - 1 ? end : payload.length - 1;
      final body = payload.sublist(start, clamped + 1);
      response.statusCode = HttpStatus.partialContent;
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-$clamped/${payload.length}',
      );
      response.headers.contentLength = body.length;
      response.add(body);
      await response.close();
    });
    addTearDown(() => server.close(force: true));

    final url = 'http://127.0.0.1:${server.port}/f.bin';
    final parsed = parseSiteUrl(url);
    final probe = SourceProbe(
      id: 'local',
      name: '本地源',
      url: url,
      lane: 'official',
      status: ProbeStatus.healthy,
      httpStatus: 206,
      supportsRange: true,
      totalSize: size,
      latencyMs: 1,
      speedBps: 4 * 1024 * 1024,
      score: 100,
      maxConns: 8,
      experimental: false,
    );

    final plan = planThreads([probe], size, 16);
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
      plan: plan,
    );

    final dir = await Directory.systemTemp.createTemp('inkfetch_req_');
    addTearDown(() => dir.delete(recursive: true));
    final dest = '${dir.path}${Platform.pathSeparator}out.bin';

    final job = DownloadJob(
      taskId: 'req-count',
      parsed: parsed,
      report: report,
      destPath: dest,
      maxConnections: 16,
      verifySha: false,
      onUpdate: (_) {},
    );
    final result = await job.run();
    expect(result.success, isTrue, reason: result.error);
    expect(await File(dest).readAsBytes(), orderedEquals(payload));

    expect(
      rangeRequests,
      lessThanOrEqualTo(plan.chunkCount * 2 + 8),
      reason:
          '${plan.chunkCount} 个分片却发了 $rangeRequests 个请求，'
          '分片被拆得太碎了（请求开销会拖垮尾段）',
    );
  }, timeout: const Timeout(Duration(minutes: 3)));
}
