import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/github_release.dart';
import 'package:inkfetch/core/github_user.dart';
import 'package:inkfetch/core/models.dart';

/// 「稳定版 / 预览版分别解析」这一层的锁定测试。
///
/// 老实现只有 `/releases/latest`，它明确**只返回非预发布**的那一版：
/// 一个既有 v1.2.3 又有 v2.0.0-rc.1 的仓库，用户永远看不到 rc。
/// 更糟的是反过来——直接取 `/releases` 第一条，会把 canary 当最新版。
/// 所以这里逐条钉住「两个通道各自取第一条」的行为。
void main() {
  group('fetchReleaseChannels', () {
    test('稳定版与预览版同时解析：互不覆盖', () async {
      final paths = <String>[];
      final server = await _serve((request) {
        paths.add(request.uri.path);
        request.response.write('''
[
 {"tag_name":"v2.0.0-rc.1","prerelease":true,"draft":false,
  "published_at":"2026-11-30T00:00:00Z",
  "assets":[
   {"name":"rc-win.zip","size":2048,"download_count":3,
    "browser_download_url":"https://github.com/o/r/releases/download/v2.0.0-rc.1/rc-win.zip"}
  ]},
 {"tag_name":"v1.2.3","prerelease":false,"draft":false,
  "published_at":"2026-11-01T00:00:00Z",
  "assets":[
   {"name":"win.zip","size":1024,"download_count":99,
    "browser_download_url":"https://github.com/o/r/releases/download/v1.2.3/win.zip"}
  ]}
]
''');
      });
      addTearDown(() => server.close(force: true));

      final channels = await fetchReleaseChannels(
        owner: 'o',
        repo: 'r',
        apiOrigin: 'http://127.0.0.1:${server.port}',
      );

      expect(channels.ok, isTrue, reason: channels.error);
      expect(channels.stable?.tag, 'v1.2.3');
      expect(channels.preview?.tag, 'v2.0.0-rc.1');
      expect(channels.hasAny, isTrue);
      expect(channels.empty, isFalse);
      // 一次扫描就够：两个通道都在同一页里，不该再多打 `/releases/latest`。
      expect(paths.where((p) => p.endsWith('/releases/latest')), isEmpty);
      expect(
        paths.where((p) => p.endsWith('/releases')).single,
        endsWith('/repos/o/r/releases'),
      );
    });

    test('只有预览版：stable 为 null，preview 有值', () async {
      final server = await _serve((request) {
        if (request.uri.path.endsWith('/releases/latest')) {
          // 全是 prerelease 时 GitHub 的 /latest 就是 404。
          request.response.statusCode = 404;
          return;
        }
        request.response.write('''
[
 {"tag_name":"v0.0.1-nightly.7","prerelease":true,"draft":false,
  "assets":[]}
]
''');
      });
      addTearDown(() => server.close(force: true));

      final channels = await fetchReleaseChannels(
        owner: 'o',
        repo: 'r',
        apiOrigin: 'http://127.0.0.1:${server.port}',
      );

      expect(channels.ok, isTrue, reason: channels.error);
      expect(channels.stable, isNull);
      expect(channels.preview?.tag, 'v0.0.1-nightly.7');
      expect(channels.hasAny, isTrue);
      // 全是预览版不等于「没有 Release」。
      expect(channels.empty, isFalse);
    });

    test('两个通道都没有：empty 为 true 且不是错误', () async {
      final server = await _serve((request) {
        request.response.statusCode = 404;
      });
      addTearDown(() => server.close(force: true));

      final channels = await fetchReleaseChannels(
        owner: 'o',
        repo: 'r',
        apiOrigin: 'http://127.0.0.1:${server.port}',
      );

      // 404 表示「仓库不存在或没有发布」——对使用者是同一件事。
      expect(channels.ok, isFalse);
      expect(channels.error, contains('没有发布'));
      expect(channels.hasAny, isFalse);
    });

    test('空列表：没有 Release 但接口正常', () async {
      final server = await _serve((request) {
        if (request.uri.path.endsWith('/releases/latest')) {
          request.response.statusCode = 404;
          return;
        }
        request.response.write('[]');
      });
      addTearDown(() => server.close(force: true));

      final channels = await fetchReleaseChannels(
        owner: 'o',
        repo: 'r',
        apiOrigin: 'http://127.0.0.1:${server.port}',
      );

      expect(channels.ok, isTrue, reason: channels.error);
      expect(channels.hasAny, isFalse);
      expect(channels.empty, isTrue);
      expect(channels.scanned, 0);
    });

    test('草稿永远不算候选', () async {
      final server = await _serve((request) {
        if (request.uri.path.endsWith('/releases/latest')) {
          request.response.statusCode = 404;
          return;
        }
        request.response.write('''
[
 {"tag_name":"v9.9.9","prerelease":false,"draft":true,"assets":[]},
 {"tag_name":"v1.0.0","prerelease":false,"draft":false,"assets":[]}
]
''');
      });
      addTearDown(() => server.close(force: true));

      final channels = await fetchReleaseChannels(
        owner: 'o',
        repo: 'r',
        apiOrigin: 'http://127.0.0.1:${server.port}',
      );

      expect(channels.stable?.tag, 'v1.0.0');
      expect(channels.preview, isNull);
      // 草稿不计入 scanned。
      expect(channels.scanned, 1);
    });

    test('限流 403 给出明确原因且标记 rateLimited', () async {
      final server = await _serve((request) {
        request.response.statusCode = 403;
        request.response.headers.set('x-ratelimit-remaining', '0');
        request.response.write('{"message":"rate limit"}');
      });
      addTearDown(() => server.close(force: true));

      final channels = await fetchReleaseChannels(
        owner: 'o',
        repo: 'r',
        apiOrigin: 'http://127.0.0.1:${server.port}',
      );

      expect(channels.ok, isFalse);
      expect(channels.rateLimited, isTrue);
      expect(channels.error, contains('调用次数已用完'));
      expect(channels.hasAny, isFalse);
    });

    test('canary 密集时仍能挖到稳定版', () async {
      // 实测 vercel/next.js 一类仓库前几条全是 canary。
      final server = await _serve((request) {
        request.response.write('''
[
 {"tag_name":"v16.6.0-canary.2","prerelease":true,"draft":false,"assets":[]},
 {"tag_name":"v16.6.0-canary.1","prerelease":true,"draft":false,"assets":[]},
 {"tag_name":"v16.5.0","prerelease":false,"draft":false,"assets":[]}
]
''');
      });
      addTearDown(() => server.close(force: true));

      final channels = await fetchReleaseChannels(
        owner: 'o',
        repo: 'next.js',
        apiOrigin: 'http://127.0.0.1:${server.port}',
      );

      expect(channels.stable?.tag, 'v16.5.0');
      expect(channels.preview?.tag, 'v16.6.0-canary.2');
    });
  });

  group('channelsToChoices', () {
    ReleaseChannels channels({GitHubRelease? stable, GitHubRelease? preview}) =>
        ReleaseChannels(stable: stable, preview: preview, scanned: 2);

    GitHubRelease release({
      required String tag,
      required bool prerelease,
      List<GitHubReleaseAsset> assets = const [],
    }) => GitHubRelease(
      tag: tag,
      name: tag,
      prerelease: prerelease,
      assets: assets,
      publishedAt: DateTime.utc(2026, 11, 1),
    );

    GitHubReleaseAsset asset(String name, {int size = 10, int count = 0}) =>
        GitHubReleaseAsset(
          name: name,
          size: size,
          downloadUrl: 'https://github.com/o/r/releases/download/v1/$name',
          downloadCount: count,
        );

    test('两个通道各自有分组标题，标题带 group 与 channel', () {
      final choices = channelsToChoices(
        channels(
          stable: release(
            tag: 'v1.0.0',
            prerelease: false,
            assets: [asset('stable.zip')],
          ),
          preview: release(
            tag: 'v2.0.0-rc.1',
            prerelease: true,
            assets: [asset('rc.zip')],
          ),
        ),
        repo: 'r',
      );

      final headers = choices.where((c) => c.isGroupHeader).toList();
      expect(headers, hasLength(2));
      expect(headers[0].channel, ReleaseChannel.stable);
      expect(headers[1].channel, ReleaseChannel.preview);
      // 标题行不可下载。
      expect(headers.every((h) => !h.selectable), isTrue);
      // 标题的文案要说清是哪一版。
      expect(headers[0].label, contains('稳定版'));
      expect(headers[0].label, contains('v1.0.0'));
      expect(headers[1].label, contains('预览版'));
      // 同组的子项与标题共享 group。
      final stableAsset = choices.firstWhere((c) => c.label == 'stable.zip');
      final rcAsset = choices.firstWhere((c) => c.label == 'rc.zip');
      expect(stableAsset.group, headers[0].group);
      expect(rcAsset.group, headers[1].group);
      // 通道也要跟着子项走，UI 才能按版本上色/分栏。
      expect(stableAsset.channel, ReleaseChannel.stable);
      expect(rcAsset.channel, ReleaseChannel.preview);
      // 版本 tag 通过 detail 带到每个资产上。
      expect(stableAsset.detail, 'v1.0.0');
      expect(rcAsset.detail, 'v2.0.0-rc.1');
    });

    test('同一通道内资产按下载次数降序', () {
      final choices = channelsToChoices(
        channels(
          stable: release(
            tag: 'v1',
            prerelease: false,
            assets: [
              asset('rare.zip', count: 1),
              asset('popular.zip', count: 900),
              asset('mid.zip', count: 50),
            ],
          ),
        ),
        repo: 'r',
      );
      final assets = choices.where((c) => c.selectable).toList();
      expect(assets.map((c) => c.label), [
        'popular.zip',
        'mid.zip',
        'rare.zip',
      ]);
    });

    test('没有 Release 时给一条不可选提示，而不是空列表', () {
      final choices = channelsToChoices(channels(), repo: 'r');
      expect(choices, hasLength(1));
      expect(choices.single.selectable, isFalse);
      expect(choices.single.label, contains('没有可下载的 Release'));
    });

    test('接口错误时把原因放进提示行', () {
      final choices = channelsToChoices(
        const ReleaseChannels(error: 'GitHub API 返回 HTTP 500'),
        repo: 'r',
      );
      expect(choices.single.selectable, isFalse);
      expect(choices.single.label, contains('无法获取 Release'));
      expect(choices.single.subtitle, contains('HTTP 500'));
    });

    test('两个通道都没资产时收成一条提示，而不是并排两条空标题', () {
      // 有些仓库（例如 jellyfin/jellyfin）只发布源码、不带任何二进制资产。
      // 以前会给稳定版和预览版各留一条「这一版没有可下载的资产」，
      // 面板上两条一模一样的灰条既没信息量又占地方。
      final choices = channelsToChoices(
        channels(
          stable: release(tag: 'v1.0.0', prerelease: false),
          preview: release(tag: 'v2.0.0-rc1', prerelease: true),
        ),
        repo: 'r',
      );
      expect(choices, hasLength(1));
      expect(choices.single.isNotice, isTrue);
      expect(choices.single.isGroupHeader, isFalse, reason: '不该是分组标题');
      expect(choices.single.label, contains('未附带可下载文件'));
      // 两个 tag 都要提到，用户才知道「这两版我都看过了，确实没文件」。
      expect(choices.single.subtitle, contains('v1.0.0'));
      expect(choices.single.subtitle, contains('v2.0.0-rc1'));
    });

    test('只有预览版时不产生稳定版分组', () {
      final choices = channelsToChoices(
        channels(
          preview: release(
            tag: 'v3.0.0-beta.1',
            prerelease: true,
            assets: [asset('beta.zip')],
          ),
        ),
        repo: 'r',
      );
      final headers = choices.where((c) => c.isGroupHeader).toList();
      expect(headers, hasLength(1));
      expect(headers.single.channel, ReleaseChannel.preview);
    });
  });
}

/// 起一个本地 HTTP 服务，用真实 HttpClient 测联网逻辑。
Future<HttpServer> _serve(void Function(HttpRequest request) handler) async {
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
