import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/downloader.dart';
import 'package:inkfetch/core/models.dart';
import 'package:inkfetch/core/site_parser.dart';

/// 尾段「源被误判成停滞」的回归测试。
///
/// 症状：下载到最后，所有源都被停用，界面上的速度掉到 0，
/// 最后那点数据只能由一条连接慢慢磨——越到后面越慢。
///
/// 成因有两层：
///
///   1. 尾段时分片不够分，闲着的源自然一个字节都传不出来。
///      「这一窗零字节」被当成「这个源停滞」，连续三个窗口就被停用，
///      于是收尾仅剩的帮手被自己关掉了。
///   2. 尾段的窗口吞吐已经不能代表「谁更快」——它只代表「谁分到了
///      多少活」。拿它去降权、停用源，同样会把尾段唯一的帮手关掉。
///
/// 这里用一个「只有一片、而且小到抢不动」的构造把两层都逼出来：
/// 分片剩不到 8KB 时抢尾拿不走它，空闲的源就真的全程闲着。
void main() {
  test('尾段不会把没活干的源停用，下载照样正常完成', () async {
    const size = 8192;
    final payload = List<int>.generate(size, (i) => i % 251);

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
      final spec = header.substring(6);
      final dash = spec.indexOf('-');
      final start = int.parse(spec.substring(0, dash));
      final end = min(int.parse(spec.substring(dash + 1)), payload.length - 1);
      final body = payload.sublist(start, end + 1);
      response.statusCode = HttpStatus.partialContent;
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-$end/${payload.length}',
      );
      response.headers.contentLength = body.length;
      // 慢到足以跨过三个观测窗口（1.5 秒一个）。
      const blockSize = 1024;
      for (var i = 0; i < body.length; i += blockSize) {
        response.add(body.sublist(i, min(i + blockSize, body.length)));
        await response.flush();
        await Future<void>.delayed(const Duration(milliseconds: 600));
      }
      await response.close();
    });
    addTearDown(() => server.close(force: true));

    final parsed = parseSiteUrl('http://127.0.0.1:${server.port}/f.bin');
    final url = 'http://127.0.0.1:${server.port}/f.bin';
    SourceProbe probe(String id) => SourceProbe(
      id: id,
      name: id,
      url: url,
      lane: 'proxy',
      status: ProbeStatus.healthy,
      httpStatus: 206,
      supportsRange: true,
      totalSize: size,
      latencyMs: 5,
      speedBps: 1024 * 1024,
      score: 1024 * 1024,
      maxConns: 2,
      experimental: false,
    );
    final sources = [probe('a'), probe('b'), probe('c'), probe('d')];

    final report = ProbeReport(
      parsed: parsed,
      sources: sources,
      testedCount: sources.length,
      usableCount: sources.length,
      rangeCount: sources.length,
      totalSize: size,
      baselineHash: null,
      expectedSha256: null,
      probedMs: 1,
      plan: ThreadPlan(
        totalConnections: 4,
        chunkSize: size,
        chunkCount: 1,
        sites: [
          for (final s in sources)
            SiteAllocation(
              id: s.id,
              name: s.name,
              url: s.url,
              lane: s.lane,
              connections: 1,
              score: 100,
              speedBps: 1024 * 1024,
              maxConns: 2,
            ),
        ],
        singleStream: false,
        reason: '测试用',
      ),
    );

    final dir = await Directory.systemTemp.createTemp('inkfetch_tail_src_');
    addTearDown(() => dir.delete(recursive: true));
    final dest = '${dir.path}${Platform.pathSeparator}out.bin';

    var everDisabled = false;
    final job = DownloadJob(
      taskId: 'tail-src',
      parsed: parsed,
      report: report,
      destPath: dest,
      maxConnections: 4,
      verifySha: false,
      onUpdate: (snapshot) {
        if (snapshot.sites.any((s) => s.disabled)) everDisabled = true;
      },
    );

    final result = await job.run();
    expect(result.success, isTrue, reason: result.error);
    expect(await File(dest).readAsBytes(), orderedEquals(payload));
    expect(
      everDisabled,
      isFalse,
      reason: '没有活干的源只是闲着，不该被判成停滞源停用',
    );
  }, timeout: const Timeout(Duration(minutes: 2)));
}
