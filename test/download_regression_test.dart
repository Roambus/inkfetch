import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/downloader.dart';
import 'package:inkfetch/core/models.dart';
import 'package:inkfetch/core/scheduler.dart';
import 'package:inkfetch/core/site_parser.dart';

/// 回归守卫：分片被反复重下 / 大文件进度虚高。
///
/// 背景：2.9.0 引入「软检查点」（下完当前分片就收手、带新配额重开一轮）
/// 后，与 `_takePart` 的「队列不够就二分」互相放大，导致分片被反复拆分，
/// 表现为小文件反复重下、大文件进度到 100% 却迟迟不结束。
///
/// 这两个用例锁住修复后的行为：
///   - 实际传输量不应显著超过文件大小（真·重复下载）；
///   - 下载阶段的进度不应提前打满（假·100% 卡住）。
void main() {
  test('分片不会被反复重下：传输总量接近文件大小', () async {
    const sizeMb = 3;
    final size = sizeMb * 1024 * 1024;
    final payload = Uint8List.fromList(
      List<int>.generate(size, (i) => (i * 41 + 17) % 251),
    );

    var requestedBytes = 0;
    var requestCount = 0;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      try {
        final range = req.headers.value(HttpHeaders.rangeHeader);
        requestCount++;
        final m = range == null
            ? null
            : RegExp(r'bytes=(\d+)-(\d+)').firstMatch(range);
        final st = m == null ? 0 : int.parse(m.group(1)!);
        final en = m == null ? size - 1 : int.parse(m.group(2)!);
        requestedBytes += en - st + 1;
        final body = payload.sublist(st, en + 1);
        req.response.statusCode = m == null ? 200 : 206;
        if (m != null) {
          req.response.headers.set(
            HttpHeaders.contentRangeHeader,
            'bytes $st-$en/$size',
          );
        }
        req.response.headers.contentLength = body.length;
        // 加一点延迟，制造抢尾/接管的竞争条件。
        await Future<void>.delayed(const Duration(milliseconds: 5));
        req.response.add(body);
      } catch (_) {
      } finally {
        unawaited(req.response.close().catchError((_) {}));
      }
    });
    addTearDown(() => server.close(force: true));

    final url = 'http://127.0.0.1:${server.port}/f.bin';
    final parsed = parseSiteUrl(url);
    final probe = SourceProbe(
      id: 's',
      name: 's',
      url: url,
      lane: 'direct',
      status: ProbeStatus.healthy,
      httpStatus: 206,
      supportsRange: true,
      latencyMs: 5,
      speedBps: 10 * 1024 * 1024,
      identityOk: true,
      score: 100,
      maxConns: 8,
      experimental: false,
    );
    final plan = planThreads([probe], size, 8);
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

    final tmp = await Directory.systemTemp.createTemp('redl_');
    addTearDown(() => tmp.delete(recursive: true));
    final dest = '${tmp.path}${Platform.pathSeparator}o.bin';

    final job = DownloadJob(
      taskId: 't',
      parsed: parsed,
      report: report,
      destPath: dest,
      maxConnections: 8,
      verifySha: false,
      onUpdate: (_) {},
    );
    final r = await job.run();

    expect(r.success, isTrue, reason: r.error);
    expect(await File(dest).readAsBytes(), orderedEquals(payload));

    // 抢尾/接管天然会重叠一点点，但 1.5 倍以上就说明在成片重下。
    final ratio = requestedBytes / size;
    expect(
      ratio,
      lessThan(1.5),
      reason:
          '实际请求 $requestedBytes B 是文件 $size B 的 '
          '${ratio.toStringAsFixed(2)} 倍（$requestCount 个请求），'
          '说明分片被反复重下',
    );
  }, timeout: const Timeout(Duration(seconds: 300)));

  test('下载阶段进度不提前打满', () async {
    const sizeMb = 8;
    final size = sizeMb * 1024 * 1024;
    final payload = Uint8List.fromList(
      List<int>.generate(size, (i) => (i * 17 + 23) % 251),
    );

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      try {
        final range = req.headers.value(HttpHeaders.rangeHeader);
        final m = range == null
            ? null
            : RegExp(r'bytes=(\d+)-(\d+)').firstMatch(range);
        final st = m == null ? 0 : int.parse(m.group(1)!);
        final en = m == null ? size - 1 : int.parse(m.group(2)!);
        final body = payload.sublist(st, en + 1);
        req.response.statusCode = m == null ? 200 : 206;
        if (m != null) {
          req.response.headers.set(
            HttpHeaders.contentRangeHeader,
            'bytes $st-$en/$size',
          );
        }
        req.response.headers.contentLength = body.length;
        // 慢速回传，保证采样能抓到中间进度。
        const block = 256 * 1024;
        var off = 0;
        while (off < body.length) {
          final n = off + block > body.length ? body.length - off : block;
          req.response.add(body.sublist(off, off + n));
          off += n;
          await req.response.flush();
          await Future<void>.delayed(const Duration(milliseconds: 30));
        }
      } catch (_) {
      } finally {
        unawaited(req.response.close().catchError((_) {}));
      }
    });
    addTearDown(() => server.close(force: true));

    final url = 'http://127.0.0.1:${server.port}/f.bin';
    final parsed = parseSiteUrl(url);
    final probe = SourceProbe(
      id: 's',
      name: 's',
      url: url,
      lane: 'direct',
      status: ProbeStatus.healthy,
      httpStatus: 206,
      supportsRange: true,
      latencyMs: 1,
      speedBps: 8 * 1024 * 1024,
      identityOk: true,
      score: 100,
      maxConns: 8,
      experimental: false,
    );
    final plan = planThreads([probe], size, 8);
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

    final tmp = await Directory.systemTemp.createTemp('prog_');
    addTearDown(() => tmp.delete(recursive: true));
    final dest = '${tmp.path}${Platform.pathSeparator}o.bin';

    var sawFullWhileDownloading = false;
    final job = DownloadJob(
      taskId: 't',
      parsed: parsed,
      report: report,
      destPath: dest,
      maxConnections: 8,
      verifySha: false,
      onUpdate: (s) {
        if (s.phase == DownloadPhase.downloading && s.progress >= 1.0) {
          sawFullWhileDownloading = true;
        }
      },
    );
    final r = await job.run();

    expect(r.success, isTrue, reason: r.error);
    expect(await File(dest).readAsBytes(), orderedEquals(payload));
    expect(
      sawFullWhileDownloading,
      isFalse,
      reason: '下载阶段进度打到 100% 会让界面看起来「卡住」',
    );
  }, timeout: const Timeout(Duration(seconds: 300)));

  test('收尾时不会与仍在进行的写入相撞（多源 + 抢占场景）', () async {
    // 回归：曾经偶发 `FileSystemException: An async operation is currently
    // pending，path = out.bin`，表现为「文件其实下完了却报下载失败」。
    //
    // 成因是收尾路径上有三处绕过了写入队列：
    //   1. `_raf.flush()` 直接调，没排队；
    //   2. `closeSync()` 前没等队列排空；
    //   3. 抢占监管者 stop() 不等手上那次 tick 结束。
    // 三者都可能和一个还没完成的 writeFrom 撞在同一个 RandomAccessFile 上。
    //
    // 这条用例刻意用两个源 + 较小分片，让抢占/重复下载有机会在收尾瞬间
    // 仍在飞行；反复跑比单次更容易暴露，所以内部循环几次。
    const size = 6 * 1024 * 1024;
    final payload = Uint8List.fromList(
      List<int>.generate(size, (i) => (i * 31 + 7) % 251),
    );

    Future<HttpServer> serve() async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        try {
          final range = req.headers.value(HttpHeaders.rangeHeader);
          final m = range == null
              ? null
              : RegExp(r'bytes=(\d+)-(\d+)').firstMatch(range);
          final st = m == null ? 0 : int.parse(m.group(1)!);
          final en = m == null ? size - 1 : int.parse(m.group(2)!);
          final body = payload.sublist(st, en + 1);
          req.response.statusCode = m == null ? 200 : 206;
          if (m != null) {
            req.response.headers.set(
              HttpHeaders.contentRangeHeader,
              'bytes $st-$en/$size',
            );
          }
          req.response.headers.contentLength = body.length;
          // 分块慢写，让多个请求的写盘时间互相重叠。
          const block = 128 * 1024;
          var off = 0;
          while (off < body.length) {
            final n = off + block > body.length ? body.length - off : block;
            req.response.add(body.sublist(off, off + n));
            off += n;
            await req.response.flush();
            await Future<void>.delayed(const Duration(milliseconds: 8));
          }
        } catch (_) {
        } finally {
          unawaited(req.response.close().catchError((_) {}));
        }
      });
      return server;
    }

    final a = await serve();
    final b = await serve();
    addTearDown(() => a.close(force: true));
    addTearDown(() => b.close(force: true));

    for (var round = 0; round < 3; round++) {
      final url = 'http://127.0.0.1:${a.port}/f.bin';
      final parsed = parseSiteUrl(url);
      final probes = [
        for (final port in [a.port, b.port])
          SourceProbe(
            id: 's$port',
            name: 's$port',
            url: 'http://127.0.0.1:$port/f.bin',
            lane: 'direct',
            status: ProbeStatus.healthy,
            httpStatus: 206,
            supportsRange: true,
            latencyMs: 1,
            speedBps: 4 * 1024 * 1024,
            identityOk: true,
            score: 100,
            maxConns: 6,
            experimental: false,
          ),
      ];
      final plan = planThreads(probes, size, 8);
      final report = ProbeReport(
        parsed: parsed,
        sources: probes,
        testedCount: 2,
        usableCount: 2,
        rangeCount: 2,
        totalSize: size,
        baselineHash: null,
        expectedSha256: null,
        probedMs: 1,
        plan: plan,
      );

      final tmp = await Directory.systemTemp.createTemp('race_');
      final dest = '${tmp.path}${Platform.pathSeparator}o.bin';
      final job = DownloadJob(
        taskId: 'race$round',
        parsed: parsed,
        report: report,
        destPath: dest,
        maxConnections: 8,
        verifySha: false,
        onUpdate: (_) {},
      );
      final r = await job.run();
      expect(r.success, isTrue, reason: '第 $round 轮：${r.error}');
      expect(await File(dest).readAsBytes(), orderedEquals(payload));
      await tmp.delete(recursive: true);
    }
  }, timeout: const Timeout(Duration(seconds: 300)));
}
