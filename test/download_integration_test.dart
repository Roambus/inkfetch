import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/downloader.dart';
import 'package:inkfetch/core/models.dart';
import 'package:inkfetch/core/request_coordinator.dart';
import 'package:inkfetch/core/resume_store.dart';
import 'package:inkfetch/core/scheduler.dart';
import 'package:inkfetch/core/url_parser.dart';

SourceProbe _probe(String id, String url, int size, {bool range = true}) {
  return SourceProbe(
    id: id,
    name: id,
    url: url,
    lane: 'proxy',
    status: range ? ProbeStatus.healthy : ProbeStatus.noRange,
    httpStatus: range ? 206 : 200,
    supportsRange: range,
    totalSize: size,
    latencyMs: 5,
    speedBps: 4000000,
    score: 4000000,
    maxConns: 4,
    experimental: false,
  );
}

class _BlockingResumeStore extends FileResumeStore {
  final entered = Completer<void>();
  final release = Completer<void>();

  @override
  Future<void> remove(String destPath) async {
    if (!entered.isCompleted) entered.complete();
    await release.future;
    return super.remove(destPath);
  }
}

void main() {
  late HttpServer server;
  late String baseUrl;
  final payload = List<int>.generate(3 * 1024 * 1024 + 137, (i) => i % 251);

  setUp(() async {
    sharedRequestCoordinator.clear();
    HttpOverrides.global = null;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    baseUrl = 'http://127.0.0.1:${server.port}';
    server.listen((request) async {
      final response = request.response;
      switch (request.uri.path) {
        case '/file':
          final header = request.headers.value(HttpHeaders.rangeHeader);
          if (header != null && header.startsWith('bytes=')) {
            final spec = header.substring(6);
            final dash = spec.indexOf('-');
            final start = int.parse(spec.substring(0, dash));
            final end = int.parse(spec.substring(dash + 1));
            final length = payload.length;
            final clampedEnd = min(end, length - 1);
            final body = payload.sublist(start, clampedEnd + 1);
            response.statusCode = HttpStatus.partialContent;
            response.headers.set(
              HttpHeaders.contentRangeHeader,
              'bytes $start-$clampedEnd/$length',
            );
            response.headers.contentLength = body.length;
            response.add(body);
          } else {
            response.statusCode = HttpStatus.ok;
            response.headers.contentLength = payload.length;
            response.add(payload);
          }
          break;
        case '/no-range':
          response.statusCode = HttpStatus.ok;
          response.headers.contentLength = payload.length;
          response.add(payload);
          break;
        case '/rate-limited':
          response.statusCode = HttpStatus.tooManyRequests;
          response.headers.set(HttpHeaders.retryAfterHeader, '120');
          response.write('rate limited');
          break;
        default:
          response.statusCode = HttpStatus.notFound;
          response.write('not found');
      }
      await response.close();
    });
  });

  tearDown(() async {
    sharedRequestCoordinator.clear();
    await server.close(force: true);
  });

  test('Content-Range 解析', () {
    final parsed = parseContentRange('bytes 0-1023/1048576');
    expect(parsed, isNotNull);
    expect(parsed!.$1, 0);
    expect(parsed.$2, 1023);
    expect(parsed.$3, 1048576);
    expect(parseContentRange('bytes 5-9/*'), (5, 9, null));
    expect(parseContentRange('invalid'), isNull);
  });

  test('多源多线程分片下载与 SHA-256 校验', () async {
    final parsed = parseGitHubUrl(
      'https://raw.githubusercontent.com/owner/repo/main/big.bin',
    );
    final sources = [
      _probe('a', '$baseUrl/file', payload.length),
      _probe('b', '$baseUrl/file', payload.length),
    ];
    final plan = planThreads(sources, payload.length, 4);
    expect(plan.singleStream, isFalse);
    final report = ProbeReport(
      parsed: parsed,
      sources: sources,
      testedCount: 2,
      usableCount: 2,
      rangeCount: 2,
      totalSize: payload.length,
      baselineHash: 'x',
      plan: plan,
      expectedSha256: sha256.convert(payload).toString(),
      probedMs: 10,
    );

    final dir = await Directory.systemTemp.createTemp('inkfetch_it_');
    final dest = '${dir.path}/big.bin';
    final snapshots = <DownloadSnapshot>[];
    final job = DownloadJob(
      taskId: 'test',
      parsed: parsed,
      report: report,
      destPath: dest,
      maxConnections: 8,
      verifySha: true,
      onUpdate: snapshots.add,
    );

    final result = await job.run();
    expect(result.success, isTrue);
    expect(result.sha256, sha256.convert(payload).toString());
    expect(result.total, payload.length);
    final bytes = await File(dest).readAsBytes();
    expect(bytes.length, payload.length);
    expect(bytes, orderedEquals(payload));
    expect(snapshots.last.phase, DownloadPhase.completed);
    expect(snapshots.last.progress, 1.0);
    await dir.delete(recursive: true);
  });

  group('下载前空间预检', () {
    test('空间不足时在下载前失败且不发请求', () async {
      final parsed = parseGitHubUrl(
        'https://raw.githubusercontent.com/owner/repo/main/space.bin',
      );
      final sources = [_probe('a', '$baseUrl/file', payload.length)];
      final plan = planThreads(sources, payload.length, 2);
      final report = ProbeReport(
        parsed: parsed,
        sources: sources,
        testedCount: 1,
        usableCount: 1,
        rangeCount: 1,
        totalSize: payload.length,
        baselineHash: 'x',
        plan: plan,
        expectedSha256: null,
        probedMs: 1,
      );
      final dir = await Directory.systemTemp.createTemp('inkfetch-space-');
      try {
        var queries = 0;
        final job = DownloadJob(
          taskId: 'space-test',
          parsed: parsed,
          report: report,
          destPath: '${dir.path}/space.bin',
          maxConnections: 2,
          verifySha: false,
          onUpdate: (_) {},
          availableSpaceQuery: (_) async {
            queries++;
            return 1024;
          },
        );
        final result = await job.run();
        expect(result.success, isFalse);
        expect(result.error, contains('存储空间不足'));
        expect(queries, 1);
        expect(await File('${dir.path}/space.bin').exists(), isFalse);
      } finally {
        await dir.delete(recursive: true);
      }
    });
  });

  test('长 Retry-After 退避期间取消能立即结束', () async {
    final parsed = parseGitHubUrl(
      'https://raw.githubusercontent.com/owner/repo/main/rate-limited.bin',
    );
    final sources = [_probe('rate', '$baseUrl/rate-limited', payload.length)];
    final report = ProbeReport(
      parsed: parsed,
      sources: sources,
      testedCount: 1,
      usableCount: 1,
      rangeCount: 1,
      totalSize: payload.length,
      baselineHash: 'x',
      plan: planThreads(sources, payload.length, 2),
      expectedSha256: null,
      probedMs: 1,
    );
    final dir = await Directory.systemTemp.createTemp('inkfetch-retry-cancel-');
    final job = DownloadJob(
      taskId: 'retry-cancel',
      parsed: parsed,
      report: report,
      destPath: '${dir.path}/rate-limited.bin',
      maxConnections: 1,
      verifySha: false,
      onUpdate: (_) {},
    );

    final running = job.run();
    await Future<void>.delayed(const Duration(milliseconds: 500));
    job.cancel();
    final result = await running.timeout(const Duration(seconds: 2));

    expect(result.cancelled, isTrue);
    expect(result.success, isFalse);
    await dir.delete(recursive: true);
  });

  group('SHA 终态安全', () {
    late Directory dir;
    late String dest;
    late ParsedUrl parsed;
    late ProbeReport report;

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('inkfetch-sha-state-');
      dest = '${dir.path}/verified.bin';
      parsed = parseGitHubUrl(
        'https://raw.githubusercontent.com/owner/repo/main/verified.bin',
      );
      final sources = [_probe('a', '$baseUrl/file', payload.length)];
      final plan = planThreads(sources, payload.length, 4);
      report = ProbeReport(
        parsed: parsed,
        sources: sources,
        testedCount: 1,
        usableCount: 1,
        rangeCount: 1,
        totalSize: payload.length,
        baselineHash: 'x',
        plan: plan,
        expectedSha256: '0' * 64,
        probedMs: 1,
      );
    });

    tearDown(() => dir.delete(recursive: true));

    DownloadJob createJob(DownloadVerifier verifier) => DownloadJob(
      taskId: 'sha-test',
      parsed: parsed,
      report: report,
      destPath: dest,
      maxConnections: 2,
      verifySha: true,
      onUpdate: (_) {},
      verifierOverride: verifier,
    );

    test('校验读取异常不会作为空 hash 成功，也不移动完整文件', () async {
      final job = createJob((
        path, {
        required onProgress,
        required onCancelReady,
      }) async {
        throw const FileSystemException('read failed');
      });
      final result = await job.run();
      expect(result.success, isFalse);
      expect(result.shaMismatch, isFalse);
      expect(result.isolatedPath, isNull);
      expect(result.error, contains('校验文件失败'));
      expect(await File(dest).length(), payload.length);
      expect(await File('$dest.octopart').exists(), isFalse);
    });

    test('hash 不匹配时移动到唯一 invalid 文件且不保留正式目标', () async {
      final actual = sha256.convert(payload).toString();
      final job = createJob(
        (path, {required onProgress, required onCancelReady}) async => actual,
      );
      final result = await job.run();
      expect(result.success, isFalse);
      expect(result.shaMismatch, isTrue);
      expect(result.isolatedPath, isNotNull);
      expect(result.isolatedPath, contains('.invalid-'));
      expect(await File(dest).exists(), isFalse);
      expect(await File(result.isolatedPath!).readAsBytes(), payload);
      expect(await File('$dest.octopart').exists(), isFalse);
    });

    test('校验中取消保留完整文件并明确标记跳过', () async {
      late DownloadJob job;
      job = createJob((
        path, {
        required onProgress,
        required onCancelReady,
      }) async {
        onCancelReady(job.cancelVerification);
        await Future<void>.delayed(Duration.zero);
        throw verificationCancelledException();
      });
      final result = await job.run();
      expect(result.success, isTrue);
      expect(result.verificationSkipped, isTrue);
      expect(result.shaVerified, isFalse);
      expect(result.error, contains('已跳过 SHA-256'));
      expect(await File(dest).readAsBytes(), payload);
      expect(await File('$dest.octopart').exists(), isFalse);
    });

    test('哈希返回后删除断点等待期间取消不会发出 completed', () async {
      final resume = _BlockingResumeStore();
      final phases = <DownloadPhase>[];
      final job = DownloadJob(
        taskId: 'sha-final-cancel',
        parsed: parsed,
        report: report,
        destPath: dest,
        maxConnections: 2,
        verifySha: true,
        resumeStore: resume,
        onUpdate: (snapshot) => phases.add(snapshot.phase),
        verifierOverride: (
          path, {
          required onProgress,
          required onCancelReady,
        }) async => '0' * 64,
      );

      final running = job.run();
      await resume.entered.future.timeout(const Duration(seconds: 20));
      job.cancel();
      resume.release.complete();
      final result = await running.timeout(const Duration(seconds: 5));

      expect(result.cancelled, isTrue);
      expect(result.success, isFalse);
      expect(phases, isNot(contains(DownloadPhase.completed)));
      expect(await File(dest).length(), payload.length);
    });

    test('跳过校验后的断点删除等待中取消不会完成', () async {
      final resume = _BlockingResumeStore();
      late DownloadJob job;
      job = DownloadJob(
        taskId: 'sha-skip-final-cancel',
        parsed: parsed,
        report: report,
        destPath: dest,
        maxConnections: 2,
        verifySha: true,
        resumeStore: resume,
        onUpdate: (_) {},
        verifierOverride:
            (path, {required onProgress, required onCancelReady}) async {
              onCancelReady(job.cancelVerification);
              await Future<void>.delayed(Duration.zero);
              throw verificationCancelledException();
            },
      );

      final running = job.run();
      await resume.entered.future.timeout(const Duration(seconds: 20));
      job.cancel();
      resume.release.complete();
      final result = await running.timeout(const Duration(seconds: 5));

      expect(result.cancelled, isTrue);
      expect(result.success, isFalse);
      expect(result.verificationSkipped, isFalse);
      expect(await File(dest).length(), payload.length);
    });

    test('mismatch 隔离前的断点删除等待中取消不会移动文件', () async {
      final resume = _BlockingResumeStore();
      final job = DownloadJob(
        taskId: 'sha-mismatch-final-cancel',
        parsed: parsed,
        report: report,
        destPath: dest,
        maxConnections: 2,
        verifySha: true,
        resumeStore: resume,
        onUpdate: (_) {},
        verifierOverride: (
          path, {
          required onProgress,
          required onCancelReady,
        }) async => '0' * 64,
      );

      final running = job.run();
      await resume.entered.future.timeout(const Duration(seconds: 20));
      job.cancel();
      resume.release.complete();
      final result = await running.timeout(const Duration(seconds: 5));

      expect(result.cancelled, isTrue);
      expect(result.success, isFalse);
      expect(result.shaMismatch, isFalse);
      expect(result.isolatedPath, isNull);
      expect(await File(dest).length(), payload.length);
    });

    test('校验中取消整个任务返回 cancelled 而非完成', () async {
      late DownloadJob job;
      job = createJob((
        path, {
        required onProgress,
        required onCancelReady,
      }) async {
        onCancelReady(() {});
        job.cancel();
        throw verificationCancelledException();
      });

      final result = await job.run();

      expect(result.success, isFalse);
      expect(result.cancelled, isTrue);
      expect(result.verificationSkipped, isFalse);
      expect(result.isolatedPath, isNull);
      expect(await File(dest).readAsBytes(), payload);
    });
  });

  test('无 Range 时回退单流下载', () async {
    final parsed = parseGitHubUrl(
      'https://raw.githubusercontent.com/owner/repo/main/single.bin',
    );
    final sources = [
      _probe('single', '$baseUrl/no-range', payload.length, range: false),
    ];
    final plan = planThreads(sources, payload.length, 4);
    final report = ProbeReport(
      parsed: parsed,
      sources: sources,
      testedCount: 1,
      usableCount: 1,
      rangeCount: 0,
      totalSize: payload.length,
      baselineHash: 'x',
      plan: plan,
      expectedSha256: null,
      probedMs: 10,
    );
    final dir = await Directory.systemTemp.createTemp('inkfetch_single_');
    final dest = '${dir.path}/single.bin';
    final job = DownloadJob(
      taskId: 'single',
      parsed: parsed,
      report: report,
      destPath: dest,
      maxConnections: 4,
      verifySha: false,
      onUpdate: (_) {},
    );
    final result = await job.run();
    expect(result.success, isTrue);
    final bytes = await File(dest).readAsBytes();
    expect(bytes, orderedEquals(payload));
    await dir.delete(recursive: true);
  });

  test('分片源返回 200 时不会被误用', () async {
    final parsed = parseGitHubUrl(
      'https://raw.githubusercontent.com/owner/repo/main/big.bin',
    );
    final sources = [
      _probe('a', '$baseUrl/file', payload.length),
      _probe('bad', '$baseUrl/no-range', payload.length),
    ];
    final report = ProbeReport(
      parsed: parsed,
      sources: sources,
      testedCount: 2,
      usableCount: 2,
      rangeCount: 2,
      totalSize: payload.length,
      baselineHash: 'x',
      plan: planThreads(sources, payload.length, 4),
      expectedSha256: null,
      probedMs: 10,
    );
    final dir = await Directory.systemTemp.createTemp('inkfetch_bad_');
    final dest = '${dir.path}/mix.bin';
    final job = DownloadJob(
      taskId: 'mix',
      parsed: parsed,
      report: report,
      destPath: dest,
      maxConnections: 8,
      verifySha: false,
      onUpdate: (_) {},
    );
    final result = await job.run();
    expect(result.success, isTrue);
    final bytes = await File(dest).readAsBytes();
    expect(bytes, orderedEquals(payload));
    await dir.delete(recursive: true);
  });

  test('响应体错误时能检测出不完整文件', () async {
    final dir = await Directory.systemTemp.createTemp('inkfetch_err_');
    final dest = '${dir.path}/missing.bin';
    final parsed = parseGitHubUrl(
      'https://raw.githubusercontent.com/owner/repo/main/big.bin',
    );
    final sources = [_probe('a', '$baseUrl/missing', payload.length)];
    final report = ProbeReport(
      parsed: parsed,
      sources: sources,
      testedCount: 1,
      usableCount: 1,
      rangeCount: 1,
      totalSize: payload.length,
      baselineHash: 'x',
      plan: planThreads(sources, payload.length, 4),
      expectedSha256: null,
      probedMs: 10,
    );
    final job = DownloadJob(
      taskId: 'fail',
      parsed: parsed,
      report: report,
      destPath: dest,
      maxConnections: 4,
      verifySha: false,
      onUpdate: (_) {},
    );
    final result = await job.run();
    expect(result.success, isFalse);
    await dir.delete(recursive: true);
  });
}
