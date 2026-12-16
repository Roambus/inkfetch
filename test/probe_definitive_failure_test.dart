import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/models.dart';
import 'package:inkfetch/core/probe.dart';

/// 404 资产的实测回归：镜像之间状态码并不一致（一部分 404、一部分
/// 403/502、官方源直接连不上），旧规则要求「全员同一个状态码」，
/// 结果只能把整段预算耗完再报一句含糊的「没有可用下载源」。
void main() {
  late HttpServer server;

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      request.response.statusCode = HttpStatus.notFound;
      await request.response.close();
    });
  });

  tearDown(() async {
    await server.close(force: true);
  });

  ParsedUrl parsed() => ParsedUrl(
    original: 'https://github.com/a/b/releases/download/v1/x.bin',
    normalized: 'https://github.com/a/b/releases/download/v1/x.bin',
    kind: UrlKind.generic,
    filename: 'x.bin',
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

  test('多数源回 404 时立刻判定文件不存在，不必等预算耗尽', () async {
    final watch = Stopwatch()..start();
    await expectLater(
      probeSources(
        parsed(),
        const ProbeOptions(timeout: Duration(seconds: 5), concurrency: 4),
        candidatesOverrideForTest: [
          for (final id in ['a', 'b', 'c', 'd', 'e']) candidate(id),
        ],
      ),
      throwsA(
        isA<ProbeFailure>().having(
          (error) => error.message,
          'message',
          contains('404'),
        ),
      ),
    );
    watch.stop();
    // 五个源全是快速 404，够票就该走人；留一点余量给慢机器。
    expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
  });

  test('只有零星 404 时不早停，交给正常流程继续找源', () async {
    // 只给两个源：票数不到阈值，不该被当成「文件不存在」。
    final results = await probeSources(
      parsed(),
      const ProbeOptions(timeout: Duration(seconds: 2), concurrency: 2),
      candidatesOverrideForTest: [candidate('a'), candidate('b')],
    );
    expect(results.sources.every((s) => !s.usable), isTrue);
    expect(results.sources.first.httpStatus, HttpStatus.notFound);
  });
}
