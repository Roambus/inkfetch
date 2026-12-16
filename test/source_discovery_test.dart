import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/models.dart';
import 'package:inkfetch/core/source_discovery.dart';

ParsedUrl _parsed(String url) => ParsedUrl(
  original: url,
  normalized: url,
  kind: UrlKind.generic,
  filename: 'file.bin',
  site: SiteKind.other,
);

void main() {
  test('isLocalOrPrivateHost 跳过本机与内网地址', () {
    expect(isLocalOrPrivateHost('localhost'), isTrue);
    expect(isLocalOrPrivateHost('127.0.0.1'), isTrue);
    expect(isLocalOrPrivateHost('192.168.1.5'), isTrue);
    expect(isLocalOrPrivateHost('10.0.0.8'), isTrue);
    expect(isLocalOrPrivateHost('172.16.2.3'), isTrue);
    expect(isLocalOrPrivateHost('172.32.2.3'), isFalse);
    expect(isLocalOrPrivateHost('github.com'), isFalse);
  });

  test('读取重定向、Link 与 URL 响应头，并与已有源和端点去重', () async {
    final seenHeaders = <String, String?>{};
    late int port;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    port = server.port;
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      seenHeaders['range'] = request.headers.value('range');
      seenHeaders['authorization'] = request.headers.value('authorization');
      seenHeaders['cookie'] = request.headers.value('cookie');
      if (request.uri.path == '/redirect') {
        request.response.statusCode = 302;
        request.response.headers.set('location', '/cdn/file.bin?token=abc');
        await request.response.close();
        return;
      }
      if (request.uri.path == '/cdn/file.bin') {
        request.response.statusCode = 206;
        request.response.headers.set(
          'link',
          '<https://mirror.example/file.bin>; rel="mirror", '
          '<http://127.0.0.1:$port/builtin.bin>; rel="duplicate", '
          '</alt/file.bin?x=1>; rel="alternate", '
          '<https://ignored.example/not-mirror>; rel="next"',
        );
        request.response.headers.set(
          'x-mirror-url',
          'https://mirror2.example/file.bin, '
          'https://mirror2.example/file.bin?token=other, '
          'http://127.0.0.1:$port/redirect, '
          'https://user:pass@evil.example/file.bin, '
          'ftp://bad.example/file.bin',
        );
        request.response.headers.set(
          'x-cdn-url',
          'https://cdn.example/file.bin',
        );
        request.response.add([1, 2, 3]);
        await request.response.close();
        return;
      }
      request.response.statusCode = 404;
      await request.response.close();
    });

    final baseline = 'http://127.0.0.1:$port/redirect';
    final discovered = await discoverDownloadSources(
      parsed: _parsed(baseline),
      existing: [
        SourceCandidate(
          id: 'direct',
          name: 'direct',
          url: baseline,
          lane: 'direct',
          maxConns: 4,
          priority: 10,
          experimental: false,
        ),
        SourceCandidate(
          id: 'builtin',
          name: 'builtin',
          url: 'http://127.0.0.1:$port/builtin.bin',
          lane: 'mirror',
          maxConns: 4,
          priority: 10,
          experimental: false,
        ),
        const SourceCandidate(
          id: 'builtin-mirror-example',
          name: 'builtin-mirror-example',
          url: 'https://mirror.example/file.bin',
          lane: 'mirror',
          maxConns: 4,
          priority: 10,
          experimental: false,
        ),
      ],
      timeout: const Duration(seconds: 2),
    );

    final urls = discovered.map((e) => e.url).toList();
    expect(urls, contains('http://127.0.0.1:$port/cdn/file.bin?token=abc'));
    expect(urls, contains('http://127.0.0.1:$port/alt/file.bin?x=1'));
    expect(urls, contains('https://mirror2.example/file.bin'));
    expect(urls, contains('https://cdn.example/file.bin'));
    // Link mirror 与内置源端点相同，应被去掉。
    expect(urls, isNot(contains('https://mirror.example/file.bin')));
    // 同端点的重复 / 无效 URL 被去掉。
    expect(
      urls.where((u) => u.contains('mirror2.example')),
      hasLength(1),
    );
    expect(urls.where((u) => u.contains('/redirect')), isEmpty);
    expect(urls.any((u) => u.contains('evil.example')), isFalse);
    expect(urls.any((u) => u.startsWith('ftp:')), isFalse);
    // 标签与通道。
    expect(
      discovered.firstWhere((e) => e.origin == 'redirect').lane,
      'cdn',
    );
    expect(
      discovered.firstWhere((e) => e.origin == 'x-mirror-url').lane,
      'mirror',
    );
    // 探测请求不携带敏感头，且只请求一个字节。
    expect(seenHeaders['range'], 'bytes=0-0');
    expect(seenHeaders['authorization'], isNull);
    expect(seenHeaders['cookie'], isNull);
  });

  test('服务器迟迟不响应时按超时降级为空列表，不阻塞下载', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      await Future<void>.delayed(const Duration(seconds: 3));
      try {
        request.response.statusCode = 200;
        await request.response.close();
      } catch (_) {}
    });
    final url = 'http://127.0.0.1:${server.port}/slow.bin';
    final watch = Stopwatch()..start();
    final result = await discoverDownloadSources(
      parsed: _parsed(url),
      existing: const [],
      timeout: const Duration(milliseconds: 200),
    );
    watch.stop();
    expect(result, isEmpty);
    expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
  });

  test('SourceForge 下载页镜像链接提取与文件名过滤', () {
    const html = r'''
      {"mirrors":[
        {"url":"https:\/\/master.dl.sourceforge.net\/project\/demo\/app-1.0.zip?viasf=1"},
        {"url":"https://phoenixnap.dl.sourceforge.net/project/demo/app-1.0.zip"},
        {"url":"https://other.dl.sourceforge.net/project/demo/other-2.0.zip"}
      ]}
    ''';
    final links = extractSourceForgeMirrorLinks(html, 'app-1.0.zip');
    expect(links.map((e) => e.host), [
      'master.dl.sourceforge.net',
      'phoenixnap.dl.sourceforge.net',
    ]);
  });
}
