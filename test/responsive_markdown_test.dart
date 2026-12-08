import 'package:flutter/material.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/discovery.dart';
import 'package:inkfetch/core/models.dart';
import 'package:inkfetch/core/platform.dart';
import 'package:inkfetch/main.dart';
import 'package:inkfetch/state/accel_controller.dart';
import 'package:inkfetch/state/app_controller.dart';

const _repo = GitHubRepository(
  owner: 'Roambus',
  name: 'inkfetch',
  fullName: 'Roambus/inkfetch',
  description: 'GitHub 多镜像下载器',
  defaultBranch: 'main',
  htmlUrl: 'https://github.com/Roambus/inkfetch',
  stars: 128,
  forks: 12,
  language: 'Dart',
);

const _readme = '''
# 墨取 InkFetch

这是一段 **Markdown 渲染验证**，包含 [项目链接](docs/guide.md)。

## 功能列表

- 标题与段落
- 有序和无序列表
- `行内代码` 与代码块
- 表格、引用和链接

```powershell
flutter build windows --release
```

> 引用：下载完成后请校验 SHA-256。

| 平台 | 产物 |
| --- | --- |
| Windows | 单文件 EXE |
| Android | APK |
''';

void main() {
  Future<AppController> pumpAt(
    WidgetTester tester, {
    required Size size,
    Brightness brightness = Brightness.light,
    double textScale = 1,
    bool repository = false,
    String readme = _readme,
    bool preparing = false,
    int tab = 0,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = textScale;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

    final controller = AppController()..initialized = true;
    if (brightness == Brightness.dark) controller.settings.theme = 'dark';
    if (repository) {
      controller.repositoryDetail = RepositoryDiscovery(
        repository: _repo,
        readme: readme,
        readmePath: 'README.md',
      );
    }
    if (preparing) {
      controller
        ..downloadSection = 1
        ..preparing = true
        ..preparationMessage = '正在解析链接与可用下载源…'
        ..snapshot = const DownloadSnapshot(
          taskId: 'prepare-test',
          phase: DownloadPhase.preparing,
          filename: 'InkFetch-3.1.0-windows-x64.zip',
          destPath: '',
          downloaded: 0,
          total: 0,
          speedBps: 0,
          etaSecs: null,
          elapsedMs: 0,
          sites: [],
          chunkMap: [],
          chunkSize: 0,
          sha256: null,
          error: null,
          savedUri: null,
          progress: 0,
        );
    }
    controller.tabIndex = tab;

    await tester.pumpWidget(
      InkFetchApp(controller: controller, accel: AccelController()),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    return controller;
  }

  testWidgets('README 构建真实 Markdown 组件，而非纯文本', (tester) async {
    final controller = await pumpAt(
      tester,
      size: const Size(390, 844),
      repository: true,
    );
    await tester.pumpAndSettle();

    expect(find.byType(MarkdownBody), findsOneWidget);
    expect(find.text('墨取 InkFetch'), findsWidgets);
    expect(
      find.textContaining('flutter build windows --release'),
      findsOneWidget,
    );
    expect(find.text('Windows'), findsWidgets);
    expect(find.text('单文件 EXE'), findsOneWidget);
    expect(find.textContaining('下载完成后请校验 SHA-256'), findsOneWidget);
    expect(tester.takeException(), isNull);
    controller.dispose();
  });

  testWidgets('README 页内锚点会交给浏览器打开对应章节', (tester) async {
    final opened = <String>[];
    NativeBridge.urlLauncherOverride = (url) async {
      opened.add(url);
      return true;
    };
    addTearDown(() => NativeBridge.urlLauncherOverride = null);
    final controller = await pumpAt(
      tester,
      size: const Size(1000, 1000),
      repository: true,
      readme: '[安装](#安装)',
    );
    await tester.pumpAndSettle();

    final anchor = find.text('安装', findRichText: true);
    expect(anchor, findsOneWidget);
    await tester.tap(anchor);
    await tester.pump();
    expect(opened, hasLength(1));
    expect(
      opened.single,
      'https://github.com/Roambus/inkfetch/blob/main/README.md#%E5%AE%89%E8%A3%85',
    );
    controller.dispose();
  });

  for (final size in const [Size(360, 800), Size(390, 844), Size(420, 900)]) {
    testWidgets('移动宽 ${size.width} 的仓库、准备任务和设置不溢出', (tester) async {
      final controller = await pumpAt(
        tester,
        size: size,
        repository: true,
        textScale: 1.25,
      );
      expect(tester.takeException(), isNull);

      controller.closeRepository();
      controller.downloadSection = 1;
      controller.preparing = true;
      controller.snapshot = const DownloadSnapshot(
        taskId: 'prepare-test',
        phase: DownloadPhase.preparing,
        filename: 'a-very-long-release-asset-name-without-spaces-3.1.0.zip',
        destPath: '',
        downloaded: 0,
        total: 0,
        speedBps: 0,
        etaSecs: null,
        elapsedMs: 0,
        sites: [],
        chunkMap: [],
        chunkSize: 0,
        sha256: null,
        error: null,
        savedUri: null,
        progress: 0,
      );
      controller.setDownloadSection(1);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.text('取消准备'), findsOneWidget);
      expect(tester.takeException(), isNull);

      controller.setTab(2);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.text('保存位置'), findsOneWidget);
      await tester.drag(
        find.byType(SingleChildScrollView).last,
        const Offset(0, -500),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
      controller.dispose();
    });
  }

  testWidgets('桌面宽屏深色仓库与下载页无溢出', (tester) async {
    final controller = await pumpAt(
      tester,
      size: const Size(1440, 960),
      brightness: Brightness.dark,
      repository: true,
    );
    expect(find.text('INKFETCH'), findsOneWidget);
    expect(tester.takeException(), isNull);

    controller.downloadSection = 1;
    controller.preparing = true;
    controller.snapshot = const DownloadSnapshot(
      taskId: 'prepare-test',
      phase: DownloadPhase.preparing,
      filename: 'InkFetch-3.1.0-windows-x64.exe',
      destPath: '',
      downloaded: 0,
      total: 100,
      speedBps: 0,
      etaSecs: null,
      elapsedMs: 0,
      sites: [],
      chunkMap: [],
      chunkSize: 0,
      sha256: null,
      error: null,
      savedUri: null,
      progress: 0,
    );
    controller.setDownloadSection(1);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(tester.takeException(), isNull);
    controller.dispose();
  });
}
