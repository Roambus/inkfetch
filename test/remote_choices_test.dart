import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/models.dart';
import 'package:inkfetch/core/remote_choices.dart';
import 'package:inkfetch/core/site_parser.dart';

/// 「先选再下」的联网部分：这是把 Release 文件真正列出来的那一环。
///
/// 没有它时，仓库链接在面板上永远只有一条「从最新 Release 选择文件…」
/// 的提示行——这正是「识别不到 Release 里的文件」这个 bug 的成因。
void main() {
  group('loadRemoteChoices', () {
    test('GitHub 仓库根链接拉回 Release 资产', () async {
      final server = await _serve((request) {
        request.response.write('''
{"tag_name":"v1.2.3","assets":[
 {"name":"app-win.zip","size":2048,"download_count":10,
  "browser_download_url":"https://github.com/o/r/releases/download/v1.2.3/app-win.zip"},
 {"name":"app-linux.tar.gz","size":1024,"download_count":5,
  "browser_download_url":"https://github.com/o/r/releases/download/v1.2.3/app-linux.tar.gz"}
]}
''');
      });
      addTearDown(() => server.close(force: true));

      final parsed = parseSiteUrl('https://github.com/o/r');
      final remote = await loadRemoteChoices(
        parsed,
        options: RemoteChoiceOptions(
          gitHubApiOrigin: 'http://127.0.0.1:${server.port}',
        ),
      );

      expect(remote.ok, isTrue);
      expect(remote.hasSelectable, isTrue);
      expect(remote.choices.map((c) => c.label), contains('app-win.zip'));
      // 下载次数多的排前面。
      expect(remote.choices.first.label, 'app-win.zip');
      expect(remote.choices.every((c) => c.selectable), isTrue);
    });

    test('拉回来的候选能直接选中并变成可下载链接', () async {
      final server = await _serve((request) {
        request.response.write('''
{"tag_name":"v2.0.0","assets":[
 {"name":"tool.zip","size":100,
  "browser_download_url":"https://github.com/o/r/releases/download/v2.0.0/tool.zip"}
]}
''');
      });
      addTearDown(() => server.close(force: true));

      final parsed = parseSiteUrl('https://github.com/o/r');
      final remote = await loadRemoteChoices(
        parsed,
        options: RemoteChoiceOptions(
          gitHubApiOrigin: 'http://127.0.0.1:${server.port}',
        ),
      );
      final chosen = selectChoice(parsed, remote.choices.single);
      expect(chosen.kind, UrlKind.release);
      expect(chosen.gitRef, 'v2.0.0');
      expect(chosen.filename, 'tool.zip');
      expect(chosen.needsUserChoice, isFalse);
    });

    test('具体 release 页面拉的是那一版，不是 latest', () async {
      final paths = <String>[];
      final server = await _serve((request) {
        paths.add(request.uri.path);
        request.response.write('''
{"tag_name":"v1.0.0","assets":[
 {"name":"old.zip","size":10,
  "browser_download_url":"https://github.com/o/r/releases/download/v1.0.0/old.zip"}
]}
''');
      });
      addTearDown(() => server.close(force: true));

      final parsed = parseSiteUrl('https://github.com/o/r/releases/tag/v1.0.0');
      await loadRemoteChoices(
        parsed,
        options: RemoteChoiceOptions(
          gitHubApiOrigin: 'http://127.0.0.1:${server.port}',
        ),
      );
      expect(paths.single, endsWith('/releases/tags/v1.0.0'));
    });

    test('API 失败时给出原因，且不丢本地快照候选', () async {
      final server = await _serve((request) {
        request.response.statusCode = 403;
        request.response.headers.set('x-ratelimit-remaining', '0');
        request.response.write('{"message":"rate limit"}');
      });
      addTearDown(() => server.close(force: true));

      final parsed = parseSiteUrl('https://github.com/o/r');
      final remote = await loadRemoteChoices(
        parsed,
        options: RemoteChoiceOptions(
          gitHubApiOrigin: 'http://127.0.0.1:${server.port}',
        ),
      );
      expect(remote.ok, isFalse);
      expect(remote.error, contains('调用次数已用完'));

      final merged = withRemoteChoices(parsed, remote);
      // 仓库快照仍然能下——联网失败不该连本地可下的东西一起废掉。
      expect(
        merged.downloadableChoices.any(
          (c) => c.resourceKind == UrlKind.archive,
        ),
        isTrue,
      );
      // 失败原因要能被界面读到。
      expect(merged.choiceReason, contains('调用次数已用完'));
    });

    test('成功的清单会替换掉占位提示行', () async {
      final server = await _serve((request) {
        request.response.write('''
{"tag_name":"v1","assets":[
 {"name":"a.bin","size":10,"browser_download_url":"https://x/a.bin"}
]}
''');
      });
      addTearDown(() => server.close(force: true));

      final parsed = parseSiteUrl('https://github.com/o/r');
      // 解析层只给出一条占位提示。
      expect(parsed.choice!.any((c) => !c.selectable), isTrue);

      final remote = await loadRemoteChoices(
        parsed,
        options: RemoteChoiceOptions(
          gitHubApiOrigin: 'http://127.0.0.1:${server.port}',
        ),
      );
      final merged = withRemoteChoices(parsed, remote);
      expect(merged.choice!.every((c) => c.selectable), isTrue);
      expect(merged.choice!.any((c) => c.label == 'a.bin'), isTrue);
    });

    test('HF 仓库拉回文件树里的文件', () async {
      final paths = <String>[];
      final oid = 'a' * 64;
      final server = await _serve((request) {
        paths.add(request.uri.path);
        request.response.write('''
[
 {"type":"file","path":"model.safetensors","size":1234,
  "lfs":{"oid":"$oid","size":1234}},
 {"type":"file","path":"config.json","size":10}
]
''');
      });
      addTearDown(() => server.close(force: true));

      final parsed = parseSiteUrl('https://huggingface.co/o/r');
      final remote = await loadRemoteChoices(
        parsed,
        options: RemoteChoiceOptions(
          hfOrigin: 'http://127.0.0.1:${server.port}',
        ),
      );
      expect(remote.ok, isTrue, reason: remote.error);
      expect(
        remote.choices.map((c) => c.label),
        containsAll(['model.safetensors', 'config.json']),
      );
      expect(paths.single, contains('/api/models/o/r/tree/main'));
      // LFS 文件的 sha256 要跟着候选走，下载后能直接校验。
      final lfs = remote.choices.firstWhere(
        (c) => c.label == 'model.safetensors',
      );
      expect(lfs.sha256, oid);
    });

    test('直链不需要联网拉候选', () async {
      // 用一个必然连不上的地址：如果它真去请求了，会超时失败。
      const options = RemoteChoiceOptions(
        gitHubApiOrigin: 'http://127.0.0.1:1',
        hfOrigin: 'http://127.0.0.1:1',
        timeout: Duration(seconds: 1),
      );
      for (final url in [
        'https://github.com/o/r/releases/download/v1/a.zip',
        'https://raw.githubusercontent.com/o/r/main/a.txt',
      ]) {
        final remote = await loadRemoteChoices(
          parseSiteUrl(url),
          options: options,
        );
        expect(remote.ok, isTrue, reason: url);
        expect(remote.choices, isEmpty, reason: url);
      }
    });
  });
}

/// 起一个本地 HTTP 服务，用真实 HttpClient 测解析。
Future<HttpServer> _serve(
  void Function(HttpRequest request) handler,
) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((request) {
    try {
      handler(request);
    } catch (_) {
      request.response.statusCode = 500;
    } finally {
      unawaited(request.response.close().catchError((_) {}));
    }
  });
  return server;
}
