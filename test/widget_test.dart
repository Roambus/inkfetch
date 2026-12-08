import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/discovery.dart';
import 'package:inkfetch/core/github_api.dart';
import 'package:inkfetch/core/models.dart';
import 'package:inkfetch/main.dart';
import 'package:inkfetch/state/accel_controller.dart';
import 'package:inkfetch/state/app_controller.dart';

void main() {
  testWidgets('首页与底部导航', (tester) async {
    final controller = AppController();
    await tester.pumpWidget(
      InkFetchApp(controller: controller, accel: AccelController()),
    );
    await tester.pumpAndSettle();

    expect(find.text('发现好项目，直接拿到文件'), findsOneWidget);
    expect(find.text('搜索'), findsWidgets);
    // 下载 / 进行中 / 历史 现在合并成一个下载区，用标签切换。
    expect(find.text('发现'), findsWidgets);
    expect(find.text('进行中'), findsWidgets);
    expect(find.text('历史'), findsWidgets);
    // 顶级导航只剩三项。
    expect(find.text('加速'), findsWidgets);
    expect(find.text('设置'), findsWidgets);
  });

  testWidgets('桌面宽屏显示品牌名', (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final controller = AppController();
    await tester.pumpWidget(
      InkFetchApp(controller: controller, accel: AccelController()),
    );
    await tester.pumpAndSettle();

    expect(find.text('墨取'), findsOneWidget);
    expect(find.text('INKFETCH'), findsOneWidget);
  });

  testWidgets('下载区内切换历史与设置页', (tester) async {
    final controller = AppController();
    await tester.pumpWidget(
      InkFetchApp(controller: controller, accel: AccelController()),
    );
    await tester.pumpAndSettle();

    // 「历史」现在是下载区里的标签，不再占顶级导航位。
    await tester.tap(find.text('历史').last);
    await tester.pumpAndSettle();
    expect(find.text('还没有下载记录'), findsOneWidget);

    await tester.tap(find.text('设置').last);
    await tester.pumpAndSettle();
    expect(find.text('保存位置'), findsOneWidget);
    expect(find.text('最大并发连接'), findsOneWidget);
    expect(find.text('镜像管理'), findsOneWidget);
  });

  testWidgets('搜索示例会提交统一查询', (tester) async {
    final controller = AppController();
    controller.discoveryOverride = GitHubDiscovery(
      apiGet: (url, options) async {
        if (url.contains('/releases?')) {
          return const GitHubApiResponse(statusCode: 200, body: '[]');
        }
        if (url.endsWith('/contents/')) {
          return const GitHubApiResponse(statusCode: 200, body: '[]');
        }
        return const GitHubApiResponse(
          statusCode: 200,
          body: '{"full_name":"Roambus/inkfetch","default_branch":"main"}',
        );
      },
    );
    await tester.pumpWidget(
      InkFetchApp(controller: controller, accel: AccelController()),
    );
    await tester.pumpAndSettle();

    final example = find.byType(ActionChip).at(2);
    await tester.ensureVisible(example);
    await tester.pumpAndSettle();
    await tester.tap(example);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(controller.urlInput, 'Roambus/inkfetch');
    expect(controller.searchQuery, 'Roambus/inkfetch');
    expect(find.text('正在读取 README、稳定版和预览版…'), findsOneWidget);
  });

  test('已有 Release 解析结果在探测时保留 SHA-256', () async {
    final controller = AppController();
    final parsed = ParsedUrl(
      original: 'https://github.com/o/r/releases/download/v1/a.zip',
      normalized: 'https://github.com/o/r/releases/download/v1/a.zip',
      kind: UrlKind.release,
      owner: 'o',
      repo: 'r',
      filename: 'a.zip',
      expectedSha256: 'a' * 64,
    );
    ParsedUrl? probed;
    controller.probeSourcesOverride = (target) async {
      probed = target;
      return ProbeReport(
        parsed: target,
        sources: const [],
        testedCount: 0,
        usableCount: 0,
        rangeCount: 0,
        totalSize: null,
        baselineHash: null,
        plan: const ThreadPlan(
          totalConnections: 0,
          chunkSize: 0,
          chunkCount: 0,
          sites: [],
          singleStream: true,
          reason: 'test',
        ),
        expectedSha256: target.expectedSha256,
        probedMs: 0,
      );
    };
    controller.setResolvedUrl(parsed);
    await controller.probe();
    expect(probed, isNotNull);
    expect(probed!.expectedSha256, 'a' * 64);
    expect(controller.report?.expectedSha256, 'a' * 64);
  });

  testWidgets('统一搜索覆盖项目、用户、仓库和直链', (tester) async {
    final controller = AppController();
    await tester.pumpWidget(
      InkFetchApp(controller: controller, accel: AccelController()),
    );
    await tester.pumpAndSettle();

    expect(find.text('搜索应用  inkfetch'), findsOneWidget);
    expect(find.text('作者仓库  Roambus'), findsOneWidget);
    expect(find.text('本应用  Roambus/inkfetch'), findsOneWidget);
    expect(find.textContaining('源码 ZIP  https://'), findsOneWidget);
    expect(find.textContaining('分片并发与慢源动态调度'), findsOneWidget);
    expect(find.textContaining('元数据缓存与备用 API 通道'), findsOneWidget);
  });

  test('点击下载后、探测完成前就建立准备任务并切换到进行中', () async {
    final controller = AppController();
    controller.urlInput = 'https://example.test/file.zip';
    final completer = Completer<ProbeReport>();
    controller.probeSourcesOverride = (_) => completer.future;

    final future = controller.startDownload();
    await Future<void>.delayed(Duration.zero);

    expect(controller.preparing, isTrue);
    expect(controller.downloadSection, 1);
    expect(controller.snapshot?.phase, DownloadPhase.preparing);
    expect(controller.snapshot?.filename, 'file.zip');
    expect(controller.probing, isTrue);

    controller.cancelDownload();
    expect(controller.preparing, isFalse);
    expect(controller.snapshot?.phase, DownloadPhase.cancelled);
    expect(controller.probing, isFalse);

    completer.complete(
      ProbeReport(
        parsed: ParsedUrl(
          original: controller.urlInput,
          normalized: controller.urlInput,
          kind: UrlKind.generic,
          filename: 'file.zip',
        ),
        sources: const [],
        testedCount: 1,
        usableCount: 0,
        rangeCount: 0,
        totalSize: 10,
        baselineHash: null,
        plan: const ThreadPlan(
          totalConnections: 1,
          chunkSize: 10,
          chunkCount: 1,
          sites: [
            SiteAllocation(
              id: 'test',
              name: 'test',
              url: 'https://example.test/file.zip',
              lane: 'direct',
              connections: 1,
              score: 1,
              speedBps: 1,
              maxConns: 1,
            ),
          ],
          singleStream: true,
          reason: 'test',
        ),
        expectedSha256: null,
        probedMs: 1,
      ),
    );
    await future;
    expect(controller.downloading, isFalse);
    controller.dispose();
  });

  test('关键词搜索失败时保留原始错误，不触发兜底解析异常', () async {
    final controller = AppController();
    controller.discoveryOverride = _FailingSearchDiscovery();
    await controller.search('flutter');
    expect(controller.discoveryError, '搜索服务不可用');
    expect(controller.searching, isFalse);
    controller.dispose();
  });

  test('旧搜索的分页响应不能覆盖随后发起的新搜索', () async {
    final controller = AppController();
    final discovery = _PagedDiscovery();
    controller.discoveryOverride = discovery;
    controller.discoveryResult = const DiscoveryResult(
      kind: DiscoveryKind.repositories,
      query: 'old',
      page: 1,
      hasMore: true,
    );

    final oldLoad = controller.loadMoreRepositories();
    final newSearch = controller.search('new');
    await newSearch;
    discovery.oldPage.complete(
      const DiscoveryResult(
        kind: DiscoveryKind.repositories,
        query: 'old',
        page: 2,
        repositories: [
          GitHubRepository(
            owner: 'old',
            name: 'stale',
            fullName: 'old/stale',
            description: '',
            defaultBranch: 'HEAD',
            htmlUrl: 'https://github.com/old/stale',
          ),
        ],
      ),
    );
    await oldLoad;

    expect(controller.searchQuery, 'new');
    expect(controller.discoveryResult?.query, 'new');
    expect(controller.discoveryResult?.repositories, isEmpty);
    expect(controller.loadingMoreRepositories, isFalse);
    controller.dispose();
  });
}

class _FailingSearchDiscovery extends GitHubDiscovery {
  @override
  Future<DiscoveryResult> search(String rawQuery) async {
    throw const DiscoveryException('搜索服务不可用');
  }

  @override
  GitHubRepository? repositoryFromQuery(String query) {
    throw StateError('bare keyword is not a repository URL');
  }
}

class _PagedDiscovery extends GitHubDiscovery {
  final Completer<DiscoveryResult> oldPage = Completer<DiscoveryResult>();

  @override
  Future<DiscoveryResult> search(String rawQuery) async {
    return DiscoveryResult(kind: DiscoveryKind.repositories, query: rawQuery);
  }

  @override
  Future<DiscoveryResult> searchMore(DiscoveryResult current) {
    return oldPage.future;
  }
}
