import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/downloader.dart';
import 'package:inkfetch/core/models.dart';
import 'package:inkfetch/core/scheduler.dart';
import 'package:inkfetch/core/url_parser.dart';

void main() {
  test('单流任务从已落盘前缀发起 Range，而不是从头重下', () async {
    HttpOverrides.global = null;
    final payload = List<int>.generate(2 * 1024 * 1024 + 17, (i) => i % 241);
    final requestedStarts = <int>[];
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final response = request.response;
      final range = request.headers.value(HttpHeaders.rangeHeader);
      final start = range == null
          ? 0
          : int.parse(range.substring(6).split('-').first);
      requestedStarts.add(start);
      response.statusCode = start == 0
          ? HttpStatus.ok
          : HttpStatus.partialContent;
      if (start > 0) {
        response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $start-${payload.length - 1}/${payload.length}',
        );
      } else {
        response.headers.contentLength = payload.length;
      }
      response.add(payload.sublist(start));
      await response.close();
    });

    final parsed = parseGitHubUrl(
      'https://raw.githubusercontent.com/owner/repo/main/stream.bin',
    );
    final probe = SourceProbe(
      id: 'single',
      name: 'single',
      url: 'http://127.0.0.1:${server.port}/stream',
      lane: 'direct',
      status: ProbeStatus.noRange,
      httpStatus: 200,
      supportsRange: false,
      totalSize: payload.length,
      latencyMs: 1,
      speedBps: 1000,
      score: 1,
      maxConns: 1,
      experimental: false,
    );
    final plan = planThreads([probe], payload.length, 1);
    expect(plan.singleStream, isTrue);
    final report = ProbeReport(
      parsed: parsed,
      sources: [probe],
      testedCount: 1,
      usableCount: 1,
      rangeCount: 0,
      totalSize: payload.length,
      baselineHash: 'x',
      plan: plan,
      expectedSha256: null,
      probedMs: 1,
    );
    final dir = await Directory.systemTemp.createTemp(
      'inkfetch_single_resume_',
    );
    final dest = '${dir.path}/stream.bin';
    const prefixLength = 256 * 1024;
    await File(dest).writeAsBytes(payload.sublist(0, prefixLength));
    await File('$dest.octopart').writeAsString(
      jsonEncode({
        'version': 2,
        'url': parsed.normalized,
        'total': payload.length,
        'chunkSize': plan.chunkSize,
        'chunkCount': plan.chunkCount,
        'completed': const [],
        'ranges': [
          [0, prefixLength - 1],
        ],
      }),
    );

    final job = DownloadJob(
      taskId: 'single-resume',
      parsed: parsed,
      report: report,
      destPath: dest,
      maxConnections: 1,
      verifySha: true,
      onUpdate: (_) {},
    );

    final result = await job.run();
    expect(result.success, isTrue, reason: result.error);
    expect(await File(dest).readAsBytes(), orderedEquals(payload));
    expect(result.sha256, sha256.convert(payload).toString());
    expect(requestedStarts, [prefixLength]);
    expect(await File('$dest.octopart').exists(), isFalse);
    await server.close(force: true);
    await dir.delete(recursive: true);
  }, timeout: const Timeout(Duration(seconds: 45)));
}
