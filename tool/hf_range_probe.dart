// 一次性实测脚本：验证 Hugging Face 的 LFS resolve 链接在跟随 302 之后
// 是否仍然返回 206 且 Range 生效。结果决定 HF 大文件能不能分片加速。
//
// 用法：dart run tool/hf_range_probe.dart [baseUrl]
// 默认走 hf-mirror.com（与本机到 huggingface.co 的连通性有关）。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

Future<void> probe(
  String label,
  String url, {
  required int start,
  required int end,
}) async {
  final client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 20)
    ..autoUncompress = false
    ..userAgent = 'InkFetch/2.0.0'
    ..idleTimeout = const Duration(seconds: 20);
  final sw = Stopwatch()..start();
  try {
    final request = await client.getUrl(Uri.parse(url)).timeout(
      const Duration(seconds: 25),
    );
    request.followRedirects = true;
    request.maxRedirects = 8;
    request.headers.set(HttpHeaders.rangeHeader, 'bytes=$start-$end');
    request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
    final response = await request.close().timeout(
      const Duration(seconds: 40),
    );
    final code = response.statusCode;
    final contentRange = response.headers.value(
      HttpHeaders.contentRangeHeader,
    );
    final contentLength = response.headers.value(
      HttpHeaders.contentLengthHeader,
    );
    final encoding = response.headers.value(
      HttpHeaders.contentEncodingHeader,
    );
    final acceptRanges = response.headers.value(HttpHeaders.acceptRangesHeader);
    final bytes = await response
        .fold<int>(0, (sum, chunk) => sum + chunk.length)
        .timeout(const Duration(seconds: 30));
    final redirects = response.redirects
        .map((r) => '${r.statusCode} ${r.location}')
        .toList();
    stdout.writeln('--- $label ---');
    stdout.writeln('  request Range: bytes=$start-$end');
    stdout.writeln('  final status : $code');
    stdout.writeln('  redirects    : ${redirects.length}');
    for (final r in redirects) {
      stdout.writeln('    -> ${r.length > 110 ? '${r.substring(0, 110)}…' : r}');
    }
    stdout.writeln('  Content-Range: $contentRange');
    stdout.writeln('  Content-Length: $contentLength');
    stdout.writeln('  Accept-Ranges: $acceptRanges');
    stdout.writeln('  Content-Encoding: $encoding');
    stdout.writeln('  body bytes   : $bytes (expected ${end - start + 1})');
    final rangeOk =
        code == HttpStatus.partialContent &&
        contentRange != null &&
        contentRange.startsWith('bytes $start-$end/');
    stdout.writeln('  => Range 可用: ${rangeOk ? 'YES' : 'NO'}');
    stdout.writeln('  elapsed: ${sw.elapsedMilliseconds}ms');
  } catch (error) {
    stdout.writeln('--- $label ---');
    stdout.writeln('  FAILED: $error');
  } finally {
    client.close(force: true);
  }
}

Future<void> main(List<String> args) async {
  final base = args.isNotEmpty ? args.first : 'https://hf-mirror.com';
  stdout.writeln('base = $base');
  // LFS 大文件（会 302 到 CDN）
  await probe(
    'LFS 大文件 model.safetensors',
    '$base/openai-community/gpt2/resolve/main/model.safetensors',
    start: 1000,
    end: 2023,
  );
  await probe(
    'LFS 大文件 第二段（非零起点）',
    '$base/openai-community/gpt2/resolve/main/model.safetensors',
    start: 50000000,
    end: 50000999,
  );
  // 普通小文件（不经过 LFS）
  await probe(
    '普通文件 config.json',
    '$base/openai-community/gpt2/resolve/main/config.json',
    start: 0,
    end: 255,
  );
  // dataset
  await probe(
    'dataset parquet',
    '$base/datasets/squad/resolve/main/plain_text/train-00000-of-00001.parquet',
    start: 0,
    end: 1023,
  );
  // 并发同一 URL 多段，确认不是「一次只能下一段」
  stdout.writeln('\n=== 并发 4 段同一 LFS 文件 ===');
  final futures = <Future<void>>[];
  for (var i = 0; i < 4; i++) {
    final s = i * 1000000;
    futures.add(
      probe(
        '并发段 $i',
        '$base/openai-community/gpt2/resolve/main/model.safetensors',
        start: s,
        end: s + 65535,
      ),
    );
  }
  await Future.wait(futures);
  stdout.writeln('\n=== json 抽样：tree API 结构 ===');
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 20);
  try {
    final req = await client.getUrl(
      Uri.parse(
        '$base/api/models/openai-community/gpt2/tree/main?recursive=true',
      ),
    );
    req.headers.set(HttpHeaders.userAgentHeader, 'InkFetch/2.0.0');
    final res = await req.close().timeout(const Duration(seconds: 40));
    final body = await utf8.decoder.bind(res).join();
    final list = jsonDecode(body);
    if (list is List) {
      stdout.writeln('  status=${res.statusCode} entries=${list.length}');
      for (final entry in list.take(6)) {
        if (entry is Map) {
          stdout.writeln(
            '  ${entry['type']} ${entry['path']} size=${entry['size']} '
            'lfs=${entry['lfs'] != null}',
          );
        }
      }
    }
  } catch (error) {
    stdout.writeln('  tree API failed: $error');
  } finally {
    client.close(force: true);
  }
}
