import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:inkfetch/core/translate/offline_model.dart';
import 'package:inkfetch/core/translate/translation_engine.dart';

Uint8List _pattern(int length) {
  final bytes = Uint8List(length);
  for (var i = 0; i < length; i++) {
    bytes[i] = (i * 31 + (i >> 11)) & 0xff;
  }
  return bytes;
}

OfflineModelSpec _spec(String url, Uint8List bytes) => OfflineModelSpec(
  id: 'resume-model',
  displayName: 'resume',
  fileName: 'model.gguf',
  downloadUrl: url,
  sha256: sha256.convert(bytes).toString(),
  sizeBytes: bytes.length,
  requiredFiles: const ['model.gguf'],
);

Future<Map<String, int>> _parseRange(String? raw) async {
  final match = RegExp(r'^bytes=(\d+)-(\d*)$').firstMatch(raw ?? '');
  if (match == null) return const {};
  return {
    'start': int.parse(match.group(1)!),
    'end': match.group(2)!.isEmpty ? -1 : int.parse(match.group(2)!),
  };
}

void main() {
  test('分片中途断流后从已写偏移继续 Range，而不是整片重传', () async {
    HttpOverrides.global = null;
    const chunkSize = 256 * 1024;
    final bytes = _pattern(3 * 1024 * 1024);
    final ranges = <String>[];
    var injected = false;
    var chunk0NetworkBytes = 0;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      final range = request.headers.value(HttpHeaders.rangeHeader);
      final response = request.response;
      if (range == null) {
        response.statusCode = 200;
        response.headers.contentLength = bytes.length;
        response.add(bytes);
        await response.close();
        return;
      }
      ranges.add(range);
      final parsed = await _parseRange(range);
      final start = parsed['start'] ?? 0;
      final end = parsed['end'] == -1 ? bytes.length - 1 : parsed['end']!;
      response.statusCode = 206;
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-$end/${bytes.length}',
      );
      response.headers.contentLength = end - start + 1;
      if (!injected && start == 0 && end == chunkSize - 1) {
        injected = true;
        const partial = 100 * 1024;
        response.add(Uint8List.sublistView(bytes, 0, partial));
        // contentLength 声明的是整片，但只发 100KiB 就关闭连接：客户端会收到
        // 截断错误，只能从已写偏移重新请求剩余部分。
        try {
          await response.flush();
          await response.close();
        } catch (_) {}
        chunk0NetworkBytes += partial;
        return;
      }
      if (start < chunkSize && !(start == 0 && end == 65535)) {
        chunk0NetworkBytes += end - start + 1;
      }
      response.add(Uint8List.sublistView(bytes, start, end + 1));
      await response.close();
    });
    final temp = await Directory.systemTemp.createTemp('inkfetch_resume_');
    addTearDown(() async {
      if (await temp.exists()) await temp.delete(recursive: true);
    });
    final url = 'http://127.0.0.1:${server.port}/model.gguf';
    final manager = OfflineModelManager(
      spec: _spec(url, bytes),
      client: http.Client(),
      supportDirectory: () async => temp,
    );
    await manager.download();
    expect(await manager.isReady(), isTrue);
    expect(injected, isTrue);
    final resumed = ranges.where((raw) {
      final m = RegExp(r'^bytes=(\d+)-(\d+)$').firstMatch(raw);
      if (m == null) return false;
      final start = int.parse(m.group(1)!);
      final end = int.parse(m.group(2)!);
      return start > 0 && start < chunkSize && end == chunkSize - 1;
    }).toList();
    expect(resumed, isNotEmpty, reason: '应从分片内偏移续传：$ranges');
    // 100KiB(失败前) + 剩余部分 ≈ 256KiB；从 0 重传会是 100KiB + 256KiB。
    expect(chunk0NetworkBytes, lessThanOrEqualTo(chunkSize + 32 * 1024));
  });

  test('取消后 sidecar 保存分片内偏移，下次下载继续剩余字节', () async {
    HttpOverrides.global = null;
    final bytes = _pattern(2 * 1024 * 1024);
    const chunkSize = 256 * 1024;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final ranges = <String>[];
    server.listen((request) async {
      final range = request.headers.value(HttpHeaders.rangeHeader);
      final response = request.response;
      if (range == null) {
        response.statusCode = 200;
        response.add(bytes);
        await response.close();
        return;
      }
      ranges.add(range);
      final parsed = await _parseRange(range);
      final start = parsed['start'] ?? 0;
      final end = parsed['end'] == -1 ? bytes.length - 1 : parsed['end']!;
      response.statusCode = 206;
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-$end/${bytes.length}',
      );
      response.headers.contentLength = end - start + 1;
      // 探测请求快速完成；真实分片每 16KiB 停 40ms（单连接约 400KB/s）。
      const slice = 16 * 1024;
      var offset = start;
      try {
        while (offset <= end) {
          final count = math.min(slice, end - offset + 1);
          response.add(Uint8List.sublistView(bytes, offset, offset + count));
          await response.flush();
          offset += count;
          if (!(start == 0 && end == 65535)) {
            await Future<void>.delayed(const Duration(milliseconds: 40));
          }
        }
        await response.close();
      } catch (_) {
        try {
          await response.close();
        } catch (_) {}
      }
    });
    final temp = await Directory.systemTemp.createTemp('inkfetch_cancel_');
    addTearDown(() async {
      if (await temp.exists()) await temp.delete(recursive: true);
    });
    final url = 'http://127.0.0.1:${server.port}/model.gguf';
    final token = OfflineDownloadCancelToken();
    var cancelled = false;
    final first = OfflineModelManager(
      spec: _spec(url, bytes),
      client: http.Client(),
      supportDirectory: () async => temp,
    );
    await expectLater(
      first.download(
        cancelToken: token,
        onStatus: (status) {
          final progress = status.progress;
          if (!cancelled &&
              progress != null &&
              progress > 0.12 &&
              progress < 1) {
            cancelled = true;
            token.cancel();
          }
        },
      ),
      throwsA(isA<TranslationException>()),
    );
    expect(cancelled, isTrue);
    final dir = await first.modelDirectoryPath();
    final sidecar = File('$dir${Platform.pathSeparator}model.gguf.part.json');
    expect(await sidecar.exists(), isTrue);
    final raw = jsonDecode(await sidecar.readAsString()) as Map;
    final progress = raw['progress'];
    expect(progress, isA<Map>());
    final partialValues = (progress as Map).values
        .whereType<num>()
        .where((value) => value > 0 && value < chunkSize)
        .toList();
    expect(partialValues, isNotEmpty, reason: 'sidecar 应记录未完成分片偏移：$raw');

    ranges.clear();
    final second = OfflineModelManager(
      spec: _spec(url, bytes),
      client: http.Client(),
      supportDirectory: () async => temp,
    );
    await second.download();
    expect(await second.isReady(), isTrue);
    final hasIntraChunkResume = ranges.any((rawRange) {
      final m = RegExp(r'^bytes=(\d+)-(\d+)$').firstMatch(rawRange);
      if (m == null) return false;
      final start = int.parse(m.group(1)!);
      return start % chunkSize != 0 && start != 0;
    });
    expect(hasIntraChunkResume, isTrue, reason: '第二次应从非分片边界继续：$ranges');
  });
}
