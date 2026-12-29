import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/discovery.dart';
import 'package:inkfetch/core/github_api.dart';
import 'package:inkfetch/core/github_release.dart';
import 'package:inkfetch/core/kv_store.dart';
import 'package:inkfetch/core/models.dart';

class MemoryStore implements KeyValueStore {
  final Map<String, String> data = {};

  @override
  Future<void> clear() async => data.clear();

  @override
  Future<String?> read(String key) async => data[key];

  @override
  Future<Map<String, String>> readAll({String? prefix}) async => {
    for (final entry in data.entries)
      if (prefix == null || entry.key.startsWith(prefix))
        entry.key: entry.value,
  };

  @override
  Future<void> remove(String key) async => data.remove(key);

  @override
  Future<void> write(String key, String value) async => data[key] = value;
}

void main() {
  late MemoryStore store;
  late Map<String, Object?> routes;
  late List<String> requested;

  setUp(() {
    store = MemoryStore();
    requested = [];
    routes = {};
  });

  GitHubDiscovery createDiscovery({bool fail = false}) {
    return GitHubDiscovery(
      cache: DiscoveryCache(store: store),
      apiGet: (url, options) async {
        requested.add(url);
        if (fail) {
          return const GitHubApiResponse(networkError: 'offline');
        }
        final path = Uri.parse(url).path;
        final body = routes[path];
        if (body == null) {
          return const GitHubApiResponse(statusCode: 404);
        }
        return GitHubApiResponse(statusCode: 200, body: jsonEncode(body));
      },
    );
  }

  GitHubRepository repo({String owner = 'flutter', String name = 'flutter'}) {
    return GitHubRepository(
      owner: owner,
      name: name,
      fullName: '$owner/$name',
      description: 'demo',
      defaultBranch: 'master',
      htmlUrl: 'https://github.com/$owner/$name',
    );
  }

  test('项目名搜索按 star 降序，owner/repo 与用户页识别正确', () async {
    routes['/search/repositories'] = {
      'items': [
        {'full_name': 'a/low', 'stargazers_count': 2},
        {'full_name': 'a/high', 'stargazers_count': 900},
      ],
    };
    final discovery = createDiscovery();
    final result = await discovery.search('flutter');
    expect(result.kind, DiscoveryKind.repositories);
    expect(result.repositories.map((r) => r.fullName), ['a/high', 'a/low']);

    await expectLater(
      discovery.search('https://github.com/flutter'),
      throwsA(isA<DiscoveryException>()),
    );
  });

  test('用户页请求公开仓库并按 star 排序', () async {
    routes['/users/alice/repos'] = [
      {'full_name': 'alice/b', 'stargazers_count': 3},
      {
        'full_name': 'alice/a',
        'stargazers_count': 20,
        'description': '简介',
        'language': 'Dart',
      },
    ];
    final result = await createDiscovery().search(
      'https://github.com/alice?tab=repositories',
    );
    expect(result.kind, DiscoveryKind.userRepositories);
    expect(result.owner, 'alice');
    expect(result.repositories.first.fullName, 'alice/a');
    expect(result.repositories.first.description, '简介');
  });

  test('残缺 GitHub 链接与 owner/repo 能补全并识别', () async {
    final discovery = createDiscovery();
    for (final input in [
      'flutter/flutter',
      'github.com/flutter/flutter',
      'https://github.com/flutter/flutter/releases',
      'https://github.com/flutter/flutter/tree/master/packages',
    ]) {
      final result = await discovery.search(input);
      expect(result.kind, DiscoveryKind.repository, reason: input);
    }
    final user = discovery.repositoryFromQuery('github.com/flutter');
    expect(user, isNull);
  });

  test('仓库根链接进入详情，具体 ZIP 与 Release 资产仍是文件', () async {
    final discovery = createDiscovery();
    final repository = await discovery.search(
      'https://github.com/flutter/flutter',
    );
    expect(repository.kind, DiscoveryKind.repository);

    final zip = await discovery.search(
      'https://github.com/flutter/flutter/archive/refs/heads/master.zip',
    );
    expect(zip.kind, DiscoveryKind.file);
    expect(zip.file!.filename.endsWith('.zip'), isTrue);

    final asset = await discovery.search(
      'https://github.com/flutter/flutter/releases/download/3.0.0/app.zip',
    );
    expect(asset.kind, DiscoveryKind.file);
    expect(asset.file!.filename, 'app.zip');

    // blob 一定指向具体文件；LICENSE、Makefile 等没有扩展名也不能
    // 被扩展名启发式误判成仓库页。
    for (final path in ['LICENSE', 'Makefile', 'src/main']) {
      final blob = await discovery.search(
        'https://github.com/flutter/flutter/blob/master/$path',
      );
      expect(blob.kind, DiscoveryKind.file, reason: path);
      expect(blob.file!.kind, UrlKind.raw, reason: path);
    }
  });

  test('README 中文优先，稳定版与预览版分别取最新', () async {
    routes['/repos/flutter/flutter'] = {
      'full_name': 'flutter/flutter',
      'description': 'SDK',
      'default_branch': 'master',
      'stargazers_count': 123,
    };
    routes['/repos/flutter/flutter/releases'] = [
      {
        'tag_name': 'v4-beta',
        'prerelease': true,
        'assets': [
          {'name': 'beta.zip', 'size': 20},
        ],
      },
      {
        'tag_name': 'v3-stable',
        'prerelease': false,
        'assets': [
          {'name': 'stable.zip', 'size': 10},
        ],
      },
    ];
    routes['/repos/flutter/flutter/contents/'] = [
      {'name': 'README.md', 'type': 'file', 'path': 'README.md'},
      {'name': 'README.zh-CN.md', 'type': 'file', 'path': 'README.zh-CN.md'},
    ];
    routes['/repos/flutter/flutter/contents/README.zh-CN.md'] = {
      'content': base64Encode(utf8.encode('# 中文说明')),
    };

    final detail = await createDiscovery().openRepository(repo());
    expect(detail.readme, contains('中文说明'));
    expect(detail.readmePath, 'README.zh-CN.md');
    expect(detail.stable!.tag, 'v3-stable');
    expect(detail.preview!.tag, 'v4-beta');
    expect(detail.archiveUrl, endsWith('/archive/HEAD.zip'));
  });

  test('中文 README 在子目录里时也要优先取中文版', () async {
    // 很多项目把多语言 README 放在子目录里（immich 的 readme_i18n/、
    // 各类 docs/ 目录）。只看仓库根目录就永远只能拿到英文版。
    routes['/repos/flutter/flutter'] = {
      'full_name': 'flutter/flutter',
      'description': 'SDK',
      'default_branch': 'master',
    };
    routes['/repos/flutter/flutter/contents/'] = [
      {'name': 'README.md', 'type': 'file', 'path': 'README.md'},
      {'name': 'readme_i18n', 'type': 'dir', 'path': 'readme_i18n'},
    ];
    routes['/repos/flutter/flutter/contents/readme_i18n'] = [
      {
        'name': 'README_zh_CN.md',
        'type': 'file',
        'path': 'readme_i18n/README_zh_CN.md',
      },
    ];
    routes['/repos/flutter/flutter/contents/readme_i18n/README_zh_CN.md'] = {
      'content': base64Encode(utf8.encode('# 中文说明')),
    };

    final detail = await createDiscovery().openRepository(repo());
    expect(detail.readme, contains('中文说明'));
    expect(detail.readmePath, 'readme_i18n/README_zh_CN.md');
  });

  test('中文写在文件名里的 README 同样优先', () async {
    routes['/repos/flutter/flutter'] = {
      'full_name': 'flutter/flutter',
      'description': 'SDK',
      'default_branch': 'master',
    };
    routes['/repos/flutter/flutter/contents/'] = [
      {'name': 'README.md', 'type': 'file', 'path': 'README.md'},
      {'name': '中文README.md', 'type': 'file', 'path': '中文README.md'},
    ];
    routes['/repos/flutter/flutter/contents/中文README.md'] = {
      'content': base64Encode(utf8.encode('# 中文说明')),
    };
    // 上面那个键是「解码后」的路径；真实请求走的是百分号编码，
    // 两种写法都登记一下，测试桩怎么取路径都能命中。
    routes['/repos/flutter/flutter/contents/${Uri.encodeComponent('中文README.md')}'] =
        {'content': base64Encode(utf8.encode('# 中文说明'))};

    final detail = await createDiscovery().openRepository(repo());
    expect(detail.readme, contains('中文说明'));
    expect(detail.readmePath, '中文README.md');
  });

  test('API 全部失败时仓库详情仍保留 ZIP 和网页入口', () async {
    final detail = await createDiscovery(fail: true).openRepository(repo());
    expect(detail.repository.fullName, 'flutter/flutter');
    expect(detail.archiveUrl, contains('flutter/flutter'));
    expect(detail.warning, contains('Release'));
    expect(detail.stable, isNull);
  });

  test('成功响应写缓存，缓存过期且断网时回退到陈旧缓存', () async {
    routes['/search/repositories'] = {
      'items': [
        {'full_name': 'a/cached', 'stargazers_count': 10},
      ],
    };
    final first = await createDiscovery().search('cached');
    expect(first.repositories, hasLength(1));

    // 让磁盘缓存过期，才会真正触发网络请求并回退到陈旧缓存。
    for (final key in store.data.keys.toList()) {
      final envelope = jsonDecode(store.data[key]!) as Map<String, dynamic>;
      envelope['at'] = DateTime.now()
          .subtract(const Duration(days: 2))
          .toIso8601String();
      store.data[key] = jsonEncode(envelope);
    }

    final offline = await createDiscovery(fail: true).search('cached');
    expect(offline.fromCache, isTrue);
    expect(offline.stale, isTrue);
    expect(offline.warning, contains('缓存'));
    expect(offline.repositories.single.fullName, 'a/cached');
  });

  test('Task19 三十个混合资产可筛选清空，Android ABI 推荐不隐藏其他项', () {
    GitHubReleaseAsset asset(String name) => GitHubReleaseAsset(
      name: name,
      size: 1,
      downloadUrl: 'https://example.com/$name',
    );

    final assets = [
      for (var i = 0; i < 30; i++) asset('windows-x64-$i.zip'),
      asset('android-arm64-v8a.apk'),
      asset('android-armeabi-v7a.apk'),
      asset('SHA256SUMS.txt'),
    ];
    expect(assets, hasLength(33));
    final filtered = filterAndRankReleaseAssets(
      assets,
      filter: const ReleaseAssetFilter(query: 'arm64'),
      device: const ReleaseDeviceProfile(
        platform: ReleaseAssetPlatform.android,
        androidAbi: 'arm64-v8a',
      ),
    );
    expect(filtered.single.name, 'android-arm64-v8a.apk');
    expect(
      filterAndRankReleaseAssets(
        assets,
        filter: const ReleaseAssetFilter(
          platform: ReleaseAssetPlatform.windows,
          kind: ReleaseAssetKind.archive,
        ),
      ),
      hasLength(30),
    );
    expect(filterAndRankReleaseAssets(assets), hasLength(assets.length));

    final android = filterAndRankReleaseAssets(
      assets,
      device: const ReleaseDeviceProfile(
        platform: ReleaseAssetPlatform.android,
        androidAbi: 'arm64-v8a',
      ),
    );
    expect(android.first.name, 'android-arm64-v8a.apk');
    expect(
      android.map((item) => item.name),
      contains('android-armeabi-v7a.apk'),
    );
  });

  test('Task19 历史 Release 下一页保留满页判断', () async {
    routes['/repos/flutter/flutter/releases'] = [
      for (var i = 0; i < 30; i++)
        {'tag_name': 'v2.$i.0', 'prerelease': false, 'assets': []},
    ];
    final page = await createDiscovery().loadMoreReleases(repo(), page: 2);
    expect(page.page, 2);
    expect(page.releases, hasLength(30));
    expect(page.hasMore, isTrue);
    expect(requested.single, contains('page=2'));
  });

  test('默认 README 与列目录并发请求，重复打开命中内存缓存不再发网络请求', () async {
    routes['/repos/flutter/flutter'] = {
      'full_name': 'flutter/flutter',
      'description': 'SDK',
      'default_branch': 'master',
      'stargazers_count': 123,
    };
    routes['/repos/flutter/flutter/releases'] = <Map<String, Object?>>[];
    routes['/repos/flutter/flutter/readme'] = {
      'name': 'README.md',
      'path': 'README.md',
      'content': base64Encode(utf8.encode('# English README')),
    };
    routes['/repos/flutter/flutter/contents/'] = [
      {'name': 'README.md', 'type': 'file', 'path': 'README.md'},
    ];
    final discovery = createDiscovery();
    final detail = await discovery.openRepository(repo());
    expect(detail.readme, contains('English README'));
    expect(detail.readmePath, 'README.md');
    // /readme 直接拿到内容，不需要再取一次 contents/README.md。
    expect(
      requested.any((url) => url.contains('/contents/README.md')),
      isFalse,
    );
    expect(requested.any((url) => url.contains('/readme')), isTrue);
    final firstRoundCount = requested.length;
    final again = await discovery.openRepository(repo());
    expect(again.readme, contains('English README'));
    // 第二次完全走内存缓存。
    expect(requested.length, firstRoundCount);
  });

  test('新鲜缓存命中不告警，断网与限流回退陈旧缓存才给可操作提示', () async {
    routes['/search/repositories'] = {
      'items': [
        {'full_name': 'a/cached', 'stargazers_count': 10},
      ],
    };
    final discovery = createDiscovery();
    final first = await discovery.search('cached');
    expect(first.warning, isNull);
    expect(first.stale, isFalse);

    // 同一会话内命中未过期内存缓存：数据依旧新鲜，不应显示网络类告警。
    final second = await discovery.search('cached');
    expect(second.fromCache, isTrue);
    expect(second.stale, isFalse);
    expect(second.warning, isNull);

    // AI 搜索走合并检索时同样不应把正常缓存命中当成故障告警。
    final mergedFirst = await discovery.searchRepositoriesMerged(
      ['cached'],
      'cached',
    );
    expect(mergedFirst.warning, isNull);
    final merged = await discovery.searchRepositoriesMerged(
      ['cached'],
      'cached',
    );
    expect(merged.fromCache, isTrue);
    expect(merged.stale, isFalse);
    expect(merged.warning, isNull);

    // 让磁盘缓存过期，验证断网与限流回退时才出现告警。
    for (final key in store.data.keys.toList()) {
      final envelope = jsonDecode(store.data[key]!) as Map<String, dynamic>;
      envelope['at'] = DateTime.now()
          .subtract(const Duration(days: 2))
          .toIso8601String();
      store.data[key] = jsonEncode(envelope);
    }

    final offline = await createDiscovery(fail: true).search('cached');
    expect(offline.fromCache, isTrue);
    expect(offline.stale, isTrue);
    expect(offline.warning, contains('缓存'));
    expect(offline.warning, isNot(contains('Token')));

    final limited = await GitHubDiscovery(
      cache: DiscoveryCache(store: store),
      apiGet: (url, options) async => const GitHubApiResponse(
        statusCode: 403,
        body: '{"message":"API rate limit exceeded"}',
      ),
    ).search('cached');
    expect(limited.fromCache, isTrue);
    expect(limited.stale, isTrue);
    expect(limited.warning, contains('额度'));
    expect(limited.warning, contains('Token'));
  });
}
