import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/discovery.dart';
import 'package:inkfetch/core/downloader.dart';
import 'package:inkfetch/core/github_release.dart';
import 'package:inkfetch/core/kv_store.dart';
import 'package:inkfetch/core/models.dart';
import 'package:inkfetch/core/network_status.dart';
import 'package:inkfetch/core/resume_store.dart';
import 'package:inkfetch/core/storage.dart';
import 'package:inkfetch/core/task_journal.dart';
import 'package:inkfetch/core/url_parser.dart';
import 'package:inkfetch/state/app_controller.dart';
import 'package:inkfetch/ui/home_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets('TR-14.4 连续点击两个真实资产下载按钮，任务独立且不离开搜索上下文', (tester) async {
    SharedPreferences.setMockInitialValues({});
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    tester.view.physicalSize = const Size(1280, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final dir = Directory.systemTemp.createTempSync('inkfetch_add_ui_');
    final network = _WifiNetwork();
    final controller = AppController(
      store: AppStore(store: _MemoryStore()),
      resume: const FileResumeStore(),
      networkStatus: network,
      journal: _MemoryJournal(),
    );
    controller.settings.downloadDir = dir.path;
    controller.settings.verifySha = false;
    controller.initialized = true;

    final release = GitHubRelease(
      tag: 'v9.9.9',
      name: 'v9.9.9',
      prerelease: false,
      publishedAt: DateTime.utc(2026, 12, 1),
      assets: [
        for (final name in ['alpha-windows-x64.zip', 'beta-windows-x64.zip'])
          GitHubReleaseAsset(
            name: name,
            size: 1024,
            downloadUrl:
                'https://github.com/o/r/releases/download/v9.9.9/$name',
            downloadCount: 10,
          ),
      ],
    );
    controller.repositoryDetail = RepositoryDiscovery(
      repository: const GitHubRepository(
        owner: 'o',
        name: 'r',
        fullName: 'o/r',
        description: 'continuous add',
        defaultBranch: 'main',
        htmlUrl: 'https://github.com/o/r',
      ),
      stable: release,
      releases: [release],
      releasesUpdatedAt: DateTime.utc(2026, 12, 10),
    );

    final pending = <Completer<DownloadResult>>[];
    final jobUrls = <String>[];
    controller.probeSourcesOverride = (parsed) async => _report(parsed);
    controller.taskJobFactoryOverride =
        ({
          required taskId,
          required parsed,
          required report,
          required destPath,
          required maxConnections,
          required verifySha,
          required onUpdate,
          required resumeStore,
          clientFactory,
        }) {
          jobUrls.add(parsed.normalized);
          final completer = Completer<DownloadResult>();
          pending.add(completer);
          return _Job(
            taskId: taskId,
            parsed: parsed,
            destPath: destPath,
            finish: completer,
          );
        };

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(useMaterial3: true),
        home: Scaffold(body: HomePage(controller: controller)),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));

    // 先输入一个与资产相关的筛选词，确认连续添加不会清除用户上下文。
    final search = find.byKey(const ValueKey('release-asset-name-filter'));
    expect(search, findsOneWidget);
    await tester.enterText(search, 'windows');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final scrollBefore = tester
        .widget<CustomScrollView>(find.byType(CustomScrollView))
        .controller!
        .offset;

    var lastTapScroll = scrollBefore;
    for (final name in ['alpha-windows-x64.zip', 'beta-windows-x64.zip']) {
      final target = find
          .ancestor(of: find.text(name), matching: find.byType(InkWell))
          .first;
      expect(target, findsOneWidget);
      await tester.ensureVisible(find.text(name));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.runAsync(() async {
        await tester.tap(target);
        for (var i = 0; i < 100; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          if (controller.tasks.where((task) => task.job != null).length ==
              (name == 'alpha-windows-x64.zip' ? 1 : 2)) {
            break;
          }
        }
      });
      await tester.pump();
      lastTapScroll = tester
          .widget<CustomScrollView>(find.byType(CustomScrollView))
          .controller!
          .offset;
    }

    expect(controller.tabIndex, 0, reason: 'Release 资产后台添加不应跳传输页');
    expect(find.byType(HomePage), findsOneWidget);
    expect(find.text('alpha-windows-x64.zip'), findsOneWidget);
    expect(find.text('beta-windows-x64.zip'), findsOneWidget);
    expect(controller.tasks, hasLength(2));
    expect(
      controller.tasks.map((task) => task.parsed?.filename),
      containsAll(['alpha-windows-x64.zip', 'beta-windows-x64.zip']),
    );
    await tester.runAsync(() async {
      for (var i = 0; i < 100 && jobUrls.length < 2; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    });
    await tester.pump();
    expect(jobUrls, hasLength(2));
    expect(jobUrls.toSet(), hasLength(2));
    expect(
      controller.tasks.map((task) => task.snapshot?.destPath).toSet(),
      hasLength(2),
    );
    expect(controller.urlInput, isEmpty, reason: '资产添加不应覆盖首页搜索输入');
    expect(find.text('windows'), findsOneWidget);
    final scrollAfter = tester
        .widget<CustomScrollView>(find.byType(CustomScrollView))
        .controller!
        .offset;
    expect(
      (scrollAfter - lastTapScroll).abs(),
      lessThan(2),
      reason: '点击添加本身不应重置或大幅移动用户滚动上下文',
    );

    final explicitParsed = parseGitHubUrl(
      'https://github.com/o/r/releases/download/v9.9.9/show-progress.zip',
    );
    late final Future<DownloadTaskSession?> explicitFuture;
    await tester.runAsync(() async {
      explicitFuture = controller.startDownload(
        url: explicitParsed.normalized,
        resolved: explicitParsed,
        showProgress: true,
      );
      await Future<void>.delayed(Duration.zero);
      expect(controller.tabIndex, 1);
    });

    controller.tabIndex = 0;
    controller.settings.openTransferAfterAdd = true;
    final settingParsed = parseGitHubUrl(
      'https://github.com/o/r/releases/download/v9.9.9/setting-progress.zip',
    );
    late final Future<DownloadTaskSession?> settingFuture;
    await tester.runAsync(() async {
      settingFuture = controller.startDownload(
        url: settingParsed.normalized,
        resolved: settingParsed,
      );
      await Future<void>.delayed(Duration.zero);
      expect(controller.tabIndex, 1);
    });

    await tester.runAsync(() async {
      for (final completer in pending) {
        if (!completer.isCompleted) {
          completer.complete(
            const DownloadResult(
              success: true,
              cancelled: false,
              destPath: '',
              filename: '',
              total: 1024,
              elapsedMs: 1,
              averageSpeedBps: 0,
              sites: [],
            ),
          );
        }
      }
      await explicitFuture;
      await settingFuture;
      await Future.wait(controller.tasks.map((task) => task.doneFuture));
      await network.dispose();
      await dir.delete(recursive: true);
    });
    await tester.pump();
    controller.dispose();
    debugDefaultTargetPlatformOverride = null;
  }, timeout: const Timeout(Duration(seconds: 45)));
}

class _MemoryStore implements KeyValueStore {
  final values = <String, String>{};

  @override
  Future<void> clear() async => values.clear();

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<Map<String, String>> readAll({String? prefix}) async => {
    for (final entry in values.entries)
      if (prefix == null || entry.key.startsWith(prefix))
        entry.key: entry.value,
  };

  @override
  Future<void> remove(String key) async => values.remove(key);

  @override
  Future<void> write(String key, String value) async => values[key] = value;
}

class _MemoryJournal extends TaskJournalStore {
  _MemoryJournal() : super('unused.json');

  @override
  Future<List<DownloadTaskRecord>> load() async => const [];

  @override
  Future<void> upsert(DownloadTaskRecord record, {bool persist = true}) async {}

  @override
  Future<void> remove(String taskId) async {}

  @override
  Future<void> save() async {}
}

class _WifiNetwork extends NetworkStatusService {
  @override
  NetworkStatus get current =>
      const NetworkStatus(transport: NetworkTransport.wifi);

  @override
  Future<NetworkStatus> check() async => current;

  @override
  Future<void> start() async {}

  @override
  Future<void> dispose() async {}
}

ProbeReport _report(ParsedUrl parsed) {
  final source = SourceProbe(
    id: 'a',
    name: 'a',
    url: 'https://example.test/${parsed.filename}',
    lane: 'direct',
    status: ProbeStatus.healthy,
    httpStatus: 206,
    supportsRange: true,
    totalSize: 1024,
    latencyMs: 1,
    speedBps: 100,
    score: 100,
    maxConns: 2,
    experimental: false,
  );
  return ProbeReport(
    parsed: parsed,
    sources: [source],
    testedCount: 1,
    usableCount: 1,
    rangeCount: 1,
    totalSize: 1024,
    baselineHash: 'hash',
    plan: const ThreadPlan(
      totalConnections: 2,
      chunkSize: 128,
      chunkCount: 8,
      sites: [
        SiteAllocation(
          id: 'a',
          name: 'a',
          url: 'https://example.test/file',
          lane: 'direct',
          connections: 2,
          score: 100,
          speedBps: 100,
          maxConns: 2,
        ),
      ],
      singleStream: false,
      reason: 'test',
    ),
    expectedSha256: null,
    probedMs: 1,
  );
}

class _Job implements DownloadJob {
  @override
  final String taskId;
  @override
  final ParsedUrl parsed;
  @override
  final String destPath;
  final Completer<DownloadResult> finish;

  _Job({
    required this.taskId,
    required this.parsed,
    required this.destPath,
    required this.finish,
  });

  @override
  int get maxConnections => 2;
  @override
  bool get verifySha => false;
  @override
  void Function(DownloadSnapshot) get onUpdate => (_) {};
  @override
  ResumeStore get resumeStore => const FileResumeStore();

  @override
  Future<DownloadResult> run() => finish.future;

  @override
  void cancel() {
    if (!finish.isCompleted) {
      finish.complete(
        DownloadResult(
          success: false,
          cancelled: true,
          destPath: destPath,
          filename: parsed.filename,
          total: 1024,
          elapsedMs: 0,
          averageSpeedBps: 0,
          sites: const [],
        ),
      );
    }
  }

  @override
  void pause() {}
  @override
  void resume() {}
  @override
  void cancelVerification() {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
