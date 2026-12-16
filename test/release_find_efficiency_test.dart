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

  Finder assetRow(String name) {
    final label = find.text(name);
    return find.ancestor(of: label, matching: find.byType(Pressable)).first;
  }

  testWidgets('TR-19.3 版本选择器加载旧版本并定位 Android arm64 资产', (tester) async {
    final latestAssets = _mixedAssets(_version, includeAndroidArm64: false);
    final oldAssets = _mixedAssets(_oldVersion, includeAndroidArm64: true);
    expect(latestAssets, hasLength(36));
    expect(oldAssets, hasLength(36));

    final latest = _release(_version, latestAssets);
    final older = _release(_oldVersion, oldAssets);
    final pageCalls = <int>[];
    await pumpHome(tester, latest: latest, older: older, onPage: pageCalls.add);

    final log = _ActionLog()..phase = 'initial_latest';
    expect(find.text(_windowsInstaller), findsOneWidget);
    expect(
      find.descendant(
        of: assetRow(_windowsInstaller),
        matching: find.text('推荐匹配'),
      ),
      findsOneWidget,
    );

    log.phase = 'expand_latest_assets';
    await tapUser(tester, find.text('展开全部 36 个文件'), '展开全部 36 个文件', log);
    expect(find.text('收起文件列表'), findsOneWidget);

    log.phase = 'open_version_selector';
    await tapUser(
      tester,
      find.byKey(const ValueKey('release-version-selector')),
      '版本选择器',
      log,
    );
    expect(find.text('选择版本'), findsOneWidget);

    log.phase = 'load_old_version';
    await tapUser(
      tester,
      find.byKey(const ValueKey('release-load-more')),
      '加载更多版本',
      log,
      needsReveal: false,
    );
    await tester.pumpAndSettle();
    expect(pageCalls, [2]);
    expect(find.byKey(const ValueKey('version-option-v$_oldVersion')), findsOneWidget);

    log.phase = 'select_old_version';
    await tapUser(
      tester,
      find.byKey(const ValueKey('version-option-v$_oldVersion')),
      '旧版本选项',
      log,
      needsReveal: false,
    );
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('release-version-selector')),
        matching: find.text('v$_oldVersion'),
      ),
      findsOneWidget,
    );
    expect(find.text(_windowsInstaller), findsNothing);

    log.phase = 'expand_old_assets';
    await tapUser(tester, find.text('展开全部 36 个文件'), '展开全部 36 个文件', log);
    final target = find.text(_androidArm64);
    expect(target, findsOneWidget);
    await reveal(tester, target, log);
    final view = homeRect(tester);
    final rect = tester.getRect(target);
    expect(rect.top, greaterThanOrEqualTo(view.top));
    expect(rect.bottom, lessThanOrEqualTo(view.bottom));
    expect(
      find.descendant(of: assetRow(_androidArm64), matching: find.text('推荐匹配')),
      findsNothing,
      reason: '固定设备为 Windows，不应把 Android 资产标成当前平台推荐。',
    );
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
