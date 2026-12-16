import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/discovery.dart';
import 'package:inkfetch/core/github_api.dart';
import 'package:inkfetch/core/github_release.dart';
import 'package:inkfetch/core/kv_store.dart';
import 'package:inkfetch/core/platform.dart';
import 'package:inkfetch/state/app_controller.dart';
import 'package:inkfetch/ui/home_page.dart';

class _MemoryStore implements KeyValueStore {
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

GitHubReleaseAsset _asset(String name, {int downloads = 0, String? digest}) =>
    GitHubReleaseAsset(
      name: name,
      size: 1024,
      downloadUrl: 'https://github.com/o/r/releases/download/v1/$name',
      downloadCount: downloads,
      digest: digest,
    );

GitHubRelease _release(
  String tag, {
  bool prerelease = false,
  List<GitHubReleaseAsset>? assets,
  String body = '',
}) => GitHubRelease(
  tag: tag,
  name: tag,
  prerelease: prerelease,
  assets: assets ?? [_asset('$tag-windows-x64.exe')],
  publishedAt: DateTime.utc(2026, 12, 1),
  body: body,
);

Future<void> tapVisible(WidgetTester tester, Finder finder) async {
  await tester.scrollUntilVisible(
    finder,
    240,
    scrollable: find.byType(Scrollable).first,
  );
  await tester.pump();
  await tester.tap(finder);
  await tester.pump();
}

void main() {
  group('资产识别、筛选与推荐', () {
    final assets = <GitHubReleaseAsset>[
      for (var i = 0; i < 30; i++)
        _asset('app-windows-x64-$i.zip', downloads: i),
      _asset('InkFetch-3.3.1-windows-x64-setup.exe', downloads: 100),
      _asset('InkFetch-3.3.1-windows-x64-portable.zip', downloads: 90),
      _asset('app-windows-arm64.zip'),
      _asset('app-android-arm64-v8a.apk', downloads: 80),
      _asset('app-android-armeabi-v7a.apk', downloads: 70),
      _asset('app-android-universal.apk', downloads: 60),
      _asset('app-linux-x86_64.AppImage'),
      _asset('app-macos-arm64.dmg'),
      _asset('SHA256SUMS.txt'),
    ];

    test('至少 30 个混合资产可按名称、平台、类型筛选并清空', () {
      expect(assets.length, greaterThanOrEqualTo(30));
      final byName = filterAndRankReleaseAssets(
        assets,
        filter: const ReleaseAssetFilter(query: 'android arm64'),
      );
      expect(byName.single.name, 'app-android-arm64-v8a.apk');

      final windows = filterAndRankReleaseAssets(
        assets,
        filter: const ReleaseAssetFilter(
          platform: ReleaseAssetPlatform.windows,
        ),
      );
      expect(windows, isNotEmpty);
      expect(
        windows.every(
          (asset) =>
              classifyReleaseAssetPlatform(asset.name) ==
                  ReleaseAssetPlatform.windows ||
              classifyReleaseAssetPlatform(asset.name) ==
                  ReleaseAssetPlatform.other,
        ),
        isTrue,
      );
      // 未标平台的校验清单不会被平台筛选藏掉。
      expect(windows.map((asset) => asset.name), contains('SHA256SUMS.txt'));
      expect(
        windows.where(
          (asset) =>
              classifyReleaseAssetPlatform(asset.name) ==
              ReleaseAssetPlatform.android,
        ),
        isEmpty,
      );

      final installers = filterAndRankReleaseAssets(
        assets,
        filter: const ReleaseAssetFilter(kind: ReleaseAssetKind.installer),
      );
      expect(
        installers.map((asset) => asset.name),
        containsAll([
          'InkFetch-3.3.1-windows-x64-setup.exe',
          'app-android-arm64-v8a.apk',
        ]),
      );
      final portable = filterAndRankReleaseAssets(
        assets,
        filter: const ReleaseAssetFilter(kind: ReleaseAssetKind.portable),
      );
      expect(
        portable.map((asset) => asset.name),
        contains('InkFetch-3.3.1-windows-x64-portable.zip'),
      );
      expect(
        portable.every(
          (asset) =>
              classifyReleaseAssetKind(asset.name) == ReleaseAssetKind.portable,
        ),
        isTrue,
      );
      final cleared = filterAndRankReleaseAssets(assets);
      expect(cleared, hasLength(assets.length));
    });

    test('Windows 匹配项置顶，安装版与便携版都保留且有推荐标记', () {
      final ranked = filterAndRankReleaseAssets(
        assets,
        device: const ReleaseDeviceProfile(
          platform: ReleaseAssetPlatform.windows,
        ),
      );
      final firstNames = ranked.take(8).map((asset) => asset.name).toList();
      expect(firstNames, contains('InkFetch-3.3.1-windows-x64-setup.exe'));
      expect(firstNames, contains('InkFetch-3.3.1-windows-x64-portable.zip'));
      expect(
        rateReleaseAsset(
          _asset('InkFetch-windows-x64-setup.exe'),
          const ReleaseDeviceProfile(platform: ReleaseAssetPlatform.windows),
        ).recommended,
        isTrue,
      );
      expect(
        ranked.any((asset) => asset.name == 'app-android-arm64-v8a.apk'),
        isTrue,
        reason: '推荐置顶不能隐藏其他平台资产',
      );
    });

    test('Android 当前 ABI 优先，其他 ABI 不被隐藏', () {
      const device = ReleaseDeviceProfile(
        platform: ReleaseAssetPlatform.android,
        androidAbi: 'arm64-v8a',
      );
      final ranked = filterAndRankReleaseAssets(assets, device: device);
      final arm64Index = ranked.indexWhere(
        (asset) => asset.name == 'app-android-arm64-v8a.apk',
      );
      final armv7Index = ranked.indexWhere(
        (asset) => asset.name == 'app-android-armeabi-v7a.apk',
      );
      final universalIndex = ranked.indexWhere(
        (asset) => asset.name == 'app-android-universal.apk',
      );
      expect(arm64Index, greaterThanOrEqualTo(0));
      expect(arm64Index, lessThan(armv7Index));
      expect(arm64Index, lessThan(universalIndex));
      expect(ranked[arm64Index].name, 'app-android-arm64-v8a.apk');
      expect(
        rateReleaseAsset(
          assets.firstWhere((a) => a.name == 'app-android-armeabi-v7a.apk'),
          device,
        ).recommended,
        isFalse,
      );
      expect(
        ranked.any((asset) => asset.name == 'app-android-armeabi-v7a.apk'),
        isTrue,
      );
    });

    test('平台与类型偏好可往返持久化，损坏数据安全回退', () async {
      final store = _MemoryStore();
      final preferences = ReleaseAssetPreferences(store: store);
      await preferences.save(
        const ReleaseAssetFilter(
          query: 'not-persisted',
          platform: ReleaseAssetPlatform.android,
          kind: ReleaseAssetKind.installer,
        ),
      );
      final loaded = await preferences.load();
      expect(loaded.platform, ReleaseAssetPlatform.android);
      expect(loaded.kind, ReleaseAssetKind.installer);
      expect(loaded.query, isEmpty);

      store.data[ReleaseAssetPreferences.storageKey] = '{broken';
      final fallback = await preferences.load();
      expect(fallback.platform, ReleaseAssetPlatform.any);
      expect(fallback.kind, ReleaseAssetKind.any);
    });
  });

  group('Release 历史分页 API', () {
    test('解析下一页、按 tag 去重所需字段并报告是否满页', () async {
      final requestedUrls = <String>[];
      final discovery = GitHubDiscovery(
        cache: DiscoveryCache(store: _MemoryStore()),
        apiGet: (url, options) async {
          requestedUrls.add(url);
          return GitHubApiResponse(
            statusCode: 200,
            body: jsonEncode([
              {
                'tag_name': 'v1.0.0',
                'prerelease': false,
                'assets': const <Object?>[],
              },
              {'tag_name': '', 'draft': true, 'assets': const <Object?>[]},
            ]),
          );
        },
      );
      const repo = GitHubRepository(
        owner: 'o',
        name: 'r',
        fullName: 'o/r',
        description: 'demo',
        defaultBranch: 'main',
        htmlUrl: 'https://github.com/o/r',
      );
      final page = await discovery.loadMoreReleases(repo, page: 2);
      expect(page.page, 2);
      expect(page.releases.single.tag, 'v1.0.0');
      expect(page.hasMore, isFalse);
      expect(requestedUrls.single, contains('per_page=30&page=2'));
    });
  });

  group('首页 Release 浏览', () {
    setUp(() {
      NativeBridge.androidAbi = null;
    });

    Future<AppController> pumpHome(
      WidgetTester tester, {
      required RepositoryDiscovery discovery,
      required Future<GitHubReleasePage> Function(int page, bool refresh)
      onPage,
      Size size = const Size(1280, 1000),
    }) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final controller = AppController()
        ..initialized = true
        ..repositoryDetail = discovery
        ..discoveryOverride = _FakePagedDiscovery(onPage);
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(useMaterial3: true),
          home: Scaffold(body: HomePage(controller: controller)),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pumpAndSettle();
      return controller;
    }

    testWidgets('版本选择器默认最新版本（含预发布），版本说明与资产同步切换', (tester) async {
      final stable = _release(
        'v3.3.1',
        body: '# Stable Notes\n\nStable release body.',
        assets: [_asset('stable-windows-x64.zip')],
      );
      final beta = _release(
        'v3.4.0-beta.1',
        prerelease: true,
        body: '# Beta Notes\n\nBeta release body.',
        assets: [_asset('beta-windows-x64.zip')],
      );
      final old = _release(
        'v3.2.0',
        body: '# Old Notes\n\nOld release body.',
        assets: [_asset('old-windows-x64.zip')],
      );
      final discovery = RepositoryDiscovery(
        repository: const GitHubRepository(
          owner: 'o',
          name: 'r',
          fullName: 'o/r',
          description: 'demo',
          defaultBranch: 'main',
          htmlUrl: 'https://github.com/o/r',
        ),
        stable: stable,
        preview: beta,
        releases: [beta, stable, old],
        releaseHasMore: false,
        releasesUpdatedAt: DateTime.utc(2026, 12, 10, 8),
      );
      await pumpHome(
        tester,
        discovery: discovery,
        onPage: (page, refresh) async =>
            GitHubReleasePage(releases: const [], page: page, hasMore: false),
      );

      // 旧的版本与历史卡片、搜索、预发布筛选和资产筛选全部移除。
      expect(find.text('版本与历史 Release'), findsNothing);
      expect(find.byKey(const ValueKey('release-version-search')), findsNothing);
      expect(
        find.byKey(const ValueKey('release-asset-name-filter')),
        findsNothing,
      );
      expect(find.text('最新稳定版'), findsNothing);
      expect(find.text('最新预览版'), findsNothing);
      expect(find.text('包含预发布'), findsNothing);

      // 默认选中最新的版本（即使它是预发布）。
      final selector = find.byKey(const ValueKey('release-version-selector'));
      expect(selector, findsOneWidget);
      expect(
        find.descendant(of: selector, matching: find.text('v3.4.0-beta.1')),
        findsOneWidget,
      );
      expect(find.text('beta-windows-x64.zip'), findsOneWidget);
      expect(find.text('Beta Notes'), findsOneWidget);
      expect(find.text('Stable Notes'), findsNothing);

      // 打开版本选择器，切换到旧版本。
      await tapVisible(tester, selector);
      await tester.pumpAndSettle();
      expect(find.text('选择版本'), findsOneWidget);
      expect(find.byKey(const ValueKey('version-option-v3.3.1')), findsOneWidget);
      expect(find.byKey(const ValueKey('version-option-v3.2.0')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('version-option-v3.2.0')));
      await tester.pumpAndSettle();

      // 版本卡片、资产和版本说明一起切换，且只保留一个版本说明卡片。
      expect(
        find.descendant(of: selector, matching: find.text('v3.2.0')),
        findsOneWidget,
      );
      expect(find.text('old-windows-x64.zip'), findsOneWidget);
      expect(find.text('old-windows-x64.zip'), findsOneWidget);
      expect(find.text('beta-windows-x64.zip'), findsNothing);
      expect(find.text('Old Notes'), findsOneWidget);
      expect(find.text('Beta Notes'), findsNothing);
      expect(find.text('Stable Notes'), findsNothing);
      expect(find.text('版本说明'), findsOneWidget);
      expect(find.text('项目说明'), findsOneWidget);
      expect(find.byKey(const ValueKey('doc-translate-readme:o/r')), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('360px 窄屏下版本选择器、折叠说明不溢出且可展开收起', (tester) async {
      final longBody = [
        '# Release Notes',
        '',
        for (var i = 0; i < 24; i++)
          'Paragraph $i explains the changes in this release with enough English text to exceed the collapsed preview height.',
      ].join('\n');
      final release = _release(
        'v1.0.0',
        body: longBody,
        assets: [
          _asset('windows-x64-setup.exe'),
          _asset('android-arm64-v8a.apk'),
          _asset('SHA256SUMS.txt'),
        ],
      );
      final discovery = RepositoryDiscovery(
        repository: const GitHubRepository(
          owner: 'o',
          name: 'r',
          fullName: 'o/r',
          description: 'demo',
          defaultBranch: 'main',
          htmlUrl: 'https://github.com/o/r',
        ),
        stable: release,
        releases: [release],
      );
      await pumpHome(
        tester,
        discovery: discovery,
        size: const Size(360, 900),
        onPage: (page, refresh) async =>
            GitHubReleasePage(releases: const [], page: page, hasMore: false),
      );

      expect(
        find.byKey(const ValueKey('release-version-selector')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('release-asset-name-filter')),
        findsNothing,
      );
      // 非中文版本说明显示翻译按钮，长内容默认折叠并显示展开按钮。
      final translate = find.byKey(
        const ValueKey('doc-translate-release:o/r@v1.0.0'),
      );
      final expand = find.byKey(
        const ValueKey('doc-expand-release:o/r@v1.0.0'),
      );
      await tester.scrollUntilVisible(
        expand,
        240,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      expect(translate, findsOneWidget);
      expect(expand, findsOneWidget);
      expect(find.text('展开'), findsOneWidget);
      await tester.tap(expand);
      await tester.pumpAndSettle();
      expect(find.text('收起'), findsOneWidget);
      await tester.tap(expand);
      await tester.pumpAndSettle();
      expect(find.text('展开'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('选择器内加载更多去重、失败保留数据并可重试', (tester) async {
      final first = _release(
        'v2.0.0',
        body: 'First release notes',
        assets: [for (var i = 0; i < 9; i++) _asset('v2-asset-$i.zip')],
      );
      final second = _release('v1.9.0', body: 'Second release notes');
      final third = _release(
        'v1.8.0',
        body: 'Third release notes',
        assets: const [],
      );
      final pageCalls = <int>[];
      var failNext = true;
      final discovery = RepositoryDiscovery(
        repository: const GitHubRepository(
          owner: 'o',
          name: 'r',
          fullName: 'o/r',
          description: 'demo',
          defaultBranch: 'main',
          htmlUrl: 'https://github.com/o/r',
        ),
        stable: first,
        releases: [first, second],
        releaseHasMore: true,
      );
      await pumpHome(
        tester,
        discovery: discovery,
        onPage: (page, refresh) async {
          pageCalls.add(page);
          if (failNext) {
            failNext = false;
            throw const DiscoveryException('offline');
          }
          return GitHubReleasePage(
            releases: [second, third],
            page: page,
            hasMore: false,
          );
        },
      );

      await tapVisible(tester, find.text('展开全部 9 个文件'));
      await tester.pump();
      expect(find.text('收起文件列表'), findsOneWidget);

      final selector = find.byKey(const ValueKey('release-version-selector'));
      await tapVisible(tester, selector);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('version-option-v1.9.0')), findsOneWidget);
      expect(find.byKey(const ValueKey('version-option-v1.8.0')), findsNothing);

      // 第一次加载失败：保留已加载选项并显示错误，可继续重试。
      await tester.tap(find.byKey(const ValueKey('release-load-more')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pumpAndSettle();
      expect(find.textContaining('版本列表加载失败'), findsWidgets);
      expect(find.byKey(const ValueKey('version-option-v1.9.0')), findsOneWidget);
      expect(find.byKey(const ValueKey('release-load-more')), findsOneWidget);

      // 第二次重试成功：加入第三页且与已有数据去重，加载更多按钮消失。
      await tester.tap(find.byKey(const ValueKey('release-load-more')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pumpAndSettle();
      expect(pageCalls, [2, 2]);
      expect(find.byKey(const ValueKey('version-option-v1.8.0')), findsOneWidget);
      expect(find.byKey(const ValueKey('release-load-more')), findsNothing);

      await tester.tap(find.byKey(const ValueKey('version-option-v1.8.0')));
      await tester.pumpAndSettle();
      expect(
        find.descendant(of: selector, matching: find.text('v1.8.0')),
        findsOneWidget,
      );
      expect(find.text('Third release notes'), findsOneWidget);
      expect(find.text('这个版本没有附带文件。'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}

class _FakePagedDiscovery extends GitHubDiscovery {
  _FakePagedDiscovery(this.onPage);

  final Future<GitHubReleasePage> Function(int page, bool refresh) onPage;

  @override
  Future<GitHubReleasePage> loadMoreReleases(
    GitHubRepository repository, {
    required int page,
    bool refresh = false,
  }) => onPage(page, refresh);
}
