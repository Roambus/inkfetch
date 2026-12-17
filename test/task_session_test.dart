import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/downloader.dart';
import 'package:inkfetch/core/ip_pool.dart';
import 'package:inkfetch/core/kv_store.dart';
import 'package:inkfetch/core/download_error.dart';
import 'package:inkfetch/core/models.dart';
import 'package:inkfetch/core/network_status.dart';
import 'package:inkfetch/core/platform.dart';
import 'package:inkfetch/core/resume_store.dart';
import 'package:inkfetch/core/storage.dart';
import 'package:inkfetch/core/task_journal.dart';
import 'package:inkfetch/state/app_controller.dart';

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

class _FakeNetwork extends NetworkStatusService {
  NetworkStatus status;
  final controller = StreamController<NetworkStatus>.broadcast();

  _FakeNetwork(this.status);

  @override
  NetworkStatus get current => status;

  @override
  Stream<NetworkStatus> get changes => controller.stream;

  Completer<void>? checkGate;
  int checkCalls = 0;

  @override
  Future<NetworkStatus> check() async {
    checkCalls++;
    final gate = checkGate;
    if (gate != null) await gate.future;
    return status;
  }

  @override
  Future<void> start() async {}

  Future<void> emit(NetworkStatus next) async {
    status = next;
    controller.add(next);
    await Future<void>.delayed(Duration.zero);
  }

  @override
  Future<void> dispose() async {
    await controller.close();
  }
}

class _FakeJob implements DownloadJob {
  @override
  final String taskId;
  @override
  final ParsedUrl parsed;
  @override
  final ProbeReport report;
  @override
  final String destPath;
  @override
  final int maxConnections;
  @override
  final bool verifySha;
  @override
  final void Function(DownloadSnapshot) onUpdate;
  @override
  final ResumeStore resumeStore;

  final started = Completer<void>();
  final finish = Completer<DownloadResult>();
  int cancelCalls = 0;
  bool completeOnCancel = true;
  int pauseCalls = 0;
  int resumeCalls = 0;
  bool paused = false;
  int lastQuota = 0;

  @override
  bool get isPaused => paused;

  @override
  void updateMaxConnections(int quota) {
    lastQuota = quota;
  }

  _FakeJob({
    required this.taskId,
    required this.parsed,
    required this.report,
    required this.destPath,
    required this.maxConnections,
    required this.verifySha,
    required this.onUpdate,
    required this.resumeStore,
  });

  @override
  Future<DownloadResult> run() {
    if (!started.isCompleted) started.complete();
    return finish.future;
  }

  @override
  void cancel() {
    cancelCalls++;
    if (completeOnCancel && !finish.isCompleted) {
      finish.complete(
        DownloadResult(
          success: false,
          cancelled: true,
          destPath: destPath,
          filename: parsed.filename,
          total: report.totalSize ?? 0,
          elapsedMs: 0,
          averageSpeedBps: 0,
          sites: const [],
        ),
      );
    }
  }

  @override
  void pause() {
    pauseCalls++;
    paused = true;
  }

  @override
  void resume() {
    resumeCalls++;
    paused = false;
  }

  @override
  void cancelVerification() {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _BlockingJournal extends TaskJournalStore {
  _BlockingJournal(super.path);

  bool blockDownloading = false;
  bool blockCompleted = false;
  bool blockQueued = false;
  final List<DownloadTaskStatus> actualStatuses = [];
  final entered = Completer<void>();
  final release = Completer<void>();

  @override
  Future<void> upsert(DownloadTaskRecord record, {bool persist = true}) async {
    final shouldBlock =
        (blockDownloading && record.status == DownloadTaskStatus.downloading) ||
        (blockCompleted && record.status == DownloadTaskStatus.completed) ||
        (blockQueued && record.status == DownloadTaskStatus.queued);
    if (shouldBlock && !entered.isCompleted) {
      entered.complete();
      await release.future;
    }
    actualStatuses.add(record.status);
    return super.upsert(record, persist: persist);
  }
}

ParsedUrl _parsed(String name) => ParsedUrl(
  kind: UrlKind.release,
  owner: 'owner',
  repo: 'repo',
  gitRef: 'main',
  path: name,
  normalized: 'https://github.com/owner/repo/releases/download/main/$name',
  original: 'https://github.com/owner/repo/releases/download/main/$name',
  filename: name,
);

SourceProbe _source(String id, String url, int size) => SourceProbe(
  id: id,
  name: id,
  url: url,
  lane: 'direct',
  status: ProbeStatus.healthy,
  httpStatus: 206,
  supportsRange: true,
  totalSize: size,
  latencyMs: 1,
  speedBps: 100,
  score: 100,
  maxConns: 8,
  experimental: false,
);

ProbeReport _report(ParsedUrl parsed, {int size = 1024}) {
  final source = _source('a', 'https://example.test/${parsed.filename}', size);
  const allocation = SiteAllocation(
    id: 'a',
    name: 'a',
    url: 'https://example.test/file',
    lane: 'direct',
    connections: 16,
    score: 100,
    speedBps: 100,
    maxConns: 8,
  );
  return ProbeReport(
    parsed: parsed,
    sources: [source],
    testedCount: 1,
    usableCount: 1,
    rangeCount: 1,
    totalSize: size,
    baselineHash: 'hash',
    plan: const ThreadPlan(
      totalConnections: 16,
      chunkSize: 128,
      chunkCount: 8,
      sites: [allocation],
      singleStream: false,
      reason: 'test',
    ),
    expectedSha256: null,
    probedMs: 1,
  );
}

Future<void> _waitForJobs(List<_FakeJob> jobs, int count) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (jobs.length < count && DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  expect(jobs.length, count);
}

DownloadResult _success(_FakeJob job) => DownloadResult(
  success: true,
  cancelled: false,
  destPath: job.destPath,
  filename: job.parsed.filename,
  total: job.report.totalSize ?? 0,
  elapsedMs: 1,
  averageSpeedBps: 1,
  sites: const [],
  shaVerified: false,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late _MemoryStore kv;
  late _BlockingJournal journal;
  late _FakeNetwork network;
  late AppController controller;
  final jobs = <_FakeJob>[];

  setUp(() async {
    jobs.clear();
    dir = await Directory.systemTemp.createTemp('inkfetch_tasks_');
    kv = _MemoryStore();
    journal = _BlockingJournal('${dir.path}/journal.json');
    network = _FakeNetwork(
      const NetworkStatus(transport: NetworkTransport.wifi),
    );
    controller = AppController(
      store: AppStore(store: kv),
      resume: const FileResumeStore(),
      journal: journal,
      networkStatus: network,
    );
    controller.settings.downloadDir = dir.path;
    controller.settings.maxConcurrentTasks = 2;
    controller.settings.maxConnections = 32;
    controller.settings.verifySha = false;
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
          final job = _FakeJob(
            taskId: taskId,
            parsed: parsed,
            report: report,
            destPath: destPath,
            maxConnections: maxConnections,
            verifySha: verifySha,
            onUpdate: onUpdate,
            resumeStore: resumeStore,
          );
          jobs.add(job);
          return job;
        };
  });

  tearDown(() async {
    controller.dispose();
    sharedIpPool.removeHost('github.com');
    await network.dispose();
    await dir.delete(recursive: true);
  });

  test('A 准备中添加 B 不覆盖上下文，两个独立 job 并发且配额受预算约束', () async {
    final first = _parsed('a.bin');
    final second = _parsed('b.bin');
    final gate = Completer<void>();
    controller.probeSourcesOverride = (parsed) async {
      if (parsed.filename == 'a.bin') await gate.future;
      return _report(parsed);
    };

    final aFuture = controller.startDownload(
      url: first.normalized,
      resolved: first,
    );
    await Future<void>.delayed(Duration.zero);
    final a = controller.tasks.single;
    final bFuture = controller.startDownload(
      url: second.normalized,
      resolved: second,
    );
    await Future<void>.delayed(Duration.zero);

    expect(controller.tasks.length, 2);
    expect(controller.selectedTaskId, isNot(a.taskId));
    expect(a.parsed?.filename, 'a.bin');
    expect(controller.selectedTask?.parsed?.filename, 'b.bin');
    gate.complete();
    await _waitForJobs(jobs, 2);

    expect(jobs.length, 2);
    expect(jobs.map((j) => j.parsed.filename).toSet(), {'a.bin', 'b.bin'});
    expect(jobs.map((j) => j.destPath).toSet(), hasLength(2));
    expect(jobs.fold<int>(0, (sum, job) => sum + job.maxConnections), 32);
    expect(jobs.every((job) => job.report.plan.totalConnections <= 16), isTrue);

    jobs[0].finish.complete(_success(jobs[0]));
    jobs[1].finish.complete(_success(jobs[1]));
    await Future.wait([aFuture, bFuture]);
    await Future<void>.delayed(Duration.zero);
    expect(controller.history.map((e) => e.taskId).toSet(), hasLength(2));
  });

  test('下载根目录是普通文件时准备失败明确标记为存储而非探测', () async {
    final rootFile = File('${dir.path}/not-a-directory');
    await rootFile.writeAsBytes([1, 2, 3]);
    controller.settings.downloadDir = rootFile.path;
    final parsed = _parsed('storage-prepare.bin');
    final run = controller.startDownload(
      url: parsed.normalized,
      resolved: parsed,
    );
    await run.timeout(const Duration(seconds: 10));
    final task = controller.tasks.single;
    expect(jobs, isEmpty, reason: '目录创建失败后不得启动下载 job');
    expect(task.snapshot?.phase, DownloadPhase.failed);
    expect(task.lastErrorStage, 'storage');
    expect(task.snapshot?.error, contains('无法创建下载目录'));
    expect(task.report, isNotNull, reason: '链接探测已经成功，不能误报为探测失败');
  });

  test('目录失败的阶段写入 journal，重启恢复后仍用于错误动作', () async {
    final rootFile = File('${dir.path}/not-a-directory-restart');
    await rootFile.writeAsBytes([1, 2, 3]);
    controller.settings.downloadDir = rootFile.path;
    final parsed = _parsed('storage-restart.bin');
    await controller
        .startDownload(url: parsed.normalized, resolved: parsed)
        .timeout(const Duration(seconds: 10));
    final original = controller.tasks.single;
    expect(original.lastErrorStage, 'storage');

    final reloadedJournal = TaskJournalStore.path('${dir.path}/journal.json');
    final restored = AppController(
      store: AppStore(store: kv),
      resume: const FileResumeStore(),
      journal: reloadedJournal,
      networkStatus: network,
    );
    addTearDown(restored.dispose);
    await restored.init();
    final recovered = restored.tasks.singleWhere(
      (task) => task.taskId == original.taskId,
    );
    expect(recovered.snapshot?.phase, DownloadPhase.failed);
    expect(recovered.snapshot?.error, contains('无法创建下载目录'));
    expect(recovered.lastErrorStage, 'storage');

    final classified = classifyDownloadError(
      recovered.snapshot?.error ?? '',
      stage: recovered.lastErrorStage,
    );
    expect(classified.stage, DownloadErrorStage.storage);
    expect(classified.actions, contains(DownloadErrorAction.chooseDirectory));
  });

  test('自动恢复时原文件消失被标记为存储/断点问题而非探测失败', () async {
    final parsed = _parsed('missing-resume.bin');
    final missingPath = '${dir.path}/missing-resume.bin';
    await controller
        .resumeIncomplete(
          IncompleteTask(
            url: parsed.normalized,
            destPath: missingPath,
            filename: parsed.filename,
            total: 1024,
            downloaded: 512,
            chunkCount: 8,
            completedChunks: 4,
          ),
        )
        .timeout(const Duration(seconds: 10));
    final task = controller.tasks.single;
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (task.snapshot?.phase != DownloadPhase.failed &&
        DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(jobs, isEmpty);
    expect(task.snapshot?.phase, DownloadPhase.failed);
    expect(task.lastErrorStage, 'storage');
    expect(task.snapshot?.error, contains('原文件已不存在'));
    expect(task.autoResume, isFalse);
  });

  test('失败 A 添加 B 不串改 A，空占位添加 B 只创建一个任务', () async {
    final aTarget = _parsed('a-failed.bin');
    final bTarget = _parsed('b-new.bin');
    final aFuture = controller.startDownload(
      url: aTarget.normalized,
      resolved: aTarget,
    );
    await _waitForJobs(jobs, 1);
    final a = controller.tasks.single;
    final aReport = a.report;
    jobs[0].finish.complete(
      DownloadResult(
        success: false,
        cancelled: false,
        error: '连接超时',
        destPath: jobs[0].destPath,
        filename: aTarget.filename,
        total: 1024,
        elapsedMs: 1,
        averageSpeedBps: 0,
        sites: const [],
      ),
    );
    await aFuture;
    expect(a.snapshot?.phase, DownloadPhase.failed);
    expect(a.report, same(aReport));

    final bFuture = controller.downloadParsed(bTarget);
    await _waitForJobs(jobs, 2);
    final b = controller.tasks.firstWhere(
      (task) => task.inputUrl == bTarget.normalized,
    );
    expect(controller.tasks, hasLength(2));
    expect(a.inputUrl, aTarget.normalized);
    expect(a.parsed?.normalized, aTarget.normalized);
    expect(a.report, same(aReport));
    expect(a.reportUrl, aTarget.normalized);
    expect(b.taskId, isNot(a.taskId));
    expect(b.destPath, endsWith('b-new.bin'));
    jobs[1].finish.complete(_success(jobs[1]));
    await bFuture;

    a.ipFallbackAttempted = true; // 本用例只验证身份隔离，不发起公网 DNS。
    await controller.retryTask(a.taskId);
    await _waitForJobs(jobs, 3);
    expect(jobs[2].parsed.filename, 'a-failed.bin');
    expect(jobs[2].report.parsed.normalized, aTarget.normalized);
    jobs[2].finish.complete(_success(jobs[2]));
    await a.doneFuture;

    // 旧兼容会话即使尚无 snapshot，只要已有 URL/parsed 就不是真空占位：
    // 不得被 only.bin 改写，B 必须使用新任务。
    controller.dismissTask(b.taskId);
    controller.dismissTask(a.taskId);
    controller.setResolvedUrl(_parsed('placeholder-only.bin'));
    final legacy = controller.selectedTask!;
    expect(legacy.snapshot, isNull);
    final onlyFuture = controller.downloadParsed(_parsed('only.bin'));
    await _waitForJobs(jobs, 4);
    expect(controller.tasks, hasLength(2));
    expect(
      controller.tasks.any((task) => task.taskId == legacy.taskId),
      isTrue,
    );
    expect(legacy.inputUrl, isEmpty);
    expect(legacy.parsed?.filename, 'placeholder-only.bin');
    final only = controller.selectedTask!;
    expect(only.inputUrl, endsWith('only.bin'));
    expect(only.taskId, isNot(legacy.taskId));
    jobs[3].finish.complete(_success(jobs[3]));
    await onlyFuture;
  });

  test('完全空白的兼容会话可被首次下载复用', () async {
    controller.probing = true;
    controller.probing = false;
    final blank = controller.selectedTask!;
    expect(blank.inputUrl, isEmpty);
    expect(blank.parsed, isNull);

    final firstFuture = controller.downloadParsed(_parsed('first-blank.bin'));
    await _waitForJobs(jobs, 1);
    expect(controller.tasks.single.taskId, blank.taskId);
    expect(blank.inputUrl, endsWith('first-blank.bin'));
    jobs[0].finish.complete(_success(jobs[0]));
    await firstFuture;
  });

  test('连接预算为 1 时两个并发准备任务不会透支，释放后排队任务补位', () async {
    controller.settings.maxConnections = 1;
    controller.settings.maxConcurrentTasks = 2;
    final first = _parsed('budget-a.bin');
    final second = _parsed('budget-b.bin');
    final gate = Completer<void>();
    controller.probeSourcesOverride = (parsed) async {
      await gate.future;
      return _report(parsed);
    };

    unawaited(controller.startDownload(url: first.normalized, resolved: first));
    unawaited(
      controller.startDownload(url: second.normalized, resolved: second),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    gate.complete();
    await _waitForJobs(jobs, 1);
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(jobs, hasLength(1));
    expect(jobs.single.maxConnections, 1);
    expect(controller.queueTasks, hasLength(1));
    expect(controller.queueTasks.single.snapshot?.error, contains('预算'));

    jobs[0].finish.complete(_success(jobs[0]));
    await _waitForJobs(jobs, 2);
    expect(jobs[1].maxConnections, 1);
    jobs[1].finish.complete(_success(jobs[1]));
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(controller.history, hasLength(2));
  });

  test('第三个任务排队，上移后先启动；完成一个才启动下一个，历史不重复', () async {
    controller.settings.maxConcurrentTasks = 1;
    final urls = [for (var i = 0; i < 3; i++) _parsed('f$i.bin')];
    final futures = [
      for (final parsed in urls)
        controller.startDownload(url: parsed.normalized, resolved: parsed),
    ];
    await _waitForJobs(jobs, 1);
    expect(controller.queueTasks, hasLength(2));

    final secondQueued = controller.queueTasks.firstWhere(
      (task) => task.inputUrl.contains('f2.bin'),
    );
    await controller.moveTaskUp(secondQueued.taskId);
    expect(controller.queueTasks.first.inputUrl, contains('f2.bin'));

    jobs[0].finish.complete(_success(jobs[0]));
    await _waitForJobs(jobs, 2);
    expect(jobs[1].parsed.filename, 'f2.bin');
    jobs[1].finish.complete(_success(jobs[1]));
    await _waitForJobs(jobs, 3);
    jobs[2].finish.complete(_success(jobs[2]));
    await Future.wait(futures);
    await Future<void>.delayed(Duration.zero);

    expect(controller.history, hasLength(3));
    expect(controller.history.map((e) => e.taskId).toSet(), hasLength(3));
    final records = await journal.load();
    expect(records.map((e) => e.taskId).toSet(), hasLength(3));
  });

  test('启动恢复：failed/paused/interrupted 不自动运行，仅 queued 自动排队', () async {
    final path = '${dir.path}/missing.part';
    final base = DownloadTaskRecord(
      taskId: 'failed-id',
      url: _parsed('failed.bin').normalized,
      filename: 'failed.bin',
      destPath: path,
      totalBytes: 100,
      downloadedBytes: 20,
      status: DownloadTaskStatus.failed,
      queueIndex: 0,
    );
    await journal.saveAll([
      base,
      base.copyWith(
        taskId: 'paused-id',
        status: DownloadTaskStatus.paused,
        queueIndex: 1,
      ),
      base.copyWith(
        taskId: 'interrupted-id',
        status: DownloadTaskStatus.downloading,
        queueIndex: 2,
      ),
      base.copyWith(
        taskId: 'queued-id',
        status: DownloadTaskStatus.queued,
        queueIndex: 3,
      ),
    ]);
    await AppStore(store: kv).saveSettings(controller.settings);
    controller.initialized = false;
    await controller.init();
    expect(controller.tasks, hasLength(4));
    final queued = controller.tasks.firstWhere((t) => t.taskId == 'queued-id');
    expect(queued.queued, isTrue);
    await _waitForJobs(jobs, 1);
    expect(jobs.map((j) => j.taskId), ['queued-id']);
    expect(
      controller.recoveryTasks.map((t) => t.taskId),
      containsAll(['failed-id', 'paused-id', 'interrupted-id']),
    );
    final failed = controller.tasks.firstWhere((t) => t.taskId == 'failed-id');
    expect(failed.queued, isFalse);
    expect(failed.snapshot?.phase, DownloadPhase.failed);
    expect(failed.destinationMissing, isTrue);
  });

  test('启动恢复优先选中有进度的暂停任务，中断准备文案不残留', () async {
    await journal.saveAll([
      DownloadTaskRecord(
        taskId: 'empty-preparing',
        url: _parsed('slow.bin').normalized,
        filename: 'slow.bin',
        destPath: '',
        status: DownloadTaskStatus.preparing,
        queueIndex: 0,
      ),
      DownloadTaskRecord(
        taskId: 'paused-progress',
        url: _parsed('slow.bin').normalized,
        filename: 'slow.bin',
        destPath: '${dir.path}/slow.bin',
        totalBytes: 64 * 1024 * 1024,
        downloadedBytes: 9 * 1024 * 1024,
        status: DownloadTaskStatus.paused,
        queueIndex: 1,
      ),
    ]);
    await AppStore(store: kv).saveSettings(controller.settings);
    controller.initialized = false;
    await controller.init();
    await Future<void>.delayed(const Duration(milliseconds: 30));

    expect(jobs, isEmpty);
    expect(controller.selectedTaskId, 'paused-progress');
    final preparing = controller.tasks.firstWhere(
      (task) => task.taskId == 'empty-preparing',
    );
    expect(preparing.snapshot?.phase, DownloadPhase.failed);
    expect(preparing.preparationMessage, isEmpty);
    final paused = controller.selectedTask!;
    expect(paused.snapshot?.downloaded, 9 * 1024 * 1024);
    expect(paused.snapshot?.phase, DownloadPhase.paused);
    expect(controller.recoveryTasks, contains(preparing));
  });

  test('计费确认按 taskId 生效；取消保留任务且不启动，允许后不重复询问', () async {
    network.status = const NetworkStatus(
      transport: NetworkTransport.mobile,
      metered: true,
    );
    final parsed = _parsed('metered.bin');
    final future = controller.startDownload(
      url: parsed.normalized,
      resolved: parsed,
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    final task = controller.tasks.single;
    expect(controller.pendingNetworkConfirmation, task.taskId);
    expect(jobs, isEmpty);

    await controller.cancelPendingStart(task.taskId);
    expect(task.snapshot?.phase, DownloadPhase.cancelled);
    expect(jobs, isEmpty);
    expect(await future, same(task));

    await controller.retryTask(task.taskId);
    await Future<void>.delayed(Duration.zero);
    expect(task.awaitingNetworkConfirmation, isTrue);
    await controller.confirmMeteredDownload(task.taskId);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(jobs, hasLength(1));
    expect(task.allowMetered, isTrue);
    jobs.single.finish.complete(_success(jobs.single));
    await task.doneFuture;
    expect(task.awaitingNetworkConfirmation, isFalse);
  });

  test('下载成功但快照仍在校验收尾时不进入恢复中心', () async {
    controller.parsed = _parsed('a.bin');
    final task = controller.selectedTask!;
    task.snapshot = DownloadSnapshot(
      taskId: task.taskId,
      phase: DownloadPhase.verifying,
      filename: 'a.bin',
      destPath: '',
      downloaded: 100,
      total: 100,
      speedBps: 0,
      etaSecs: null,
      elapsedMs: 1,
      sites: [],
      chunkMap: [],
      chunkSize: 1,
      sha256: null,
      error: null,
      savedUri: null,
      progress: 1,
    );
    task.result = const DownloadResult(
      success: true,
      cancelled: false,
      destPath: '',
      filename: 'a.bin',
      total: 100,
      elapsedMs: 1,
      averageSpeedBps: 0,
      sites: [],
    );

    expect(controller.recoveryTasks, isNot(contains(task)));
  });

  test('网络失败后的普通重试最多准备一次 IP，存储错误不触发扫描', () async {
    var preparations = 0;
    var ipProbeCalls = 0;
    controller.ipPreparationOverrideForTest = (host) async {
      preparations++;
      sharedIpPool.add(host, '192.0.2.10', latencyMs: 12, origin: 'test');
      return 1;
    };
    controller.ipSourceProbeOverrideForTest =
        ({required host, required url, required ips}) async {
          ipProbeCalls++;
          expect(ips.single.ip, '192.0.2.10');
          return [_source('ip-test', url, 1024)];
        };
    controller.probeSourcesWithExtrasOverrideForTest = (parsed, extras) async {
      final report = _report(parsed);
      if (extras.isEmpty) return report;
      return ProbeReport(
        parsed: parsed,
        sources: [...report.sources, extras.single],
        testedCount: report.testedCount + 1,
        usableCount: report.usableCount + 1,
        rangeCount: report.rangeCount + 1,
        totalSize: report.totalSize,
        baselineHash: report.baselineHash,
        plan: report.plan,
        expectedSha256: report.expectedSha256,
        probedMs: report.probedMs,
      );
    };
    final parsed = _parsed('ip-retry.bin');
    unawaited(
      controller.startDownload(url: parsed.normalized, resolved: parsed),
    );
    await _waitForJobs(jobs, 1);
    expect(preparations, 0, reason: '健康首次启动不做额外 IP 扫描');
    expect(ipProbeCalls, 0);
    jobs[0].finish.complete(
      const DownloadResult(
        success: false,
        cancelled: false,
        error: 'DNS 解析超时',
        destPath: '',
        filename: 'ip-retry.bin',
        total: 100,
        elapsedMs: 1,
        averageSpeedBps: 0,
        sites: [],
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 30));
    final task = controller.tasks.single;
    expect(task.snapshot?.phase, DownloadPhase.failed);

    await controller.retryTask(task.taskId);
    expect(preparations, 1);
    await _waitForJobs(jobs, 2);
    expect(ipProbeCalls, 1, reason: '准备好的 IP 必须进入下一次探测');
    expect(jobs[1].report.sources.any((s) => s.id == 'ip-test'), isTrue);
    jobs[1].finish.complete(_success(jobs[1]));
    await Future<void>.delayed(const Duration(milliseconds: 20));

    // 再次构造失败也不重复扫描；显式“换源重试”是用户主动行为，不在此列。
    task.snapshot = task.snapshot?.copyWith(
      phase: DownloadPhase.failed,
      error: '连接超时',
    );
    task.job = null;
    task.preparing = false;
    await controller.retryTask(task.taskId);
    expect(preparations, 1);
    await _waitForJobs(jobs, 3);
    jobs[2].finish.complete(_success(jobs[2]));
    await Future<void>.delayed(const Duration(milliseconds: 20));

    final storageParsed = _parsed('storage.bin');
    unawaited(
      controller.startDownload(
        url: storageParsed.normalized,
        resolved: storageParsed,
      ),
    );
    await _waitForJobs(jobs, 4);
    jobs[3].finish.complete(
      const DownloadResult(
        success: false,
        cancelled: false,
        error: '存储空间不足',
        destPath: '',
        filename: 'storage.bin',
        total: 100,
        elapsedMs: 1,
        averageSpeedBps: 0,
        sites: [],
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    final storageTask = controller.tasks.firstWhere(
      (item) => item.taskId == jobs[3].taskId,
    );
    await controller.retryTask(storageTask.taskId);
    expect(preparations, 1);
    await _waitForJobs(jobs, 5);
    jobs[4].finish.complete(_success(jobs[4]));
    await storageTask.doneFuture;
    await task.doneFuture;

    task.snapshot = task.snapshot?.copyWith(
      phase: DownloadPhase.failed,
      error: '连接重置',
    );
    task.job = null;
    task.preparing = false;
    await controller.probe(
      force: true,
      silent: true,
      includeIpFallback: true,
      taskId: task.taskId,
    );
    await controller.retryTask(task.taskId);
    expect(preparations, 2, reason: '用户显式换源只重新准备一次');
    await _waitForJobs(jobs, 6);
    expect(ipProbeCalls, 2);
    expect(jobs[5].report.sources.any((s) => s.id == 'ip-test'), isTrue);
    jobs[5].finish.complete(_success(jobs[5]));
    await task.doneFuture;
  });

  test('首次显式换源后普通重试不重复准备 IP 或清空报告', () async {
    var preparations = 0;
    var ipProbeCalls = 0;
    var allProbeCalls = 0;
    controller.ipPreparationOverrideForTest = (host) async {
      preparations++;
      sharedIpPool.add(host, '192.0.2.11', latencyMs: 12, origin: 'test');
      return 1;
    };
    controller.ipSourceProbeOverrideForTest =
        ({required host, required url, required ips}) async {
          ipProbeCalls++;
          return [_source('ip-first-switch', url, 1024)];
        };
    controller.probeSourcesWithExtrasOverrideForTest = (parsed, extras) async {
      allProbeCalls++;
      final report = _report(parsed);
      if (extras.isEmpty) return report;
      return ProbeReport(
        parsed: parsed,
        sources: [...report.sources, extras.single],
        testedCount: report.testedCount + 1,
        usableCount: report.usableCount + 1,
        rangeCount: report.rangeCount + 1,
        totalSize: report.totalSize,
        baselineHash: report.baselineHash,
        plan: report.plan,
        expectedSha256: report.expectedSha256,
        probedMs: report.probedMs,
      );
    };
    final parsed = _parsed('first-switch.bin');
    unawaited(
      controller.startDownload(url: parsed.normalized, resolved: parsed),
    );
    await _waitForJobs(jobs, 1);
    jobs[0].finish.complete(
      const DownloadResult(
        success: false,
        cancelled: false,
        error: '连接超时',
        destPath: '',
        filename: 'first-switch.bin',
        total: 100,
        elapsedMs: 1,
        averageSpeedBps: 0,
        sites: [],
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 30));
    final task = controller.tasks.single;
    expect(task.ipFallbackAttempted, isFalse);
    expect(allProbeCalls, 1, reason: '首次启动已有一轮普通探测');
    allProbeCalls = 0;

    final switched = await controller.probe(
      force: true,
      silent: true,
      includeIpFallback: true,
      taskId: task.taskId,
    );
    expect(switched, isNotNull);
    expect(preparations, 1);
    expect(ipProbeCalls, 1);
    expect(allProbeCalls, 1);
    final preparedReport = task.report!;
    final preparedReportUrl = task.reportUrl;

    await controller.retryTask(task.taskId);
    expect(preparations, 1, reason: '显式换源已经准备过本轮候选');
    expect(allProbeCalls, 1, reason: '普通重试不得清空并重新探测报告');
    expect(task.report, same(preparedReport));
    expect(task.reportUrl, preparedReportUrl);
    await _waitForJobs(jobs, 2);
    expect(ipProbeCalls, 1);
    expect(jobs[1].report.sources, hasLength(preparedReport.sources.length));
    expect(
      jobs[1].report.sources.map((s) => s.id),
      preparedReport.sources.map((s) => s.id),
    );
    expect(
      jobs[1].report.plan.sites.map((s) => s.id),
      preparedReport.plan.sites.map((s) => s.id),
    );
    expect(
      jobs[1].report.sources.any((s) => s.id == 'ip-first-switch'),
      isTrue,
    );
    jobs[1].finish.complete(_success(jobs[1]));
    await task.doneFuture;
  });

  test('显式换源探测失败后普通重试仍消费已准备 IP，且不重复扫描', () async {
    var preparations = 0;
    var unifiedProbeCalls = 0;
    var ipProbeCalls = 0;
    final extrasByCall = <int, int>{};
    controller.ipPreparationOverrideForTest = (host) async {
      preparations++;
      sharedIpPool.add(host, '192.0.2.12', latencyMs: 10, origin: 'test');
      return 1;
    };
    controller.ipSourceProbeOverrideForTest =
        ({required host, required url, required ips}) async {
          ipProbeCalls++;
          return [_source('ip-after-failed-switch', url, 1024)];
        };
    controller.probeSourcesWithExtrasOverrideForTest = (parsed, extras) async {
      unifiedProbeCalls++;
      extrasByCall[unifiedProbeCalls] = extras.length;
      if (unifiedProbeCalls == 2 || unifiedProbeCalls == 3) {
        throw SocketException('模拟换源统一探测失败');
      }
      final report = _report(parsed);
      if (extras.isEmpty) return report;
      return ProbeReport(
        parsed: parsed,
        sources: [...report.sources, ...extras],
        testedCount: report.testedCount + extras.length,
        usableCount: report.usableCount + extras.length,
        rangeCount: report.rangeCount + extras.length,
        totalSize: report.totalSize,
        baselineHash: report.baselineHash,
        plan: report.plan,
        expectedSha256: report.expectedSha256,
        probedMs: report.probedMs,
      );
    };
    final parsed = _parsed('failed-switch.bin');
    final firstRun = controller.startDownload(
      url: parsed.normalized,
      resolved: parsed,
    );
    unawaited(firstRun);
    await _waitForJobs(jobs, 1);
    jobs[0].finish.complete(
      const DownloadResult(
        success: false,
        cancelled: false,
        error: '连接重置',
        destPath: '',
        filename: 'failed-switch.bin',
        total: 1024,
        elapsedMs: 1,
        averageSpeedBps: 0,
        sites: [],
      ),
    );
    await firstRun;
    final task = controller.tasks.single;

    final failedSwitch = await controller.probe(
      force: true,
      silent: true,
      includeIpFallback: true,
      taskId: task.taskId,
    );
    expect(failedSwitch, isNull);
    expect(preparations, 1);
    expect(task.useIpCandidatesOnNextProbe, isTrue);

    await controller.retryTask(task.taskId);
    final secondRun = task.doneFuture;
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (unifiedProbeCalls < 3 && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(unifiedProbeCalls, 3);
    expect(extrasByCall[3], 1);
    expect(task.useIpCandidatesOnNextProbe, isTrue);
    expect(jobs, hasLength(1), reason: '第二轮仍探测失败，不得启动 job');

    await controller.retryTask(task.taskId);
    await _waitForJobs(jobs, 2);
    expect(preparations, 1, reason: '连续失败后重试仍不得再次扫描 IP');
    expect(ipProbeCalls, 3, reason: '地址只准备一次；每轮重新验证并携带 IP 源');
    expect(unifiedProbeCalls, 4);
    expect(extrasByCall[4], 1);
    expect(task.useIpCandidatesOnNextProbe, isFalse);
    expect(
      jobs[1].report.sources.any((s) => s.id == 'ip-after-failed-switch'),
      isTrue,
    );
    jobs[1].finish.complete(_success(jobs[1]));
    await secondRun;
    await task.doneFuture;
  });

  test('探测中重试被忽略且不取消当前探测，完成后可正常启动', () async {
    final probeGate = Completer<void>();
    var probeCalls = 0;
    controller.probeSourcesOverride = (parsed) async {
      probeCalls++;
      if (probeCalls == 2) await probeGate.future;
      return _report(parsed);
    };
    final parsed = _parsed('probe-retry-race.bin');
    final firstRun = controller.startDownload(
      url: parsed.normalized,
      resolved: parsed,
    );
    unawaited(firstRun);
    await _waitForJobs(jobs, 1);
    jobs[0].finish.complete(
      const DownloadResult(
        success: false,
        cancelled: false,
        error: '连接超时',
        destPath: '',
        filename: 'probe-retry-race.bin',
        total: 1024,
        elapsedMs: 1,
        averageSpeedBps: 0,
        sites: [],
      ),
    );
    await firstRun;
    final task = controller.tasks.single;

    final switching = controller.probe(
      force: true,
      silent: true,
      includeIpFallback: false,
      taskId: task.taskId,
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(task.probing, isTrue);
    final generation = task.runGeneration;
    await controller.retryTask(task.taskId);
    expect(task.runGeneration, generation);
    expect(probeCalls, 2);
    expect(jobs, hasLength(1));

    probeGate.complete();
    final report = await switching;
    expect(report, isNotNull);
    expect(task.probing, isFalse);
    await controller.retryTask(task.taskId);
    await _waitForJobs(jobs, 2);
    expect(task.runGeneration, greaterThan(generation));
    jobs[1].finish.complete(_success(jobs[1]));
    await task.doneFuture;
  });

  test('取消旧准备后快速重试会串行启动新代次，旧等待者不影响新 job', () async {
    final parsed = _parsed('generation.bin');
    final oldProbe = Completer<void>();
    var probeCount = 0;
    controller.probeSourcesOverride = (value) async {
      probeCount++;
      if (probeCount == 1) await oldProbe.future;
      return _report(value);
    };
    unawaited(
      controller.startDownload(url: parsed.normalized, resolved: parsed),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    final task = controller.tasks.single;
    final oldDone = task.doneFuture;

    await controller.cancelTask(task.taskId);
    await controller.retryTask(task.taskId);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(jobs, isEmpty, reason: '旧准备未退出前不得创建同任务第二个 job');
    oldProbe.complete();
    await oldDone;
    await _waitForJobs(jobs, 1);
    final newJob = jobs.single;
    final newDone = task.doneFuture;

    await Future<void>.delayed(const Duration(milliseconds: 40));

    expect(identical(task.job, newJob), isTrue);
    expect(task.preparing, isFalse);
    await oldDone;
    var oldCompleted = false;
    unawaited(oldDone.then((_) => oldCompleted = true));
    await Future<void>.delayed(Duration.zero);
    expect(oldCompleted, isTrue);
    var newCompleted = false;
    unawaited(newDone.then((_) => newCompleted = true));
    await Future<void>.delayed(Duration.zero);
    expect(newCompleted, isFalse);

    newJob.finish.complete(_success(newJob));
    await newDone;
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(task.snapshot?.phase, DownloadPhase.completed);
  });

  test('探测中暂停保留 paused，恢复后可继续启动', () async {
    final parsed = _parsed('probe-pause.bin');
    final probeGate = Completer<void>();
    controller.probeSourcesOverride = (value) async {
      await probeGate.future;
      return _report(value);
    };
    unawaited(
      controller.startDownload(url: parsed.normalized, resolved: parsed),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    final task = controller.tasks.single;

    await controller.pauseTask(task.taskId);
    probeGate.complete();
    await Future<void>.delayed(const Duration(milliseconds: 40));

    expect(task.snapshot?.phase, DownloadPhase.paused);
    expect(task.snapshot?.error, contains('准备已暂停'));
    expect(task.queued, isFalse);
    expect(jobs, isEmpty);

    controller.probeSourcesOverride = (value) async => _report(value);
    await controller.resumeTask(task.taskId);
    await _waitForJobs(jobs, 1);
    jobs.single.finish.complete(_success(jobs.single));
    await task.doneFuture;
  });

  test('旧代次退出后新探测才启动，暂停只作用于当前新代次', () async {
    final parsed = _parsed('generation-pause.bin');
    final oldProbe = Completer<void>();
    final newProbe = Completer<void>();
    var probeCount = 0;
    controller.probeSourcesOverride = (value) async {
      probeCount++;
      if (probeCount == 1) await oldProbe.future;
      if (probeCount == 2) await newProbe.future;
      return _report(value);
    };
    unawaited(
      controller.startDownload(url: parsed.normalized, resolved: parsed),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    final task = controller.tasks.single;
    await controller.cancelTask(task.taskId);
    await controller.retryTask(task.taskId);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(probeCount, 1);
    oldProbe.complete();
    final probeDeadline = DateTime.now().add(const Duration(seconds: 5));
    while (probeCount < 2 && DateTime.now().isBefore(probeDeadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(probeCount, 2);

    await controller.pauseTask(task.taskId);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(task.preparing, isTrue);

    newProbe.complete();
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(task.snapshot?.phase, DownloadPhase.paused);
    expect(task.queued, isFalse);
    expect(jobs, isEmpty);

    controller.probeSourcesOverride = (value) async => _report(value);
    await controller.resumeTask(task.taskId);
    await _waitForJobs(jobs, 1);
    jobs.single.finish.complete(_success(jobs.single));
    await task.doneFuture;
  });

  test('网络检查等待期间取消任务，检查返回后不会创建 job', () async {
    final gate = Completer<void>();
    network.checkGate = gate;
    final parsed = _parsed('network-cancel.bin');
    unawaited(
      controller.startDownload(url: parsed.normalized, resolved: parsed),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    final task = controller.tasks.single;

    await controller.cancelTask(task.taskId);
    gate.complete();
    await Future<void>.delayed(const Duration(milliseconds: 40));

    expect(jobs, isEmpty);
    expect(task.preparing, isFalse);
    expect(task.snapshot?.phase, DownloadPhase.cancelled);
  });

  test('首次网络检查等待期间暂停，返回后不会启动 job', () async {
    final gate = Completer<void>();
    network.checkGate = gate;
    final parsed = _parsed('network-pause.bin');
    unawaited(
      controller.startDownload(url: parsed.normalized, resolved: parsed),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    final task = controller.tasks.single;

    await controller.pauseTask(task.taskId);
    gate.complete();
    await Future<void>.delayed(const Duration(milliseconds: 40));

    expect(jobs, isEmpty);
    expect(task.queuePaused, isTrue);
    expect(task.snapshot?.phase, DownloadPhase.paused);

    network.checkGate = null;
    await controller.resumeTask(task.taskId);
    await _waitForJobs(jobs, 1);
    jobs.single.finish.complete(_success(jobs.single));
    await task.doneFuture;
  });

  test('初始日志等待中取消并立即继续，旧代次不会创建第二个 job', () async {
    journal.blockDownloading = true;
    final parsed = _parsed('journal-generation.bin');
    unawaited(
      controller.startDownload(url: parsed.normalized, resolved: parsed),
    );
    await journal.entered.future.timeout(const Duration(seconds: 2));
    final task = controller.tasks.single;

    final cancellation = controller.cancelTask(task.taskId);
    await Future<void>.delayed(Duration.zero);
    final resume = controller.resumeTask(task.taskId);
    journal.release.complete();
    await cancellation;
    await resume;
    await Future<void>.delayed(const Duration(milliseconds: 80));

    await _waitForJobs(jobs, 1);
    expect(task.activeRunGenerations, hasLength(1));
    expect(task.job, same(jobs.single));
    expect(task.runGeneration, greaterThan(1));

    jobs.single.finish.complete(_success(jobs.single));
    await task.doneFuture;
    expect(controller.history.single.status, 'completed');
  });

  test('完成后 journal 等待期间重试，旧收尾不得覆盖新任务状态', () async {
    journal.blockCompleted = true;
    final parsed = _parsed('completed-journal-generation.bin');
    unawaited(
      controller.startDownload(url: parsed.normalized, resolved: parsed),
    );
    await _waitForJobs(jobs, 1);
    final task = controller.tasks.single;
    final firstJob = jobs.single;
    firstJob.finish.complete(_success(firstJob));
    await journal.entered.future.timeout(const Duration(seconds: 2));

    final retry = controller.retryTask(task.taskId);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    journal.release.complete();
    await retry;
    await Future<void>.delayed(const Duration(milliseconds: 60));

    await _waitForJobs(jobs, 2);
    expect(task.job, same(jobs[1]));
    jobs[1].finish.complete(_success(jobs[1]));
    await task.doneFuture;
    expect(task.snapshot?.phase, DownloadPhase.completed);
    expect(controller.history.length, 1);
    final firstCompleted = journal.actualStatuses.indexOf(
      DownloadTaskStatus.completed,
    );
    final secondCompleted = journal.actualStatuses.lastIndexOf(
      DownloadTaskStatus.completed,
    );
    expect(firstCompleted, greaterThanOrEqualTo(0));
    expect(secondCompleted, greaterThan(firstCompleted));
    final between = journal.actualStatuses
        .sublist(firstCompleted + 1, secondCompleted)
        .toSet();
    expect(
      between.intersection({
        DownloadTaskStatus.paused,
        DownloadTaskStatus.queued,
        DownloadTaskStatus.preparing,
        DownloadTaskStatus.downloading,
      }),
      isNotEmpty,
      reason: '重试状态必须排在旧 completed 与新 completed 之间',
    );
    expect(journal.actualStatuses.last, DownloadTaskStatus.completed);
    final persisted = (await journal.load()).single;
    expect(persisted.status, DownloadTaskStatus.completed);
  });

  test('queued 日志阻塞时移出队列，释放后不会重新写回任务记录', () async {
    controller.settings.maxConcurrentTasks = 1;
    final firstParsed = _parsed('queue-journal-blocker.bin');
    unawaited(
      controller.startDownload(
        url: firstParsed.normalized,
        resolved: firstParsed,
      ),
    );
    await _waitForJobs(jobs, 1);

    journal.blockQueued = true;
    final secondParsed = _parsed('queue-journal-removed.bin');
    unawaited(
      controller.startDownload(
        url: secondParsed.normalized,
        resolved: secondParsed,
      ),
    );
    await journal.entered.future.timeout(const Duration(seconds: 2));
    expect(controller.queueTasks, hasLength(1));

    final removing = controller.cancelQueued(0);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    journal.release.complete();
    await removing.timeout(const Duration(seconds: 5));

    expect(controller.tasks, hasLength(1));
    final persisted = await journal.load();
    expect(persisted, hasLength(1));
    expect(persisted.single.url, isNot(secondParsed.normalized));
    expect(
      persisted.single.taskId,
      controller.tasks.single.taskId,
      reason: '被移出的是 B，正在下载的 A 仍应保留',
    );
    jobs[0].finish.complete(_success(jobs[0]));
    await controller.tasks.single.doneFuture;
  });

  test('恢复任务手动继续后遇槽位不足，补位仍保留计费许可', () async {
    network.status = const NetworkStatus(
      transport: NetworkTransport.mobile,
      metered: true,
    );
    controller.settings.autoResumeUnmeteredOnly = true;
    controller.settings.confirmMobileDataDownload = false;
    controller.settings.maxConcurrentTasks = 1;

    final blockerParsed = _parsed('slot-blocker.bin');
    unawaited(
      controller.startDownload(
        url: blockerParsed.normalized,
        resolved: blockerParsed,
      ),
    );
    await _waitForJobs(jobs, 1);

    final recoveredParsed = _parsed('recovered-manual.bin');
    const recoveredId = 'recovered-manual-id';
    controller.snapshot = DownloadSnapshot(
      taskId: recoveredId,
      phase: DownloadPhase.paused,
      filename: recoveredParsed.filename,
      destPath: '',
      downloaded: 1,
      total: 100,
      speedBps: 0,
      etaSecs: null,
      elapsedMs: 1,
      sites: const [],
      chunkMap: const [],
      chunkSize: 1,
      sha256: null,
      error: null,
      savedUri: null,
      progress: 0.01,
    );
    controller.selectTaskForSnapshot(recoveredId);
    controller.parsed = recoveredParsed;
    final recovered = controller.selectedTask!;
    recovered
      ..inputUrl = recoveredParsed.normalized
      ..recoveredFromJournal = true
      ..queued = false;

    await controller.resumeTask(recovered.taskId);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(jobs, hasLength(1));
    expect(
      recovered.queued || recovered.manualStartRequested,
      isTrue,
      reason: '槽位不足时应保留排队状态或手动启动授权',
    );

    jobs[0].finish.complete(_success(jobs[0]));
    await _waitForJobs(jobs, 2);
    expect(jobs[1].taskId, recovered.taskId);
    jobs[1].finish.complete(_success(jobs[1]));
    await recovered.doneFuture;
  });

  test('计费网络中手动继续不被自动恢复策略拦截', () async {
    network.status = const NetworkStatus(
      transport: NetworkTransport.mobile,
      metered: true,
    );
    controller.settings.autoResumeUnmeteredOnly = true;
    final parsed = _parsed('manual-metered.bin');
    unawaited(
      controller.startDownload(url: parsed.normalized, resolved: parsed),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    final task = controller.tasks.single;
    if (task.awaitingNetworkConfirmation) {
      await controller.cancelPendingStart(task.taskId);
      await controller.retryTask(task.taskId);
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }

    expect(jobs, isEmpty);
    await controller.resumeTask(task.taskId);
    await _waitForJobs(jobs, 1);
    expect(task.waitingForNetwork || task.awaitingNetworkConfirmation, isFalse);
    jobs.single.finish.complete(_success(jobs.single));
    await task.doneFuture;
  });

  test('离线等待保留 queued 日志，重启后仍可调度且不被当成用户暂停', () async {
    network.status = const NetworkStatus(transport: NetworkTransport.none);
    final parsed = _parsed('offline-queue.bin');
    final initialStart = controller.startDownload(
      url: parsed.normalized,
      resolved: parsed,
    );
    await initialStart;
    final task = controller.tasks.single;
    expect(task.queued, isTrue);
    expect(task.waitingForNetwork, isTrue);
    var record = (await journal.load()).single;
    expect(record.status, DownloadTaskStatus.queued);

    await AppStore(store: kv).saveSettings(controller.settings);
    controller.dispose();
    final restarted = AppController(
      store: AppStore(store: kv),
      resume: const FileResumeStore(),
      journal: journal,
      networkStatus: network,
    );
    restarted.settings.downloadDir = dir.path;
    restarted.settings.maxConcurrentTasks = 2;
    restarted.settings.maxConnections = 32;
    restarted.settings.verifySha = false;
    restarted.probeSourcesOverride = (parsed) async => _report(parsed);
    restarted.taskJobFactoryOverride =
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
          final job = _FakeJob(
            taskId: taskId,
            parsed: parsed,
            report: report,
            destPath: destPath,
            maxConnections: maxConnections,
            verifySha: verifySha,
            onUpdate: onUpdate,
            resumeStore: resumeStore,
          );
          jobs.add(job);
          return job;
        };
    await restarted.init();
    controller = restarted;
    final restored = controller.tasks.single;
    expect(restored.taskId, task.taskId);
    expect(restored.queued, isTrue);
    expect(restored.autoStartQueued, isTrue);
    expect(restored.snapshot?.phase, DownloadPhase.paused);

    network.status = const NetworkStatus(transport: NetworkTransport.wifi);
    await controller.resumeAllTasks();
    await _waitForJobs(jobs, 1);
    jobs.single.finish.complete(_success(jobs.single));
    await restored.doneFuture;
    record = (await journal.load()).single;
    expect(record.status, DownloadTaskStatus.completed);
  });

  test('旧队列不会复活 completed、cancelled 或 copyPending 记录', () async {
    final completed = _parsed('old-complete.bin').normalized;
    final cancelled = _parsed('old-cancel.bin').normalized;
    final copyPending = _parsed('old-copy.bin').normalized;
    final fresh = _parsed('fresh-queue.bin').normalized;
    final store = AppStore(store: kv);
    await store.saveSettings(controller.settings);
    await store.saveQueue([completed, cancelled, copyPending, fresh]);
    await store.saveHistory([
      HistoryEntry(
        taskId: 'copy-history',
        filename: 'old-copy.bin',
        url: copyPending,
        destPath: '${dir.path}/old-copy.bin',
        total: 10,
        downloaded: 10,
        speedBps: 0,
        status: 'completed',
        copyPending: true,
        createdAt: DateTime.now(),
      ),
    ]);
    await journal.saveAll([
      DownloadTaskRecord(
        taskId: 'completed-id',
        url: completed,
        filename: 'old-complete.bin',
        destPath: '',
        status: DownloadTaskStatus.completed,
        queueIndex: 0,
      ),
      DownloadTaskRecord(
        taskId: 'cancelled-id',
        url: cancelled,
        filename: 'old-cancel.bin',
        destPath: '',
        status: DownloadTaskStatus.cancelled,
        queueIndex: 1,
      ),
      DownloadTaskRecord(
        taskId: 'copy-id',
        url: copyPending,
        filename: 'old-copy.bin',
        destPath: '',
        status: DownloadTaskStatus.copyPending,
        queueIndex: 2,
      ),
    ]);
    controller.initialized = false;

    await controller.init();
    await _waitForJobs(jobs, 1);

    expect(jobs.single.parsed.filename, 'fresh-queue.bin');
    expect(
      controller.tasks.map((task) => task.inputUrl),
      isNot(contains(completed)),
    );
    expect(
      controller.tasks.map((task) => task.inputUrl),
      isNot(contains(cancelled)),
    );
    expect(
      controller.tasks.map((task) => task.inputUrl),
      isNot(contains(copyPending)),
    );
    jobs.single.finish.complete(_success(jobs.single));
    await Future<void>.delayed(const Duration(milliseconds: 30));
  });

  test('删除失败任务同时删除合法 SHA 隔离文件，失败时保留记录', () async {
    final parsed = _parsed('sha-delete.bin');
    unawaited(
      controller.startDownload(url: parsed.normalized, resolved: parsed),
    );
    await _waitForJobs(jobs, 1);
    final task = controller.tasks.single;
    final original = '${dir.path}/sha-delete.bin';
    final isolated = '$original.invalid-123456-abcdef123456';
    await File(isolated).writeAsBytes([9]);
    jobs.single.finish.complete(
      DownloadResult(
        success: false,
        cancelled: false,
        error: 'SHA mismatch',
        destPath: original,
        filename: parsed.filename,
        total: 1,
        elapsedMs: 1,
        averageSpeedBps: 0,
        sites: const [],
        shaMismatch: true,
        isolatedPath: isolated,
      ),
    );
    await task.doneFuture;
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(controller.history.single.isolatedPath, isolated);

    controller.fileDeleterOverride = (path) async {
      if (path == isolated) return false;
      final file = File(path);
      if (await file.exists()) await file.delete();
      return true;
    };
    final failed = await controller.deleteTaskFiles(task.taskId);
    expect(failed.success, isFalse);
    expect(await File(isolated).exists(), isTrue);
    expect(controller.tasks.single, same(task));
    expect(controller.history, hasLength(1));

    controller.fileDeleterOverride = (path) async {
      final file = File(path);
      if (await file.exists()) await file.delete();
      return true;
    };
    final deleted = await controller.deleteTaskFiles(task.taskId);
    expect(deleted.success, isTrue);
    expect(await File(isolated).exists(), isFalse);
    expect(controller.history, isEmpty);
  });

  test('删除等待期间才产生的新隔离文件不会漏删', () async {
    final parsed = _parsed('sha-late-delete.bin');
    unawaited(
      controller.startDownload(url: parsed.normalized, resolved: parsed),
    );
    await _waitForJobs(jobs, 1);
    final task = controller.tasks.single;
    final job = jobs.single;
    job.completeOnCancel = false;
    final original = '${dir.path}/sha-late-delete.bin';
    final isolated = '$original.invalid-123456789-abcdef123456';
    await File(original).writeAsBytes([1]);
    controller.fileDeleterOverride = (path) async {
      final file = File(path);
      if (await file.exists()) await file.delete();
      return true;
    };

    final deletion = controller.deleteTaskFiles(task.taskId);
    final deadline = DateTime.now().add(const Duration(seconds: 2));
    while (!task.deleteRequested && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(task.deleteRequested, isTrue);

    await File(isolated).writeAsBytes([9]);
    await File(original).delete();
    job.finish.complete(
      DownloadResult(
        success: false,
        cancelled: false,
        error: 'SHA mismatch',
        destPath: original,
        filename: parsed.filename,
        total: 1,
        elapsedMs: 1,
        averageSpeedBps: 0,
        sites: const [],
        shaMismatch: true,
        isolatedPath: isolated,
      ),
    );

    final result = await deletion;
    expect(result.success, isTrue);
    expect(await File(isolated).exists(), isFalse);
    expect(controller.tasks, isEmpty);
    expect(controller.history, isEmpty);
  });

  test('SAF 复制等待期间发起删除，复制完成后删除新 URI 并清理记录', () async {
    controller.platformIsAndroidOverride = false;
    final saveEntered = Completer<void>();
    final releaseSave = Completer<void>();
    controller.saveToTreeOverride =
        ({required srcPath, required treeUri, required fileName}) async {
          if (!saveEntered.isCompleted) saveEntered.complete();
          await releaseSave.future;
          return const SavedFile(
            uri: 'content://document/new-saved',
            name: 'late-saf.bin',
          );
        };
    final deletedUris = <String>[];
    controller.savedFileDeleterOverride = (entry) async {
      deletedUris.add(entry.savedUri ?? '');
      return true;
    };

    final parsed = _parsed('late-saf.bin');
    unawaited(
      controller.startDownload(url: parsed.normalized, resolved: parsed),
    );
    await _waitForJobs(jobs, 1);
    final task = controller.tasks.single;
    controller
      ..platformIsAndroidOverride = true
      ..settings.androidTreeUri = 'content://tree/test'
      ..settings.androidTreeName = 'Documents';
    jobs.single.finish.complete(_success(jobs.single));
    await saveEntered.future.timeout(const Duration(seconds: 2));

    final deletion = controller.deleteTaskFiles(task.taskId);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    releaseSave.complete();
    final result = await deletion.timeout(const Duration(seconds: 5));

    expect(result.success, isTrue);
    expect(deletedUris, ['content://document/new-saved']);
    expect(controller.tasks, isEmpty);
    expect(controller.history, isEmpty);
  });

  test('历史重试保存更新非选中会话后，删除采用最新 SAF URI', () async {
    controller.platformIsAndroidOverride = false;
    final parsed = _parsed('history-retry-saf.bin');
    unawaited(
      controller.startDownload(url: parsed.normalized, resolved: parsed),
    );
    await _waitForJobs(jobs, 1);
    final task = controller.tasks.single;
    final job = jobs.single;
    final original = '${dir.path}/history-retry-saf.bin';
    await File(original).writeAsBytes([1, 2, 3]);
    job.finish.complete(
      DownloadResult(
        success: true,
        cancelled: false,
        destPath: original,
        filename: parsed.filename,
        total: 3,
        elapsedMs: 1,
        averageSpeedBps: 0,
        sites: const [],
      ),
    );
    await task.doneFuture;
    await Future<void>.delayed(const Duration(milliseconds: 20));

    // 构造“历史等待仅重试保存”的真实状态，不触发第二次下载。
    final oldEntry = controller.history.single;
    controller.history[0] = oldEntry.copyWith(
      destPath: original,
      savedUri: null,
      copyPending: true,
    );
    task
      ..savedUri = null
      ..finalPath = original;
    controller
      ..platformIsAndroidOverride = true
      ..settings.androidTreeUri = 'content://tree/test';
    controller.saveToTreeOverride =
        ({required srcPath, required treeUri, required fileName}) async =>
            const SavedFile(
              uri: 'content://document/from-history',
              name: 'history-retry-saf.bin',
            );
    expect(
      await controller.retryHistorySave(controller.history.single),
      isTrue,
    );
    expect(task.savedUri, 'content://document/from-history');

    final deletedUris = <String>[];
    controller.savedFileDeleterOverride = (entry) async {
      deletedUris.add(entry.savedUri ?? '');
      return true;
    };
    final result = await controller.deleteHistoryEntryFile(
      controller.history.single,
    );

    expect(result.success, isTrue);
    expect(deletedUris, ['content://document/from-history']);
    expect(controller.tasks, isEmpty);
    expect(controller.history, isEmpty);
  });

  test('历史保存与删除并发时，内部源文件和新 SAF URI 都会删除', () async {
    controller.platformIsAndroidOverride = false;
    final parsed = _parsed('saf-delete-race.bin');
    unawaited(
      controller.startDownload(url: parsed.normalized, resolved: parsed),
    );
    await _waitForJobs(jobs, 1);
    final task = controller.tasks.single;
    final original = '${dir.path}/saf-delete-race.bin';
    await File(original).writeAsBytes([1, 2, 3]);
    jobs.single.finish.complete(
      DownloadResult(
        success: true,
        cancelled: false,
        destPath: original,
        filename: parsed.filename,
        total: 3,
        elapsedMs: 1,
        averageSpeedBps: 0,
        sites: const [],
      ),
    );
    await task.doneFuture;
    await Future<void>.delayed(const Duration(milliseconds: 20));
    controller.history[0] = controller.history.single.copyWith(
      destPath: original,
      savedUri: null,
      copyPending: true,
    );
    task
      ..savedUri = null
      ..finalPath = original;

    controller
      ..platformIsAndroidOverride = true
      ..settings.androidTreeUri = 'content://tree/test';
    final saveEntered = Completer<void>();
    final releaseSave = Completer<void>();
    controller.saveToTreeOverride =
        ({required srcPath, required treeUri, required fileName}) async {
          if (!saveEntered.isCompleted) saveEntered.complete();
          await releaseSave.future;
          return const SavedFile(
            uri: 'content://document/race-saved',
            name: 'saf-delete-race.bin',
          );
        };
    final deletedUris = <String>[];
    controller.savedFileDeleterOverride = (entry) async {
      deletedUris.add(entry.savedUri ?? '');
      return true;
    };
    final retry = controller.retryHistorySave(controller.history.single);
    await saveEntered.future;
    final deletion = controller.deleteTaskFiles(task.taskId);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    releaseSave.complete();
    expect(await retry, isTrue);
    final result = await deletion.timeout(const Duration(seconds: 5));

    expect(result.success, isTrue);
    expect(deletedUris, contains('content://document/race-saved'));
    expect(await File(original).exists(), isFalse);
    expect(controller.tasks, isEmpty);
    expect(controller.history, isEmpty);
  });

  test('启动前网络等待中的任务被删除，排队任务仍会补位', () async {
    controller.settings.maxConcurrentTasks = 1;
    final gate = Completer<void>();
    network.checkGate = gate;
    final firstParsed = _parsed('network-delete-blocker.bin');
    unawaited(
      controller.startDownload(
        url: firstParsed.normalized,
        resolved: firstParsed,
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    final blocker = controller.tasks.single;

    final secondParsed = _parsed('queued-after-network-delete.bin');
    unawaited(
      controller.startDownload(
        url: secondParsed.normalized,
        resolved: secondParsed,
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 30));
    final queued = controller.tasks.last;
    expect(queued.queued, isTrue);

    final deletion = controller.deleteTaskFiles(blocker.taskId);
    gate.complete();
    await deletion.timeout(const Duration(seconds: 5));
    network.checkGate = null;
    await _waitForJobs(jobs, 1);
    expect(jobs.single.taskId, queued.taskId);
    jobs.single.finish.complete(_success(jobs.single));
    await queued.doneFuture;
  });

  test('删除活动任务后，排队中的其他任务会自动补位', () async {
    controller.settings.maxConcurrentTasks = 1;
    final firstParsed = _parsed('delete-blocker.bin');
    unawaited(
      controller.startDownload(
        url: firstParsed.normalized,
        resolved: firstParsed,
      ),
    );
    await _waitForJobs(jobs, 1);
    final blocker = controller.tasks.single;
    final secondParsed = _parsed('queued-after-delete.bin');
    unawaited(
      controller.startDownload(
        url: secondParsed.normalized,
        resolved: secondParsed,
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 30));
    final queued = controller.tasks.last;
    expect(queued.queued, isTrue);

    final deletion = controller.deleteTaskFiles(blocker.taskId);
    if (!jobs[0].finish.isCompleted) {
      jobs[0].finish.complete(
        const DownloadResult(
          success: false,
          cancelled: true,
          destPath: '',
          filename: 'delete-blocker.bin',
          total: 1,
          elapsedMs: 1,
          averageSpeedBps: 0,
          sites: [],
        ),
      );
    }
    await deletion.timeout(const Duration(seconds: 5));
    await _waitForJobs(jobs, 2);
    expect(jobs[1].taskId, queued.taskId);

    jobs[1].finish.complete(_success(jobs[1]));
    await queued.doneFuture;
  });

  test('SAF 删除失败后可重试，成功后才清理任务和历史', () async {
    final parsed = _parsed('saf-delete-retry.bin');
    controller.snapshot = DownloadSnapshot(
      taskId: 'saf-delete-retry-id',
      phase: DownloadPhase.completed,
      filename: parsed.filename,
      destPath: 'Documents/${parsed.filename}',
      downloaded: 3,
      total: 3,
      speedBps: 0,
      etaSecs: null,
      elapsedMs: 1,
      sites: const [],
      chunkMap: const [],
      chunkSize: 1,
      sha256: null,
      error: null,
      savedUri: 'content://document/retry-delete',
      progress: 1,
    );
    controller.selectTaskForSnapshot('saf-delete-retry-id');
    final task = controller.selectedTask!
      ..savedUri = 'content://document/retry-delete'
      ..finalPath = 'Documents/${parsed.filename}';
    controller.history.add(
      HistoryEntry(
        taskId: task.taskId,
        filename: parsed.filename,
        url: parsed.normalized,
        destPath: 'Documents/${parsed.filename}',
        savedUri: 'content://document/retry-delete',
        total: 3,
        downloaded: 3,
        speedBps: 0,
        status: 'completed',
        createdAt: DateTime.now(),
      ),
    );
    controller.platformIsAndroidOverride = true;
    var fail = true;
    controller.savedFileDeleterOverride = (entry) async => !fail;

    final first = await controller.deleteTaskFiles(task.taskId);
    expect(first.success, isFalse);
    expect(controller.tasks.single, same(task));
    expect(task.pendingSavedUris, contains('content://document/retry-delete'));

    fail = false;
    final second = await controller.deleteTaskFiles(task.taskId);
    expect(second.success, isTrue);
    expect(controller.tasks, isEmpty);
    expect(controller.history, isEmpty);
  });

  test('独立历史删除也会清理 SHA 隔离文件', () async {
    final original = '${dir.path}/history-sha.bin';
    final isolated = '$original.invalid-999-0123456789ab';
    await File(isolated).writeAsBytes([1]);
    final entry = HistoryEntry(
      taskId: 'history-sha',
      filename: 'history-sha.bin',
      url: _parsed('history-sha.bin').normalized,
      destPath: original,
      total: 1,
      downloaded: 1,
      speedBps: 0,
      status: 'failed',
      createdAt: DateTime.now(),
      isolatedPath: isolated,
    );
    controller.history.add(entry);
    controller.fileDeleterOverride = (path) async {
      final file = File(path);
      if (await file.exists()) await file.delete();
      return true;
    };

    final result = await controller.deleteHistoryEntryFile(entry);

    expect(result.success, isTrue);
    expect(await File(isolated).exists(), isFalse);
    expect(controller.history, isEmpty);
  });

  test('删除取消不改变文件；删除失败保留任务/日志，成功才清理', () async {
    final parsed = _parsed('delete.bin');
    final running = controller.startDownload(
      url: parsed.normalized,
      resolved: parsed,
    );
    await _waitForJobs(jobs, 1);
    final task = controller.tasks.single;
    final file = File(task.destPath);
    await file.writeAsBytes([1, 2, 3]);
    final before = await journal.load();
    expect(before.any((r) => r.taskId == task.taskId), isTrue);

    controller.fileDeleterOverride = (_) async => false;
    final failed = await controller.deleteTaskFiles(task.taskId);
    expect(failed.success, isFalse);
    expect(file.existsSync(), isTrue);
    expect(controller.tasks.any((t) => t.taskId == task.taskId), isTrue);
    expect((await journal.load()).any((r) => r.taskId == task.taskId), isTrue);

    controller.fileDeleterOverride = (_) async {
      await file.delete();
      return true;
    };
    if (!jobs.single.finish.isCompleted) {
      jobs.single.finish.complete(_success(jobs.single));
    }
    final deleted = await controller.deleteTaskFiles(task.taskId);
    await running;
    expect(deleted.success, isTrue);
    expect(file.existsSync(), isFalse);
    expect(controller.tasks, isEmpty);
    expect((await journal.load()).any((r) => r.taskId == task.taskId), isFalse);
  });
}
