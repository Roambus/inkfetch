import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/downloader.dart';
import 'package:inkfetch/core/kv_store.dart';
import 'package:inkfetch/core/models.dart';
import 'package:inkfetch/core/network_status.dart';
import 'package:inkfetch/core/resume_store.dart';
import 'package:inkfetch/core/storage.dart';
import 'package:inkfetch/core/task_journal.dart';
import 'package:inkfetch/core/url_parser.dart';
import 'package:inkfetch/state/app_controller.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _MemoryStore implements KeyValueStore {
  final values = <String, String>{};
  @override
  Future<void> clear() async => values.clear();
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<Map<String, String>> readAll({String? prefix}) async => {
    for (final e in values.entries)
      if (prefix == null || e.key.startsWith(prefix)) e.key: e.value,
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

class _Job implements DownloadJob {
  @override
  final String taskId;
  @override
  final ParsedUrl parsed;
  @override
  final String destPath;
  final Completer<DownloadResult> finish;
  final void Function(DownloadSnapshot) emit;
  _Job({
    required this.taskId,
    required this.parsed,
    required this.destPath,
    required this.finish,
    required this.emit,
  });
  @override
  int get maxConnections => 2;
  @override
  bool get verifySha => false;
  @override
  void Function(DownloadSnapshot) get onUpdate => emit;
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

DownloadSnapshot _snap(String taskId, DownloadPhase phase, int downloaded) =>
    DownloadSnapshot(
      taskId: taskId,
      phase: phase,
      filename: 'file.bin',
      destPath: '/tmp/file.bin',
      total: 1024,
      downloaded: downloaded,
      elapsedMs: downloaded,
      speedBps: 100,
      etaSecs: 1,
      sites: const [],
      chunkMap: const [],
      chunkSize: 128,
      sha256: null,
      error: null,
      savedUri: null,
      progress: downloaded / 1024,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('同阶段进度更新只通知 downloadProgress，不触发控制器全局监听', () async {
    SharedPreferences.setMockInitialValues({});
    final dir = Directory.systemTemp.createTempSync('inkfetch_progress_split_');
    final controller = AppController(
      store: AppStore(store: _MemoryStore()),
      resume: const FileResumeStore(),
      networkStatus: _WifiNetwork(),
      journal: _MemoryJournal(),
    );
    controller.settings.downloadDir = dir.path;
    controller.settings.verifySha = false;
    controller.initialized = true;
    controller.probeSourcesOverride = (parsed) async => _report(parsed);
    void Function(DownloadSnapshot)? emit;
    final finish = Completer<DownloadResult>();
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
          emit = onUpdate;
          return _Job(
            taskId: taskId,
            parsed: parsed,
            destPath: destPath,
            finish: finish,
            emit: onUpdate,
          );
        };
    final parsed = expectParsed(
      'https://github.com/o/r/releases/download/v1/file.bin',
    );
    final future = controller.downloadParsed(parsed);
    for (var i = 0; i < 200 && emit == null; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(emit, isNotNull);
    final taskId = controller.selectedTaskId!;
    // 先进入 downloading（阶段变化会通知控制器），再清空计数观察心跳。
    emit!(_snap(taskId, DownloadPhase.downloading, 0));
    var controllerNotifies = 0;
    var progressNotifies = 0;
    controller.addListener(() => controllerNotifies++);
    controller.downloadProgress.addListener(() => progressNotifies++);
    for (var i = 1; i <= 10; i++) {
      emit!(_snap(taskId, DownloadPhase.downloading, i * 10));
    }
    expect(progressNotifies, 10);
    expect(controllerNotifies, 0);
    // 阶段变为完成时必须通知控制器，外壳/任务数/通知栏继续更新。
    emit!(_snap(taskId, DownloadPhase.completed, 1024));
    expect(controllerNotifies, 1);
    expect(progressNotifies, 11);
    finish.complete(
      const DownloadResult(
        success: true,
        cancelled: false,
        destPath: '/tmp/file.bin',
        filename: 'file.bin',
        total: 1024,
        elapsedMs: 1,
        averageSpeedBps: 100,
        sites: [],
      ),
    );
    await future;
    await Future.wait(controller.tasks.map((t) => t.doneFuture));
    controller.dispose();
    await dir.delete(recursive: true);
  });
}

ParsedUrl expectParsed(String url) {
  final parsed = parseUrl(url);
  expect(parsed.normalized, isNotEmpty);
  return parsed;
}
