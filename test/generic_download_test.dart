import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/downloader.dart';
import 'package:inkfetch/core/models.dart';
import 'package:inkfetch/core/probe.dart';
import 'package:inkfetch/core/site_parser.dart';

/// 通用直链（任意站点）的端到端下载。
///
/// 这条链路以前是断的：`parseSiteUrl` 遇到未知域名直接抛「暂不支持该域名」。
/// 现在任意 http(s) 直链会解析成 [UrlKind.generic]，由单个「直连」源承载，
/// 只要对方支持 Range 就能多线程分片下载。
///
/// 这里用真实的本地 HTTP 服务跑完整链路
/// （解析 → 探测 → 线程规划 → 分片下载 → 落盘校验），
/// 因为这一层最容易被「单元测试都对、接起来不通」绕过。
void main() {
  group('通用直链下载', () {
    test('任意站点支持 Range 时走多线程并下出正确文件', () async {
      const size = 4 * 1024 * 1024;
      final payload = _pseudoRandom(size);
      final smallerRanges = <(int, int)>[];
      final server = await _serveRanged(
        payload,
        onRange: (start, end) {
          if (end - start + 1 < size) smallerRanges.add((start, end));
        },
      );
      addTearDown(() => server.close(force: true));

      final url = 'http://127.0.0.1:${server.port}/files/archive.bin?token=abc';
      final parsed = parseSiteUrl(url);

      // 解析层：不该再拒绝未知域名。
      expect(parsed.kind, UrlKind.generic);
      expect(parsed.site, SiteKind.other);
      // 查询参数不能进文件名，否则落盘会变成 archive.bin?token=abc。
      expect(parsed.filename, 'archive.bin');

      final report = await probeSources(
        parsed,
        const ProbeOptions(maxTotalConnections: 8),
      );
      expect(report.totalSize, size);
      expect(report.rangeCount, greaterThan(0));
      // 单源也要吃满连接——generic 的全部价值就在这里。
      expect(report.plan.singleStream, isFalse);
      expect(report.plan.totalConnections, greaterThan(1));

      final tmp = await Directory.systemTemp.createTemp('inkfetch_generic_');
      addTearDown(() => tmp.delete(recursive: true));
      final dest = '${tmp.path}${Platform.pathSeparator}out.bin';

      final job = DownloadJob(
        taskId: 'generic',
        parsed: parsed,
        report: report,
        destPath: dest,
        maxConnections: 8,
        verifySha: false,
        onUpdate: (_) {},
      );
      final result = await job.run();

      expect(result.success, isTrue, reason: result.error);
      expect(await File(dest).readAsBytes(), orderedEquals(payload));
      // 确实分片了，而不是悄悄退回单流。
      expect(smallerRanges, isNotEmpty);
    });

    test('源不支持 Range 时自动退回单流，仍然下出正确文件', () async {
      const size = 512 * 1024;
      final payload = _pseudoRandom(size);
      // 忽略 Range、永远返回 200 + 全量。
      final server = await _serveNoRange(payload);
      addTearDown(() => server.close(force: true));

      final parsed = parseSiteUrl('http://127.0.0.1:${server.port}/plain.bin');
      expect(parsed.kind, UrlKind.generic);

      final report = await probeSources(
        parsed,
        const ProbeOptions(maxTotalConnections: 8),
      );
      // 不支持 Range 的单源必须走单流，这是已有的兜底路径。
      expect(report.plan.singleStream, isTrue);

      final tmp = await Directory.systemTemp.createTemp('inkfetch_generic_');
      addTearDown(() => tmp.delete(recursive: true));
      final dest = '${tmp.path}${Platform.pathSeparator}out.bin';

      final job = DownloadJob(
        taskId: 'generic-norange',
        parsed: parsed,
        report: report,
        destPath: dest,
        maxConnections: 8,
        verifySha: false,
        onUpdate: (_) {},
      );
      final result = await job.run();

      expect(result.success, isTrue, reason: result.error);
      expect(await File(dest).readAsBytes(), orderedEquals(payload));
    });

    test('非 http(s) 协议在解析阶段就被拒，不会走到网络层', () async {
      expect(
        () => parseSiteUrl('ftp://example.com/a.bin'),
        throwsA(isA<UrlParseException>()),
      );
      expect(
        () => parseSiteUrl('file:///etc/passwd'),
        throwsA(isA<UrlParseException>()),
      );
    });
  });
}

Uint8List _pseudoRandom(int size) {
  final data = Uint8List(size);
  final rng = math.Random(42);
  for (var i = 0; i < size; i++) {
    data[i] = rng.nextInt(256);
  }
  return data;
}

/// 支持 Range 的本地服务。
Future<HttpServer> _serveRanged(
  Uint8List payload, {
  void Function(int start, int end)? onRange,
}) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((request) {
    try {
      final range = request.headers.value(HttpHeaders.rangeHeader);
      if (range == null) {
        request.response.statusCode = HttpStatus.ok;
        request.response.headers.contentLength = payload.length;
        request.response.add(payload);
      } else {
        final match = RegExp(r'bytes=(\d+)-(\d+)').firstMatch(range);
        if (match == null) {
          request.response.statusCode = HttpStatus.badRequest;
        } else {
          final start = int.parse(match.group(1)!);
          final end = int.parse(match.group(2)!);
          onRange?.call(start, end);
          request.response.statusCode = HttpStatus.partialContent;
          request.response.headers.set(
            HttpHeaders.contentRangeHeader,
            'bytes $start-$end/${payload.length}',
          );
          request.response.headers.contentLength = end - start + 1;
          request.response.add(payload.sublist(start, end + 1));
        }
      }
    } catch (_) {
      request.response.statusCode = 500;
    } finally {
      unawaited(request.response.close().catchError((_) {}));
    }
  });
  return server;
}

/// 忽略 Range 的本地服务：永远 200 + 全量。
Future<HttpServer> _serveNoRange(Uint8List payload) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((request) {
    try {
      request.response.statusCode = HttpStatus.ok;
      request.response.headers.contentLength = payload.length;
      request.response.add(payload);
    } catch (_) {
      request.response.statusCode = 500;
    } finally {
      unawaited(request.response.close().catchError((_) {}));
    }
  });
  return server;
}
