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
}) => GitHubRelease(
  tag: tag,
  name: tag,
  prerelease: prerelease,
  assets: assets ?? [_asset('$tag-windows-x64.exe')],
  publishedAt: DateTime.utc(2026, 12, 1),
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
      return controller;
    }

    testWidgets('版本搜索、预发布筛选与资产清空在真实首页生效', (tester) async {
      final stable = _release(
        'v3.3.1',
        assets: [
          for (var i = 0; i < 8; i++)
            _asset('windows-x64-$i.zip', downloads: i),
          _asset('android-arm64-v8a.apk'),
          _asset('SHA256SUMS.txt'),
        ],
      );
      final beta = _release('v3.4.0-beta.1', prerelease: true);
      final old = _release('v3.2.0');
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
        releaseHasMore: true,
        releasesUpdatedAt: DateTime.utc(2026, 12, 10, 8),
      );
      await pumpHome(
        tester,
        discovery: discovery,
        onPage: (page, refresh) async =>
            GitHubReleasePage(releases: const [], page: page, hasMore: false),
      );
      await tester.pumpAndSettle();

      expect(find.text('最新稳定版'), findsOneWidget);
      expect(find.text('最新预览版'), findsOneWidget);
      await tester.enterText(
        find.byKey(const ValueKey('release-version-search')),
        '3.2.0',
      );
      await tester.pump();
      expect(find.textContaining('v3.2.0'), findsWidgets);
      expect(find.text('正式版本'), findsOneWidget);
      expect(find.text('最新稳定版'), findsNothing);

      await tapVisible(tester, find.byTooltip('清空版本搜索'));
      await tapVisible(tester, find.text('包含预发布'));
      await tester.pump();
      expect(find.text('预发布版本'), findsNothing);
      await tapVisible(tester, find.text('包含预发布'));

      final assetField = find.byKey(
        const ValueKey('release-asset-name-filter'),
      );
      expect(assetField, findsNWidgets(2));
      await tester.enterText(assetField.first, 'android');
      await tester.pump();
      expect(find.text('android-arm64-v8a.apk'), findsOneWidget);
      expect(find.text('windows-x64-7.zip'), findsNothing);
      expect(find.textContaining('个资产被筛选条件隐藏'), findsOneWidget);
      await tapVisible(tester, find.text('清空筛选').first);
      expect(find.text('android-arm64-v8a.apk'), findsOneWidget);
      expect(find.text('windows-x64-7.zip'), findsOneWidget);
      expect(
        tester
            .widget<EditableText>(
              find.descendant(
                of: assetField.first,
                matching: find.byType(EditableText),
              ),
            )
            .controller
            .text,
        isEmpty,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('360px 窄屏下版本搜索和资产过滤控件不溢出', (tester) async {
      final stable = _release(
        'v1.0.0',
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
        stable: stable,
        releases: [stable],
      );
      await pumpHome(
        tester,
        discovery: discovery,
        size: const Size(360, 900),
        onPage: (page, refresh) async =>
            GitHubReleasePage(releases: const [], page: page, hasMore: false),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('release-version-search')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('release-asset-name-filter')),
        findsOneWidget,
      );
      await tester.enterText(
        find.byKey(const ValueKey('release-asset-name-filter')),
        'arm64',
      );
      await tester.pump();
      expect(find.text('1 / 3 个文件'), findsOneWidget);
      expect(find.textContaining('被筛选条件隐藏'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('加载更多去重、失败保留数据、重试成功且展开状态不丢', (tester) async {
      final first = _release(
        'v2.0.0',
        assets: [for (var i = 0; i < 9; i++) _asset('v2-asset-$i.zip')],
      );
      final second = _release('v1.9.0');
      final third = _release('v1.8.0');
      var pageCalls = 0;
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
          pageCalls++;
          expect(page, 2);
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
      await tester.pumpAndSettle();

      await tapVisible(tester, find.text('展开全部 9 个文件'));
      expect(find.text('收起文件列表'), findsOneWidget);

      await tapVisible(tester, find.text('加载更多历史版本'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.textContaining('已保留当前列表'), findsOneWidget);
      expect(find.text('v1.9.0'), findsOneWidget);
      expect(find.text('重试加载'), findsOneWidget);
      expect(find.text('收起文件列表'), findsOneWidget);

      await tapVisible(tester, find.text('重试加载'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(pageCalls, 2);
      expect(find.text('v1.8.0'), findsOneWidget);
      expect(find.text('v1.9.0'), findsOneWidget);
      expect(find.text('加载更多历史版本'), findsNothing);
      expect(find.textContaining('已加载的 3 个版本'), findsOneWidget);
      expect(find.text('收起文件列表'), findsOneWidget);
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
