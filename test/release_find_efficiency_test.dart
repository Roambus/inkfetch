import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/discovery.dart';
import 'package:inkfetch/core/github_release.dart';
import 'package:inkfetch/core/platform.dart';
import 'package:inkfetch/state/app_controller.dart';
import 'package:inkfetch/ui/home_page.dart';
import 'package:inkfetch/ui/widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _version = '9.9.9';
const _oldVersion = '9.8.0';
const _windowsInstaller = 'InkFetch-$_version-windows-x64-setup.exe';
const _androidArm64 = 'InkFetch-$_oldVersion-android-arm64-v8a.apk';

GitHubReleaseAsset _asset(String name, String version, {int downloads = 0}) =>
    GitHubReleaseAsset(
      name: name,
      size: 1024 * 1024,
      downloadUrl: 'https://github.com/o/r/releases/download/v$version/$name',
      downloadCount: downloads,
    );

/// 36 个混合资产。[includeAndroidArm64] 为 false 时用另一个 Windows 包补位，
/// 以便固定任务的 Android 目标只存在于第二页的旧 Release。
List<GitHubReleaseAsset> _mixedAssets(
  String version, {
  required bool includeAndroidArm64,
}) {
  return [
    for (var i = 0; i < 24; i++)
      _asset(
        'InkFetch-$version-windows-x64-build-$i.zip',
        version,
        downloads: 1000 + i,
      ),
    _asset('InkFetch-$version-windows-x64-setup.exe', version, downloads: 900),
    _asset(
      'InkFetch-$version-windows-x64-portable.zip',
      version,
      downloads: 800,
    ),
    _asset(
      'InkFetch-$version-windows-arm64-setup.exe',
      version,
      downloads: 700,
    ),
    if (includeAndroidArm64)
      _asset('InkFetch-$version-android-arm64-v8a.apk', version, downloads: 600)
    else
      _asset(
        'InkFetch-$version-windows-x64-symbols.zip',
        version,
        downloads: 600,
      ),
    _asset(
      'InkFetch-$version-android-armeabi-v7a.apk',
      version,
      downloads: 500,
    ),
    _asset('InkFetch-$version-android-universal.apk', version, downloads: 400),
    _asset('InkFetch-$version-linux-x86_64.AppImage', version, downloads: 300),
    _asset('InkFetch-$version-linux-amd64.deb', version, downloads: 200),
    _asset('InkFetch-$version-linux-arm64.tar.gz', version, downloads: 150),
    _asset('InkFetch-$version-macos-arm64.dmg', version, downloads: 100),
    _asset('SHA256SUMS.txt', version, downloads: 50),
    _asset('README.txt', version),
  ];
}

GitHubRelease _release(String version, List<GitHubReleaseAsset> assets) =>
    GitHubRelease(
      tag: 'v$version',
      name: 'InkFetch $version',
      prerelease: false,
      assets: assets,
      publishedAt: DateTime.utc(2026, 12, 1),
    );

class _ActionLog {
  final List<Map<String, Object?>> entries = [];
  String phase = 'setup';

  void click(String target) {
    entries.add({'phase': phase, 'type': 'click', 'target': target});
  }

  void input(String target, String text) {
    entries.add({
      'phase': phase,
      'type': 'textInputSession',
      'target': target,
      'characters': text.length,
      'text': text,
    });
  }

  void scroll(double pixels, double direction) {
    entries.add({
      'phase': phase,
      'type': 'scrollDrag',
      'pixels': double.parse(pixels.toStringAsFixed(1)),
      'direction': direction < 0 ? 'down' : 'up',
    });
  }

  int count(String type) => entries.where((e) => e['type'] == type).length;

  int get clicks => count('click');
  int get textInputs => count('textInputSession');
  int get scrollDrags => count('scrollDrag');
  int get userActions => entries.length;
  int get charactersTyped => entries
      .where((e) => e['type'] == 'textInputSession')
      .fold(0, (sum, e) => sum + (e['characters'] as int));
  double get scrollPixels => entries
      .where((e) => e['type'] == 'scrollDrag')
      .fold(0, (sum, e) => sum + (e['pixels'] as num).toDouble());

  Map<String, Object?> toJson() => {
    'clicks': clicks,
    'textInputSessions': textInputs,
    'charactersTyped': charactersTyped,
    'scrollDrags': scrollDrags,
    'scrollPixels': double.parse(scrollPixels.toStringAsFixed(1)),
    // 一次文本输入会话计一步；逐字符输入和键盘按键不单独计步。
    'userActions': userActions,
    'actionEntries': entries,
  };
}

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    NativeBridge.androidAbi = 'arm64-v8a';
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
  });

  void resetPlatform() {
    debugDefaultTargetPlatformOverride = null;
    NativeBridge.androidAbi = null;
  }

  Future<AppController> pumpHome(
    WidgetTester tester, {
    required GitHubRelease latest,
    required GitHubRelease older,
    required void Function(int page) onPage,
  }) async {
    tester.view.physicalSize = const Size(1280, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final repository = const GitHubRepository(
      owner: 'o',
      name: 'r',
      fullName: 'o/r',
      description: 'TR-19.3 fixture',
      defaultBranch: 'main',
      htmlUrl: 'https://github.com/o/r',
    );
    final discovery = RepositoryDiscovery(
      repository: repository,
      stable: latest,
      releases: [latest],
      releaseHasMore: true,
      releasesUpdatedAt: DateTime.utc(2026, 12, 10, 8),
    );
    final controller = AppController()
      ..initialized = true
      ..repositoryDetail = discovery
      ..discoveryOverride = _FakePagedDiscovery((page, refresh) async {
        onPage(page);
        return GitHubReleasePage(releases: [older], page: page, hasMore: false);
      });
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(useMaterial3: true),
        home: Scaffold(body: HomePage(controller: controller)),
      ),
    );
    await tester.pumpAndSettle();
    return controller;
  }

  ScrollController outerScroll(WidgetTester tester) => tester
      .widget<CustomScrollView>(find.byType(CustomScrollView))
      .controller!;

  Rect homeRect(WidgetTester tester) => tester.getRect(find.byType(HomePage));

  /// 用真实触摸拖拽把控件移入 1000px 高的视口；只统计实际发生位移的拖拽。
  Future<void> reveal(
    WidgetTester tester,
    Finder finder,
    _ActionLog log,
  ) async {
    for (var attempt = 0; attempt < 16; attempt++) {
      final rect = tester.getRect(finder);
      final view = homeRect(tester);
      final direction = rect.bottom > view.bottom - 12
          ? -1.0
          : rect.top < view.top + 12
          ? 1.0
          : 0.0;
      if (direction == 0) return;

      final scroll = outerScroll(tester);
      final before = scroll.position.pixels;
      await tester.drag(
        find.byType(CustomScrollView),
        Offset(0, direction * 360),
      );
      await tester.pumpAndSettle();
      final moved = (scroll.position.pixels - before).abs();
      if (moved > 0.5) log.scroll(moved, direction);
    }
    fail('无法通过真实滚动显示 $finder');
  }

  Future<void> tapUser(
    WidgetTester tester,
    Finder finder,
    String target,
    _ActionLog log, {
    bool needsReveal = true,
  }) async {
    if (needsReveal) await reveal(tester, finder, log);
    await tester.tap(finder);
    log.click(target);
    await tester.pumpAndSettle();
  }

  Future<void> enterTextUser(
    WidgetTester tester,
    Finder finder,
    String text,
    String target,
    _ActionLog log,
  ) async {
    await reveal(tester, finder, log);
    await tester.tap(finder);
    log.click('聚焦$target');
    await tester.pump();
    await tester.enterText(finder, text);
    log.input(target, text);
    await tester.pump();
  }

  Finder releaseCard(String version) =>
      find.byKey(ValueKey('release-v$version'));

  Finder assetField(String version) => find.descendant(
    of: releaseCard(version),
    matching: find.byKey(const ValueKey('release-asset-name-filter')),
  );

  Finder countText(String version, int count, int total) => find.descendant(
    of: releaseCard(version),
    matching: find.text('$count / $total 个文件'),
  );

  Finder assetRow(String name) {
    final label = find.text(name);
    return find.ancestor(of: label, matching: find.byType(Pressable)).first;
  }

  testWidgets('TR-19.3 固定任务：Windows 筛选、清空后跨页定位 Android arm64', (tester) async {
    final latestAssets = _mixedAssets(_version, includeAndroidArm64: false);
    final oldAssets = _mixedAssets(_oldVersion, includeAndroidArm64: true);
    expect(latestAssets, hasLength(36));
    expect(oldAssets, hasLength(36));
    expect(
      latestAssets
          .map((asset) => classifyReleaseAssetPlatform(asset.name))
          .toSet(),
      containsAll([
        ReleaseAssetPlatform.windows,
        ReleaseAssetPlatform.android,
        ReleaseAssetPlatform.linux,
        ReleaseAssetPlatform.macos,
      ]),
    );

    final latest = _release(_version, latestAssets);
    final older = _release(_oldVersion, oldAssets);
    final pageCalls = <int>[];
    await pumpHome(tester, latest: latest, older: older, onPage: pageCalls.add);

    final log = _ActionLog();
    final initialExtent = outerScroll(tester).position.maxScrollExtent;
    expect(find.text(_windowsInstaller), findsOneWidget);
    expect(
      find.descendant(
        of: assetRow(_windowsInstaller),
        matching: find.text('推荐匹配'),
      ),
      findsOneWidget,
    );

    log.phase = 'windows_platform_filter';
    await tapUser(
      tester,
      find.descendant(of: releaseCard(_version), matching: find.text('全部平台')),
      '平台下拉框',
      log,
    );
    await tapUser(
      tester,
      find.widgetWithText(DropdownMenuItem<ReleaseAssetPlatform>, 'Windows'),
      'Windows 选项',
      log,
      needsReveal: false,
    );
    expect(countText(_version, 30, 36), findsOneWidget);

    log.phase = 'installer_kind_filter';
    await tapUser(
      tester,
      find.descendant(of: releaseCard(_version), matching: find.text('全部类型')),
      '类型下拉框',
      log,
    );
    await tapUser(
      tester,
      find.widgetWithText(DropdownMenuItem<ReleaseAssetKind>, '安装版/安装包'),
      '安装版/安装包选项',
      log,
      needsReveal: false,
    );
    expect(countText(_version, 2, 36), findsOneWidget);
    expect(find.text(_windowsInstaller), findsOneWidget);
    expect(find.textContaining('另有 34 个资产被筛选条件隐藏'), findsOneWidget);
    expect(
      find.descendant(
        of: assetRow(_windowsInstaller),
        matching: find.text('推荐匹配'),
      ),
      findsOneWidget,
    );

    log.phase = 'clear_filters';
    await tapUser(
      tester,
      find.descendant(of: releaseCard(_version), matching: find.text('清空筛选')),
      '清空筛选',
      log,
    );
    expect(countText(_version, 36, 36), findsOneWidget);

    log.phase = 'load_second_release_page';
    await tapUser(tester, find.text('加载更多历史版本'), '加载更多历史版本', log);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();
    expect(pageCalls, [2]);
    expect(releaseCard(_oldVersion), findsOneWidget);

    final historyExtent = outerScroll(tester).position.maxScrollExtent;
    final view = homeRect(tester);
    final oldCardTop = tester.getRect(releaseCard(_oldVersion)).top;
    final oldBelowViewport = math.max(0.0, oldCardTop - view.bottom);

    log.phase = 'old_version_search';
    await enterTextUser(
      tester,
      find.byKey(const ValueKey('release-version-search')),
      _oldVersion,
      '版本搜索',
      log,
    );
    expect(releaseCard(_oldVersion), findsOneWidget);
    expect(releaseCard(_version), findsNothing);

    log.phase = 'android_arm64_name_filter';
    await enterTextUser(
      tester,
      assetField(_oldVersion),
      'android arm64',
      '旧 Release 资产名称筛选',
      log,
    );
    expect(countText(_oldVersion, 1, 36), findsOneWidget);
    expect(find.text(_androidArm64), findsOneWidget);
    expect(find.textContaining('另有 35 个资产被筛选条件隐藏'), findsOneWidget);
    final androidRect = tester.getRect(find.text(_androidArm64));
    expect(androidRect.top, greaterThanOrEqualTo(view.top));
    expect(androidRect.bottom, lessThanOrEqualTo(view.bottom));
    expect(
      find.descendant(of: assetRow(_androidArm64), matching: find.text('推荐匹配')),
      findsNothing,
      reason: '固定设备为 Windows，不应把 Android 资产标成当前平台推荐。',
    );

    final report = {
      'scenario': 'fixed_windows_then_android_on_page_2',
      'test': 'TR-19.3 固定任务：Windows 筛选、清空后跨页定位 Android arm64',
      'viewport': '1280x1000 logical pixels',
      'hostDevice': 'Windows; androidAbi=arm64-v8a only affects Android hosts',
      'releases': {'loadedPages': 2, 'latestAssets': 36, 'oldAssets': 36},
      'filteredAssetCounts': {
        'initial': 36,
        'windowsPlatformIncludingOtherAuxiliaryFiles': 30,
        'windowsAndInstaller': 2,
        'cleared': 36,
        'androidArm64NameQuery': 1,
      },
      'recommendation': {
        'windowsTargetRecommended': true,
        'windowsInstallerMatchesAfterFilters': 2,
        'androidTargetRecommendedOnWindows': false,
      },
      'longList': {
        'initialCollapsedMaxScrollExtentPx': initialExtent.round(),
        'twoHistoryCardsMaxScrollExtentPx': historyExtent.round(),
        'oldReleaseTopBelowViewportPx': oldBelowViewport.round(),
      },
      'steps': log.toJson(),
      'counting': '每次点击、每次文本输入会话、每次实际触摸拖拽各计 1 步；输入字符数另列。',
      'limitations': [
        '测试数据为本地合成，不是 GitHub 真实多页响应。',
        '只验证定位，不点击下载，因此未进入下载队列或连续下载流程。',
        '固定主机为 Windows；Android ABI 推荐需在 Android 主机场景另行评价。',
      ],
    };
    // ignore: avoid_print
    print('FIND_STEPS_JSON ${jsonEncode(report)}');

    expect(log.clicks, 8, reason: '两次下拉各 2 击、清空、加载、两个输入框聚焦。');
    expect(log.textInputs, 2);
    expect(log.scrollDrags, greaterThan(0));
    expect(log.userActions, log.clicks + log.textInputs + log.scrollDrags);
    expect(tester.takeException(), isNull);
    resetPlatform();
  });

  testWidgets('TR-19.3 无筛选基线：展开 36 个资产并滚动查找 Android arm64', (tester) async {
    final assets = _mixedAssets(_version, includeAndroidArm64: true);
    final release = _release(_version, assets);
    await pumpHome(
      tester,
      latest: release,
      older: _release(_oldVersion, const []),
      onPage: (_) {},
    );

    final log = _ActionLog()..phase = 'manual_long_list_baseline';
    expect(
      find.text(_androidArm64.replaceFirst(_oldVersion, _version)),
      findsNothing,
    );
    await tapUser(tester, find.text('展开全部 36 个文件'), '展开全部 36 个文件', log);
    final target = find.text('InkFetch-$_version-android-arm64-v8a.apk');
    expect(target, findsOneWidget);

    final view = homeRect(tester);
    final targetRect = tester.getRect(target);
    final targetBelow = math.max(0.0, targetRect.top - view.bottom);
    final expandedExtent = outerScroll(tester).position.maxScrollExtent;
    await reveal(tester, target, log);
    final revealedRect = tester.getRect(target);
    expect(revealedRect.top, greaterThanOrEqualTo(view.top));
    expect(revealedRect.bottom, lessThanOrEqualTo(view.bottom));
    expect(targetBelow, greaterThan(0));
    expect(log.clicks, 1);
    expect(log.scrollDrags, greaterThan(0));

    final report = {
      'scenario': 'unfiltered_expanded_long_list_baseline',
      'test': 'TR-19.3 无筛选基线：展开 36 个资产并滚动查找 Android arm64',
      'assetCount': 36,
      'targetTopBelowViewportPx': targetBelow.round(),
      'expandedMaxScrollExtentPx': expandedExtent.round(),
      'steps': log.toJson(),
      'limitations': ['只测量展开后的滚动定位，不包含下载。'],
    };
    // ignore: avoid_print
    print('FIND_STEPS_JSON ${jsonEncode(report)}');
    expect(tester.takeException(), isNull);
    resetPlatform();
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
