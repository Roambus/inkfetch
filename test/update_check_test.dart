import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:inkfetch/core/github_api.dart';
import 'package:inkfetch/core/update_check.dart';

void main() {
  group('compareSemanticVersions', () {
    test('按段比较数字', () {
      expect(compareSemanticVersions('3.1.0', '3.0.0'), greaterThan(0));
      expect(compareSemanticVersions('3.0.0', '3.1.0'), lessThan(0));
      expect(compareSemanticVersions('3.1.0', '3.1.0+17'), 0);
      expect(compareSemanticVersions('v3.10.0', '3.9.9'), greaterThan(0));
    });

    test('忽略预发布后缀，缺失段按 0', () {
      expect(compareSemanticVersions('3.1.0-beta', '3.1.0'), 0);
      expect(compareSemanticVersions('3.1', '3.1.0'), 0);
      expect(compareSemanticVersions('', '0.0.0'), 0);
    });
  });

  group('UpdateCheckResult assets', () {
    const windowsPortable = UpdateAsset(
      name: 'InkFetch-3.1.0-windows-x64.exe',
      browserDownloadUrl: 'https://github.com/Roambus/inkfetch/releases/download/v3.1.0/app.exe',
    );
    const windowsSetup = UpdateAsset(
      name: 'InkFetch-3.1.0-windows-x64-setup.exe',
      browserDownloadUrl: 'https://example.test/setup.exe',
    );
    const arm64 = UpdateAsset(
      name: 'InkFetch-3.1.0-android-arm64-v8a.apk',
      browserDownloadUrl: 'https://example.test/arm64.apk',
    );
    const universal = UpdateAsset(
      name: 'InkFetch-3.1.0-android-universal.apk',
      browserDownloadUrl: 'https://example.test/universal.apk',
    );
    const result = UpdateCheckResult(
      latest: '3.1.0',
      current: '3.0.0',
      releaseUrl: 'https://github.com/Roambus/inkfetch/releases/tag/v3.1.0',
      assets: [windowsSetup, windowsPortable, arm64, universal],
    );

    test('Windows 只选单文件便携版，不选 setup', () {
      expect(result.assetFor(android: false), windowsPortable);
    });

    test('Android 优先匹配 ABI，缺失时回退 universal', () {
      expect(result.assetFor(android: true, androidAbi: 'arm64-v8a'), arm64);
      expect(result.assetFor(android: true, androidAbi: 'x86_64'), universal);
    });

    test('无适配资产返回 null', () {
      const empty = UpdateCheckResult(
        latest: '3.1.0',
        current: '3.0.0',
        releaseUrl: '',
      );
      expect(empty.assetFor(android: false), isNull);
      expect(empty.assetFor(android: true), isNull);
    });
  });

  group('checkForUpdate GitHub Release', () {
    test('读取 tag、说明、资产与 digest', () async {
      late String requested;
      final result = await checkForUpdate(
        currentVersion: '3.0.0',
        apiGet: (url) async {
          requested = url;
          return GitHubApiResponse(
            statusCode: 200,
            body: '''
{
  "tag_name": "v3.1.0",
  "html_url": "https://github.com/Roambus/inkfetch/releases/tag/v3.1.0",
  "body": "## 新功能\\n- Markdown",
  "assets": [{
    "name": "InkFetch-3.1.0-windows-x64.exe",
    "browser_download_url": "https://example.test/app.exe",
    "size": 12345,
    "digest": "sha256:ABCDEF"
  }]
}
''',
          );
        },
      );
      expect(requested, contains('/Roambus/inkfetch/releases/latest'));
      expect(result!.latest, '3.1.0');
      expect(result.hasUpdate, isTrue);
      expect(result.notes, contains('Markdown'));
      expect(result.assets.single.size, 12345);
      expect(result.assets.single.digest, 'abcdef');
    });

    test('SHA256SUMS.txt 按产物名匹配并补全 digest（大小写容错）', () async {
      final result = await checkForUpdate(
        currentVersion: '3.0.0',
        apiGet: (_) async => GitHubApiResponse(
          statusCode: 200,
          body: '''
{
  "tag_name": "v3.2.1",
  "html_url": "https://github.com/Roambus/inkfetch/releases/tag/v3.2.1",
  "assets": [
    {
      "name": "InkFetch-3.2.1-windows-x64.exe",
      "browser_download_url": "https://example.test/app.exe",
      "size": 12000000
    },
    {
      "name": "SHA256SUMS.txt",
      "browser_download_url": "https://example.test/SHA256SUMS.txt",
      "size": 400
    }
  ]
}
''',
        ),
        assetGet: (url, headers) async => http.Response(
          'AAAA1111BBBB2222CCCC3333DDDD4444EEEE5555FFFF6666AAAA7777BBBB8888  inkfetch-3.2.1-windows-x64.exe\n'
          '99990000  other-file.txt\n',
          200,
        ),
      );
      final portable = result!.assets.firstWhere(
        (a) => a.name.endsWith('windows-x64.exe'),
      );
      expect(
        portable.digest,
        'aaaa1111bbbb2222cccc3333dddd4444eeee5555ffff6666aaaa7777bbbb8888',
      );
    });

    test('SHA256SUMS.txt 拉取失败时回退：digest 保持为空', () async {
      final result = await checkForUpdate(
        currentVersion: '3.0.0',
        apiGet: (_) async => GitHubApiResponse(
          statusCode: 200,
          body: '''
{
  "tag_name": "v3.2.1",
  "html_url": "https://github.com/Roambus/inkfetch/releases/tag/v3.2.1",
  "assets": [
    {
      "name": "InkFetch-3.2.1-windows-x64.exe",
      "browser_download_url": "https://example.test/app.exe",
      "size": 12000000
    },
    {
      "name": "SHA256SUMS.txt",
      "browser_download_url": "https://example.test/SHA256SUMS.txt",
      "size": 400
    }
  ]
}
''',
        ),
        assetGet: (url, headers) async => throw Exception('network down'),
      );
      expect(result!.assets.first.digest, isNull);
    });

    test('无更新时 hasUpdate 为 false', () async {
      final result = await checkForUpdate(
        currentVersion: '3.1.0',
        apiGet: (_) async => GitHubApiResponse(
          statusCode: 200,
          body: '{"tag_name":"v3.1.0","assets":[]}',
        ),
      );
      expect(result!.hasUpdate, isFalse);
    });

    test('预发布与草稿不作为稳定更新', () async {
      for (final body in [
        '{"tag_name":"v3.2.0-beta","prerelease":true}',
        '{"tag_name":"v3.2.0","draft":true}',
      ]) {
        final result = await checkForUpdate(
          currentVersion: '3.1.0',
          apiGet: (_) async => GitHubApiResponse(statusCode: 200, body: body),
        );
        expect(result, isNull);
      }
    });

    test('404 返回 null，网络错误抛可展示异常，坏 JSON 抛异常', () async {
      expect(
        await checkForUpdate(
          currentVersion: '3.0.0',
          apiGet: (_) async => GitHubApiResponse(statusCode: 404, body: ''),
        ),
        isNull,
      );
      await expectLater(
        checkForUpdate(
          currentVersion: '3.0.0',
          apiGet: (_) async => const GitHubApiResponse(
            statusCode: null,
            body: '',
            networkError: 'offline',
          ),
        ),
        throwsA(isA<UpdateCheckException>()),
      );
      await expectLater(
        checkForUpdate(
          currentVersion: '3.0.0',
          apiGet: (_) async => GitHubApiResponse(statusCode: 200, body: 'bad'),
        ),
        throwsA(isA<UpdateCheckException>()),
      );
    });
  });
}
