import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/kv_store.dart';
import 'package:inkfetch/core/models.dart';
import 'package:inkfetch/core/resume_store.dart';
import 'package:inkfetch/core/storage.dart';
import 'package:inkfetch/state/app_controller.dart';
import 'package:inkfetch/ui/download_page.dart';
import 'package:inkfetch/ui/dialogs.dart';
import 'package:inkfetch/ui/shortcuts.dart';
import 'package:inkfetch/ui/theme.dart';
import 'package:inkfetch/ui/widgets.dart';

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

void main() {
  Future<void> press(
    WidgetTester tester,
    LogicalKeyboardKey key, {
    bool control = false,
  }) async {
    if (control) {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    }
    await tester.sendKeyEvent(key);
    if (control) {
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    }
    await tester.pump();
  }

  Widget app({required Widget child}) {
    return MaterialApp(
      theme: buildAppTheme(Brightness.light),
      home: Scaffold(body: child),
    );
  }

  testWidgets('导航快捷键触发对应 action，F6 聚焦搜索', (tester) async {
    final destinations = <int>[];
    var search = 0;
    var settings = 0;
    await tester.pumpWidget(
      app(
        child: AppShortcuts(
          focusSearch: () => search++,
          goTo: destinations.add,
          openSettings: () => settings++,
          child: FilledButton(
            autofocus: true,
            onPressed: () {},
            child: const Text('当前焦点'),
          ),
        ),
      ),
    );
    await tester.pump();

    await press(tester, LogicalKeyboardKey.digit2, control: true);
    await press(tester, LogicalKeyboardKey.digit4, control: true);
    await press(tester, LogicalKeyboardKey.comma, control: true);
    await press(tester, LogicalKeyboardKey.f6);
    await press(tester, LogicalKeyboardKey.keyK, control: true);

    expect(destinations, [1, 3]);
    expect(settings, 1);
    expect(search, 2);
  });

  testWidgets('文本输入和 IME 组合期间不触发导航，但普通输入中允许 Ctrl+K', (tester) async {
    final controller = TextEditingController();
    addTearDown(controller.dispose);
    final destinations = <int>[];
    var search = 0;
    await tester.pumpWidget(
      app(
        child: AppShortcuts(
          focusSearch: () => search++,
          goTo: destinations.add,
          openSettings: () {},
          child: TextField(controller: controller, autofocus: true),
        ),
      ),
    );
    await tester.pump();

    await press(tester, LogicalKeyboardKey.digit2, control: true);
    expect(destinations, isEmpty);

    await press(tester, LogicalKeyboardKey.keyK, control: true);
    expect(search, 1);

    controller.value = const TextEditingValue(
      text: 'にほん',
      selection: TextSelection.collapsed(offset: 3),
      composing: TextRange(start: 0, end: 3),
    );
    await tester.pump();
    await press(tester, LogicalKeyboardKey.keyK, control: true);
    await press(tester, LogicalKeyboardKey.digit1, control: true);

    expect(search, 1);
    expect(destinations, isEmpty);
  });

  testWidgets('对话框中不触发底层导航快捷键', (tester) async {
    final destinations = <int>[];
    await tester.pumpWidget(
      app(
        child: AppShortcuts(
          focusSearch: () {},
          goTo: destinations.add,
          openSettings: () {},
          child: Builder(
            builder: (context) => FilledButton(
              autofocus: true,
              onPressed: () => showDialog<void>(
                context: context,
                builder: (context) => AlertDialog(
                  actions: [
                    TextButton(
                      autofocus: true,
                      onPressed: () => Navigator.pop(context),
                      child: const Text('关闭'),
                    ),
                  ],
                ),
              ),
              child: const Text('打开对话框'),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.text('打开对话框'));
    await tester.pumpAndSettle();

    await press(tester, LogicalKeyboardKey.digit3, control: true);
    expect(destinations, isEmpty);
  });

  testWidgets('传输快捷键只调用接入回调，删除仅请求确认', (tester) async {
    var paused = 0;
    var retried = 0;
    var deleteConfirmation = 0;
    await tester.pumpWidget(
      app(
        child: TransferShortcutScope(
          onTogglePlayback: () => paused++,
          onRetry: () => retried++,
          onRequestDeleteConfirmation: () => deleteConfirmation++,
          child: const Focus(autofocus: true, child: Text('选中任务')),
        ),
      ),
    );
    await tester.pump();

    await press(tester, LogicalKeyboardKey.space);
    await press(tester, LogicalKeyboardKey.keyR);
    await press(tester, LogicalKeyboardKey.delete);

    expect(paused, 1);
    expect(retried, 1);
    expect(deleteConfirmation, 1);
  });

  testWidgets('传输快捷键在文本输入中不触发', (tester) async {
    final controller = TextEditingController();
    addTearDown(controller.dispose);
    var actions = 0;
    await tester.pumpWidget(
      app(
        child: TransferShortcutScope(
          onTogglePlayback: () => actions++,
          onRetry: () => actions++,
          onRequestDeleteConfirmation: () => actions++,
          child: TextField(controller: controller, autofocus: true),
        ),
      ),
    );
    await tester.pump();

    await press(tester, LogicalKeyboardKey.keyR);
    await press(tester, LogicalKeyboardKey.delete);

    expect(actions, 0);
  });

  testWidgets('失败任务显示分类恢复动作，重试走真实控制器且快捷键只开确认', (tester) async {
    tester.view.physicalSize = const Size(1200, 1800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final controller = AppController(
      store: AppStore(store: _MemoryStore()),
      resume: const FileResumeStore(),
    )..initialized = true;
    addTearDown(controller.dispose);
    controller.settings.verifySha = false;
    controller.probeSourcesOverride = (parsed) async {
      return ProbeReport(
        parsed: parsed,
        sources: const [],
        testedCount: 1,
        usableCount: 0,
        rangeCount: 0,
        totalSize: 100,
        baselineHash: null,
        plan: const ThreadPlan(
          totalConnections: 0,
          chunkSize: 0,
          chunkCount: 0,
          sites: [],
          singleStream: false,
          reason: 'test',
        ),
        expectedSha256: null,
        probedMs: 1,
      );
    };
    controller.snapshot = const DownloadSnapshot(
      taskId: 'failed-ui',
      phase: DownloadPhase.failed,
      filename: 'failed.bin',
      destPath: '',
      downloaded: 10,
      total: 100,
      speedBps: 0,
      etaSecs: null,
      elapsedMs: 1000,
      sites: [],
      chunkMap: [],
      chunkSize: 0,
      sha256: null,
      error: 'HTTP 404 Not Found',
      savedUri: null,
      progress: 0.1,
    );
    final task = controller.tasks.single;
    task
      ..inputUrl = 'https://example.invalid/failed.bin'
      ..snapshot = controller.snapshot;

    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(Brightness.light),
        home: Builder(
          builder: (context) => AppShortcuts(
            focusSearch: () {},
            goTo: (_) {},
            openSettings: () {},
            retryTransfer: () => controller.retryTask(task.taskId),
            requestDeleteConfirmation: () => confirmDeletePartialTask(
              context,
              controller,
              controller.snapshot!,
            ),
            child: Scaffold(body: TransfersPage(controller: controller)),
          ),
        ),
      ),
    );
    await tester.pump();

    final message = tester.widget<Text>(
      find
          .descendant(
            of: find.byType(ErrorRecoveryNotice),
            matching: find.byType(Text),
          )
          .first,
    );
    expect(message.data, contains('下载文件不存在'));
    expect(message.data, contains('文件可能已被删除'));
    expect(find.text('发生阶段：服务器响应'), findsOneWidget);
    expect(find.textContaining('影响：当前任务未完成'), findsOneWidget);
    // 阶段和影响默认可见，不依赖展开“技术详情”。
    expect(find.text('技术详情'), findsOneWidget);
    expect(find.text('阶段：服务器响应'), findsNothing);
    expect(find.text('浏览器打开'), findsOneWidget);
    expect(find.text('复制诊断'), findsOneWidget);

    await tester.tap(find.text('重新下载').first);
    await tester.pump();
    expect(task.queued || task.preparing, isTrue);
    // 不让真实日志 I/O 决定 Widget 测试；恢复为静止失败态后单独验证删除键。
    task
      ..queued = false
      ..preparing = false
      ..snapshot = task.snapshot?.copyWith(phase: DownloadPhase.failed);
    await tester.pump();
    await tester.pump();

    await tester.sendKeyEvent(LogicalKeyboardKey.delete);
    await tester.pumpAndSettle();
    expect(find.text('删除未完成的下载？'), findsOneWidget);
    expect(task.deleteRequested, isFalse);
    await tester.tap(find.text('取消').last);
    await tester.pumpAndSettle();
    expect(task.deleteRequested, isFalse);
  });

  testWidgets('准备阶段目录失败在主卡片显示存储影响和目录动作', (tester) async {
    tester.view.physicalSize = const Size(1200, 1800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final controller = AppController(
      store: AppStore(store: _MemoryStore()),
      resume: const FileResumeStore(),
    )..initialized = true;
    addTearDown(controller.dispose);
    controller.snapshot = const DownloadSnapshot(
      taskId: 'storage-prepare-ui',
      phase: DownloadPhase.failed,
      filename: 'blocked.bin',
      destPath: '',
      downloaded: 0,
      total: 100,
      speedBps: 0,
      etaSecs: null,
      elapsedMs: 10,
      sites: [],
      chunkMap: [],
      chunkSize: 0,
      sha256: null,
      error: '无法创建下载目录：FileSystemException: Creation failed, path = /not-a-directory',
      savedUri: null,
      progress: 0,
    );
    final task = controller.tasks.single..lastErrorStage = 'storage';

    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(Brightness.light),
        home: Scaffold(body: TransfersPage(controller: controller)),
      ),
    );
    await tester.pump();

    expect(find.text('发生阶段：文件写入'), findsOneWidget);
    expect(find.textContaining('影响：写入或保存已停止'), findsOneWidget);
    expect(find.text('发生阶段：链接探测'), findsNothing);
    expect(find.text('选择目录'), findsOneWidget);
    expect(find.text('换源重试'), findsNothing);
    expect(task.lastErrorStage, 'storage');
  });

  testWidgets('主要图标按钮和 Pressable 有语义及至少 48dp 热区', (tester) async {
    final semanticsHandle = tester.ensureSemantics();
    await tester.pumpWidget(
      app(
        child: Column(
          children: [
            IconButton(
              tooltip: '清空输入',
              onPressed: () {},
              icon: const Icon(Icons.close_rounded),
            ),
            Pressable(
              onTap: () {},
              semanticLabel: '下载 file.zip',
              child: const Text('file.zip'),
            ),
            const Pressable(
              onTap: null,
              semanticLabel: '不可用操作',
              child: Text('禁用'),
            ),
          ],
        ),
      ),
    );

    final iconSemantics = tester.getSemantics(find.byType(IconButton));
    expect(iconSemantics.tooltip, contains('清空输入'));
    expect(
      tester.getSize(find.byType(IconButton)).height,
      greaterThanOrEqualTo(48),
    );
    expect(tester.getSize(find.byType(Pressable).first).height, 48);

    final disabled = find.descendant(
      of: find.byType(Pressable).last,
      matching: find.byType(Semantics),
    );
    final semantics = tester.widget<Semantics>(disabled.first);
    expect(semantics.properties.enabled, isFalse);
    semanticsHandle.dispose();
  });

  testWidgets('减少动画让 Appear 立即完成并向组件提供零时长', (tester) async {
    Duration? resolved;
    await tester.pumpWidget(
      ReduceMotionScope(
        enabled: true,
        child: MaterialApp(
          home: Builder(
            builder: (context) {
              resolved = Motion.durationOf(context, Motion.base);
              return const Scaffold(body: Appear(child: Text('内容')));
            },
          ),
        ),
      ),
    );

    expect(resolved, Duration.zero);
    final fade = tester.widget<FadeTransition>(
      find.descendant(
        of: find.byType(Appear),
        matching: find.byType(FadeTransition),
      ),
    );
    expect(fade.opacity.value, 1);
  });
}
