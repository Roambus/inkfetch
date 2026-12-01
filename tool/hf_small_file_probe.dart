// 实测脚本：HF 普通文件（非 LFS）在发送 Range 时的真实表现。
//
// 结论（2026-12）：HF 对非 LFS 小文件**忽略 Range**、直接 200 返回，
// 并且带 Content-Encoding: gzip（即使请求头要求 identity）。
// 因此这类文件只能整段下载；详见 doc/hf_range_report.md。
//
// 用法：dart run tool/hf_small_file_probe.dart
import 'dart:io';

Future<void> probe(String label, String url, {bool sendRange = false}) async {
  for (final autoUncompress in [false, true]) {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 20)
      ..autoUncompress = autoUncompress
      ..userAgent = 'InkFetch/2.0.0';
    try {
      final req = await client.getUrl(Uri.parse(url));
      req.followRedirects = true;
      req.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      if (sendRange) {
        req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-255');
      }
      final res = await req.close().timeout(const Duration(seconds: 40));
      final encoding = res.headers.value(HttpHeaders.contentEncodingHeader);
      final len = res.headers.value(HttpHeaders.contentLengthHeader);
      final cr = res.headers.value(HttpHeaders.contentRangeHeader);
      final bytes = await res.fold<int>(0, (s, c) => s + c.length);
      stdout.writeln(
        '$label autoUncompress=$autoUncompress => '
        'status=${res.statusCode} enc=$encoding len=$len cr=$cr body=$bytes',
      );
    } catch (e) {
      stdout.writeln('$label autoUncompress=$autoUncompress => FAILED $e');
    } finally {
      client.close(force: true);
    }
  }
}

Future<void> main() async {
  const base = 'https://hf-mirror.com';
  await probe(
    'config.json (no range)',
    '$base/openai-community/gpt2/resolve/main/config.json',
  );
  await probe(
    'config.json (with Range)',
    '$base/openai-community/gpt2/resolve/main/config.json',
    sendRange: true,
  );
  await probe(
    'README.md (no range)',
    '$base/openai-community/gpt2/resolve/main/README.md',
  );
}
