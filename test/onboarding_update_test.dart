import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/downloader.dart';
import 'package:inkfetch/core/models.dart';
import 'package:inkfetch/core/kv_store.dart';
import 'package:inkfetch/core/platform.dart';
import 'package:inkfetch/core/resume_store.dart';
import 'package:inkfetch/core/storage.dart';
import 'package:inkfetch/core/update_check.dart';
import 'package:inkfetch/main.dart';
import 'package:inkfetch/state/accel_controller.dart';
import 'package:inkfetch/state/app_controller.dart';
import 'package:inkfetch/ui/theme.dart';
import 'package:inkfetch/ui/update_dialog.dart';

void main() {
  testWidgets('Android 首次无目录时阻挡主界面，取消后可重试并进入', (tester) async {
    final controller = AppController(store: AppStore(store: _MemoryStore()))
      ..platformIsAndroidOverride = true
      ..initialized = true;
    var pickerCalls = 0;
    controller.directoryPickerOverride = () async {
      pickerCalls++;
      return pickerCalls == 1
          ? null
          : const PickedDirectory(
              path: 'content://tree/test',
              treeUri: 'content://tree/test',
              name: 'Download',
            );
    };

    await tester.pumpWidget(
      InkFetchApp(controller: controller, accel: AccelController()),
    );
    await tester.pump();

    expect(find.text('先选一个下载文件夹'), findsOneWidget);
    expect(find.text('发现好项目，直接拿到文件'), findsNothing);

    await tester.tap(find.text('选择文件夹并继续'));
    await tester.pumpAndSettle();
    expect(pickerCalls, 1);
    expect(find.text('先选一个下载文件夹'), findsOneWidget);

    await tester.tap(find.text('选择文件夹并继续'));
    await tester.pumpAndSettle();
    expect(pickerCalls, 2);
    expect(controller.settings.androidTreeUri, 'content://tree/test');
    expect(find.text('先选一个下载文件夹'), findsNothing);
    expect(find.text('发现好项目，直接拿到文件'), findsOneWidget);

    controller.dispose();
  });

  testWidgets('已有目录授权时不显示首次引导', (tester) async {
    final controller = AppController(store: AppStore(store: _MemoryStore()))
      ..platformIsAndroidOverride = true
      ..initialized = true;
    controller.settings.androidTreeUri = 'content://tree/existing';
    await tester.pumpWidget(
      InkFetchApp(controller: controller, accel: AccelController()),
    );
    await tester.pump();
    expect(find.text('先选一个下载文件夹'), findsNothing);
    expect(find.text('发现好项目，直接拿到文件'), findsOneWidget);
    controller.dispose();
  });

  test('启动时发现 SAF 授权被撤销会重新要求选择目录', () async {
    final memory = _MemoryStore();
    final store = AppStore(store: memory);
    await store.saveSettings(
      AppSettings()
        ..androidTreeUri = 'content://tree/revoked'
        ..androidTreeName = 'InkFetch',
    );
    final controller = AppController(store: store)
      ..platformIsAndroidOverride = true
      ..directoryAccessCheckOverride = (_) async => false;
    addTearDown(controller.dispose);

    await controller.init();
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);

    expect(controller.settings.androidTreeUri, isNull);
    expect(controller.needsInitialFolder, isTrue);
    expect(controller.notice, contains('授权已失效'));
  });

  test('无法核实 SAF 授权时保留原设置，避免误清除', () async {
    final memory = _MemoryStore();
    final store = AppStore(store: memory);
    await store.saveSettings(
      AppSettings()
        ..androidTreeUri = 'content://tree/unknown'
        ..androidTreeName = 'InkFetch',
    );
    final controller = AppController(store: store)
      ..platformIsAndroidOverride = true
      ..directoryAccessCheckOverride = (_) async => null;
    addTearDown(controller.dispose);

    await controller.init();
    await Future<void>.delayed(Duration.zero);

    expect(controller.settings.androidTreeUri, 'content://tree/unknown');
    expect(controller.needsInitialFolder, isFalse);
  });

  test('更新状态流覆盖准备、进度、成功、失败重试与探测期取消', () async {
    final temp = await Directory.systemTemp.createTemp('inkfetch-update-test');
    final controller = AppController()
      ..platformIsAndroidOverride = true
      ..updateTemporaryDirectoryOverride = () async => temp;
    addTearDown(() async {
      controller.dispose();
      await temp.delete(recursive: true);
    });

    controller.updateResult = _update;
    NativeBridge.androidAbi = 'arm64-v8a';
    var installCalls = 0;
    controller.apkInstallerOverride = ({required path}) async {
      installCalls++;
      return true;
    };

    final report = _report();
    controller.updateProbeOverride = (_) async => report;
    controller.updateRunnerOverride = (parsed, report, path, onUpdate) async {
      onUpdate(_snapshot(DownloadPhase.downloading, 25, 100));
      await Future<void>.delayed(Duration.zero);
      onUpdate(_snapshot(DownloadPhase.verifying, 100, 100));
      return _successfulUpdateResult(path);
    };

    await controller.downloadUpdate();
    expect(controller.updateSnapshot?.phase, DownloadPhase.completed);
    expect(controller.updateSnapshot?.progress, 1);
    expect(controller.updateFilePath, isNotNull);
    expect(controller.updateError, isNull);
    expect(installCalls, 1);
    expect(controller.history, isEmpty, reason: '更新包不写入普通下载历史');

    var attempts = 0;
    controller.updateRunnerOverride = (parsed, report, path, onUpdate) async {
      attempts++;
      if (attempts <= 2) {
        return DownloadResult(
          success: false,
          cancelled: false,
          error: '模拟网络中断',
          destPath: path,
          filename: 'update.apk',
          total: 100,
          elapsedMs: 1,
          averageSpeedBps: 0,
          sites: const [],
        );
      }
      return _successfulUpdateResult(path);
    };
    await controller.downloadUpdate();
    // 首次失败后应用内会自动重试一次，两次都失败才算失败。
    expect(attempts, 2, reason: '失败后应自动重试一次');
    expect(controller.updateSnapshot?.phase, DownloadPhase.failed);
    expect(controller.updateError, contains('网络连接失败'));
    await controller.downloadUpdate();
    expect(controller.updateSnapshot?.phase, DownloadPhase.completed);
    expect(attempts, 3);

    final probeCompleter = Completer<ProbeReport>();
    controller.updateProbeOverride = (_) => probeCompleter.future;
    final pending = controller.downloadUpdate();
    await Future<void>.delayed(Duration.zero);
    expect(controller.updateSnapshot?.phase, DownloadPhase.preparing);
    controller.cancelUpdateDownload();
    expect(controller.updateSnapshot?.phase, DownloadPhase.cancelled);
    probeCompleter.complete(report);
    await pending;
    expect(controller.updateSnapshot?.phase, DownloadPhase.cancelled);
    expect(controller.updateDownloading, isFalse);
  });

  test('缺少官方摘要或核验失败时不会进入可安装状态', () async {
    final controller = AppController(store: AppStore(store: _MemoryStore()))
      ..platformIsAndroidOverride = true
      ..updateTemporaryDirectoryOverride = () async =>
          Directory.systemTemp.createTempSync('inkfetch-update-digest');
    addTearDown(controller.dispose);
    final original = _update.assets.first;
    controller.updateResult = UpdateCheckResult(
      latest: _update.latest,
      current: _update.current,
      releaseUrl: _update.releaseUrl,
      assets: [
        UpdateAsset(
          name: original.name,
          browserDownloadUrl: original.browserDownloadUrl,
          size: original.size,
        ),
      ],
    );
    var probes = 0;
    controller.updateProbeOverride = (_) async {
      probes++;
      return _report();
    };
    await controller.downloadUpdate();
    expect(probes, 0);
    expect(controller.updateFilePath, isNull);
    expect(controller.updateError, contains('未提供'));

    controller.updateResult = _update;
    controller.updateRunnerOverride = (_, _, path, _) async => DownloadResult(
      success: true,
      cancelled: false,
      destPath: path,
      filename: 'update.apk',
      total: 100,
      elapsedMs: 1,
      averageSpeedBps: 100,
      sites: const [],
      sha256: 'f' * 64,
      expectedSha256: _updateDigest,
      shaVerified: false,
    );
    await controller.downloadUpdate();
    expect(controller.updateSnapshot?.phase, DownloadPhase.failed);
    expect(controller.updateFilePath, isNull);
    expect(controller.updateError, contains('阻止打开安装器'));
  });

  test('更新包不受普通下载关闭 SHA 设置影响，目录等待期取消不会启动任务', () async {
    final controller = AppController(store: AppStore(store: _MemoryStore()));
    controller.updateResult = _update;
    controller.updateProbeOverride = (_) async => _report();
    controller.updateTemporaryDirectoryOverride = () async =>
        Directory.systemTemp.createTempSync('inkfetch-update-cancel-');
    controller.settings.verifySha = false;
    addTearDown(controller.dispose);

    var factoryCalls = 0;
    bool? capturedVerifySha;
    DownloadJob cancelledFactory({
      required ParsedUrl parsed,
      required ProbeReport report,
      required String destPath,
      required int maxConnections,
      required bool verifySha,
      required void Function(DownloadSnapshot) onUpdate,
      required ResumeStore resumeStore,
    }) {
      factoryCalls++;
      capturedVerifySha = verifySha;
      throw StateError('取消后不应创建下载任务');
    }

    controller.updateJobFactoryOverride = cancelledFactory;

    final directoryCompleter = Completer<Directory>();
    controller.updateDirectoryCreatorOverride = (_) =>
        directoryCompleter.future;
    final pending = controller.downloadUpdate();
    await Future<void>.delayed(Duration.zero);
    controller.cancelUpdateDownload();
    directoryCompleter.complete(Directory.systemTemp);
    await pending;
    expect(factoryCalls, 0);
    expect(controller.updateSnapshot?.phase, DownloadPhase.cancelled);

    // 目录创建立即完成，验证真实 DownloadJob 构造参数中的强制校验。
    controller.updateDirectoryCreatorOverride = null;
    controller.updateRunnerOverride = (_, _, path, _) async => DownloadResult(
      success: false,
      cancelled: true,
      destPath: path,
      filename: 'update.apk',
      total: 100,
      elapsedMs: 1,
      averageSpeedBps: 0,
      sites: const [],
    );
    // 用可调用对象记录参数，同时返回真实构造器创建的任务；runner 接管执行，
    // 因而不会发起网络请求，也不会依赖平台下载插件。
    controller.updateJobFactoryOverride =
        ({
          required ParsedUrl parsed,
          required ProbeReport report,
          required String destPath,
          required int maxConnections,
          required bool verifySha,
          required void Function(DownloadSnapshot) onUpdate,
          required ResumeStore resumeStore,
        }) {
          factoryCalls++;
          capturedVerifySha = verifySha;
          return DownloadJob(
            taskId: 'update-verify-sha',
            parsed: parsed,
            report: report,
            destPath: destPath,
            maxConnections: maxConnections,
            verifySha: verifySha,
            resumeStore: resumeStore,
            onUpdate: onUpdate,
          );
        };
    await controller.downloadUpdate();
    expect(factoryCalls, 1);
    expect(capturedVerifySha, isTrue);
  });

  testWidgets('更新对话框显示失败原因与重试动作', (tester) async {
    final controller = AppController();
    controller.updateResult = _update;
    controller.updateError = '模拟失败';
    controller.updateSnapshot = _snapshot(
      DownloadPhase.failed,
      40,
      100,
    ).copyWith(error: '模拟失败');

    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(Brightness.light),
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => showUpdateDialog(context, controller, _update),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.text('InkFetch-9.9.9-windows-x64.exe'), findsOneWidget);
    expect(find.text('重试下载'), findsOneWidget);
    expect(find.textContaining('模拟失败'), findsWidgets);
    controller.dispose();
  });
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

const _updateDigest =
    '0000000000000000000000000000000000000000000000000000000000000000';

DownloadResult _successfulUpdateResult(String path) => DownloadResult(
  success: true,
  cancelled: false,
  destPath: path,
  filename: 'update.apk',
  total: 100,
  elapsedMs: 1,
  averageSpeedBps: 100,
  sites: const [],
  sha256: _updateDigest,
  expectedSha256: _updateDigest,
  shaVerified: true,
);

const _update = UpdateCheckResult(
  latest: '9.9.9',
  current: '3.1.0',
  releaseUrl: 'https://github.com/Roambus/inkfetch/releases/tag/v9.9.9',
  notes: '- 测试更新说明',
  assets: [
    UpdateAsset(
      name: 'InkFetch-9.9.9-windows-x64.exe',
      browserDownloadUrl: 'https://github.com/Roambus/inkfetch/releases/download/v9.9.9/InkFetch-9.9.9-windows-x64.exe',
      size: 100,
      digest: _updateDigest,
    ),
    UpdateAsset(
      name: 'InkFetch-9.9.9-android-arm64-v8a.apk',
      browserDownloadUrl: 'https://github.com/Roambus/inkfetch/releases/download/v9.9.9/InkFetch-9.9.9-android-arm64-v8a.apk',
      size: 100,
      digest: _updateDigest,
    ),
    UpdateAsset(
      name: 'InkFetch-9.9.9-android-universal.apk',
      browserDownloadUrl: 'https://github.com/Roambus/inkfetch/releases/download/v9.9.9/InkFetch-9.9.9-android-universal.apk',
      size: 200,
      digest: _updateDigest,
    ),
  ],
);

ProbeReport _report() => ProbeReport(
  parsed: ParsedUrl(
    original: _update.assets.first.browserDownloadUrl,
    normalized: _update.assets.first.browserDownloadUrl,
    kind: UrlKind.release,
    filename: 'update.apk',
  ),
  sources: const [],
  testedCount: 1,
  usableCount: 1,
  rangeCount: 1,
  totalSize: 100,
  baselineHash: null,
  plan: const ThreadPlan(
    totalConnections: 1,
    chunkSize: 100,
    chunkCount: 1,
    sites: [
      SiteAllocation(
        id: 'official',
        name: 'GitHub',
        url: 'https://example.test/update.apk',
        lane: 'official',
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
);

DownloadSnapshot _snapshot(DownloadPhase phase, int done, int total) =>
    DownloadSnapshot(
      taskId: 'update-test',
      phase: phase,
      filename: 'update.apk',
      destPath: '',
      downloaded: done,
      total: total,
      speedBps: 10,
      etaSecs: 1,
      elapsedMs: 1,
      sites: const [],
      chunkMap: const [],
      chunkSize: total,
      sha256: null,
      error: null,
      savedUri: null,
      progress: total == 0 ? 0 : done / total,
    );
