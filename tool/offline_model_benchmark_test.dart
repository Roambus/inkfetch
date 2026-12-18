// 离线模型下载基准：单镜像、每连接限速 256KB/s，测 24MB 模型。
// 运行：flutter test --no-pub tool/offline_model_benchmark_test.dart --reporter expanded
import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:inkfetch/core/translate/offline_model.dart';

const _total = 24 * 1024 * 1024;
const _slice = 32 * 1024;
const _sliceDelay = Duration(milliseconds: 125);

void main() {
  test('offline model segmented download benchmark', () async {
    HttpOverrides.global = null;
    final bytes = Uint8List(_total);
    for (var i = 0; i < _total; i++) {
      bytes[i] = (i * 31 + (i >> 11)) & 0xff;
    }
    final digest = sha256.convert(bytes).toString();
    final tracker = _ServerTracker();
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) => _handle(request, bytes, tracker));

    final temp = await Directory.systemTemp.createTemp('inkfetch_model_bench_');
    addTearDown(() async {
      if (await temp.exists()) await temp.delete(recursive: true);
    });
    final spec = OfflineModelSpec(
      id: 'bench-model',
      displayName: 'bench',
      fileName: 'bench.bin',
      downloadUrl: 'http://127.0.0.1:${server.port}/bench.bin',
      sha256: digest,
      sizeBytes: _total,
      requiredFiles: const ['bench.bin'],
    );
    final manager = OfflineModelManager(
      spec: spec,
      client: http.Client(),
      supportDirectory: () async => temp,
    );
    final watch = Stopwatch()..start();
    var maxProgress = 0.0;
    await manager.download(
      onStatus: (status) {
        final p = status.progress;
        if (p != null && p > maxProgress) maxProgress = p;
      },
    );
    watch.stop();
    expect(await manager.isReady(), isTrue);
    stdout.writeln(
      'MODEL_BENCH wallMs=${watch.elapsedMilliseconds} '
      'requests=${tracker.requests} '
      'rangeRequests=${tracker.rangeRequests} '
      'bytesSent=${tracker.bytesSent} '
      'maxActive=${tracker.maxActive} maxProgress=$maxProgress',
    );
  }, timeout: const Timeout(Duration(minutes: 5)));
}

class _ServerTracker {
  int requests = 0;
  int rangeRequests = 0;
  int bytesSent = 0;
  int active = 0;
  int maxActive = 0;

  void enter() {
    active++;
    requests++;
    if (active > maxActive) maxActive = active;
  }

  void leave() => active = math.max(0, active - 1);
}

Future<void> _handle(
  HttpRequest request,
  Uint8List bytes,
  _ServerTracker tracker,
) async {
  final response = request.response;
  final range = request.headers.value(HttpHeaders.rangeHeader);
  var start = 0;
  var end = bytes.length - 1;
  if (range != null) {
    tracker.rangeRequests++;
    final m = RegExp(r'^bytes=(\d+)-(\d*)$').firstMatch(range);
    if (m == null) {
      response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      await response.close();
      return;
    }
    start = int.parse(m.group(1)!);
    end = m.group(2)!.isEmpty
        ? bytes.length - 1
        : math.min(bytes.length - 1, int.parse(m.group(2)!));
    response.statusCode = HttpStatus.partialContent;
    response.headers.set(
      HttpHeaders.contentRangeHeader,
      'bytes $start-$end/${bytes.length}',
    );
  }
  response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
  response.headers.contentLength = end - start + 1;
  tracker.enter();
  try {
    await response.flush();
    var offset = start;
    while (offset <= end) {
      await Future<void>.delayed(_sliceDelay);
      final count = math.min(_slice, end - offset + 1);
      response.add(Uint8List.sublistView(bytes, offset, offset + count));
      await response.flush();
      tracker.bytesSent += count;
      offset += count;
    }
    await response.close();
  } catch (_) {
    try {
      await response.close();
    } catch (_) {}
  } finally {
    tracker.leave();
  }
}
