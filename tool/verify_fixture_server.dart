// 本地验收服务器：仅用于开发/测试，不参与应用运行。
//
// 启动：dart run tool/verify_fixture_server.dart [port]
// 路由：
//   /file.bin       支持 Range 的确定性 8MB 文件
//   /slow.bin       每 64KB 延迟 80ms
//   /slow64.bin     64MB，每 64KB 延迟 120ms（用于暂停/强杀验收）
//   /interrupt.bin  发送前 1MB 后断流；Range 起点大于 0 时正常返回
//   /ignored.bin    始终 200 整份响应
//   /limited.bin    前两次 429，之后正常
import 'dart:async';
import 'dart:io';
import 'dart:math';

Future<void> main(List<String> args) async {
  final port = int.tryParse(args.firstOrNull ?? '') ?? 18080;
  final payload = List<int>.generate(
    8 * 1024 * 1024,
    (i) => (i * 31 + i ~/ 251) & 0xff,
  );
  final limitedHits = <String, int>{};
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
  stdout.writeln('fixture server: http://127.0.0.1:${server.port}');
  await for (final request in server) {
    unawaited(_handle(request, payload, limitedHits));
  }
}

Future<void> _handle(
  HttpRequest request,
  List<int> payload,
  Map<String, int> limitedHits,
) async {
  final response = request.response;
  final path = request.uri.path;
  final totalLength = path == '/slow64.bin' ? 64 * 1024 * 1024 : payload.length;
  try {
    if (path == '/limited.bin') {
      final hit = (limitedHits['hit'] ?? 0) + 1;
      limitedHits['hit'] = hit;
      if (hit <= 2) {
        response.statusCode = 429;
        response.headers.set(HttpHeaders.retryAfterHeader, '1');
        await response.close();
        return;
      }
    }
    if (path == '/ignored.bin') {
      response.statusCode = 200;
      response.headers.contentLength = payload.length;
      response.add(payload);
      await response.close();
      return;
    }
    final range = request.headers.value(HttpHeaders.rangeHeader);
    var start = 0;
    var end = totalLength - 1;
    if (range != null && range.startsWith('bytes=')) {
      final spec = range.substring(6).split(',').first;
      final parts = spec.split('-');
      start = int.tryParse(parts.first) ?? 0;
      if (parts.length > 1 && parts[1].isNotEmpty) {
        end = min(int.tryParse(parts[1]) ?? end, end);
      }
      if (start >= totalLength) {
        response.statusCode = 416;
        await response.close();
        return;
      }
      response.statusCode = 206;
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-$end/$totalLength',
      );
    } else {
      response.statusCode = 200;
    }
    response.headers.contentLength = end - start + 1;
    final interrupt = path == '/interrupt.bin' && start == 0;
    final length = interrupt
        ? min(1024 * 1024, end - start + 1)
        : end - start + 1;
    final slow = path == '/slow.bin' || path == '/slow64.bin';
    final chunk = slow ? 64 * 1024 : 256 * 1024;
    for (var offset = 0; offset < length; offset += chunk) {
      if (slow) {
        await Future<void>.delayed(
          Duration(milliseconds: path == '/slow64.bin' ? 1000 : 80),
        );
      }
      final count = min(chunk, length - offset);
      final begin = start + offset;
      final endOffset = begin + count;
      if (path == '/slow64.bin') {
        // 确定性生成，避免为验收服务器常驻 64MB 内存。
        response.add(
          List<int>.generate(count, (i) => ((begin + i) * 31) & 0xff),
        );
      } else {
        response.add(payload.sublist(begin, endOffset));
      }
      await response.flush();
    }
    if (interrupt) {
      await response.close().catchError((_) {});
      request.response
          .detachSocket(writeHeaders: false)
          .then((socket) {
            socket.destroy();
          })
          .catchError((_) {});
      return;
    }
    await response.close();
  } catch (_) {
    try {
      await response.close();
    } catch (_) {}
  }
}
