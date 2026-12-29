import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';

import '../core/desktop_window.dart';
import '../core/discovery.dart';
import '../core/downloader.dart';
import '../core/format.dart';
import '../core/github_api.dart';
import '../core/ip_pool.dart';
import '../core/ip_source_bridge.dart';
import '../core/kv_store.dart';
import '../core/mirrors.dart';
import '../core/models.dart';
import '../core/network_policy.dart';
import '../core/network_status.dart';
import '../core/platform.dart';
import '../core/probe.dart';
import '../core/source_health.dart';
import '../core/relay.dart';
import '../core/resume_store.dart';
import '../core/scheduler.dart';
import '../core/site_parser.dart';
import '../core/storage.dart';
import '../core/task_journal.dart';
import '../core/update_check.dart';
import '../core/url_parser.dart';
import '../core/ai_search/ai_intent_planner.dart';
import 'ai_search_controller.dart';
import 'translation_controller.dart';

/// 用户主动取消更新下载时由下载结果转成的内部信号，
/// 用于让自动重试逻辑识别「不该再试」的失败。
class _UpdateCancelled implements Exception {
  const _UpdateCancelled();
}

class _FolderCopyResult {
  final SavedFile? saved;
  final bool cancelled;
  final String? error;

  const _FolderCopyResult({this.saved, this.cancelled = false, this.error});
}

/// 一个下载任务的完整可变上下文。所有探测、路径、job、回调和结果都只
/// 属于这个对象；界面的“当前任务”只是 [AppController.selectedTaskId]。
class DownloadTaskSession {
  final String taskId;
  final DateTime createdAt;
  String inputUrl;
  ParsedUrl? parsed;
  ProbeReport? report;
  String? reportUrl;
  ProbeCancelToken? probeCancelToken;
  String? lastError;
  DateTime? probedAt;
  bool probing = false;
  int probeSeq = 0;
  String probeMessage = '';
  bool preparing = false;
  String preparationMessage = '正在准备下载…';
  int preparationSeq = 0;
  bool pauseRequested = false;
  DateTime? lastJournalWrite;
  Completer<void>? doneCompleter;
  int runGeneration = 0;
  final Set<int> activeRunGenerations = <int>{};
  Future<void> get doneFuture async {
    final active = activeRunGenerations.toList(growable: false);
    if (active.isEmpty) {
      final current = doneCompleter;
      if (current != null && !current.isCompleted) await current.future;
      return;
    }
    await Future.wait([
      for (final generation in active)
        if (_runCompleters[generation] case final completer?)
          if (!completer.isCompleted) completer.future,
    ]);
  }

  final Map<int, Completer<void>> _runCompleters = {};
  Future<void> folderSaveFuture = Future<void>.value();
  final Set<String> pendingSavedUris = <String>{};
  Future<void> journalWriteChain = Future<void>.value();
  int journalGeneration = 0;
  DownloadSnapshot? snapshot;
  DownloadJob? job;
  Future<DownloadResult>? jobFuture;
  DownloadResult? result;
  String destPath = '';
  String? finalPath;
  String? savedUri;
  String? folderUri;
  String? saveNote;
  bool copyPending = false;
  bool queued = false;
  bool dismissed = false;
  bool queuePaused = false;
  bool manualStartRequested = false;
  bool autoStartQueued = false;
  bool awaitingNetworkConfirmation = false;
  bool waitingForNetwork = false;
  String? networkMessage;
  bool allowMetered = false;
  bool recoveredFromJournal = false;
  bool destinationMissing = false;
  String? recoveryCategory;
  bool autoResume = false;
  bool cancelRequested = false;
  bool networkInterrupted = false;
  bool deleteRequested = false;
  bool finishing = false;
  bool legacyRunning = false;
  int maxConnections = 0;
  DateTime? finishedAt;
  int? prepareMs;
  int? firstSourceMs;
  int? planReadyMs;
  int? firstFileRequestMs;
  bool ipFallbackAttempted = false;
  bool useIpCandidatesOnNextProbe = false;

  /// 本次失败的明确发生阶段（DownloadErrorStage.name）。只存在于当前
  /// 会话；journal 旧记录没有该字段时由错误分类器推断。
  String? lastErrorStage;

  DownloadTaskSession({
    required this.taskId,
    required this.inputUrl,
    DateTime? createdAt,
    this.parsed,
    this.report,
    this.destPath = '',
    this.snapshot,
    this.queued = false,
    this.autoStartQueued = false,
    this.autoResume = false,
    this.allowMetered = false,
  }) : createdAt = createdAt ?? DateTime.now();

  DownloadPhase? get phase => snapshot?.phase;

  bool get hasFile => destPath.isNotEmpty;

  bool get isRunning => preparing || job != null || finishing || legacyRunning;

  bool get isActive =>
      isRunning &&
      !deleteRequested &&
      snapshot?.phase != DownloadPhase.completed &&
      snapshot?.phase != DownloadPhase.failed &&
      snapshot?.phase != DownloadPhase.cancelled;

  bool get canPause =>
      job != null && snapshot?.phase == DownloadPhase.downloading;

  bool get canResume => job != null && snapshot?.phase == DownloadPhase.paused;

  bool get canRetry =>
      job == null &&
      !preparing &&
      !queued &&
      !awaitingNetworkConfirmation &&
      (phase == DownloadPhase.failed ||
          phase == DownloadPhase.cancelled ||
          phase == DownloadPhase.paused);
}

/// 删除任务文件的明确结果。失败时调用方必须保留任务、历史和续传状态。
class TaskDeleteResult {
  final bool success;
  final String message;
  final bool fileMissing;

  const TaskDeleteResult({
    required this.success,
    required this.message,
    this.fileMissing = false,
  });
}

class _ProbeCacheEntry {
  final ProbeReport report;
  final DateTime at;

  const _ProbeCacheEntry(this.report, this.at);
}

class AppController extends ChangeNotifier {
  final AppStore _store;
  final Set<String> _deletingHistoryTaskIds = <String>{};
  Future<void> _queueWriteChain = Future<void>.value();

  AppController({
    AppStore? store,
    ResumeStore? resume,
    TaskJournalStore? journal,
    NetworkStatusService? networkStatus,
    NetworkPolicy? networkPolicy,
    TranslationController? translation,
    AiSearchController? aiSearch,
  }) : _store = store ?? AppStore(),
       // Windows 上续传状态写注册表，其他平台仍旧写下载目录里的 `.octopart`。
       // 测试可以注入文件实现，免得在测试里碰平台通道。
       _resume = resume ?? defaultResumeStore(),
       _journalOverride = journal,
       _networkStatusOverride = networkStatus,
       _networkPolicy = networkPolicy ?? const NetworkPolicy(),
       translation = translation ?? TranslationController(),
       aiSearch = aiSearch ?? AiSearchController() {
    // 下载源健康快照跨进程持久化：重启 App 后仍能优先探测上次快线路。
    SourceHealthRegistry.instance.attachStore(defaultKeyValueStore());
  }

  /// 30 分钟内的探测结果缓存（按链接 + 探测设置），避免同一链接重复下载
  /// 时重新等待整套多源探测。
  static const Duration _probeCacheTtl = Duration(minutes: 30);
  final Map<String, _ProbeCacheEntry> _probeCache = {};

  String _probeCacheKey(ParsedUrl parsed) {
    final disabled = settings.disabledMirrors.toList()..sort();
    return '${parsed.normalized}|c${settings.maxConnections}'
        '|d${settings.deepProbeAll ? 1 : 0}|m${disabled.join(',')}';
  }

  /// 翻译设置、离线模型状态与说明卡片翻译入口。
  final TranslationController translation;

  /// AI 搜索：中文自然语言意图分析与模型管理。
  final AiSearchController aiSearch;

  /// Windows 上续传状态写注册表，其他平台仍旧写下载目录里的 `.octopart`。
  final ResumeStore _resume;
  final TaskJournalStore? _journalOverride;
  final NetworkStatusService? _networkStatusOverride;
  final NetworkPolicy _networkPolicy;
  TaskJournalStore? _journal;
  NetworkStatusService? _networkStatus;
  StreamSubscription<NetworkStatus>? _networkSub;
  bool _networkListening = false;
  NetworkStatus _lastNetworkStatus = const NetworkStatus(
    transport: NetworkTransport.other,
  );

  /// 测试可替换文件删除/回收站实现。返回 false 表示文件仍被占用或删除失败；
  /// 实现不得在失败时报告成功。默认仅做永久删除，因为当前平台通道没有
  /// 可验证的 Windows 回收站能力。
  Future<bool> Function(String path)? fileDeleterOverride;

  /// 测试可注入任务执行器。默认创建真实 [DownloadJob]；参数包含独立会话
  /// 的 parsed/report/path/连接配额，便于验证 A/B 不串上下文。
  DownloadJob Function({
    required String taskId,
    required ParsedUrl parsed,
    required ProbeReport report,
    required String destPath,
    required int maxConnections,
    required bool verifySha,
    required void Function(DownloadSnapshot) onUpdate,
    required ResumeStore resumeStore,
    HttpClient Function()? clientFactory,
  })?
  taskJobFactoryOverride;

  /// 用户显式换源时才扫描；普通启动只复用当前网络的新鲜验证结果。
  Future<int> Function(String host)? ipPreparationOverrideForTest;

  /// 测试可观察/替换 IP 源的真实 Range 探测，避免依赖本机无法稳定构造的
  /// 受信任 TLS 证书；生产路径仍调用 [probeIpSources]。
  Future<List<SourceProbe>> Function({
    required String host,
    required String url,
    required List<IpRecord> ips,
  })?
  ipSourceProbeOverrideForTest;

  final IpSourceBridge _ipBridge = IpSourceBridge(pool: sharedIpPool);

  Future<void> _prepareIpFallback(ParsedUrl parsed) async {
    final host = Uri.tryParse(parsed.normalized)?.host;
    if (host == null || host.isEmpty) return;
    final prepare = ipPreparationOverrideForTest ?? _ipBridge.prepareHost;
    try {
      await prepare(host);
    } catch (_) {
      // IP 优选只是恢复手段，失败后继续使用普通镜像/系统 DNS。
    }
  }

  HttpClient Function()? _taskClientFactory(ParsedUrl parsed) {
    final host = Uri.tryParse(parsed.normalized)?.host;
    if (host == null || !sharedIpPool.hasFreshVerification(host)) return null;
    return () {
      final client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 20);
      _ipBridge.install(client);
      return client;
    };
  }

  /// 可取消探测注入；测试可用 Completer 验证迟到结果不会回写任务。
  Future<ProbeReport> Function(ParsedUrl parsed, ProbeCancelToken token)?
  cancelableProbeOverrideForTest;

  /// 测试可绕过真实探测并按 URL/任务返回不同报告。
  final Map<String, ProbeReport> _probeByUrlForTest = {};

  bool get _registryResume => _resume is RegistryResumeStore;

  /// 高频下载进度只走这个 ValueNotifier：传输坞、传输页进度卡监听它，
  /// 搜索页、设置页、阅读页不监听，不会跟着每 300ms 重绘整页。
  final ValueNotifier<DownloadSnapshot?> downloadProgress = ValueNotifier(null);

  AppSettings settings = AppSettings();
  List<HistoryEntry> history = [];
  bool initialized = false;
  int tabIndex = 0;

  /// 下载区内部的三个分段：0 下载、1 进行中、2 历史。
  ///
  /// 「下载 / 任务 / 记录」原本是三个顶级页，实际是一件事的三个阶段，
  /// 现在收进同一个页面用标签切换，这个字段记住当前看的是哪一段。
  int downloadSection = 0;

  String urlInput = '';

  GitHubDiscovery? _discovery;

  /// 测试可注入；正常运行时为空，按设置创建真实多通道服务。
  GitHubDiscovery? discoveryOverride;

  /// 测试可拦截探测入参，验证链接元数据在进入下载内核前没有丢失。
  Future<ProbeReport> Function(ParsedUrl parsed)? probeSourcesOverride;

  /// 与 [probeSourcesOverride] 类似，但能观察控制器传入的 IP 额外候选。
  /// 设置后优先于普通 override；仅用于测试探测接线。
  Future<ProbeReport> Function(
    ParsedUrl parsed,
    List<SourceProbe> extraSources,
  )?
  probeSourcesWithExtrasOverrideForTest;

  /// 更新包探测可单独注入；未设置时复用 [probeSourcesOverride] 或真实探测。
  Future<ProbeReport> Function(ParsedUrl parsed)? updateProbeOverride;

  /// 测试可覆盖更新包临时目录，避免依赖平台 path_provider。
  Future<Directory> Function()? updateTemporaryDirectoryOverride;

  /// Android 平台能力可在主机测试中替换；默认走 MethodChannel。
  Future<PickedDirectory?> Function()? directoryPickerOverride;
  Future<bool> Function({required String path})? apkInstallerOverride;
  Future<SavedFile?> Function({
    required String srcPath,
    required String treeUri,
    required String fileName,
  })?
  saveToTreeOverride;

  GitHubDiscovery get discovery => _discovery ??=
      discoveryOverride ??
      GitHubDiscovery(allowProxyFallback: settings.allowGitHubApiProxy);

  void _refreshDiscoveryOptions() {
    _discovery =
        discoveryOverride ??
        GitHubDiscovery(allowProxyFallback: settings.allowGitHubApiProxy);
  }

  DiscoveryResult? discoveryResult;
  RepositoryDiscovery? repositoryDetail;
  List<GitHubRepository> recentRepositories = const [];
  bool searching = false;
  bool openingRepository = false;
  bool loadingMoreRepositories = false;
  String? discoveryError;
  String searchQuery = '';

  /// AI 搜索：模型理解/检索阶段进行中。
  bool aiSearching = false;

  /// GitHub Token 在线验证状态（设置页展示）。
  bool verifyingGitHubToken = false;
  String? githubTokenVerification;
  int _githubTokenVerifySeq = 0;

  /// 输入框内容变化后，旧的验证结果（或仍在途的旧 Token 验证）不再对应当前
  /// 输入，立即清空并丢弃迟到结果，避免把旧 Token 的“有效/无效”显示在新
  /// Token 旁边误导用户。
  void clearGitHubTokenVerification({bool cancelInFlight = false}) {
    if (githubTokenVerification == null &&
        !(cancelInFlight && verifyingGitHubToken)) {
      return;
    }
    _githubTokenVerifySeq++;
    githubTokenVerification = null;
    if (cancelInFlight) verifyingGitHubToken = false;
    _safeNotify();
  }

  /// 搜索进行中的阶段提示，例如“正在理解需求…”“已拆出 X/Y · 正在检索…”。
  String searchPhaseMessage = '';
  int _searchSeq = 0;
  int _repositorySeq = 0;

  /// 所有排队、准备中、下载中与本轮已结束的任务。列表顺序就是队列顺序；
  /// 已结束任务保留到用户“新的下载”或从列表移除，历史仍单独保存。
  final List<DownloadTaskSession> _tasks = [];
  List<DownloadTaskSession> get tasks => List.unmodifiable(_tasks);
  String? selectedTaskId;

  DownloadTaskSession? get selectedTask {
    final id = selectedTaskId;
    if (id == null) return null;
    for (final task in _tasks) {
      if (task.taskId == id) return task;
    }
    return null;
  }

  List<DownloadTaskSession> get queueTasks =>
      _tasks.where((task) => task.queued).toList(growable: false);

  /// 启动中断、失败、暂停或等待人工处理的任务；不会因为出现在这里就重跑。
  List<DownloadTaskSession> get recoveryTasks => _tasks
      .where(
        (task) =>
            !task.deleteRequested &&
            !task.queued &&
            task.job == null &&
            !task.preparing &&
            !task.finishing &&
            task.result?.success != true &&
            task.snapshot?.phase != DownloadPhase.completed &&
            task.snapshot?.phase != DownloadPhase.cancelled,
      )
      .toList(growable: false);

  String? recoveryReasonFor(DownloadTaskSession task) {
    if (task.waitingForNetwork || task.awaitingNetworkConfirmation) {
      return task.networkMessage ?? task.snapshot?.error;
    }
    if (task.destinationMissing) {
      return '原未完成文件已不存在，无法沿用旧断点；继续时会重新下载。';
    }
    const authorizationErrors = {
      'authorizationLost',
      'permission',
      'permissionDenied',
      'readOnly',
    };
    if (authorizationErrors.contains(task.recoveryCategory)) {
      return '保存目录授权已失效或不可写，请重新选择保存位置后再继续。';
    }
    if (task.recoveryCategory == 'insufficientSpace' ||
        task.recoveryCategory == 'diskFull') {
      return '磁盘空间不足，请清理空间或更换目录后继续。';
    }
    return task.snapshot?.error;
  }

  List<DownloadTaskSession> get activeTasks => _tasks
      .where(
        (task) =>
            !task.deleteRequested &&
            (task.preparing ||
                task.job != null ||
                task.finishing ||
                task.legacyRunning),
      )
      .toList(growable: false);

  /// 桌面关闭保护需要覆盖准备、下载、校验、收尾和 Android 复制。
  int get activeTaskCount {
    final ids = <String>{for (final task in activeTasks) task.taskId};
    if (copyingToFolder && _copyTaskId != null) ids.add(_copyTaskId!);
    return ids.length;
  }

  bool get hasActiveTasks => activeTaskCount > 0;

  DownloadTaskSession _ensureSelectedSession() {
    final existing = selectedTask;
    if (existing != null) return existing;
    final task = DownloadTaskSession(taskId: _newTaskId(), inputUrl: urlInput);
    _tasks.add(task);
    selectedTaskId = task.taskId;
    return task;
  }

  /// 以下 getter/setter 保留给现有传输页、通知与旧测试，统一指向选中任务。
  ParsedUrl? get parsed => selectedTask?.parsed;
  set parsed(ParsedUrl? value) => _ensureSelectedSession().parsed = value;

  ProbeReport? get report => selectedTask?.report;
  set report(ProbeReport? value) => _ensureSelectedSession().report = value;

  String? get reportUrl => selectedTask?.reportUrl;
  set reportUrl(String? value) => _ensureSelectedSession().reportUrl = value;

  bool get probing => selectedTask?.probing ?? false;
  set probing(bool value) => _ensureSelectedSession().probing = value;

  bool get preparing => selectedTask?.preparing ?? false;
  set preparing(bool value) => _ensureSelectedSession().preparing = value;

  String get probeMessage => selectedTask?.probeMessage ?? '';
  set probeMessage(String value) =>
      _ensureSelectedSession().probeMessage = value;

  String get preparationMessage =>
      selectedTask?.preparationMessage ?? '正在准备下载…';
  set preparationMessage(String value) =>
      _ensureSelectedSession().preparationMessage = value;

  String? probeError;

  DownloadSnapshot? get snapshot => selectedTask?.snapshot;
  set snapshot(DownloadSnapshot? value) {
    if (value == null) {
      selectedTask?.snapshot = null;
      return;
    }
    DownloadTaskSession? task;
    for (final item in _tasks) {
      if (item.taskId == value.taskId) {
        task = item;
        break;
      }
    }
    if (task == null) {
      task = DownloadTaskSession(
        taskId: value.taskId,
        inputUrl: value.destPath,
        destPath: value.destPath,
        snapshot: value,
      );
      _tasks.add(task);
    }
    task.snapshot = value;
    task.destPath = value.destPath.isEmpty ? task.destPath : value.destPath;
    selectedTaskId = task.taskId;
  }

  bool get downloading {
    final task = selectedTask;
    if (task == null) return false;
    return task.legacyRunning ||
        task.job != null ||
        (task.finishing &&
            task.snapshot?.phase != DownloadPhase.completed &&
            task.snapshot?.phase != DownloadPhase.failed &&
            task.snapshot?.phase != DownloadPhase.cancelled);
  }

  set downloading(bool value) => _ensureSelectedSession().legacyRunning = value;

  bool _disposed = false;

  /// 队列由独立会话派生；旧 API 的下标、持久化与 UI 仍然可用。
  List<String> get queuedUrls =>
      queueTasks.map((task) => task.inputUrl).toList(growable: false);

  /// 可以续传的未完成任务，应用重启后仍会恢复。
  List<IncompleteTask> incompleteTasks = [];

  bool copyingToFolder = false;
  double copyProgress = 0.0;
  String? _copyTaskId;

  int _copyDone = 0;
  int _copyTotal = 0;
  DownloadSnapshot? _notificationTask;
  final AndroidNotificationThrottle _notificationThrottle =
      AndroidNotificationThrottle();
  bool _notificationServiceActive = false;
  bool _notificationPermissionRequested = false;
  Timer? _notificationFlushTimer;

  String? _androidInternalDir;
  String? lastFolderUri;

  int noticeSeq = 0;
  String? notice;

  /// ── 加速服务器（中转）配置状态 ─────────────────────────────
  /// 正在跑「测试连接」。
  bool testingRelay = false;

  /// 上一次测试连接的结果；null 表示还没测过。
  RelayTestResult? relayTestResult;

  /// 测一次用户填写的加速服务器。
  ///
  /// 失败不弹通知、不抛异常：这是用户主动点的一次探测，结果就摆在那行
  /// 文字里。地址没填或格式不对时立刻返回，一个请求都不发。
  Future<void> testRelayConnection(String? rawUrl) async {
    if (testingRelay) return;
    final error = relayBaseUrlError(rawUrl);
    final normalized = normalizeRelayBaseUrl(rawUrl);
    if (error != null || normalized == null) {
      relayTestResult = RelayTestResult(ok: false, error: error ?? '未配置服务器');
      _safeNotify();
      return;
    }
    testingRelay = true;
    relayTestResult = null;
    _safeNotify();
    try {
      final trip = await measureRoundTrip(
        relayProbeUrl(normalized)!,
        headers: const {'X-InkFetch-Relay': kRelayToken},
      );
      if (!trip.ok) {
        relayTestResult = RelayTestResult(
          ok: false,
          error: trip.error ?? '连不上',
        );
      } else if (trip.bytes == 0) {
        // 能连上但探针是空的：多半是 404 占了 200，或文件被清掉了。
        relayTestResult = const RelayTestResult(
          ok: false,
          error: '服务器有响应，但没有取到探针文件',
        );
      } else {
        relayTestResult = RelayTestResult(ok: true, latencyMs: trip.totalMs);
      }
    } catch (error) {
      relayTestResult = RelayTestResult(ok: false, error: error.toString());
    } finally {
      testingRelay = false;
      _safeNotify();
    }
  }

  /// ── 版本检查状态 ────────────────────────────────────────────
  /// 启动后延迟检查一次，不阻塞首屏。结果放在这里，弹窗由 AppShell 决定。
  UpdateCheckResult? updateResult;
  bool checkingUpdate = false;
  String currentAppVersion = '3.4.0-beta.11';

  /// 应用内更新包的独立状态。普通下载任务不会被更新包覆盖。
  DownloadSnapshot? updateSnapshot;
  bool updateDownloading = false;
  String? updateError;
  String? updateFilePath;
  DownloadJob? _updateJob;
  int _updateSeq = 0;

  /// 测试注入：避免更新状态流测试访问真实网络。
  Future<UpdateCheckResult?> Function(String currentVersion)?
  updateCheckOverride;
  Future<DownloadResult> Function(
    ParsedUrl parsed,
    ProbeReport report,
    String destPath,
    void Function(DownloadSnapshot) onUpdate,
  )?
  updateRunnerOverride;

  /// 测试可模拟 Android SAF 授权是否仍有效；null 表示无法核实。
  Future<bool?> Function(String treeUri)? directoryAccessCheckOverride;

  /// 测试可延迟更新目录创建，验证取消不会在 await 后继续启动下载。
  Future<Directory> Function(String path)? updateDirectoryCreatorOverride;

  /// 测试可捕获真实更新任务的构造参数，并替代网络执行。
  DownloadJob Function({
    required ParsedUrl parsed,
    required ProbeReport report,
    required String destPath,
    required int maxConnections,
    required bool verifySha,
    required void Function(DownloadSnapshot) onUpdate,
    required ResumeStore resumeStore,
  })?
  updateJobFactoryOverride;

  /// 当前应该弹出来的更新：线上比本地新，且用户没跳过这个版本。
  /// 只读计算，不是存储字段——跳过状态存在 settings 里。
  UpdateCheckResult? get pendingUpdate {
    final result = updateResult;
    if (result == null || !result.hasUpdate) return null;
    if (settings.skippedVersion == result.latest) return null;
    return result;
  }

  int _taskSeq = 0;
  bool _copyCancelled = false;
  StreamSubscription<Map<String, dynamic>>? _nativeSub;

  /// 仅供组件测试模拟 Android；发布运行时为 null。
  bool? platformIsAndroidOverride;

  bool get isAndroid => platformIsAndroidOverride ?? NativeBridge.isAndroid;

  /// Android 必须有可持久化授权的目录，才能保证下载文件可被外部应用打开。
  bool get needsInitialFolder =>
      isAndroid &&
      initialized &&
      (settings.androidTreeUri == null || settings.androidTreeUri!.isEmpty);

  bool _pickingFolder = false;
  bool get pickingFolder => _pickingFolder;

  bool get busy => probing || downloading || preparing;

  String get destinationLabel {
    if (isAndroid) {
      final tree = settings.androidTreeName;
      if (tree != null && tree.isNotEmpty) return tree;
      return '应用下载目录（可改为系统下载文件夹）';
    }
    return settings.downloadDir ?? '未设置';
  }

  String? get destinationSubLabel {
    if (isAndroid) {
      if (settings.androidTreeUri != null) return '下载完成后自动复制到所选文件夹';
      return '卸载应用会删除文件，可在设置中选择文件夹';
    }
    return settings.downloadDir;
  }

  bool _initializing = false;

  Future<void> init() async {
    if (initialized || _initializing || _disposed) return;
    _initializing = true;
    _listenNativeEvents();
    _syncDesktopProtection();
    unawaited(translation.ensureLoaded());
    // AI 搜索：启动即读取模型状态并后台预热引擎，点击搜索时无需再等加载。
    unawaited(aiSearch.ensureLoaded());
    unawaited(aiSearch.warmUp());
    unawaited(NativeBridge.loadAndroidAbi());
    var legacyQueue = <String>[];
    try {
      final info = await PackageInfo.fromPlatform();
      currentAppVersion = info.version;
    } catch (_) {}
    try {
      final (loadedSettings, loadedHistory, loadedQueue) = await _store.load();
      settings = loadedSettings;
      setGitHubApiToken(settings.githubToken);
      history = _uniqueHistory(loadedHistory);
      legacyQueue = loadedQueue;
      if (NativeBridge.isDesktop &&
          (settings.downloadDir == null || settings.downloadDir!.isEmpty)) {
        settings.downloadDir = await NativeBridge.defaultDownloadDir();
      }
      if (isAndroid) {
        _androidInternalDir = await NativeBridge.defaultDownloadDir();
        if (_androidInternalDir == null || _androidInternalDir!.isEmpty) {
          final docs = await getApplicationDocumentsDirectory();
          _androidInternalDir = docs.path;
        }
      }
      final recent = await _store.loadRecentRepos();
      recentRepositories = [
        for (final item in recent) GitHubRepository.fromJson(item),
      ].where((r) => r.owner.isNotEmpty && r.name.isNotEmpty).toList();
    } catch (_) {}
    await _restoreTaskJournal(legacyQueue);
    initialized = true;
    _initializing = false;
    _safeNotify();
    if (isAndroid) unawaited(_verifyAndroidDirectoryAccess());
    await refreshIncompleteTasks();
    final network = await _ensureNetwork();
    if (network.online) {
      unawaited(_scheduleQueuedAndRecovery(startup: true));
    }
    // 首屏之后再查版本：它不影响任何本地功能，不该跟启动抢时间。
    unawaited(
      Future<void>.delayed(const Duration(seconds: 2), () async {
        if (!_disposed) await checkUpdate();
      }),
    );
  }

  Future<void> _requestNotificationPermissionOnce() async {
    if (_notificationPermissionRequested || _disposed) return;
    _notificationPermissionRequested = true;
    final granted = await NativeBridge.requestNotificationPermission();
    if (_disposed || granted != false) return;
    _emitNotice('通知权限未开启；下载仍会继续，进度与操作可在应用内查看');
  }

  Future<void> _verifyAndroidDirectoryAccess() async {
    final treeUri = settings.androidTreeUri;
    if (treeUri == null || treeUri.isEmpty) return;
    final access = await (directoryAccessCheckOverride != null
        ? directoryAccessCheckOverride!(treeUri)
        : NativeBridge.hasDirectoryAccess(treeUri));
    if (_disposed || access != false || settings.androidTreeUri != treeUri) {
      return;
    }
    // 授权可能被系统或用户撤销。仅清除失效的保存位置，历史记录和已下载
    // 文件不动；主界面会重新要求选择可写目录。
    settings.androidTreeUri = null;
    settings.androidTreeName = null;
    await _store.saveSettings(settings);
    _emitNotice('文件夹授权已失效，请重新选择下载文件夹');
  }

  void _listenNativeEvents() {
    if (!isAndroid) return;
    _nativeSub = NativeBridge.nativeEvents.listen((event) {
      final type = event['type'];
      if (type == 'notificationAction') {
        unawaited(_handleNotificationAction(event['action'] as String?));
        return;
      }
      if (type != 'copyProgress' || !copyingToFolder) return;
      _copyDone = (event['done'] as num?)?.toInt() ?? 0;
      final eventTotal = (event['total'] as num?)?.toInt() ?? 0;
      if (eventTotal > 0) _copyTotal = eventTotal;
      copyProgress = _copyTotal > 0
          ? (_copyDone / _copyTotal).clamp(0.0, 1.0).toDouble()
          : 0.0;
      _safeNotify();
    }, onError: (_) {});
  }

  final Set<String> _desktopNotified = {};
  bool _desktopProgressShown = false;

  void _syncDesktopWindow() {
    if (!DesktopWindow.isSupported) return;
    for (final task in _tasks) {
      if (task.deleteRequested) continue;
      final phase = task.snapshot?.phase;
      final name = task.snapshot?.filename ?? _basename(task.inputUrl);
      if (phase == DownloadPhase.completed &&
          _desktopNotified.add(task.taskId)) {
        unawaited(DesktopWindow.notify(title: '下载完成', body: name));
      } else if (phase == DownloadPhase.failed &&
          _desktopNotified.add(task.taskId)) {
        unawaited(
          DesktopWindow.notify(
            title: '下载失败',
            body: '$name\n${task.snapshot?.error ?? '请返回应用重试'}',
          ),
        );
      } else if (phase == DownloadPhase.downloading ||
          phase == DownloadPhase.preparing) {
        // 重试后允许再次提醒成功/失败。
        _desktopNotified.remove(task.taskId);
      }
    }
    if (copyingToFolder) {
      final total = _copyTotal;
      _desktopProgressShown = true;
      unawaited(
        DesktopWindow.setTaskbarProgress(
          done: _copyDone,
          total: total,
          state: total > 0 ? 'normal' : 'indeterminate',
        ),
      );
      return;
    }
    final active = activeTasks;
    if (active.isEmpty) {
      if (_desktopProgressShown) {
        _desktopProgressShown = false;
        unawaited(
          DesktopWindow.setTaskbarProgress(done: 0, total: 0, state: 'none'),
        );
      }
      return;
    }
    final selected = selectedTask;
    final task = selected != null && selected.isActive
        ? selected
        : active.first;
    final snap = task.snapshot;
    if (snap == null) return;
    var state = 'normal';
    var done = snap.downloaded;
    var total = snap.total;
    switch (snap.phase) {
      case DownloadPhase.preparing:
        state = 'indeterminate';
      case DownloadPhase.paused:
        state = 'paused';
      case DownloadPhase.verifying:
        done = snap.verifiedBytes ?? 0;
        total = snap.verifyTotalBytes ?? snap.total;
        if (snap.verifiedBytes == null) state = 'indeterminate';
      case DownloadPhase.cancelled:
        state = 'none';
      default:
        break;
    }
    if (state != 'none' && total <= 0) state = 'indeterminate';
    _desktopProgressShown = state != 'none';
    unawaited(
      DesktopWindow.setTaskbarProgress(done: done, total: total, state: state),
    );
  }

  void _safeNotify() {
    if (_disposed) return;
    _syncNotification();
    _syncDesktopWindow();
    DesktopWindow.activeTaskCount = activeTaskCount;
    DesktopWindow.protectClose = settings.confirmCloseWithActiveTasks;
    notifyListeners();
  }

  /// 供主窗口关闭协商读取；控制器本身不弹 UI。
  /// 无活动任务时应直接关闭，是否提示由主会话决定。
  Future<DesktopCloseDecision> Function()? get requestCloseDecision => null;

  bool shouldProtectClose() =>
      settings.confirmCloseWithActiveTasks && hasActiveTasks;

  Future<TaskJournalStore> _ensureJournal() async {
    final existing = _journal;
    if (existing != null) return existing;
    TaskJournalStore journal;
    if (_journalOverride != null) {
      journal = _journalOverride;
    } else {
      String path;
      if (!kIsWeb && Platform.isWindows) {
        path = WindowsStorePaths.current().file(
          TaskJournalStore.defaultFileName,
        );
      } else {
        try {
          final docs = await getApplicationDocumentsDirectory();
          final dir = Directory(
            '${docs.path}${Platform.pathSeparator}inkfetch',
          );
          await dir.create(recursive: true);
          path =
              '${dir.path}${Platform.pathSeparator}'
              '${TaskJournalStore.defaultFileName}';
        } catch (_) {
          path =
              '${Directory.systemTemp.path}${Platform.pathSeparator}'
              '${TaskJournalStore.defaultFileName}';
        }
      }
      journal = TaskJournalStore.path(path);
    }
    _journal = journal;
    return journal;
  }

  DownloadTaskStatus _journalStatus(DownloadTaskSession task) {
    if (!task.queuePaused &&
        (task.awaitingNetworkConfirmation ||
            task.waitingForNetwork ||
            (task.queued && task.snapshot?.phase == DownloadPhase.paused))) {
      return DownloadTaskStatus.queued;
    }
    if (task.copyPending) return DownloadTaskStatus.copyPending;
    return switch (task.snapshot?.phase) {
      DownloadPhase.preparing => DownloadTaskStatus.preparing,
      DownloadPhase.downloading ||
      DownloadPhase.verifying => DownloadTaskStatus.downloading,
      DownloadPhase.paused => DownloadTaskStatus.paused,
      DownloadPhase.completed => DownloadTaskStatus.completed,
      DownloadPhase.failed => DownloadTaskStatus.failed,
      DownloadPhase.cancelled => DownloadTaskStatus.cancelled,
      null =>
        task.queued ? DownloadTaskStatus.queued : DownloadTaskStatus.preparing,
    };
  }

  DownloadTaskRecord _journalRecord(DownloadTaskSession task) {
    final snapshot = task.snapshot;
    final status = _journalStatus(task);
    final queueIndex = queueTasks.indexOf(task);
    final parsed = task.parsed;
    final report = task.report;
    return DownloadTaskRecord(
      taskId: task.taskId,
      url: task.inputUrl,
      filename: snapshot?.filename ?? parsed?.filename ?? '准备下载',
      destPath: task.destPath.isNotEmpty
          ? task.destPath
          : (snapshot?.destPath ?? ''),
      savedUri: task.savedUri ?? snapshot?.savedUri,
      folderUri: task.folderUri ?? settings.androidTreeUri,
      totalBytes: snapshot?.total ?? report?.totalSize ?? 0,
      downloadedBytes: snapshot?.downloaded ?? 0,
      status: status,
      queueIndex: queueIndex < 0 ? _tasks.indexOf(task) : queueIndex,
      createdAt: task.createdAt,
      updatedAt: DateTime.now(),
      errorStage: task.lastErrorStage,
      error: snapshot?.error ?? task.saveNote,
      allowMetered: task.allowMetered,
      parsedJson: report != null
          ? {'report': report.toJson()}
          : parsed?.toJson(),
    );
  }

  Future<void> _upsertJournal(
    DownloadTaskSession task, {
    bool persist = true,
    int? generation,
  }) {
    if (task.taskId.isEmpty || task.deleteRequested || task.dismissed) {
      return Future.value();
    }
    final record = _journalRecord(task);
    final previous = task.journalWriteChain;
    final write = previous.catchError((_) {}).then((_) async {
      if (generation != null && generation != task.runGeneration) return;
      if (task.deleteRequested || task.dismissed) return;
      try {
        final journal = await _ensureJournal();
        await journal.upsert(record, persist: persist);
      } catch (_) {
        // 日志失败不能阻断下载；旧 AppStore 队列/历史仍保留兼容路径。
      }
    });
    task.journalWriteChain = write;
    return write;
  }

  Future<void> _removeJournal(
    String taskId, {
    DownloadTaskSession? task,
  }) async {
    final session =
        task ?? _tasks.where((item) => item.taskId == taskId).firstOrNull;
    if (session != null) await session.journalWriteChain;
    try {
      await (await _ensureJournal()).remove(taskId);
    } catch (_) {}
  }

  Future<void> _persistQueue() {
    final write = _queueWriteChain.catchError((_) {}).then((_) async {
      // 不使用调用发生时的旧列表：等待日志期间用户可能已移出队列。
      final ordered = queueTasks.where((task) => !task.dismissed).toList();
      await _store.saveQueue([for (final task in ordered) task.inputUrl]);
      try {
        final journal = await _ensureJournal();
        await journal.reorder([
          for (final task in _tasks)
            if (!task.dismissed) task.taskId,
        ]);
        for (var i = 0; i < ordered.length; i++) {
          await journal.upsert(
            _journalRecord(ordered[i]).copyWith(queueIndex: i),
            persist: false,
          );
        }
        await journal.save();
      } catch (_) {}
    });
    _queueWriteChain = write;
    return write;
  }

  Future<NetworkStatus> _ensureNetwork() async {
    final existing = _networkStatus;
    if (existing != null) return existing.current;
    final service = _networkStatusOverride ?? NetworkStatusService();
    _networkStatus = service;
    if (!_networkListening) {
      _networkListening = true;
      _lastNetworkStatus = service.current;
      _networkSub = service.changes.listen(_onNetworkChanged);
      unawaited(() async {
        try {
          await service.start();
          if (!_disposed) _lastNetworkStatus = service.current;
        } catch (_) {}
      }());
    }
    try {
      return await service.check();
    } catch (_) {
      return service.current;
    }
  }

  Future<void> _onNetworkChanged(NetworkStatus next) async {
    if (_disposed) return;
    final previous = _lastNetworkStatus;
    _lastNetworkStatus = next;
    final transportChanged = previous.transport != next.transport;
    final meteredChanged = previous.isMetered != next.isMetered;
    _safeNotify();
    if (transportChanged || meteredChanged) {
      sharedIpPool.invalidateNetwork(
        '${next.transport.name}:${next.metered ?? 'unknown'}',
      );
    }
    if ((transportChanged || meteredChanged) &&
        previous.online &&
        next.online) {
      // 不尝试在旧 TCP/TLS 连接上“漂移”。主动取消当前 job，并保留断点，
      // 结果按可恢复失败处理，绝不能标记为用户取消。
      for (final task in _tasks.toList()) {
        final job = task.job;
        if (job == null || task.snapshot?.phase == DownloadPhase.paused) {
          continue;
        }
        task.networkInterrupted = true;
        task.autoResume = true;
        job.cancel();
      }
    }
    if (next.online) await _scheduleQueuedAndRecovery();
    // 只在真正恢复联网时扫描一次磁盘断点；普通传输/计费切换不重复扫描。
    if (!previous.online && next.online) {
      await refreshIncompleteTasks();
    }
  }

  /// 启动时恢复日志。旧 queue 只保存 URL，因此为它们分配新 taskId；
  /// 日志中相同 URL/路径的记录优先复用，避免重复任务和重复历史。
  Future<void> _restoreTaskJournal(List<String> legacyQueue) async {
    try {
      final journal = await _ensureJournal();
      final records = await journal.load();
      final knownUrls = <String>{
        for (final entry in history)
          if (entry.status == 'completed' ||
              entry.status == 'cancelled' ||
              entry.copyPending)
            entry.url,
      };
      for (final record in records) {
        // 旧 queue 只有 URL。任何已有日志终态都必须先占位，否则遗留队列
        // 会把已完成、已取消或等待仅重试保存的项目重新下载一遍。
        knownUrls.add(record.url);
      }
      for (final record in records) {
        if (record.status == DownloadTaskStatus.completed ||
            record.status == DownloadTaskStatus.cancelled) {
          continue;
        }
        if (record.status == DownloadTaskStatus.copyPending) {
          // 仅重试保存由历史入口负责；这里不创建新的下载会话。
          continue;
        }
        final parsedJson = record.parsedJson;
        ParsedUrl? parsed;
        ProbeReport? report;
        try {
          if (parsedJson != null && parsedJson['report'] is Map) {
            report = ProbeReport.fromJson(
              Map<String, dynamic>.from(parsedJson['report'] as Map),
            );
            parsed = report.parsed;
          } else if (parsedJson != null) {
            parsed = ParsedUrl.fromJson(parsedJson);
          }
        } catch (_) {}
        // failed/paused 以及进程退出时的 downloading/preparing 都只进入
        // 恢复中心；只有用户此前明确排在队列里的项允许启动后自动执行。
        final queued = record.status == DownloadTaskStatus.queued;
        final interrupted =
            record.status == DownloadTaskStatus.downloading ||
            record.status == DownloadTaskStatus.preparing;
        final snapshot = DownloadSnapshot(
          taskId: record.taskId,
          phase: switch (record.status) {
            DownloadTaskStatus.paused => DownloadPhase.paused,
            DownloadTaskStatus.failed ||
            DownloadTaskStatus.downloading ||
            DownloadTaskStatus.preparing => DownloadPhase.failed,
            DownloadTaskStatus.cancelled => DownloadPhase.cancelled,
            _ => DownloadPhase.paused,
          },
          filename: record.filename,
          destPath: record.destPath,
          downloaded: record.downloadedBytes,
          total: record.totalBytes,
          speedBps: 0,
          etaSecs: null,
          elapsedMs: 0,
          sites: const [],
          chunkMap: const [],
          chunkSize: 0,
          sha256: null,
          error:
              record.error ??
              (interrupted ? '上次下载在进程退出时中断；确认后可从已落盘断点继续' : null),
          savedUri: record.savedUri,
          progress: record.totalBytes > 0
              ? (record.downloadedBytes / record.totalBytes).clamp(0.0, 1.0)
              : 0,
        );
        final task = DownloadTaskSession(
          taskId: record.taskId,
          inputUrl: record.url,
          createdAt: record.createdAt,
          parsed: parsed,
          report: report,
          destPath: record.destPath,
          snapshot: snapshot,
          queued: queued,
          autoStartQueued: queued,
          autoResume: false,
          allowMetered: record.allowMetered,
        );
        task.folderUri = record.folderUri;
        task.savedUri = record.savedUri;
        task.preparationMessage = '';
        task.recoveredFromJournal = true;
        task.recoveryCategory = record.errorCategory;
        task.lastErrorStage = record.errorStage;
        if (record.destPath.isNotEmpty &&
            !record.destPath.startsWith('content://') &&
            record.downloadedBytes > 0) {
          try {
            task.destinationMissing = !await File(record.destPath).exists();
          } catch (_) {}
        }
        _tasks.add(task);
      }
      for (final url in legacyQueue) {
        if (knownUrls.contains(url)) continue;
        _enqueue(url, notify: false);
      }
      if (_tasks.isNotEmpty) {
        _tasks.sort((a, b) {
          final ai = records
              .where((r) => r.taskId == a.taskId)
              .map((r) => r.queueIndex)
              .firstOrNull;
          final bi = records
              .where((r) => r.taskId == b.taskId)
              .map((r) => r.queueIndex)
              .firstOrNull;
          final byIndex = (ai ?? 1 << 30).compareTo(bi ?? 1 << 30);
          return byIndex != 0 ? byIndex : a.createdAt.compareTo(b.createdAt);
        });
        // 优先选中已有实际进度或目标文件的恢复任务；0 字节的中断准备
        // 记录不应遮住用户真正关心的暂停/失败下载。
        final preferred = _tasks
            .where(
              (task) =>
                  task.destPath.isNotEmpty &&
                  ((task.snapshot?.downloaded ?? 0) > 0 ||
                      (task.snapshot?.total ?? 0) > 0),
            )
            .firstOrNull;
        selectedTaskId = (preferred ?? _tasks.first).taskId;
      }
    } catch (_) {}
  }

  void _syncDesktopProtection() {
    DesktopWindow.activeTaskCount = activeTaskCount;
    DesktopWindow.protectClose = settings.confirmCloseWithActiveTasks;
  }

  void _emitNotice(String message) {
    notice = message;
    noticeSeq++;
    _safeNotify();
  }

  void _stopNotificationService() {
    _notificationFlushTimer?.cancel();
    _notificationFlushTimer = null;
    if (!_notificationServiceActive) return;
    _notificationServiceActive = false;
    _notificationThrottle.reset();
    unawaited(NativeBridge.stopDownloadNotification());
  }

  void _syncNotification() {
    if (_disposed || !isAndroid) return;
    final selected = selectedTask;
    final otherActive = activeTasks
        .where((task) => task.taskId != selected?.taskId)
        .firstOrNull;
    final notificationTask = copyingToFolder
        ? null
        : (selected?.isActive == true ? selected : otherActive ?? selected);
    final current = copyingToFolder
        ? _notificationTask
        : notificationTask?.snapshot;
    // 下载内核发出终态时 job 尚未清空，保留服务到结果收尾；所有任务结束
    // 且复制也结束后立即停止，避免失败通知误显示成“准备中”。
    final settled =
        activeTasks.isEmpty &&
        !copyingToFolder &&
        (current?.phase == DownloadPhase.completed ||
            current?.phase == DownloadPhase.failed ||
            current?.phase == DownloadPhase.cancelled);
    if (current == null ||
        settled ||
        (activeTasks.isEmpty && !copyingToFolder)) {
      _stopNotificationService();
      return;
    }

    final String phase;
    final String text;
    final int done;
    final int total;
    final bool indeterminate;
    if (copyingToFolder) {
      phase = 'copying';
      done = _copyDone;
      total = _copyTotal;
      indeterminate = total <= 0;
      final percent = total > 0
          ? '${((done / total).clamp(0.0, 1.0) * 100).floor()}% · '
          : '';
      text = total > 0
          ? '正在保存到所选文件夹 · $percent'
                '${humanBytes(done)} / ${humanBytes(total)}'
          : '正在保存到所选文件夹 · 已复制 ${humanBytes(done)}';
    } else {
      final snap = current;
      phase = switch (snap.phase) {
        DownloadPhase.preparing => 'preparing',
        DownloadPhase.downloading => 'downloading',
        DownloadPhase.paused => 'paused',
        DownloadPhase.verifying => 'verifying',
        DownloadPhase.completed => 'completed',
        DownloadPhase.failed => 'failed',
        DownloadPhase.cancelled => 'cancelled',
      };
      final verifyingUncertain =
          phase == 'verifying' && snap.verifiedBytes == null;
      done = phase == 'verifying' ? (snap.verifiedBytes ?? 0) : snap.downloaded;
      total = phase == 'verifying' && (snap.verifyTotalBytes ?? 0) > 0
          ? (snap.verifyTotalBytes ?? snap.total)
          : snap.total;
      indeterminate = phase == 'preparing' || verifyingUncertain || total <= 0;
      final percent = total > 0
          ? '${((done / total).clamp(0.0, 1.0) * 100).floor()}% · '
          : '';
      text = switch (phase) {
        'preparing' => notificationTask?.preparationMessage ?? '正在准备下载…',
        'verifying' when verifyingUncertain => '正在校验 SHA-256，进度不确定',
        'verifying' when total > 0 =>
          '正在校验 SHA-256 · $percent${humanBytes(done)} / ${humanBytes(total)}',
        'verifying' => '正在校验 SHA-256 · 已校验 ${humanBytes(done)}',
        'completed' => '下载完成，正在处理保存结果…',
        'failed' => '下载失败，正在整理错误信息…',
        'cancelled' => '下载已取消',
        _ when total <= 0 =>
          '${phase == 'paused' ? '已暂停' : '下载中'} · 已下载 ${humanBytes(done)}',
        _ => [
          '${phase == 'paused' ? '已暂停' : '下载中'} · $percent'
              '${humanBytes(done)} / ${humanBytes(total)}',
          if (phase == 'downloading' && snap.speedBps > 0)
            humanSpeed(snap.speedBps),
          if (phase == 'downloading' && snap.etaSecs != null)
            '剩余 ${humanDuration(snap.etaSecs)}',
        ].join(' · '),
      };
    }

    final now = DateTime.now();
    if (!_notificationThrottle.shouldSend(now)) {
      _notificationFlushTimer ??= Timer(
        _notificationThrottle.untilNextAllowed(now),
        () {
          _notificationFlushTimer = null;
          _syncNotification();
        },
      );
      return;
    }
    _notificationFlushTimer?.cancel();
    _notificationFlushTimer = null;
    final state = AndroidNotificationState(
      fileName: current.filename,
      phase: phase,
      text: text,
      done: done,
      total: total,
      indeterminate: indeterminate,
    );
    if (!_notificationServiceActive) {
      _notificationServiceActive = true;
      unawaited(NativeBridge.startDownloadNotification(state));
    } else {
      unawaited(NativeBridge.updateDownloadNotification(state));
    }
  }

  Future<void> _handleNotificationAction(String? action) async {
    switch (action) {
      case 'open':
        setTab(1);
      case 'pause':
        pauseDownload();
      case 'resume':
        resumeDownload();
      case 'cancel':
        if (copyingToFolder) {
          await cancelFolderCopy();
        } else if (snapshot?.phase == DownloadPhase.verifying) {
          cancelVerification();
        } else {
          cancelDownload();
        }
    }
  }

  /// 中性提示：操作已生效（复制、删除这类不需要确认也无须担心的）。
  void notify(String message) => _emitNotice(message);

  void setTab(int index) {
    if (tabIndex == index) return;
    tabIndex = index;
    _safeNotify();
  }

  /// 切换下载区内的分段（下载 / 进行中 / 历史）。
  void setDownloadSection(int index) {
    final clamped = index.clamp(0, 2);
    if (downloadSection == clamped) return;
    downloadSection = clamped;
    _safeNotify();
  }

  void setUrl(String value) {
    if (urlInput == value) return;
    urlInput = value;
    if (report != null && value.trim() != report!.parsed.original.trim()) {
      report = null;
      reportUrl = null;
      parsed = null;
      probeError = null;
      probeMessage = '';
    }
    _safeNotify();
  }

  void clearSearch() {
    _searchSeq++;
    _repositorySeq++;
    searching = false;
    aiSearching = false;
    searchPhaseMessage = '';
    openingRepository = false;
    loadingMoreRepositories = false;
    discoveryResult = null;
    repositoryDetail = null;
    discoveryError = null;
    searchQuery = '';
    urlInput = '';
    _safeNotify();
  }

  void closeRepository() {
    _repositorySeq++;
    repositoryDetail = null;
    discoveryError = null;
    _safeNotify();
  }

  Future<void> _rememberRepository(GitHubRepository repository) async {
    recentRepositories = [
      repository,
      ...recentRepositories.where((r) => r.fullName != repository.fullName),
    ].take(12).toList();
    _safeNotify();
    await _store.saveRecentRepos([
      for (final repo in recentRepositories) repo.toJson(),
    ]);
  }

  /// 统一搜索入口。关键词、用户页和仓库直接进入浏览结果；具体文件进入文件卡。
  /// 中文自然语言输入走 AI 搜索：先由模型理解需求并扩写检索词，再发 GitHub
  /// 请求；模型未就绪/分析失败时才退回字面关键词，并在界面明确标注。
  Future<void> search([String? raw]) async {
    final query = (raw ?? urlInput).trim();
    if (query.isEmpty) {
      discoveryError = '输入项目名、owner/repo 或文件链接';
      _safeNotify();
      return;
    }
    if (isNaturalLanguageQuery(query)) {
      await searchAi(query);
      return;
    }
    urlInput = query;
    searchQuery = query;
    final seq = ++_searchSeq;
    _repositorySeq++;
    searching = true;
    loadingMoreRepositories = false;
    discoveryError = null;
    discoveryResult = null;
    repositoryDetail = null;
    downloadSection = 0;
    _safeNotify();
    try {
      final result = await discovery.search(query);
      if (_disposed || seq != _searchSeq) return;
      discoveryResult = result;
      if (result.kind == DiscoveryKind.repository &&
          result.repositories.isNotEmpty) {
        searching = false;
        _safeNotify();
        await openRepository(result.repositories.first);
        return;
      }
      if (result.kind == DiscoveryKind.file && result.file != null) {
        parsed = result.file;
        urlInput = result.file!.normalized;
      }
    } catch (error) {
      if (seq == _searchSeq) {
        // 即使 API 全部不可用，能识别出 owner/repo 时仍提供 ZIP 与网页入口。
        // 普通关键词可能在搜索接口失败后再次触发链接解析异常，必须吞掉它，
        // 否则真正的网络错误会被覆盖，并形成未处理的异步异常。
        GitHubRepository? fallback;
        try {
          fallback = discovery.repositoryFromQuery(query);
        } catch (_) {
          fallback = null;
        }
        if (fallback != null) {
          discoveryResult = DiscoveryResult(
            kind: DiscoveryKind.repository,
            query: query,
            repositories: [fallback],
            warning: '仓库信息暂时无法连接；源码 ZIP、原网页和直链下载仍可尝试。',
          );
          searching = false;
          _safeNotify();
          await openRepository(fallback);
          return;
        }
        discoveryError = error is DiscoveryException
            ? error.message
            : _friendly(error);
      }
    } finally {
      if (!_disposed && seq == _searchSeq) {
        searching = false;
        _safeNotify();
      }
    }
  }

  /// AI 搜索：自然语言查询（中英文均可）。
  ///
  /// 三级渐进式流程，尽量缩短“点击到看到结果”的等待：
  ///   1. 点击瞬间立刻用启发式关键词发一版 GitHub 搜索（零延迟）；
  ///   2. 并行让本地模型理解需求；模型未就绪时用内置在线翻译把整句需求
  ///      翻成英文关键词做扩写兜底；
  ///   3. 初版结果先到先展示（保持 aiSearching=true，界面标注“正在优化
  ///      搜索词”），模型就绪后用结构化查询重搜并替换；RAG 重排的 README
  ///      摘要到达时再渐进刷新一次。
  Future<void> searchAi(String query) async {
    final seq = ++_searchSeq;
    _repositorySeq++;
    urlInput = query;
    searchQuery = query;
    searching = true;
    aiSearching = true;
    searchPhaseMessage = '正在理解需求…';
    loadingMoreRepositories = false;
    discoveryError = null;
    discoveryResult = null;
    repositoryDetail = null;
    downloadSection = 0;
    _safeNotify();

    bool active() => !_disposed && seq == _searchSeq;
    final initialPlan = heuristicPlan(query);
    var finalApplied = false;
    var finalPlanSelected = false;
    var provisionalShown = false;
    var phaseText = '正在理解需求…';

    // 1) 立即发一版启发式搜索，结果先到先展示。
    Future<DiscoveryResult?> provisionalFuture = discovery
        .searchRepositoriesMerged(
          initialPlan.githubQueries,
          query,
          aiIntent: initialPlan.intent,
          aiSource: initialPlan.source,
          fallbackQueries: initialPlan.fallbackQueries,
          displayQueries: initialPlan.displayQueries,
          relevanceTerms: initialPlan.terms,
          aiPlan: initialPlan,
        )
        .then<DiscoveryResult?>((result) {
          // 一旦最终计划（模型/翻译扩写）已确定，即使最终检索尚未返回，
          // 也不能让迟到的启发式初版把「翻译扩写/模型理解」标签与结果
          // 覆盖回「关键词匹配」，否则界面会来回闪烁。
          if (!active() || finalPlanSelected) return result;
          provisionalShown = true;
          discoveryResult = result.withAiPlan(
            intent: initialPlan.intent,
            queries: initialPlan.displayQueries,
            source: initialPlan.source,
          );
          discoveryError = null;
          searching = false;
          if (searchPhaseMessage == '正在理解需求…' ||
              searchPhaseMessage.startsWith('正在理解需求')) {
            searchPhaseMessage = '已先显示初步结果，正在进一步理解需求…';
          }
          _safeNotify();
          return result;
        })
        .catchError((Object _) => null);

    try {
      // 2) 本地模型理解意图（模型未就绪时几乎立刻返回启发式计划）。
      AiSearchPlan? analyzed;
      try {
        analyzed = await aiSearch.analyze(query);
      } catch (_) {
        analyzed = null;
      }
      if (!active()) return;
      var plan = analyzed ?? initialPlan;

      // 3) 模型未就绪/失败时，用内置在线翻译扩写英文关键词。
      final hasHan = RegExp(r'[\u3400-\u4DBF\u4E00-\u9FFF]').hasMatch(query);
      if (plan.source != 'model' && hasHan) {
        final translated = await translation.translateQueryToEnglish(query);
        if (!active()) return;
        if (translated != null && translated.trim().isNotEmpty) {
          final augmented = heuristicPlanWithTranslation(query, translated);
          // 翻译扩写只补充英文关键词；保留模型/启发式的中文关键词。
          if (augmented.en.trim().isNotEmpty &&
              augmented.en != initialPlan.en) {
            plan = augmented;
          }
        }
      }

      finalPlanSelected = true;
      final usedModel = plan.source == 'model';
      final facetLabels = plan.displayQueries;
      if (usedModel) {
        final understood = plan.summary.replaceAll(RegExp(r'\s+'), ' ');
        final shortIntent = understood.length > 42
            ? '${understood.substring(0, 42)}…'
            : understood;
        phaseText = facetLabels.isNotEmpty
            ? '已理解：$shortIntent · 已拆出 ${facetLabels.take(3).join(' / ')} · 正在检索…'
            : '已理解：$shortIntent · 正在检索…';
      } else if (plan.source == 'translation') {
        phaseText = '未启用本地模型，已用在线翻译扩写关键词 · 正在检索…';
      } else {
        phaseText = '未启用语义理解（模型未就绪或分析失败），按字面关键词检索…';
      }
      searchPhaseMessage = phaseText;
      _safeNotify();

      final sameQueries = _sameStringList(
        plan.githubQueries,
        initialPlan.githubQueries,
      );
      if (sameQueries) {
        // 检索词没有变化：直接复用初版结果，只把意图标签/来源更新为模型
        // 或翻译扩写版本，不重复发一轮相同的 GitHub 请求。
        final result = await provisionalFuture;
        if (!active()) return;
        if (result != null) {
          finalApplied = true;
          discoveryResult = result.withAiPlan(
            intent: plan.intent,
            queries: plan.displayQueries,
            source: plan.source,
          );
          discoveryError = null;
        } else if (!provisionalShown) {
          discoveryError = '搜索暂时不可用，请稍后重试';
        }
        return;
      }

      // 4) 用最终计划重搜；RAG 阶段先回传轻量排序，再渐进刷新重排结果。
      final result = await discovery.searchRepositoriesMerged(
        plan.githubQueries,
        query,
        aiIntent: plan.intent,
        aiSource: plan.source,
        fallbackQueries: plan.fallbackQueries,
        displayQueries: plan.displayQueries,
        relevanceTerms: plan.terms,
        aiPlan: plan,
        onPartialResult: (partial) {
          if (!active() || finalApplied) return;
          discoveryResult = partial.withAiPlan(
            intent: plan.intent,
            queries: plan.displayQueries,
            source: plan.source,
          );
          searching = false;
          _safeNotify();
        },
      );
      if (!active()) return;
      finalApplied = true;
      discoveryResult = result.withAiPlan(
        intent: plan.intent,
        queries: plan.displayQueries,
        source: plan.source,
      );
      discoveryError = null;
    } catch (error) {
      if (!active()) return;
      // 深度搜索失败但初版已经展示时保留初版结果，只给一条提示。
      if (provisionalShown) {
        _emitNotice('深度搜索失败，已保留初步结果');
      } else {
        final fallback = await provisionalFuture;
        if (!active()) return;
        if (fallback != null) {
          finalApplied = true;
          discoveryResult = fallback.withAiPlan(
            intent: initialPlan.intent,
            queries: initialPlan.displayQueries,
            source: initialPlan.source,
          );
        } else {
          discoveryError = error is DiscoveryException
              ? error.message
              : _friendly(error);
        }
      }
    } finally {
      if (active()) {
        searching = false;
        aiSearching = false;
        searchPhaseMessage = '';
        _safeNotify();
      }
    }
  }

  static bool _sameStringList(List<String> a, List<String> b) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  Future<void> loadMoreRepositories() async {
    final current = discoveryResult;
    if (current == null || loadingMoreRepositories || !current.hasMore) return;
    final seq = _searchSeq;
    loadingMoreRepositories = true;
    _safeNotify();
    try {
      final next = await discovery.searchMore(current);
      // 加载期间用户可能已发起新搜索；旧页结果不能覆盖新结果。
      if (_disposed ||
          seq != _searchSeq ||
          !identical(discoveryResult, current)) {
        return;
      }
      discoveryResult = next;
    } catch (error) {
      if (!_disposed &&
          seq == _searchSeq &&
          identical(discoveryResult, current)) {
        _emitNotice('加载更多失败：${_friendly(error)}');
      }
    } finally {
      if (!_disposed && seq == _searchSeq) {
        loadingMoreRepositories = false;
        _safeNotify();
      }
    }
  }

  Future<void> openRepository(
    GitHubRepository repository, {
    bool refresh = false,
  }) async {
    final seq = ++_repositorySeq;
    openingRepository = true;
    discoveryError = null;
    repositoryDetail = null;
    _safeNotify();
    try {
      final detail = await discovery.openRepository(
        repository,
        refresh: refresh,
      );
      if (_disposed || seq != _repositorySeq) return;
      repositoryDetail = detail;
      unawaited(_rememberRepository(detail.repository));
    } catch (error) {
      if (seq == _repositorySeq) discoveryError = _friendly(error);
    } finally {
      if (!_disposed && seq == _repositorySeq) {
        openingRepository = false;
        _safeNotify();
      }
    }
  }

  /// 从搜索结果直接下载，不强制用户先做完整镜像测速。
  Future<void> downloadParsed(ParsedUrl target) async {
    final existing = selectedTask;
    final isBlankPlaceholder =
        existing != null &&
        existing.inputUrl.trim().isEmpty &&
        existing.parsed == null &&
        existing.snapshot == null &&
        existing.destPath.isEmpty &&
        existing.result == null &&
        existing.report == null;
    if (isBlankPlaceholder) {
      // 只有从未形成真实下载的空占位才复用；失败、完成、暂停或运行中的
      // A 都不能在这里被改写成 B，否则 startDownload 新建 B 后会留下
      // 被串改的 A、失效报告或错误的 IP 恢复目标。
      existing
        ..inputUrl = target.normalized
        ..parsed = target
        ..report = null
        ..reportUrl = null;
    }
    // url + resolved 明确要求 startDownload 使用目标身份；若上面未复用
    // 空占位，这里会创建唯一的新任务，且绝不调用 setResolvedUrl 改 A。
    await startDownload(
      taskId: isBlankPlaceholder ? existing.taskId : null,
      url: target.normalized,
      resolved: target,
      showProgress: false,
    );
  }

  Future<void> downloadUrl(String url) async {
    try {
      final target = parseSiteUrl(url);
      await downloadParsed(target);
    } catch (error) {
      _emitNotice(_friendly(error));
    }
  }

  Future<void> downloadArchive(GitHubRepository repository) async {
    final owner = repository.owner;
    final name = repository.name;
    final branch = repository.defaultBranch.isEmpty
        ? 'HEAD'
        : repository.defaultBranch;
    await downloadUrl('https://github.com/$owner/$name/archive/$branch.zip');
  }

  /// 把「用户在选择面板里挑好的那一项」落成可直接下载的链接。
  ///
  /// 之后一切（探测、下载、重试、加入队列）都只认 [urlInput]，
  /// 不需要各自再处理一遍"这个链接下面有多个文件"这件事。
  void setResolvedUrl(ParsedUrl resolved) {
    parsed = resolved;
    urlInput = resolved.normalized;
    // 换了目标，之前的探测结果作废。
    report = null;
    reportUrl = null;
    probeError = null;
    probeMessage = '';
    _safeNotify();
    final note = resolved.note;
    if (note != null && note.isNotEmpty) _emitNotice(note);
  }

  /// 界面层遇到需要告诉用户的问题时用这个，不要直接弹 SnackBar。
  void notifyError(String message) => _emitNotice(message);

  Future<ProbeReport?> probe({
    bool silent = false,
    bool force = false,
    bool includeIpFallback = false,
    String? taskId,
  }) async {
    final task = taskId == null ? _ensureSelectedSession() : _taskById(taskId);
    if (task == null || task.job != null || task.probing) return null;
    if (!force &&
        task.report != null &&
        task.reportUrl != null &&
        task.probedAt != null) {
      try {
        final current = parseGitHubUrl(task.inputUrl);
        if (current.normalized == task.reportUrl &&
            DateTime.now().difference(task.probedAt!).inMinutes < 2) {
          if (!silent) _emitNotice('已使用最近 2 分钟的测试结果');
          return task.report;
        }
      } catch (_) {}
    }
    final resolvedTarget = task.parsed?.normalized == task.inputUrl.trim()
        ? task.parsed
        : null;
    final probeSeq = ++task.probeSeq;
    final cancelToken = ProbeCancelToken();
    task.probeCancelToken?.cancel();
    task.probeCancelToken = cancelToken;
    probeError = null;
    task.lastError = null;
    task.report = null;
    task.reportUrl = null;
    task.parsed = resolvedTarget;
    task.probeMessage = '正在解析链接…';
    task.probing = true;
    _safeNotify();

    try {
      cancelToken.throwIfCancelled();
      final parsedUrl = resolvedTarget ?? parseGitHubUrl(task.inputUrl);
      if (!_probeCurrent(task, probeSeq, cancelToken)) return null;
      task.parsed = parsedUrl;
      _safeNotify();
      final override = probeSourcesOverride;
      final ipProbeOverride = ipSourceProbeOverrideForTest;
      final cacheKey = _probeCacheKey(parsedUrl);
      final usesTestOverrides =
          override != null ||
          cancelableProbeOverrideForTest != null ||
          probeSourcesWithExtrasOverrideForTest != null ||
          _probeByUrlForTest.containsKey(parsedUrl.normalized);
      if (force && !usesTestOverrides) _probeCache.remove(cacheKey);
      if (!force && !usesTestOverrides) {
        final cached = _probeCache[cacheKey];
        if (cached != null) {
          final age = DateTime.now().difference(cached.at);
          if (!age.isNegative && age < _probeCacheTtl) {
            task.report = cached.report;
            task.reportUrl = parsedUrl.normalized;
            task.probedAt = cached.at;
            task.probeMessage = '';
            if (includeIpFallback) task.useIpCandidatesOnNextProbe = false;
            if (!silent) {
              _emitNotice(
                age.inMinutes <= 0
                    ? '已复用刚刚的探测结果'
                    : '已复用 ${age.inMinutes} 分钟前的探测结果',
              );
            }
            return cached.report;
          }
          _probeCache.remove(cacheKey);
        }
      }
      var ipSources = const <SourceProbe>[];
      if (includeIpFallback) {
        // 无论候选由普通失败重试还是用户显式“换源”准备，都记录本轮已尝试。
        // 否则显式 probe 后的 retryTask 会把同一任务当成“尚未自动恢复”，
        // 立刻再准备一次并清空刚生成的报告。
        task.ipFallbackAttempted = true;
        final host = Uri.tryParse(parsedUrl.normalized)?.host;
        if (host != null && host.isNotEmpty) {
          // retryTask(prepareIpFallback:) 已经为这一轮准备过；不要在紧随
          // 其后的 probe 中重复做 DNS/DoH/TLS 验证。显式 includeIpFallback
          // 的新探测仍会重新准备一次。
          if (force || !task.useIpCandidatesOnNextProbe) {
            await _prepareIpFallback(parsedUrl);
          }
          task.useIpCandidatesOnNextProbe = true;
          final ready = _ipBridge.readyIps(host);
          if (ready.isNotEmpty) {
            if (ipProbeOverride != null) {
              ipSources = await ipProbeOverride(
                host: host,
                url: parsedUrl.normalized,
                ips: ready,
              );
            } else if (override == null) {
              ipSources = await probeIpSources(
                host: host,
                url: parsedUrl.normalized,
                ips: ready,
                bridge: _ipBridge,
              );
            }
          }
        }
      }
      final cancelableOverride = cancelableProbeOverrideForTest;
      final extrasOverride = probeSourcesWithExtrasOverrideForTest;
      final tested =
          _probeByUrlForTest[parsedUrl.normalized] ??
          (extrasOverride != null
              ? await extrasOverride(parsedUrl, ipSources)
              : cancelableOverride != null
              ? await cancelableOverride(parsedUrl, cancelToken)
              : override != null
              ? await override(parsedUrl)
              : await probeSources(
                  parsedUrl,
                  ProbeOptions(
                    maxTotalConnections: settings.maxConnections,
                    probeBytes: settings.deepProbeAll
                        ? 1024 * 1024
                        : 128 * 1024,
                  ),
                  disabledMirrors: settings.disabledMirrors,
                  extraSources: ipSources,
                  cancelToken: cancelToken,
                  onProgress: (message) {
                    if (!_probeCurrent(task, probeSeq, cancelToken)) return;
                    task.probeMessage = message;
                    _safeNotify();
                  },
                ));
      if (!_probeCurrent(task, probeSeq, cancelToken)) return null;
      task.report = tested;
      task.reportUrl = parsedUrl.normalized;
      task.probedAt = DateTime.now();
      task.probeMessage = '';
      if (!usesTestOverrides) {
        _probeCache[cacheKey] = _ProbeCacheEntry(tested, task.probedAt!);
      }
      if (includeIpFallback) {
        // 只有当前代次的统一探测真正完成后才消费候选意图。失败、取消和
        // 被新代次取代时保留原值，让后续有效重试仍能带入已准备的 IP。
        task.useIpCandidatesOnNextProbe = false;
      }
      if (!silent) {
        final plan = tested.plan;
        _emitNotice(
          '测试完成：${tested.usableCount} 个可用源，'
          '${plan.totalConnections} 条连接',
        );
      }
      return tested;
    } catch (error) {
      if (!_probeCurrent(task, probeSeq, cancelToken) ||
          error is ProbeCancelled) {
        return null;
      }
      final message = error is UrlParseException
          ? error.message
          : _friendly(error);
      task.lastError = message;
      if (selectedTaskId == task.taskId) probeError = message;
      task.probeMessage = '';
      if (!silent) _emitNotice(message);
      return null;
    } finally {
      if (identical(task.probeCancelToken, cancelToken)) {
        task.probeCancelToken = null;
      }
      if (probeSeq == task.probeSeq && !task.deleteRequested) {
        task.probing = false;
        _safeNotify();
      }
    }
  }

  bool _probeCurrent(
    DownloadTaskSession task,
    int seq,
    ProbeCancelToken token,
  ) =>
      !_disposed &&
      !task.deleteRequested &&
      seq == task.probeSeq &&
      !token.isCancelled;

  DownloadTaskSession? _taskById(String id) {
    for (final task in _tasks) {
      if (task.taskId == id) return task;
    }
    return null;
  }

  void selectTask(String taskId) {
    if (_taskById(taskId) == null || selectedTaskId == taskId) return;
    selectedTaskId = taskId;
    probeError = null;
    downloadProgress.value = selectedTask?.snapshot;
    _safeNotify();
  }

  void selectTaskForSnapshot(String taskId) {
    if (_taskById(taskId) != null) selectedTaskId = taskId;
  }

  String _newTaskId() {
    _taskSeq = (_taskSeq + 1) % 100000;
    return 'task-${DateTime.now().millisecondsSinceEpoch}-$_taskSeq';
  }

  bool _allPaused = false;
  bool get allPaused => _allPaused;
  final Set<String> _startingTaskIds = <String>{};
  bool _scheduling = false;
  bool _scheduleAgain = false;
  bool _meteredAllowedThisSession = false;
  Future<void> _copyChain = Future<void>.value();

  int get connectionBudget => math.min(settings.maxConnections, 48);

  /// 为并发任务预留公平份额；settings.maxConcurrentTasks 会被限制在 1～3。
  int get fairTaskConnections =>
      math.max(1, connectionBudget ~/ settings.maxConcurrentTasks.clamp(1, 3));

  int get allocatedConnections => _tasks
      .where(
        (task) =>
            !task.deleteRequested &&
            (task.job != null || task.preparing || task.finishing),
      )
      .fold(0, (sum, task) => sum + task.maxConnections);

  /// 每个 job 创建时领取自己的配额。
  ///
  /// 旧实现是「先到先得、后来者等待别人释放」，一个已启动的任务能把全部
  /// 预算攥到结束；现在改为动态按活动任务均分：任务开始/结束/暂停/恢复、
  /// 或者用户改了连接数时，重新计算每个任务的份额并热更新到运行中的 job。
  /// 暂停的任务只保留 1 条，把连接让给还在下载的任务。
  int connectionQuotaFor(DownloadTaskSession task) {
    _rebalanceConnectionQuotas();
    if (task.maxConnections > 0) return task.maxConnections;
    return fairTaskConnections;
  }

  List<DownloadTaskSession> _quotaHolders() {
    return _tasks
        .where(
          (task) =>
              !task.deleteRequested && (task.job != null || task.preparing),
        )
        .toList();
  }

  void _rebalanceConnectionQuotas() {
    if (_disposed) return;
    final holders = _quotaHolders();
    if (holders.isEmpty) return;
    final budget = connectionBudget;
    final paused = holders
        .where((task) => task.snapshot?.phase == DownloadPhase.paused)
        .toList();
    final pausedIds = paused.map((task) => task.taskId).toSet();
    final working = holders
        .where((task) => !pausedIds.contains(task.taskId))
        .toList();
    final quotas = <String, int>{};
    if (working.isEmpty) {
      // 全部暂停时每个任务留 1 条，恢复后会立刻重新分配。
      for (final task in holders) {
        quotas[task.taskId] = 1;
      }
    } else {
      for (final task in paused) {
        quotas[task.taskId] = 1;
      }
      final available = math.max(1, budget - paused.length);
      final base = available ~/ working.length;
      final remainder = available % working.length;
      for (var i = 0; i < working.length; i++) {
        quotas[working[i].taskId] = base + (i < remainder ? 1 : 0);
      }
    }
    for (final task in holders) {
      final quota = math.max(1, quotas[task.taskId] ?? 1);
      if (task.maxConnections == quota) continue;
      task.maxConnections = quota;
      try {
        task.job?.updateMaxConnections(quota);
      } catch (_) {
        // 测试或外部注入的轻量 job 实现可能没有配额接口，忽略即可。
      }
    }
  }

  /// 探测计划中的连接数是按单任务算出的；启动前必须按本任务配额缩减，
  /// 否则 DownloadJob 的初始 _targetQuota 仍会沿用旧计划。
  ProbeReport _reportWithQuota(ProbeReport report, int quota) =>
      resizeProbeReportForQuota(report, quota);

  String? get pendingNetworkConfirmation {
    for (final task in _tasks) {
      if (task.awaitingNetworkConfirmation) return task.taskId;
    }
    return null;
  }

  DownloadTaskSession? get pendingNetworkConfirmationTask {
    final id = pendingNetworkConfirmation;
    return id == null ? null : _taskById(id);
  }

  DownloadSnapshot _preparingSnapshot(
    DownloadTaskSession task, {
    String filename = '准备下载',
    int total = 0,
  }) {
    final old = task.snapshot;
    return DownloadSnapshot(
      taskId: task.taskId,
      phase: DownloadPhase.preparing,
      filename: old?.filename ?? filename,
      destPath: task.destPath,
      downloaded: old?.downloaded ?? 0,
      total: old?.total ?? total,
      speedBps: 0,
      etaSecs: null,
      elapsedMs: old?.elapsedMs ?? 0,
      sites: old?.sites ?? const [],
      chunkMap: old?.chunkMap ?? const [],
      chunkSize: old?.chunkSize ?? 0,
      sha256: old?.sha256,
      error: null,
      savedUri: old?.savedUri,
      progress: old?.progress ?? 0,
      verifiedBytes: old?.verifiedBytes,
      verifyTotalBytes: old?.verifyTotalBytes,
    );
  }

  DownloadTaskSession _createTask(
    String rawUrl, {
    ParsedUrl? parsed,
    ProbeReport? report,
    bool select = true,
  }) {
    final normalized = rawUrl.trim();
    String filename = '准备下载';
    try {
      final preview = parsed ?? parseGitHubUrl(normalized);
      filename = preview.filename;
      parsed = preview;
    } catch (_) {
      // 无效链接仍建立失败任务卡，由探测阶段给出可执行错误。
    }
    final taskId = _newTaskId();
    final task = DownloadTaskSession(
      taskId: taskId,
      inputUrl: normalized,
      parsed: parsed,
      report: report,
      snapshot: DownloadSnapshot(
        taskId: taskId,
        phase: DownloadPhase.preparing,
        filename: filename,
        destPath: '',
        downloaded: 0,
        total: report?.totalSize ?? 0,
        speedBps: 0,
        etaSecs: null,
        elapsedMs: 0,
        sites: const [],
        chunkMap: const [],
        chunkSize: 0,
        sha256: null,
        error: null,
        savedUri: null,
        progress: 0,
      ),
    );
    _tasks.add(task);
    if (select) selectedTaskId = task.taskId;
    return task;
  }

  /// 兼容旧入口：无参数时使用搜索框/选中任务；[url]/[resolved] 用于连续
  /// 添加不同资产，绝不覆盖正在准备的 A 的 parsed/report。
  Future<DownloadTaskSession?> startDownload({
    String? taskId,
    String? url,
    ParsedUrl? resolved,
    bool? showProgress,
    bool automatic = false,
  }) async {
    final trimmed = (url ?? urlInput).trim();
    DownloadTaskSession? task;
    if (taskId != null) {
      task = _taskById(taskId);
      if (task == null) return null;
    } else if (url == null) {
      final selected = selectedTask;
      final canRetrySelected =
          selected != null &&
          selected.job == null &&
          !selected.preparing &&
          !selected.queued &&
          (selected.snapshot?.phase == DownloadPhase.failed ||
              selected.snapshot?.phase == DownloadPhase.cancelled ||
              selected.snapshot?.phase == DownloadPhase.paused);
      if (canRetrySelected) {
        task = selected;
      }
    }

    if (task == null) {
      if (trimmed.isEmpty) {
        _emitNotice('请先输入有效的下载链接');
        return null;
      }
      final duplicate = _tasks
          .where(
            (item) =>
                item.inputUrl == trimmed &&
                !item.deleteRequested &&
                (item.queued || item.preparing || item.job != null),
          )
          .firstOrNull;
      if (duplicate != null && resolved == null) {
        selectedTaskId = duplicate.taskId;
        _emitNotice('该链接已在下载或队列中');
        return duplicate;
      }
      task = _createTask(
        trimmed,
        parsed: resolved ?? (parsed?.normalized == trimmed ? parsed : null),
        report: resolved == null && reportUrl == trimmed ? report : null,
      );
      unawaited(_upsertJournal(task));
    }

    if (task.preparing || task.probing || task.job != null || task.finishing) {
      return task;
    }
    if (task.awaitingNetworkConfirmation) return task;

    if (showProgress ?? settings.openTransferAfterAdd) {
      tabIndex = 1;
      selectedTaskId = task.taskId;
    }
    _safeNotify();

    if (!_allPaused || automatic) {
      final started = await _tryStartTask(
        task,
        automatic: automatic,
        userRetry: taskId != null,
      );
      if (started) await task.doneFuture;
    } else {
      task.queued = false;
      task.snapshot = (task.snapshot ?? _preparingSnapshot(task)).copyWith(
        phase: DownloadPhase.paused,
      );
      await _upsertJournal(task);
    }
    return task;
  }

  bool _occupiesDownloadSlot(DownloadTaskSession task) =>
      task.preparing ||
      task.job != null ||
      task.finishing ||
      task.legacyRunning ||
      _startingTaskIds.contains(task.taskId);

  Future<bool> _tryStartTask(
    DownloadTaskSession task, {
    required bool automatic,
    bool userRetry = false,
  }) async {
    if (_startingTaskIds.contains(task.taskId)) return false;
    if (userRetry) task.manualStartRequested = true;
    _startingTaskIds.add(task.taskId);
    try {
      return await _tryStartTaskInner(
        task,
        automatic: automatic,
        userRetry: userRetry,
      );
    } finally {
      _startingTaskIds.remove(task.taskId);
    }
  }

  Future<bool> _tryStartTaskInner(
    DownloadTaskSession task, {
    required bool automatic,
    bool userRetry = false,
  }) async {
    if (_disposed ||
        task.deleteRequested ||
        task.cancelRequested ||
        task.queuePaused ||
        task.pauseRequested) {
      return false;
    }
    final runningCount = _tasks
        .where(
          (other) =>
              other.taskId != task.taskId &&
              !other.deleteRequested &&
              _occupiesDownloadSlot(other),
        )
        .length;
    final slotLimit = math.min(settings.maxConcurrentTasks, connectionBudget);
    if (runningCount >= slotLimit) {
      task.queued = true;
      task.snapshot = (task.snapshot ?? _preparingSnapshot(task)).copyWith(
        phase: DownloadPhase.paused,
        error: connectionBudget < settings.maxConcurrentTasks
            ? '等待全局连接预算释放；当前所有任务共享最多 $connectionBudget 条连接'
            : '等待空闲下载槽（最多同时 $slotLimit 个任务）',
      );
      await _upsertJournal(task);
      return false;
    }
    final network = await _ensureNetwork();
    if (_disposed || task.deleteRequested || task.cancelRequested) {
      if (task.deleteRequested) unawaited(_scheduleQueuedAndRecovery());
      return false;
    }
    if (task.activeRunGenerations.isNotEmpty) {
      task.queued = true;
      return false;
    }
    if (task.queuePaused || task.pauseRequested) {
      task
        ..pauseRequested = false
        ..queuePaused = true
        ..queued = false
        ..waitingForNetwork = false
        ..awaitingNetworkConfirmation = false;
      task.snapshot = (task.snapshot ?? _preparingSnapshot(task)).copyWith(
        phase: DownloadPhase.paused,
        error: '已暂停；继续时会重新检查下载源和断点',
      );
      await _upsertJournal(task);
      _safeNotify();
      return false;
    }
    final manualStart = userRetry || task.manualStartRequested;
    final mustRespectMeteredAuto =
        automatic &&
        !manualStart &&
        (task.autoResume ||
            task.networkInterrupted ||
            task.autoStartQueued ||
            task.recoveredFromJournal);
    if (mustRespectMeteredAuto &&
        !_networkPolicy.canAutoResume(
          status: network,
          autoResumeUnmeteredOnly: settings.autoResumeUnmeteredOnly,
          userAllowedMetered: task.allowMetered || _meteredAllowedThisSession,
        )) {
      task.queued = true;
      task.waitingForNetwork = true;
      task.networkMessage = network.online
          ? '当前为计费网络；已按设置暂停自动恢复，联网到非计费网络后继续'
          : '等待可用网络；任务与断点会保留';
      task.snapshot = (task.snapshot ?? _preparingSnapshot(task)).copyWith(
        phase: DownloadPhase.paused,
        error: task.networkMessage,
      );
      await _upsertJournal(task);
      _safeNotify();
      return false;
    }

    final decision = _networkPolicy.evaluateStart(
      status: network,
      totalBytes:
          task.report?.totalSize ??
          ((task.snapshot?.total ?? 0) > 0 ? task.snapshot!.total : null),
      confirmMobileData: settings.confirmMobileDataDownload,
      thresholdMb: settings.mobileDataConfirmThresholdMb,
      userAllowedThisSession:
          manualStart || task.allowMetered || _meteredAllowedThisSession,
    );
    if (!decision.allowed) {
      task.queued = true;
      task.snapshot = (task.snapshot ?? _preparingSnapshot(task)).copyWith(
        phase: DownloadPhase.paused,
        error: decision.reason,
      );
      if (decision.needsConfirmation) {
        task.awaitingNetworkConfirmation = true;
        task.networkMessage = decision.reason;
        _emitNotice('${decision.reason}确认后才会开始：${task.inputUrl}');
      } else {
        task.waitingForNetwork = true;
        task.networkMessage = decision.reason;
        _emitNotice(decision.reason ?? '当前没有可用网络');
      }
      await _upsertJournal(task);
      _safeNotify();
      return false;
    }

    task
      ..queued = false
      ..queuePaused = false
      ..manualStartRequested = false
      ..waitingForNetwork = false
      ..awaitingNetworkConfirmation = false
      ..networkMessage = null
      ..cancelRequested = false
      ..networkInterrupted = false
      ..pauseRequested = false;
    unawaited(_runTask(task));
    return true;
  }

  Future<void> confirmMeteredDownload([String? taskId]) async {
    final task = taskId == null
        ? pendingNetworkConfirmationTask
        : _taskById(taskId);
    if (task == null || !task.awaitingNetworkConfirmation) return;
    task.allowMetered = true;
    _meteredAllowedThisSession = true;
    task.queuePaused = false;
    task.awaitingNetworkConfirmation = false;
    await _upsertJournal(task);
    _safeNotify();
    await _scheduleQueuedAndRecovery();
  }

  Future<void> cancelPendingStart([String? taskId]) async {
    final task = taskId == null
        ? pendingNetworkConfirmationTask
        : _taskById(taskId);
    if (task == null || !task.awaitingNetworkConfirmation) return;
    task
      ..awaitingNetworkConfirmation = false
      ..queued = false
      ..waitingForNetwork = false
      ..cancelRequested = true;
    task.snapshot = (task.snapshot ?? _preparingSnapshot(task)).copyWith(
      phase: DownloadPhase.cancelled,
      error: '已取消开始；未写入下载文件',
    );
    await _upsertJournal(task);
    _safeNotify();
  }

  Future<void> _scheduleQueuedAndRecovery({bool startup = false}) async {
    if (_disposed) return;
    if (_scheduling) {
      _scheduleAgain = true;
      return;
    }
    _scheduling = true;
    try {
      do {
        _scheduleAgain = false;
        if (_allPaused) break;
        for (final task in _tasks.toList()) {
          if (_disposed) return;
          final active =
              task.preparing ||
              task.job != null ||
              task.finishing ||
              task.legacyRunning;
          if (active ||
              task.deleteRequested ||
              task.queuePaused ||
              task.awaitingNetworkConfirmation ||
              (!task.queued && !task.networkInterrupted)) {
            continue;
          }
          final count = _tasks
              .where(
                (other) =>
                    !other.deleteRequested && _occupiesDownloadSlot(other),
              )
              .length;
          if (count >= settings.maxConcurrentTasks) break;
          await _tryStartTask(
            task,
            automatic: true,
            userRetry: task.manualStartRequested,
          );
        }
      } while (_scheduleAgain);
    } finally {
      _scheduling = false;
      _syncDesktopProtection();
    }
  }

  Future<void> _runTask(DownloadTaskSession task) async {
    if (task.deleteRequested) return;
    final generation = ++task.runGeneration;
    final completer = Completer<void>();
    task.doneCompleter = completer;
    task._runCompleters[generation] = completer;
    task.activeRunGenerations.add(generation);
    final preparationSeq = ++task.preparationSeq;
    final prepareWatch = Stopwatch()..start();
    task
      ..preparing = true
      ..pauseRequested = false
      ..prepareMs = null
      ..firstSourceMs = null
      ..planReadyMs = null
      ..firstFileRequestMs = null
      ..lastErrorStage = null;
    task.probing = false;
    task.preparationMessage = '正在解析链接与可用下载源…';
    task.snapshot = _preparingSnapshot(task);
    _rebalanceConnectionQuotas();
    _safeNotify();
    await _upsertJournal(task);
    if (!_preparationCurrent(task, preparationSeq) ||
        generation != task.runGeneration ||
        task.cancelRequested ||
        task.deleteRequested) {
      return _finishRun(task, generation: generation);
    }

    var filename = task.snapshot?.filename ?? '准备下载';
    try {
      final preview = task.parsed?.normalized == task.inputUrl
          ? task.parsed
          : parseGitHubUrl(task.inputUrl);
      filename = preview?.filename ?? filename;
      task.parsed ??= preview;
    } catch (_) {
      // 下面的 probe 会统一报告无效链接。
    }
    task.snapshot = task.snapshot?.copyWith(phase: DownloadPhase.preparing);
    _safeNotify();

    var current = task.report;
    if (current == null ||
        task.reportUrl != task.parsed?.normalized ||
        task.parsed == null) {
      current = await probe(
        silent: true,
        taskId: task.taskId,
        includeIpFallback: task.useIpCandidatesOnNextProbe,
      );
      // IP 意图由 probe 按当前代次和成功结果消费；这里不能无条件清除，
      // 否则本轮再次失败后，下一次普通重试会丢失已准备的候选。
      if (generation == task.runGeneration &&
          preparationSeq == task.preparationSeq &&
          task.pauseRequested &&
          !task.cancelRequested) {
        await _pausePreparation(task);
        return _finishRun(task, generation: generation);
      }
      if (!_preparationCurrent(task, preparationSeq) ||
          generation != task.runGeneration) {
        return _finishRun(task, generation: generation);
      }
      if (current == null) {
        await _failPreparation(task, task.lastError ?? '请先输入有效的下载链接');
        return _finishRun(task, generation: generation);
      }
    }
    if (!_preparationCurrent(task, preparationSeq)) {
      return _finishRun(task, generation: generation);
    }
    task.firstSourceMs ??= prepareWatch.elapsedMilliseconds;
    task.planReadyMs = prepareWatch.elapsedMilliseconds;
    if (current.plan.totalConnections == 0 || current.plan.sites.isEmpty) {
      await _failPreparation(task, '没有可用下载源，请稍后重试或检查镜像设置');
      return _finishRun(task, generation: generation);
    }

    final maxConnections = connectionQuotaFor(task);
    if (maxConnections <= 0) {
      task
        ..preparing = false
        ..queued = true
        ..snapshot = (task.snapshot ?? _preparingSnapshot(task)).copyWith(
          phase: DownloadPhase.paused,
          error: '等待其他任务释放全局连接预算',
        );
      await _upsertJournal(task);
      _safeNotify();
      return _finishRun(task, generation: generation);
    }
    current = _reportWithQuota(current, maxConnections);
    final resolvedFilename = current.parsed.filename;
    filename = resolvedFilename;
    task
      ..parsed = current.parsed
      ..report = current
      ..reportUrl = current.parsed.normalized
      ..preparationMessage = '已找到 ${current.plan.sites.length} 个下载源，正在创建任务…';
    task.snapshot = DownloadSnapshot(
      taskId: task.taskId,
      phase: DownloadPhase.preparing,
      filename: filename,
      destPath: task.destPath,
      downloaded: task.snapshot?.downloaded ?? 0,
      total: current.totalSize ?? task.snapshot?.total ?? 0,
      speedBps: 0,
      etaSecs: null,
      elapsedMs: task.snapshot?.elapsedMs ?? 0,
      sites: current.plan.sites
          .map(
            (s) => SiteProgress(
              id: s.id,
              name: s.name,
              lane: s.lane,
              connections: s.connections,
            ),
          )
          .toList(),
      chunkMap: List<int>.filled(current.plan.chunkCount, 0),
      chunkSize: current.plan.chunkSize,
      sha256: null,
      error: null,
      savedUri: null,
      progress: task.snapshot?.progress ?? 0,
    );
    _safeNotify();

    if (generation == task.runGeneration &&
        preparationSeq == task.preparationSeq &&
        task.pauseRequested) {
      await _pausePreparation(task);
      return _finishRun(task, generation: generation);
    }

    String destPath = task.destPath;
    try {
      final exists = destPath.isEmpty ? false : await File(destPath).exists();
      if (!_preparationCurrent(task, preparationSeq) ||
          generation != task.runGeneration) {
        return _finishRun(task, generation: generation);
      }
      if (destPath.isNotEmpty &&
          !exists &&
          (task.snapshot?.downloaded ?? 0) > 0 &&
          task.autoResume) {
        task.autoResume = false;
        await _failPreparation(
          task,
          '原文件已不存在，无法沿用旧断点；点击重试可重新下载',
          errorStage: 'storage',
        );
        return _finishRun(task, generation: generation);
      }
      if (destPath.isEmpty || !exists) {
        destPath = await _prepareDestination(filename);
      }
    } catch (error) {
      if (!_preparationCurrent(task, preparationSeq) ||
          generation != task.runGeneration) {
        return _finishRun(task, generation: generation);
      }
      await _failPreparation(task, '无法创建下载目录：$error', errorStage: 'storage');
      return _finishRun(task, generation: generation);
    }
    if (generation == task.runGeneration &&
        preparationSeq == task.preparationSeq &&
        task.pauseRequested &&
        !task.cancelRequested) {
      await _pausePreparation(task);
      return _finishRun(task, generation: generation);
    }
    if (!_preparationCurrent(task, preparationSeq) ||
        generation != task.runGeneration) {
      return _finishRun(task, generation: generation);
    }

    task
      ..destPath = destPath
      ..preparationMessage = '正在连接下载源…';
    unawaited(_requestNotificationPermissionOnce());
    task.snapshot = task.snapshot?.copyWith(
      destPath: destPath,
      phase: DownloadPhase.downloading,
    );
    lastFolderUri = settings.androidTreeUri;
    _safeNotify();
    await _upsertJournal(task);
    if (task.cancelRequested || task.deleteRequested) {
      return _finishRun(task, generation: generation);
    }
    if (generation == task.runGeneration &&
        preparationSeq == task.preparationSeq &&
        task.pauseRequested &&
        !task.cancelRequested) {
      await _pausePreparation(task);
      return _finishRun(task, generation: generation);
    }
    if (!_preparationCurrent(task, preparationSeq) ||
        generation != task.runGeneration) {
      return _finishRun(task, generation: generation);
    }

    task.maxConnections = maxConnections;
    task.preparing = false;
    task.prepareMs = prepareWatch.elapsedMilliseconds;
    task.firstFileRequestMs = task.prepareMs;
    task.planReadyMs ??= task.prepareMs;
    void onUpdate(DownloadSnapshot value) {
      if (value.taskId != task.taskId) return;
      if (task.deleteRequested &&
          value.phase != DownloadPhase.cancelled &&
          value.phase != DownloadPhase.failed) {
        return;
      }
      final previousPhase = task.snapshot?.phase;
      task.snapshot = value;
      downloadProgress.value = value;
      final now = DateTime.now();
      final last = task.lastJournalWrite;
      if (last == null || now.difference(last) >= const Duration(seconds: 1)) {
        task.lastJournalWrite = now;
        unawaited(_upsertJournal(task));
      }
      // 300ms 一次的进度心跳不再触发整棵应用的 ChangeNotifier 广播；
      // 只有阶段变化（开始/暂停/校验/完成/失败）才通知外壳与其他页面。
      // 通知栏仍按自己的 1s 节流同步最新快照。
      if (previousPhase != value.phase) {
        _safeNotify();
      } else if (isAndroid) {
        _syncNotification();
      }
    }

    DownloadJob job;
    try {
      final factory = taskJobFactoryOverride;
      job = factory != null
          ? factory(
              taskId: task.taskId,
              parsed: current.parsed,
              report: current,
              destPath: destPath,
              maxConnections: maxConnections,
              verifySha: settings.verifySha,
              onUpdate: onUpdate,
              resumeStore: _resume,
              clientFactory: _taskClientFactory(current.parsed),
            )
          : DownloadJob(
              taskId: task.taskId,
              parsed: current.parsed,
              report: current,
              destPath: destPath,
              maxConnections: maxConnections,
              verifySha: settings.verifySha,
              resumeStore: _resume,
              onUpdate: onUpdate,
              clientFactory: _taskClientFactory(current.parsed),
            );
    } catch (error) {
      await _completeFailedRun(
        task,
        current,
        destPath,
        filename,
        _friendly(error),
      );
      return _finishRun(task, generation: generation);
    }

    task.job = job;
    _rebalanceConnectionQuotas();
    _syncNotification();
    DownloadResult result;
    final running = job.run();
    task.jobFuture = running;
    try {
      result = await running;
    } catch (error) {
      result = DownloadResult(
        success: false,
        cancelled: false,
        error: _friendly(error),
        destPath: destPath,
        filename: filename,
        total: current.totalSize ?? 0,
        elapsedMs: 0,
        averageSpeedBps: 0,
        sites: const [],
      );
    } finally {
      if (generation == task.runGeneration) {
        task.job = null;
        task.jobFuture = null;
        task.finishing = true;
        _rebalanceConnectionQuotas();
      }
    }

    if (generation != task.runGeneration) {
      return _finishRun(task, generation: generation);
    }
    if (task.deleteRequested) {
      // 删除等待方会在本代次结束后重读 result；SHA 隔离路径不能因
      // 提前返回而丢失，否则原目标已改名后会漏删 invalid 文件。
      if (result.isolatedPath != null) task.result = result;
      task.finishing = false;
      return _finishRun(task, generation: generation);
    }

    final networkInterrupted = task.networkInterrupted;
    final userCancelled = result.cancelled && !networkInterrupted;
    var finalPath = destPath;
    String? savedUri;
    var saveNote = result.error;

    if (result.success && isAndroid && settings.androidTreeUri != null) {
      final treeUri = settings.androidTreeUri!;
      final treeName = settings.androidTreeName ?? '已选文件夹';
      final copyCompleter = Completer<void>();
      _copyChain = _copyChain
          .then((_) async {
            if (task.deleteRequested) return;
            _copyTaskId = task.taskId;
            final save = await _copyDownloadedFile(
              srcPath: destPath,
              fileName: filename,
              treeUri: treeUri,
              totalBytes: result.total,
            );
            _copyTaskId = null;
            final saved = save.saved;
            if (saved != null) {
              finalPath = '$treeName/${saved.name}';
              savedUri = saved.uri;
              task.savedUri = saved.uri;
              task.finalPath = finalPath;
              try {
                await File(destPath).delete();
              } catch (_) {}
            } else {
              final note = save.cancelled
                  ? '已取消复制，文件保留在应用目录，可稍后仅重试保存'
                  : '复制到所选文件夹失败，文件已保留；可仅重试保存或更换目录'
                        '${save.error == null ? '' : '：${save.error}'}';
              saveNote = note;
              task.snapshot = task.snapshot?.copyWith(error: note);
              _emitNotice(note);
            }
          })
          .catchError((Object error) {
            saveNote = _friendly(error);
          })
          .whenComplete(copyCompleter.complete);
      await copyCompleter.future;
    }
    final copyPending =
        result.success &&
        isAndroid &&
        settings.androidTreeUri != null &&
        savedUri == null;

    if (task.prepareMs != null || task.firstSourceMs != null) {
      result = DownloadResult(
        success: result.success,
        cancelled: result.cancelled,
        error: result.error,
        destPath: result.destPath,
        filename: result.filename,
        total: result.total,
        elapsedMs: result.elapsedMs,
        sha256: result.sha256,
        expectedSha256: result.expectedSha256,
        averageSpeedBps: result.averageSpeedBps,
        sites: result.sites,
        shaVerified: result.shaVerified,
        shaMismatch: result.shaMismatch,
        verificationSkipped: result.verificationSkipped,
        isolatedPath: result.isolatedPath,
        sourceIds: result.sourceIds,
        storageCheck: result.storageCheck,
        rangeResumeUnsupported: result.rangeResumeUnsupported,
        metrics: {
          ...result.metrics,
          if (task.prepareMs != null) 'prepareMs': task.prepareMs,
          if (task.firstSourceMs != null) 'firstSourceMs': task.firstSourceMs,
          if (task.planReadyMs != null) 'planReadyMs': task.planReadyMs,
          if (task.firstFileRequestMs != null)
            'firstFileRequestMs': task.firstFileRequestMs,
        },
      );
    }

    task
      ..result = result
      ..finalPath = finalPath
      ..savedUri = savedUri
      ..folderUri = settings.androidTreeUri
      ..saveNote = saveNote
      ..copyPending = copyPending
      ..finishedAt = DateTime.now();

    if (networkInterrupted) {
      saveNote = '网络已切换，下载已安全停止并保留断点；将按网络设置自动恢复';
      task.snapshot = task.snapshot?.copyWith(
        phase: DownloadPhase.failed,
        error: saveNote,
      );
    }

    final completed = result.success;
    final status = networkInterrupted
        ? 'failed'
        : userCancelled
        ? 'cancelled'
        : completed
        ? 'completed'
        : 'failed';
    final entry = HistoryEntry(
      taskId: task.taskId,
      filename: filename,
      url: current.parsed.normalized,
      destPath: finalPath,
      savedUri: savedUri,
      folderUri: settings.androidTreeUri,
      total: result.total,
      downloaded: result.success
          ? result.total
          : (task.snapshot?.downloaded ?? 0),
      speedBps: result.averageSpeedBps,
      sha256: result.sha256,
      status: status,
      createdAt: task.createdAt,
      finishedAt: task.finishedAt,
      error: userCancelled ? null : saveNote,
      copyPending: copyPending,
      isolatedPath: result.isolatedPath,
      metrics: result.metrics,
    );
    _upsertHistory(entry);

    task.snapshot = task.snapshot?.copyWith(
      phase: networkInterrupted
          ? DownloadPhase.failed
          : userCancelled
          ? DownloadPhase.cancelled
          : completed
          ? DownloadPhase.completed
          : DownloadPhase.failed,
      destPath: finalPath,
      savedUri: savedUri,
      error: userCancelled ? null : saveNote,
      shaVerified: result.shaVerified,
    );
    task.finishing = false;

    if (networkInterrupted) {
      task
        ..queued = true
        ..autoResume = true
        ..networkInterrupted = false;
    } else if (userCancelled) {
      task.queued = false;
      _emitNotice('下载已取消，未完成的分片已保留，可继续或删除');
    } else if (completed && copyPending) {
      _emitNotice(saveNote ?? '文件已下载，但尚未保存到所选文件夹');
    } else if (completed) {
      _emitNotice(
        '下载完成：$filename · ${humanBytes(result.total)}，'
        '${humanSpeed(result.averageSpeedBps)}',
      );
    } else {
      _emitNotice(result.error ?? '下载失败');
    }
    await _upsertJournal(task, generation: generation);
    _safeNotify();
    await refreshIncompleteTasks();
    _finishRun(task, generation: generation);
  }

  Future<void> _pausePreparation(DownloadTaskSession task) async {
    task
      ..pauseRequested = false
      ..preparing = false
      ..probing = false
      ..queued = false
      ..probeMessage = '';
    task.probeCancelToken?.cancel();
    task.snapshot = (task.snapshot ?? _preparingSnapshot(task)).copyWith(
      phase: DownloadPhase.paused,
      error: '准备已暂停；继续时会重新检查下载源和断点',
    );
    await _upsertJournal(task);
    _safeNotify();
  }

  bool _preparationCurrent(DownloadTaskSession task, int seq) =>
      !_disposed &&
      !task.deleteRequested &&
      seq == task.preparationSeq &&
      !task.cancelRequested;

  Future<void> _completeFailedRun(
    DownloadTaskSession task,
    ProbeReport report,
    String path,
    String filename,
    String message,
  ) async {
    task.snapshot = (task.snapshot ?? _preparingSnapshot(task)).copyWith(
      phase: DownloadPhase.failed,
      destPath: path,
      error: message,
    );
    task.finishing = false;
    final entry = HistoryEntry(
      taskId: task.taskId,
      filename: filename,
      url: report.parsed.normalized,
      destPath: path,
      folderUri: settings.androidTreeUri,
      total: report.totalSize ?? 0,
      downloaded: task.snapshot?.downloaded ?? 0,
      speedBps: 0,
      status: 'failed',
      createdAt: task.createdAt,
      finishedAt: DateTime.now(),
      error: message,
    );
    _upsertHistory(entry);
    _emitNotice(message);
    await _upsertJournal(task, generation: task.runGeneration);
  }

  void _upsertHistory(HistoryEntry entry) {
    final index = history.indexWhere((item) => item.taskId == entry.taskId);
    if (index >= 0) {
      history[index] = entry;
    } else {
      history.insert(0, entry);
    }
    final seen = <String>{};
    history = history
        .where((item) => item.taskId.isEmpty || seen.add(item.taskId))
        .toList();
    if (history.length > AppStore.historyLimit) {
      history = history.sublist(0, AppStore.historyLimit);
    }
    unawaited(_store.saveHistory(history));
  }

  List<HistoryEntry> _uniqueHistory(List<HistoryEntry> entries) {
    final seen = <String>{};
    return entries
        .where((entry) => entry.taskId.isEmpty || seen.add(entry.taskId))
        .toList();
  }

  void _finishRun(DownloadTaskSession task, {required int generation}) {
    final current = generation == task.runGeneration;
    if (current) {
      task
        ..preparing = false
        ..probing = false
        ..probeMessage = ''
        ..finishing = false
        ..job = null
        ..jobFuture = null;
    }
    final completer = task._runCompleters.remove(generation);
    task.activeRunGenerations.remove(generation);
    if (current) task.doneCompleter = null;
    if (completer != null && !completer.isCompleted) completer.complete();
    _rebalanceConnectionQuotas();
    _safeNotify();
    unawaited(refreshIncompleteTasks());
    unawaited(_scheduleQueuedAndRecovery());
  }

  Future<void> _failPreparation(
    DownloadTaskSession task,
    String message, {
    String errorStage = 'probe',
  }) async {
    task
      ..preparing = false
      ..probing = false
      ..probeMessage = ''
      ..queued = false
      ..finishing = false
      ..lastErrorStage = errorStage;
    task.snapshot = (task.snapshot ?? _preparingSnapshot(task)).copyWith(
      phase: DownloadPhase.failed,
      error: message,
    );
    _emitNotice(message);
    await _upsertJournal(task);
    _rebalanceConnectionQuotas();
    _safeNotify();
    await refreshIncompleteTasks();
  }

  Future<String> _prepareDestination(String filename) async {
    String root;
    if (isAndroid) {
      root = _androidInternalDir ?? settings.androidTreeUri ?? '';
      if (root.isEmpty) {
        final docs = await getApplicationDocumentsDirectory();
        root = docs.path;
      }
      await Directory(root).create(recursive: true);
      return '$root${Platform.pathSeparator}$filename';
    }
    root = settings.downloadDir ?? '';
    if (root.isEmpty) {
      root = await NativeBridge.defaultDownloadDir() ?? '';
    }
    if (root.isEmpty) {
      root = (await getApplicationDocumentsDirectory()).path;
      settings.downloadDir = root;
      unawaited(_store.saveSettings(settings));
    }
    await Directory(root).create(recursive: true);
    final base = filename;
    final dot = base.lastIndexOf('.');
    var candidate = '$root${Platform.pathSeparator}$base';
    if (await _hasResume(candidate)) {
      return candidate;
    }
    var counter = 1;
    while (await File(candidate).exists()) {
      final name = dot > 0
          ? '${base.substring(0, dot)} ($counter)${base.substring(dot)}'
          : '$base ($counter)';
      candidate = '$root${Platform.pathSeparator}$name';
      counter++;
    }
    return candidate;
  }

  /// 目标路径上是否已有可续传状态：注册表实现查键，文件实现查 `.octopart`。
  Future<bool> _hasResume(String destPath) async {
    return await _resume.load(destPath) != null;
  }

  DownloadTaskSession? _enqueue(
    String url, {
    ParsedUrl? parsed,
    bool notify = true,
    bool select = false,
  }) {
    final trimmed = url.trim();
    if (trimmed.isEmpty) return null;
    final existing = _tasks
        .where((task) => task.queued && task.inputUrl == trimmed)
        .firstOrNull;
    if (existing != null) {
      if (notify) _emitNotice('该链接已在下载队列中');
      return existing;
    }
    final task = _createTask(trimmed, parsed: parsed, select: select);
    task
      ..queued = true
      ..snapshot = task.snapshot?.copyWith(
        phase: DownloadPhase.paused,
        error: '等待下载槽',
      );
    unawaited(_upsertJournal(task));
    unawaited(_persistQueue());
    if (notify) {
      _emitNotice('已加入下载队列（第 ${queueTasks.length} 个）');
    }
    unawaited(_scheduleQueuedAndRecovery());
    return task;
  }

  Future<void> cancelQueued(int index) async {
    final queue = queueTasks;
    if (index < 0 || index >= queue.length) return;
    final task = queue[index];
    task.dismissed = true;
    _tasks.remove(task);
    await _removeJournal(task.taskId, task: task);
    await _persistQueue();
    _emitNotice('已移出队列：${_basename(task.inputUrl)}');
    _safeNotify();
  }

  Future<void> clearQueue() async {
    final queue = queueTasks;
    if (queue.isEmpty) return;
    for (final task in queue) {
      task.dismissed = true;
      _tasks.remove(task);
      await _removeJournal(task.taskId, task: task);
    }
    await _persistQueue();
    _emitNotice('下载队列已清空');
    _safeNotify();
  }

  Future<void> moveQueued(String taskId, int delta) async {
    final queue = [...queueTasks];
    final index = queue.indexWhere((task) => task.taskId == taskId);
    final target = index + delta;
    if (index < 0 || target < 0 || target >= queue.length) return;
    final moved = queue.removeAt(index);
    queue.insert(target, moved);
    final iterator = queue.iterator;
    for (var i = 0; i < _tasks.length; i++) {
      if (_tasks[i].queued) {
        iterator.moveNext();
        _tasks[i] = iterator.current;
      }
    }
    await _persistQueue();
    _safeNotify();
  }

  Future<void> moveTaskUp(String taskId) => moveQueued(taskId, -1);
  Future<void> moveTaskDown(String taskId) => moveQueued(taskId, 1);

  Future<void> reorderQueued(int oldIndex, int newIndex) async {
    final queue = [...queueTasks];
    if (oldIndex < 0 || oldIndex >= queue.length) return;
    final moved = queue.removeAt(oldIndex);
    // ReorderableListView.onReorderItem 传入的 newIndex 已经按移除后的列表
    // 调整过，对应插入位置 0..queue.length。
    final target = newIndex.clamp(0, queue.length);
    if (target == oldIndex) {
      queue.insert(oldIndex, moved);
      return;
    }
    queue.insert(target, moved);
    final iterator = queue.iterator;
    for (var i = 0; i < _tasks.length; i++) {
      if (_tasks[i].queued) {
        iterator.moveNext();
        _tasks[i] = iterator.current;
      }
    }
    await _persistQueue();
    _safeNotify();
  }

  Future<void> pauseAllTasks() async {
    _allPaused = true;
    for (final task in _tasks) {
      if (task.deleteRequested) continue;
      if (task.job != null) {
        task.job?.pause();
      } else if (task.preparing) {
        task.pauseRequested = true;
        task.probeCancelToken?.cancel();
        task.probeSeq += 1;
      }
      if (task.queued ||
          task.waitingForNetwork ||
          task.awaitingNetworkConfirmation ||
          _startingTaskIds.contains(task.taskId)) {
        task
          ..queued = false
          ..queuePaused = true
          ..waitingForNetwork = false
          ..awaitingNetworkConfirmation = false;
        task.snapshot = (task.snapshot ?? _preparingSnapshot(task)).copyWith(
          phase: DownloadPhase.paused,
        );
      }
      await _upsertJournal(task);
    }
    _rebalanceConnectionQuotas();
    _emitNotice('已暂停全部任务；当前分片会安全保留');
    _safeNotify();
  }

  Future<void> resumeAllTasks() async {
    _allPaused = false;
    for (final task in _tasks.toList()) {
      if (task.deleteRequested) continue;
      if (task.job != null && task.snapshot?.phase == DownloadPhase.paused) {
        task.job?.resume();
      } else if (task.job == null &&
          !task.preparing &&
          (task.snapshot?.phase == DownloadPhase.paused || task.queued)) {
        task
          ..queued = true
          ..queuePaused = false
          ..manualStartRequested = true
          ..cancelRequested = false
          ..pauseRequested = false
          ..deleteRequested = false
          ..recoveredFromJournal = false
          ..autoStartQueued = false;
        await _upsertJournal(task);
        await _tryStartTask(task, automatic: false, userRetry: true);
        continue;
      }
      await _upsertJournal(task);
    }
    _rebalanceConnectionQuotas();
    _safeNotify();
    await _scheduleQueuedAndRecovery();
  }

  Future<void> pauseTask(String taskId) async {
    final task = _taskById(taskId);
    if (task == null) return;
    if (task.job != null) {
      task.job?.pause();
    } else if (task.preparing) {
      task.pauseRequested = true;
      task.probeCancelToken?.cancel();
      task.probeSeq += 1;
    } else if (task.queued ||
        task.waitingForNetwork ||
        task.awaitingNetworkConfirmation ||
        _startingTaskIds.contains(taskId)) {
      task
        ..queued = false
        ..queuePaused = true
        ..waitingForNetwork = false
        ..awaitingNetworkConfirmation = false
        ..snapshot = (task.snapshot ?? _preparingSnapshot(task)).copyWith(
          phase: DownloadPhase.paused,
        );
    }
    await _upsertJournal(task);
    _rebalanceConnectionQuotas();
    _safeNotify();
  }

  Future<void> resumeTask(String taskId) async {
    final task = _taskById(taskId);
    if (task == null || task.deleteRequested || task.probing) return;
    if (!task.queuePaused &&
        (task.awaitingNetworkConfirmation || task.waitingForNetwork)) {
      task
        ..queuePaused = false
        ..manualStartRequested = true
        ..cancelRequested = false
        ..deleteRequested = false
        ..recoveredFromJournal = false
        ..autoStartQueued = false
        ..lastErrorStage = null;
      await _tryStartTask(task, automatic: false, userRetry: true);
      return;
    }
    if (task.job != null && task.snapshot?.phase == DownloadPhase.paused) {
      task.job?.resume();
    } else if (task.job == null && !task.preparing) {
      task
        ..queued = true
        ..queuePaused = false
        ..manualStartRequested = true
        ..cancelRequested = false
        ..pauseRequested = false
        ..deleteRequested = false
        ..autoResume = false
        ..recoveredFromJournal = false
        ..autoStartQueued = false
        ..networkInterrupted = false
        ..lastErrorStage = null
        ..snapshot = (task.snapshot ?? _preparingSnapshot(task)).copyWith(
          phase: DownloadPhase.paused,
          error: null,
        );
      await _persistQueue();
      await _scheduleQueuedAndRecovery();
    }
    _rebalanceConnectionQuotas();
    _safeNotify();
  }

  Future<void> cancelTask(String taskId) async {
    final task = _taskById(taskId);
    if (task == null || task.deleteRequested) return;
    task
      ..cancelRequested = true
      ..queued = false
      ..queuePaused = false
      ..manualStartRequested = false
      ..waitingForNetwork = false
      ..awaitingNetworkConfirmation = false;
    if (task.job != null) {
      task.job?.cancel();
    } else if (task.preparing ||
        task.probing ||
        task.activeRunGenerations.isNotEmpty) {
      task.preparationSeq += 1;
      task.probeSeq += 1;
      task.probeCancelToken?.cancel();
      task.pauseRequested = false;
      task.preparing = false;
      task.probing = false;
      task.probeMessage = '';
      task.snapshot = task.snapshot?.copyWith(
        phase: DownloadPhase.cancelled,
        error: '已取消准备，未开始写入文件',
      );
      await _upsertJournal(task);
      // 旧 _runTask 会在日志等待结束后自行退出并完成对应 generation；
      // 不能在这里无代次地清理，否则快速重试会被旧流程误结束。
    } else {
      task.snapshot = task.snapshot?.copyWith(
        phase: DownloadPhase.cancelled,
        error: '已取消；已有断点保留，可继续下载',
      );
      await _upsertJournal(task);
      _safeNotify();
    }
  }

  bool _mayBenefitFromIpFallback(String? error) {
    if (error == null) return false;
    final text = error.toLowerCase();
    return text.contains('dns') ||
        text.contains('host') ||
        text.contains('socket') ||
        text.contains('connection') ||
        text.contains('连接') ||
        text.contains('超时') ||
        text.contains('停滞') ||
        text.contains('网络') ||
        text.contains('tls') ||
        text.contains('handshake');
  }

  Future<void> retryTask(
    String taskId, {
    bool prepareIpFallback = false,
  }) async {
    final task = _taskById(taskId);
    if (task == null ||
        task.job != null ||
        task.preparing ||
        task.probing ||
        task.finishing) {
      // 探测有自己的取消令牌和代次。此时启动 _runTask 会递增 probeSeq、
      // 取消当前探测，并可能丢掉本轮 IP 恢复意图；UI 同步禁用冲突操作。
      return;
    }
    final shouldPrepareIp =
        task.parsed != null &&
        (prepareIpFallback ||
            (!task.ipFallbackAttempted &&
                task.snapshot?.phase == DownloadPhase.failed &&
                _mayBenefitFromIpFallback(task.snapshot?.error)));
    if (shouldPrepareIp) {
      task.ipFallbackAttempted = true;
      await _prepareIpFallback(task.parsed!);
      // 旧报告没有包含刚准备好的 IP 候选；使它失效，下一次 _runTask
      // 会把 IP 源加入统一探测、身份校验和连接计划。
      task.report = null;
      task.reportUrl = null;
      task.useIpCandidatesOnNextProbe = true;
    }
    if (task.destPath.isNotEmpty && !await File(task.destPath).exists()) {
      task.snapshot = task.snapshot?.copyWith(downloaded: 0, progress: 0);
    }
    task
      ..cancelRequested = false
      ..pauseRequested = false
      ..networkInterrupted = false
      ..autoResume = false
      ..recoveredFromJournal = false
      ..autoStartQueued = false
      ..allowMetered = false
      ..lastErrorStage = null
      ..queued = true
      ..snapshot = (task.snapshot ?? _preparingSnapshot(task)).copyWith(
        phase: DownloadPhase.paused,
        error: null,
      );
    await _upsertJournal(task);
    await _scheduleQueuedAndRecovery();
  }

  /// 只把任务卡片移出列表；已产生的历史记录和磁盘文件保持不变。
  Future<void> dismissTask(String taskId) async {
    final task = _taskById(taskId);
    if (task == null || task.isRunning) return;
    task.dismissed = true;
    _tasks.remove(task);
    if (selectedTaskId == taskId) {
      selectedTaskId = _tasks.firstOrNull?.taskId;
    }
    await _removeJournal(taskId, task: task);
    _safeNotify();
  }

  Future<void> refreshIncompleteTasks() async {
    final roots = <String>{};
    if (isAndroid) {
      final dir = _androidInternalDir;
      if (dir != null && dir.isNotEmpty) roots.add(dir);
    } else {
      final dir = settings.downloadDir;
      if (dir != null && dir.isNotEmpty) roots.add(dir);
    }
    final tasks = <IncompleteTask>[];
    // Windows 上状态在注册表里，直接枚举所有 `resume.*` 键；
    // 其他平台仍旧扫下载目录里的 `.octopart` 文件。
    final records = _registryResume
        ? await _resume.listIncomplete()
        : <ResumeRecord>[
            for (final root in roots)
              ...await _resume.listIncomplete(root: root),
          ];
    for (final record in records) {
      try {
        if (_tasks.any((task) => _samePath(task.destPath, record.destPath))) {
          // 当前会话（包括刚删除后正在刷新列表的任务）由任务区单独展示。
          continue;
        }
        final json = record.payload;
        final url = json['url'] as String?;
        final total = json['total'] as int? ?? 0;
        final chunkSize = json['chunkSize'] as int? ?? 0;
        final chunkCount = json['chunkCount'] as int? ?? 0;
        final completed = (json['completed'] as List<dynamic>? ?? [])
            .map((e) => (e as num).toInt())
            .toList();
        if (url == null || url.isEmpty || total <= 0) continue;
        final destPath = record.destPath;
        // 下载过程中的临时状态文件也属于未完成任务，但当前任务单独展示。
        tasks.add(
          IncompleteTask(
            url: url,
            destPath: destPath,
            filename: _basename(destPath),
            total: total,
            downloaded: _completedBytes(completed, chunkSize, total),
            chunkCount: chunkCount,
            completedChunks: completed.length,
          ),
        );
      } catch (_) {}
    }
    tasks.sort((a, b) => a.filename.compareTo(b.filename));
    incompleteTasks = tasks;
    _safeNotify();
  }

  int _completedBytes(List<int> indexes, int chunkSize, int total) {
    if (chunkSize <= 0) return 0;
    var sum = 0;
    for (final index in indexes) {
      final start = index * chunkSize;
      if (start >= total) continue;
      sum += math.min(chunkSize, total - start);
    }
    return sum;
  }

  Future<void> resumeIncomplete(IncompleteTask incomplete) async {
    var task = _tasks
        .where((item) => _samePath(item.destPath, incomplete.destPath))
        .firstOrNull;
    if (task == null) {
      task = _createTask(incomplete.url, select: true);
      task
        ..destPath = incomplete.destPath
        ..autoResume = true
        ..snapshot = (task.snapshot ?? _preparingSnapshot(task)).copyWith(
          destPath: incomplete.destPath,
          downloaded: incomplete.downloaded,
          total: incomplete.total,
          progress: incomplete.progress,
          phase: DownloadPhase.paused,
        );
    }
    urlInput = incomplete.url;
    selectedTaskId = task.taskId;
    task
      ..queued = true
      ..lastErrorStage = null;
    await _upsertJournal(task);
    _safeNotify();
    await _scheduleQueuedAndRecovery();
  }

  /// Windows 使用系统回收站；其他桌面/移动平台为永久删除。SAF 删除另行
  /// 通过授权适配器执行，未接入时明确失败而不是假装成功。
  bool get supportsRecycleBin => !kIsWeb && Platform.isWindows;
  bool get supportsUndoDelete => supportsRecycleBin;

  Future<bool> _defaultFileDeleter(String path) async {
    if (!kIsWeb && Platform.isWindows) {
      try {
        final recycled = await DesktopWindow.moveToRecyclingBin(path);
        if (recycled) return true;
        return false;
      } on MissingPluginException {
        // 单元测试、非标准宿主或旧版 runner 没有该通道；这里没有真实
        // Windows Shell 可执行删除，回退 dart:io 仅用于这些环境。
        // 正式 runner 的通道一旦返回 false 或 delete_failed，绝不静默
        // 降级为永久删除。
      } on PlatformException {
        return false;
      } catch (_) {
        return false;
      }
    }
    try {
      await File(path).delete();
      return true;
    } catch (_) {
      return false;
    }
  }

  /// SAF 或内容 URI 删除可由平台适配层注入；未注入时明确报不支持。
  Future<bool> Function(HistoryEntry entry)? savedFileDeleterOverride;

  Future<bool> _defaultSavedFileDeleter(HistoryEntry entry) async {
    final uri = entry.savedUri;
    if (uri == null || !uri.startsWith('content://')) return false;
    try {
      return await NativeBridge.deleteSavedDocument(uri);
    } catch (_) {
      return false;
    }
  }

  Future<void> _waitForTaskToStop(DownloadTaskSession task) async {
    final stopped = task.doneFuture;
    task
      ..deleteRequested = true
      ..cancelRequested = true
      ..queued = false
      ..queuePaused = false
      ..manualStartRequested = false
      ..waitingForNetwork = false
      ..awaitingNetworkConfirmation = false;
    task.preparationSeq += 1;
    task.probeSeq += 1;
    task.probeCancelToken?.cancel();
    task.job?.cancel();
    try {
      await stopped.timeout(const Duration(seconds: 20));
    } catch (_) {
      // 超时后仍不删除：句柄可能未释放，按占用失败处理。
    }
    if (task.activeRunGenerations.isEmpty) {
      task
        ..preparing = false
        ..probing = false
        ..finishing = false
        ..legacyRunning = false;
    }
  }

  Future<TaskDeleteResult> deleteTaskFiles(
    String taskId, {
    bool removeHistoryEntry = true,
  }) async {
    final task = _taskById(taskId);
    if (task == null) {
      return const TaskDeleteResult(success: false, message: '任务已不存在');
    }
    await _waitForTaskToStop(task);
    var saveFuture = task.folderSaveFuture;
    while (true) {
      await saveFuture;
      // 保存可能在完成前更新 URI；等待期间不允许新的保存提交。
      final next = task.folderSaveFuture;
      if (identical(next, saveFuture)) break;
      saveFuture = next;
    }
    if (task.job != null ||
        task.activeRunGenerations.isNotEmpty ||
        task.preparing ||
        task.finishing) {
      task.deleteRequested = false;
      const message = '下载尚未完全停止，文件可能被占用；请稍后重试删除';
      _emitNotice(message);
      return const TaskDeleteResult(success: false, message: message);
    }

    final historyEntry = history
        .where((entry) => entry.taskId == taskId)
        .firstOrNull;
    final paths = <String>{
      if (task.destPath.isNotEmpty) task.destPath,
      if ((task.snapshot?.destPath ?? '').isNotEmpty) task.snapshot!.destPath,
      if ((task.finalPath ?? '').isNotEmpty) task.finalPath!,
      if ((task.result?.destPath ?? '').isNotEmpty) task.result!.destPath,
      if ((historyEntry?.destPath ?? '').isNotEmpty) historyEntry!.destPath,
    };
    for (final isolated in [
      task.result?.isolatedPath,
      historyEntry?.isolatedPath,
    ]) {
      if (_isGeneratedIsolatedPath(isolated, paths)) paths.add(isolated!);
    }
    final savedUris = <String>{
      ...task.pendingSavedUris,
      if (task.savedUri?.isNotEmpty == true) task.savedUri!,
      if (task.snapshot?.savedUri?.isNotEmpty == true) task.snapshot!.savedUri!,
      if (historyEntry?.savedUri?.isNotEmpty == true) historyEntry!.savedUri!,
    };
    final savedDestPaths = <String>{
      if (task.savedUri?.isNotEmpty == true &&
          task.finalPath?.isNotEmpty == true)
        task.finalPath!,
      if (task.snapshot?.savedUri?.isNotEmpty == true &&
          task.snapshot!.destPath.isNotEmpty)
        task.snapshot!.destPath,
      if (historyEntry?.savedUri?.isNotEmpty == true &&
          historyEntry!.destPath.isNotEmpty)
        historyEntry.destPath,
    };

    var fileMissing = false;
    for (final path in paths) {
      if (savedUris.isNotEmpty &&
          savedDestPaths.any((saved) => _samePath(path, saved))) {
        continue;
      }
      final file = File(path);
      if (!await file.exists()) {
        fileMissing = true;
        continue;
      }
      final deleter = fileDeleterOverride ?? _defaultFileDeleter;
      var deleted = false;
      try {
        deleted = await deleter(path);
      } catch (_) {
        deleted = false;
      }
      if (!deleted || await file.exists()) {
        task.deleteRequested = false;
        task.snapshot = task.snapshot?.copyWith(
          phase: DownloadPhase.cancelled,
          error: '文件被占用或删除失败；任务、断点和历史均已保留，请关闭占用后重试',
        );
        const message = '文件被占用或删除失败，未显示为删除成功；请关闭占用后重试';
        _emitNotice(message);
        _safeNotify();
        return const TaskDeleteResult(success: false, message: message);
      }
      await _resume.remove(path);
    }

    if (isAndroid && savedUris.isNotEmpty) {
      for (final uri in savedUris) {
        final entry = HistoryEntry(
          taskId: task.taskId,
          filename: task.snapshot?.filename ?? '下载文件',
          url: task.parsed?.normalized ?? task.inputUrl,
          destPath: task.finalPath ?? task.destPath,
          savedUri: uri,
          folderUri: task.folderUri ?? historyEntry?.folderUri,
          total: task.snapshot?.total ?? 0,
          downloaded: task.snapshot?.downloaded ?? 0,
          speedBps: 0,
          status: 'completed',
          createdAt: task.createdAt,
        );
        final deleted =
            await (savedFileDeleterOverride ?? _defaultSavedFileDeleter)(entry);
        if (!deleted) {
          task.pendingSavedUris.add(uri);
          task.deleteRequested = false;
          const message = 'SAF 文件删除失败，任务与记录已保留；可稍后重试删除';
          _emitNotice(message);
          return const TaskDeleteResult(success: false, message: message);
        }
        task.pendingSavedUris.remove(uri);
      }
    }

    for (final path in paths) {
      await _resume.remove(path);
    }
    await task.journalWriteChain;
    task.dismissed = true;
    _tasks.remove(task);
    if (selectedTaskId == taskId) {
      selectedTaskId = _tasks.firstOrNull?.taskId;
    }
    incompleteTasks = incompleteTasks
        .where((item) => !paths.any((p) => _samePath(p, item.destPath)))
        .toList();
    if (removeHistoryEntry) {
      history.removeWhere((entry) => entry.taskId == taskId);
      unawaited(_store.saveHistory(history));
    }
    await _removeJournal(taskId, task: task);
    await _persistQueue();
    await refreshIncompleteTasks();
    unawaited(_scheduleQueuedAndRecovery());
    final message = fileMissing
        ? '文件已不存在；已清理任务、历史关联与断点记录'
        : supportsRecycleBin
        ? '文件已移入回收站；任务与断点记录已清理'
        : '已永久删除文件、任务与断点记录';
    _emitNotice(message);
    _safeNotify();
    return TaskDeleteResult(
      success: true,
      message: message,
      fileMissing: fileMissing,
    );
  }

  /// 删掉一个未完成任务；若它有活动会话，复用同一套“先停后删”。
  Future<TaskDeleteResult> deleteIncomplete(IncompleteTask task) async {
    final session = _tasks
        .where((item) => _samePath(item.destPath, task.destPath))
        .firstOrNull;
    if (session != null) return deleteTaskFiles(session.taskId);

    final file = File(task.destPath);
    if (await file.exists()) {
      var deleted = false;
      try {
        deleted = await (fileDeleterOverride ?? _defaultFileDeleter)(
          task.destPath,
        );
      } catch (_) {
        deleted = false;
      }
      if (!deleted || await file.exists()) {
        const message = '文件被占用或删除失败，未清理断点；请关闭占用后重试';
        _emitNotice(message);
        return const TaskDeleteResult(success: false, message: message);
      }
    }
    await _resume.remove(task.destPath);
    history.removeWhere((entry) => _samePath(entry.destPath, task.destPath));
    unawaited(_store.saveHistory(history));
    final records = (await (await _ensureJournal()).load())
        .where((record) => _samePath(record.destPath, task.destPath))
        .toList();
    for (final record in records) {
      await _removeJournal(record.taskId);
    }
    await refreshIncompleteTasks();
    final message = supportsRecycleBin
        ? '未完成文件已移入回收站，断点记录已清理'
        : '已永久删除未完成文件与断点记录';
    _emitNotice(message);
    return TaskDeleteResult(success: true, message: message);
  }

  /// 兼容旧调用：删除选中任务的文件、断点和任务记录。
  Future<TaskDeleteResult> discardCurrentTask() async {
    final task = selectedTask;
    if (task == null) {
      return const TaskDeleteResult(success: true, message: '没有可删除的任务');
    }
    return deleteTaskFiles(task.taskId);
  }

  bool _samePath(String a, String b) {
    if (a.isEmpty || b.isEmpty) return false;
    if (a == b) return true;
    return a.replaceAll('/', '\\').toLowerCase() ==
        b.replaceAll('/', '\\').toLowerCase();
  }

  bool _isGeneratedIsolatedPath(String? candidate, Iterable<String> parents) {
    if (candidate == null ||
        candidate.isEmpty ||
        candidate.startsWith('content://')) {
      return false;
    }
    final normalized = candidate.replaceAll('/', r'\');
    final base = normalized.split(r'\').last;
    if (!RegExp(r'\.invalid-\d+-[a-fA-F0-9]{12}$').hasMatch(base)) {
      return false;
    }
    final original = base.replaceFirst(
      RegExp(r'\.invalid-\d+-[a-fA-F0-9]{12}$'),
      '',
    );
    return parents.any((parent) {
      if (parent.isEmpty || parent.startsWith('content://')) return false;
      final parentBase = parent.replaceAll('/', r'\').split(r'\').last;
      return parentBase == original &&
          _samePath(
            candidate.substring(0, candidate.length - base.length),
            parent.substring(0, parent.length - parentBase.length),
          );
    });
  }

  Future<void> deleteCurrentPartial() async {
    await discardCurrentTask();
  }

  Future<TaskDeleteResult> deleteHistoryEntryFile(HistoryEntry entry) async {
    final session = _tasks
        .where(
          (task) =>
              task.taskId == entry.taskId ||
              _samePath(task.destPath, entry.destPath),
        )
        .firstOrNull;
    if (session != null) return deleteTaskFiles(session.taskId);
    _deletingHistoryTaskIds.add(entry.taskId);
    try {
      await _copyChain;
      entry =
          history.where((item) => item.taskId == entry.taskId).firstOrNull ??
          entry;

      if (isAndroid &&
          (entry.savedUri != null || entry.destPath.startsWith('content://'))) {
        final deleter = savedFileDeleterOverride ?? _defaultSavedFileDeleter;
        if (!await deleter(entry)) {
          return const TaskDeleteResult(success: false, message: 'SAF 删除失败');
        }
      } else if (entry.destPath.isNotEmpty &&
          !entry.destPath.startsWith('content://')) {
        final isolated =
            _isGeneratedIsolatedPath(entry.isolatedPath, [entry.destPath])
            ? entry.isolatedPath!
            : null;
        for (final path in {entry.destPath, ?isolated}) {
          final file = File(path);
          if (await file.exists()) {
            final deleted = await (fileDeleterOverride ?? _defaultFileDeleter)(
              path,
            );
            if (!deleted || await file.exists()) {
              const message = '文件被占用或删除失败，历史记录已保留';
              _emitNotice(message);
              return const TaskDeleteResult(success: false, message: message);
            }
          }
          await _resume.remove(path);
        }
      }
      await deleteHistoryEntry(entry);
      await _removeJournal(entry.taskId);
      const message = '文件已删除，历史记录与断点关联已清理';
      _emitNotice(message);
      return const TaskDeleteResult(success: true, message: message);
    } finally {
      _deletingHistoryTaskIds.remove(entry.taskId);
    }
  }

  Future<void> cancelFolderCopy() async {
    if (!isAndroid || !copyingToFolder) return;
    _copyCancelled = true;
    await NativeBridge.cancelFolderCopy();
  }

  Future<_FolderCopyResult> _copyDownloadedFile({
    required String srcPath,
    required String fileName,
    required String treeUri,
    int totalBytes = 0,
  }) async {
    unawaited(_requestNotificationPermissionOnce());
    _copyCancelled = false;
    _copyDone = 0;
    _copyTotal = totalBytes > 0 ? totalBytes : (snapshot?.total ?? 0);
    _notificationTask = DownloadSnapshot(
      taskId: fileName,
      phase: DownloadPhase.completed,
      filename: fileName,
      destPath: srcPath,
      downloaded: _copyTotal,
      total: _copyTotal,
      speedBps: 0,
      etaSecs: null,
      elapsedMs: 0,
      sites: const [],
      chunkMap: const [],
      chunkSize: 0,
      sha256: null,
      error: null,
      savedUri: null,
      progress: 1,
    );
    copyingToFolder = true;
    copyProgress = 0;
    _safeNotify();
    try {
      if (saveToTreeOverride == null && _copyTotal > 0) {
        final available = await NativeBridge.availableTreeBytes(treeUri);
        if (available != null && available < _copyTotal) {
          return _FolderCopyResult(
            error:
                '所选文件夹所在存储空间不足：需要 ${_formatBytes(_copyTotal)}，'
                '可用 ${_formatBytes(available)}',
          );
        }
      }
      final save = saveToTreeOverride ?? NativeBridge.saveToTree;
      final saved = await save(
        srcPath: srcPath,
        treeUri: treeUri,
        fileName: fileName,
      );
      if (saved != null) return _FolderCopyResult(saved: saved);
      return _FolderCopyResult(cancelled: _copyCancelled);
    } on SaveToTreeException catch (error) {
      return _FolderCopyResult(error: error.message);
    } catch (error) {
      return _FolderCopyResult(error: _friendly(error));
    } finally {
      copyingToFolder = false;
      copyProgress = 0;
      _copyDone = 0;
      _copyTotal = 0;
      _safeNotify();
    }
  }

  static String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    final kb = bytes / 1024;
    if (kb < 1024) return '${kb.toStringAsFixed(1)} KB';
    final mb = kb / 1024;
    if (mb < 1024) return '${mb.toStringAsFixed(1)} MB';
    return '${(mb / 1024).toStringAsFixed(2)} GB';
  }

  /// 已下载文件不重新联网，只重新复制到 SAF。适用于授权暂时失效、
  /// 存储空间不足、用户取消复制或更换目录后的恢复。
  Future<bool> retryHistorySave(
    HistoryEntry entry, {
    bool chooseDirectory = false,
  }) {
    final session = _tasks
        .where((task) => task.taskId == entry.taskId)
        .firstOrNull;
    if (session?.deleteRequested == true ||
        _deletingHistoryTaskIds.contains(entry.taskId)) {
      return Future.value(false);
    }
    final saveCompleter = Completer<void>();
    if (session != null) session.folderSaveFuture = saveCompleter.future;
    final operation = _copyChain.then((_) async {
      try {
        return await _retryHistorySave(entry, chooseDirectory: chooseDirectory);
      } finally {
        if (!saveCompleter.isCompleted) saveCompleter.complete();
      }
    });
    _copyChain = operation.then<void>((_) {}, onError: (_) {});
    return operation;
  }

  Future<bool> _retryHistorySave(
    HistoryEntry entry, {
    bool chooseDirectory = false,
  }) async {
    final session = _tasks
        .where((task) => task.taskId == entry.taskId)
        .firstOrNull;
    if (session?.deleteRequested == true ||
        _deletingHistoryTaskIds.contains(entry.taskId)) {
      return false;
    }
    if (!isAndroid || !entry.copyPending || copyingToFolder) return false;
    if (downloading || preparing) {
      _emitNotice('请等待当前下载结束后再重试保存');
      return false;
    }
    final source = File(entry.destPath);
    if (!await source.exists()) {
      _emitNotice('临时文件已不存在，需要重新下载');
      return false;
    }
    if (chooseDirectory) {
      final picked = await pickDownloadDirectory();
      if (!picked) return false;
    }
    final treeUri = settings.androidTreeUri ?? entry.folderUri;
    if (treeUri == null || treeUri.isEmpty) {
      _emitNotice('请先重新选择保存文件夹');
      return false;
    }

    final hasSameTaskSnapshot = snapshot?.taskId == entry.taskId;
    final save = await _copyDownloadedFile(
      srcPath: entry.destPath,
      fileName: entry.filename,
      treeUri: treeUri,
      totalBytes: entry.total,
    );
    if (save.saved == null) {
      final message = save.cancelled
          ? '已取消保存，临时文件仍保留，可稍后重试'
          : '保存失败，临时文件仍保留；可重试保存或更换目录'
                '${save.error == null ? '' : '：${save.error}'}';
      final index = history.indexWhere((item) => item.taskId == entry.taskId);
      if (index >= 0) {
        history[index] = history[index].copyWith(
          error: message,
          copyPending: true,
        );
        unawaited(_store.saveHistory(history));
      }
      if (hasSameTaskSnapshot && snapshot?.taskId == entry.taskId) {
        snapshot = snapshot?.copyWith(error: message);
      }
      _emitNotice(message);
      return false;
    }

    final saved = save.saved!;
    final displayPath = '${settings.androidTreeName ?? '已选文件夹'}/${saved.name}';
    if (session?.deleteRequested == true) {
      final cleaned =
          await (savedFileDeleterOverride ?? _defaultSavedFileDeleter)(
            HistoryEntry(
              taskId: entry.taskId,
              filename: entry.filename,
              url: entry.url,
              destPath: displayPath,
              savedUri: saved.uri,
              folderUri: treeUri,
              total: entry.total,
              downloaded: entry.downloaded,
              speedBps: 0,
              status: 'completed',
              createdAt: entry.createdAt,
            ),
          );
      if (session != null) {
        if (cleaned) {
          session.pendingSavedUris.remove(saved.uri);
        } else {
          // 保留到下一次删除重试；不要写进 result.error，否则会污染
          // 下载终态并让后续删除永久提前失败。
          session.pendingSavedUris.add(saved.uri);
        }
      }
      return cleaned;
    }
    final index = history.indexWhere((item) => item.taskId == entry.taskId);
    if (index >= 0) {
      final old = history[index];
      // 更换目录后同时更新 folderUri，历史“打开所在文件夹”才不会回到旧授权。
      // 使用 copyWith 保留 SHA、隔离路径和运行指标等审计字段。
      history[index] = old.copyWith(
        destPath: displayPath,
        savedUri: saved.uri,
        folderUri: treeUri,
        clearError: true,
        copyPending: false,
      );
      unawaited(_store.saveHistory(history));
    }
    if (session != null && !session.deleteRequested) {
      session
        ..savedUri = saved.uri
        ..finalPath = displayPath
        ..snapshot = session.snapshot?.copyWith(
          destPath: displayPath,
          savedUri: saved.uri,
          error: null,
        );
    }
    if (hasSameTaskSnapshot && snapshot?.taskId == entry.taskId) {
      snapshot = snapshot?.copyWith(
        destPath: displayPath,
        savedUri: saved.uri,
        error: null,
      );
    }
    if (session?.deleteRequested != true) {
      try {
        await source.delete();
      } catch (_) {}
    }
    if (session?.deleteRequested != true) {
      _emitNotice('已保存到所选文件夹');
    }
    return true;
  }

  void pauseDownload() {
    selectedTask?.job?.pause();
    _safeNotify();
  }

  void resumeDownload() {
    selectedTask?.job?.resume();
    _safeNotify();
  }

  void cancelVerification() {
    selectedTask?.job?.cancelVerification();
    _safeNotify();
  }

  void cancelDownload() {
    final id = selectedTaskId;
    if (id != null) unawaited(cancelTask(id));
  }

  void clearTask() {
    final task = selectedTask;
    if (task == null || task.isRunning) return;
    unawaited(dismissTask(task.taskId));
  }

  bool _firstFolderPromptDone = false;

  Future<void> promptFolderOnFirstLaunch() async {
    if (!isAndroid || !initialized || _firstFolderPromptDone) return;
    final tree = settings.androidTreeUri;
    if (tree != null && tree.isNotEmpty) return;
    _firstFolderPromptDone = true;
    await pickDownloadDirectory();
  }

  Future<bool> pickDownloadDirectory({bool initial = false}) async {
    if (_pickingFolder) return false;
    _pickingFolder = true;
    _safeNotify();
    try {
      final picked = await (directoryPickerOverride != null
          ? directoryPickerOverride!()
          : NativeBridge.pickDirectory());
      if (picked == null) {
        if (!initial) _emitNotice('未选择文件夹，保存位置没有改变');
        return false;
      }
      if (isAndroid) {
        if (picked.treeUri == null || picked.treeUri!.isEmpty) {
          _emitNotice('未能获得文件夹访问授权，请重试');
          return false;
        }
        settings.androidTreeUri = picked.treeUri;
        settings.androidTreeName = picked.name;
        lastFolderUri = picked.treeUri;
      } else {
        settings.downloadDir = picked.path;
      }
      await _store.saveSettings(settings);
      _emitNotice(initial ? '保存文件夹已设置，可以开始使用' : '保存位置已更新');
      _safeNotify();
      return true;
    } finally {
      _pickingFolder = false;
      _safeNotify();
    }
  }

  Future<void> resetDownloadDirectory() async {
    if (isAndroid) {
      settings.androidTreeUri = null;
      settings.androidTreeName = null;
    } else {
      settings.downloadDir = await NativeBridge.defaultDownloadDir();
    }
    await _store.saveSettings(settings);
    _emitNotice('已恢复默认保存位置');
    _safeNotify();
  }

  Future<void> setMaxConnections(int value) async {
    settings.maxConnections = value.clamp(4, 48).toInt();
    await _store.saveSettings(settings);
    _rebalanceConnectionQuotas();
    _safeNotify();
  }

  /// 更新一个或多个新增设置并立即持久化；调用方负责取值范围。
  Future<void> updateSettings(void Function(AppSettings value) change) async {
    change(settings);
    settings.maxConcurrentTasks = settings.maxConcurrentTasks.clamp(1, 3);
    settings.mobileDataConfirmThresholdMb = settings
        .mobileDataConfirmThresholdMb
        .clamp(0, 10240);
    await _store.saveSettings(settings);
    _rebalanceConnectionQuotas();
    _safeNotify();
  }

  Future<void> setTheme(String theme) async {
    settings.theme = theme;
    await _store.saveSettings(settings);
    _safeNotify();
  }

  Future<void> setVerifySha(bool value) async {
    settings.verifySha = value;
    await _store.saveSettings(settings);
    _safeNotify();
  }

  Future<void> setDeepProbe(bool value) async {
    settings.deepProbeAll = value;
    await _store.saveSettings(settings);
    _safeNotify();
  }

  Future<void> setGitHubApiProxy(bool value) async {
    settings.allowGitHubApiProxy = value;
    _refreshDiscoveryOptions();
    await _store.saveSettings(settings);
    _safeNotify();
  }

  /// 保存可选的 GitHub Token（仅随直连 api.github.com 发送）。
  Future<void> setGitHubToken(String value) async {
    final token = value.trim();
    if (settings.githubToken == token) return;
    _githubTokenVerifySeq++;
    verifyingGitHubToken = false;
    settings.githubToken = token;
    githubTokenVerification = null;
    setGitHubApiToken(token);
    await _store.saveSettings(settings);
    _safeNotify();
  }

  /// 验证当前保存的 GitHub Token：直连 `/rate_limit`（不消耗额度），
  /// 返回可读的额度或错误提示。故意不走代理，确保 Token 只发给 GitHub。
  Future<void> verifyGitHubToken() async {
    if (verifyingGitHubToken) return;
    if (settings.githubToken.trim().isEmpty) {
      githubTokenVerification = '请先填写并保存 GitHub Token';
      _safeNotify();
      return;
    }
    final seq = ++_githubTokenVerifySeq;
    verifyingGitHubToken = true;
    githubTokenVerification = null;
    _safeNotify();
    String result;
    try {
      final response = await gitHubApiGet(
        '/rate_limit',
        options: const GitHubApiOptions(
          allowProxyFallback: false,
          timeout: Duration(seconds: 8),
        ),
      );
      result = describeGitHubTokenCheck(response);
    } catch (error) {
      result = '验证失败：$error';
    }
    if (seq != _githubTokenVerifySeq) return;
    githubTokenVerification = result;
    verifyingGitHubToken = false;
    _safeNotify();
  }

  Future<void> resetDownloadSettings() async {
    settings
      ..maxConnections = 32
      ..deepProbeAll = false
      ..verifySha = true
      ..allowGitHubApiProxy = true;
    _refreshDiscoveryOptions();
    await _store.saveSettings(settings);
    _safeNotify();
    _emitNotice('下载与搜索设置已恢复默认');
  }

  /// 保存用户填写的中转服务器地址。
  ///
  /// 传 null 或空串表示「清空配置」，回落到未配置状态。地址在这里不校验
  /// 合法性——输入框已经拦过一遍了；即便存进来一个坏地址，中转相关功能
  /// 也只会在使用时安静失败，不会影响下载。
  Future<void> setRelayBaseUrl(String? value) async {
    final normalized = normalizeRelayBaseUrl(value);
    final raw = (value ?? '').trim();
    // 非空但规整不出来 = 用户存了个不合法的地址，此时保持原样存下，
    // 让设置页能把错误显示出来；真正的中转调用会自己判定为不可用。
    final next = normalized ?? (raw.isEmpty ? null : raw);
    if (settings.relayBaseUrl == next) return;
    settings.relayBaseUrl = next;
    // 先通知界面再落盘：设置是内存里的状态，存盘只是持久化。
    // 存储在某些环境里会慢（注册表、平台通道），不该让输入框的反馈
    // 等它——用户点完「保存」，页面上就应该立刻变。
    _safeNotify();
    await _store.saveSettings(settings);
  }

  Future<void> toggleMirror(String id, bool enabled) async {
    final disabled = settings.disabledMirrors.toList();
    if (enabled) {
      disabled.remove(id);
    } else if (!disabled.contains(id)) {
      disabled.add(id);
    }
    settings.disabledMirrors = disabled;
    await _store.saveSettings(settings);
    _safeNotify();
  }

  Future<void> resetMirrors() async {
    settings.disabledMirrors = [];
    await _store.saveSettings(settings);
    _emitNotice('镜像已全部启用');
    _safeNotify();
  }

  int get enabledMirrorCount =>
      builtinMirrors.length - settings.disabledMirrors.length;

  /// ── 版本检查 ────────────────────────────────────────────────

  /// 检查线上版本。
  ///
  /// 不 await 在首屏路径上：网络慢的时候不能让窗口空着等一个 JSON。
  /// 失败什么也不做——用户开的是下载器，不是来排障网络连通的。
  Future<void> checkUpdate({bool manual = false}) async {
    if (checkingUpdate) return;
    checkingUpdate = true;
    if (manual) {
      _emitNotice('正在检查更新…');
    }
    _safeNotify();
    try {
      final result = updateCheckOverride != null
          ? await updateCheckOverride!(currentAppVersion)
          : await checkForUpdate(
              currentVersion: currentAppVersion,
              allowGitHubApiProxy: settings.allowGitHubApiProxy,
            );
      updateResult = result;
      if (result != null) {
        settings.lastUpdateCheck = DateTime.now().toIso8601String();
        await _store.saveSettings(settings);
        if (manual) {
          if (result.hasUpdate) {
            _emitNotice('发现新版本 ${result.latest}');
          } else {
            _emitNotice('已是最新版本 ${result.current}');
          }
        }
      } else if (manual) {
        _emitNotice('暂时无法从 GitHub 获取版本信息，请稍后再试');
      }
    } catch (error) {
      if (manual) _emitNotice('检查更新失败：${_friendly(error)}');
    } finally {
      checkingUpdate = false;
      _safeNotify();
    }
  }

  UpdateAsset? get availableUpdateAsset => updateResult?.assetFor(
    android: isAndroid,
    androidAbi: NativeBridge.androidAbi,
  );

  /// 在应用内下载 GitHub Release 资产。这里复用探测和多源下载，
  /// 但不写入普通历史，也不覆盖用户正在进行的下载任务。
  Future<void> downloadUpdate() async {
    if (updateDownloading) return;
    final updateSeq = ++_updateSeq;
    final result = updateResult;
    final asset = availableUpdateAsset;
    if (result == null || asset == null) {
      updateError = '这个版本暂未提供当前平台的安装包，请稍后到 GitHub Releases 查看';
      _safeNotify();
      return;
    }
    if (asset.digest == null ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(asset.digest!)) {
      // 没有可信摘要时，“计算了 SHA”并不等于“与官方值一致”。
      // 不自动运行来源无法核验的安装包；引导用户到发布页手动下载。
      updateError =
          'GitHub 未提供此安装包的 SHA-256 摘要，已停止自动更新；请在发布页手动下载并核对 SHA256SUMS.txt';
      updateSnapshot = null;
      updateFilePath = null;
      updateDownloading = false;
      _safeNotify();
      return;
    }
    updateError = null;
    updateFilePath = null;
    updateDownloading = true;
    _safeNotify();

    try {
      // 自动重试一次：更新下载对成功率的要求高于首响速度，
      // 探测抖动、单源临时抽风导致的失败，换一轮探测通常就能过。
      const maxAttempts = 2;
      for (var attempt = 1; attempt <= maxAttempts; attempt++) {
        if (attempt > 1) {
          updateError = null;
          updateSnapshot = updateSnapshot?.copyWith(
            phase: DownloadPhase.preparing,
            progress: 0,
            downloaded: 0,
            speedBps: 0,
            error: null,
          );
          _safeNotify();
          await Future.delayed(const Duration(milliseconds: 800));
          if (updateSeq != _updateSeq) return;
        }
        try {
          await _runUpdateDownload(updateSeq, asset);
          return;
        } on _UpdateCancelled {
          // 已取消：不重试，状态由 attempt 写入。
          if (updateSeq != _updateSeq) return;
          rethrow;
        } catch (error) {
          if (updateSeq != _updateSeq) return;
          if (attempt >= maxAttempts) rethrow;
          // 失败状态已由 attempt 写入（failed 阶段 + updateError），
          // 重试时统一清掉重来。
        }
      }
    } on _UpdateCancelled {
      // 已取消，无后续动作。
    } catch (_) {
      // 最终失败的处理已在 attempt 内完成（failed 阶段 + updateError）。
    } finally {
      if (updateSeq == _updateSeq) {
        updateDownloading = false;
        _updateJob = null;
        _safeNotify();
      }
    }
  }

  /// 单次更新下载尝试：探测 → 多源下载 → SHA 核验 → 调起安装。
  /// 失败以异常抛出（阶段与错误信息在此写入）；用户取消时静默返回，
  /// 外层通过 _updateSeq 识别取消。
  Future<void> _runUpdateDownload(int updateSeq, UpdateAsset asset) async {
    final taskId = 'update-${DateTime.now().millisecondsSinceEpoch}';
    updateSnapshot = DownloadSnapshot(
      taskId: taskId,
      phase: DownloadPhase.preparing,
      filename: asset.name,
      destPath: '',
      downloaded: 0,
      total: asset.size,
      speedBps: 0,
      etaSecs: null,
      elapsedMs: 0,
      sites: const [],
      chunkMap: const [],
      chunkSize: 0,
      sha256: null,
      error: null,
      savedUri: null,
      progress: 0,
    );
    _safeNotify();

    try {
      final parsed = parseGitHubUrl(asset.browserDownloadUrl);
      final updateProbe = updateProbeOverride ?? probeSourcesOverride;
      var report = updateProbe != null
          ? await updateProbe(parsed)
          : await probeSources(
              parsed,
              ProbeOptions(
                maxTotalConnections: settings.maxConnections,
                probeBytes: 128 * 1024,
              ),
              disabledMirrors: settings.disabledMirrors,
            );
      if (updateSeq != _updateSeq) return;
      if (report.plan.sites.isEmpty || report.plan.totalConnections == 0) {
        throw const FormatException('没有可用的更新下载源');
      }
      if (asset.digest != null && asset.digest!.isNotEmpty) {
        report = report.copyWith(expectedSha256: asset.digest);
      }
      final dir = await (updateTemporaryDirectoryOverride != null
          ? updateTemporaryDirectoryOverride!()
          : getTemporaryDirectory());
      if (updateSeq != _updateSeq) return;
      final updatesDir = Directory(
        '${dir.path}${Platform.pathSeparator}updates',
      );
      final createDirectory =
          updateDirectoryCreatorOverride ??
          (path) => Directory(path).create(recursive: true);
      await createDirectory(updatesDir.path);
      if (updateSeq != _updateSeq) return;
      final rawName = asset.name.replaceAll('\\', '/').split('/').last.trim();
      if (rawName.isEmpty || rawName == '.' || rawName == '..') {
        throw const FormatException('更新包文件名无效');
      }
      var destPath = '${updatesDir.path}${Platform.pathSeparator}$rawName';
      if (await File(destPath).exists()) {
        if (updateSeq != _updateSeq) return;
        final stamp = DateTime.now().millisecondsSinceEpoch;
        final dot = rawName.lastIndexOf('.');
        final name = dot > 0
            ? '${rawName.substring(0, dot)}-$stamp${rawName.substring(dot)}'
            : '$rawName-$stamp';
        destPath = '${updatesDir.path}${Platform.pathSeparator}$name';
      }
      if (updateSeq != _updateSeq) return;
      final canonicalDir = Directory(updatesDir.path).absolute.path;
      if (File(destPath).parent.absolute.path != canonicalDir) {
        throw const FormatException('更新包目标路径不受信任');
      }
      updateSnapshot = updateSnapshot?.copyWith(
        phase: DownloadPhase.downloading,
        destPath: destPath,
        total: report.totalSize ?? asset.size,
      );
      _safeNotify();

      void onUpdate(DownloadSnapshot value) {
        if (updateSeq != _updateSeq) return;
        updateSnapshot = value;
        _safeNotify();
      }

      final job = updateJobFactoryOverride != null
          ? updateJobFactoryOverride!(
              parsed: parsed,
              report: report,
              destPath: destPath,
              maxConnections: settings.maxConnections,
              verifySha: true,
              resumeStore: _resume,
              onUpdate: onUpdate,
            )
          : DownloadJob(
              taskId: taskId,
              parsed: parsed,
              report: report,
              destPath: destPath,
              maxConnections: settings.maxConnections,
              // 更新包下载后会直接启动安装器；即使用户关闭普通下载的哈希校验，
              // 也要计算文件哈希，并在 GitHub 提供 digest 时强制比对。
              verifySha: true,
              resumeStore: _resume,
              onUpdate: onUpdate,
            );
      if (updateSeq != _updateSeq) return;
      _updateJob = job;
      final DownloadResult downloaded;
      if (updateRunnerOverride != null) {
        downloaded = await updateRunnerOverride!(
          parsed,
          report,
          destPath,
          onUpdate,
        );
      } else {
        downloaded = await job.run();
      }
      if (identical(_updateJob, job)) _updateJob = null;
      if (updateSeq != _updateSeq) return;
      if (!downloaded.success) {
        if (downloaded.cancelled) {
          // 用户在这次尝试里主动取消：外层不自动重试。
          throw const _UpdateCancelled();
        }
        throw FormatException(downloaded.error ?? '更新包下载失败');
      }
      if (!downloaded.shaVerified ||
          downloaded.sha256?.toLowerCase() != asset.digest) {
        // 即使下载器报告成功，也只有与 GitHub 官方 digest 明确匹配的包
        // 才能进入“运行安装包”状态。
        throw const FormatException('更新包 SHA-256 未通过官方摘要核验，已阻止打开安装器');
      }
      updateFilePath = destPath;
      updateSnapshot = updateSnapshot?.copyWith(
        phase: DownloadPhase.completed,
        progress: 1,
        downloaded: downloaded.total,
        total: downloaded.total,
      );
      if (isAndroid) {
        // 测试注入与 NativeBridge 使用相同的命名参数签名，避免运行时
        // 才暴露 tear-off 参数不匹配。
        final override = apkInstallerOverride;
        final launched = await (override ?? NativeBridge.installApk)(
          path: destPath,
        );
        if (!launched) {
          updateError = '安装包已下载，但未能调起系统安装器；请从下载目录手动安装';
        }
      } else if (Platform.isWindows) {
        final opened = await NativeBridge.openFile(path: destPath);
        if (!opened) {
          await NativeBridge.openFolder(path: destPath);
          updateError = '安装包已下载，已为你打开所在文件夹，请手动运行';
        }
      }
    } catch (error) {
      if (updateSeq != _updateSeq) return;
      // 只清掉自己这个尝试的句柄；若是取消后新任务已在跑，不能动它的 job。
      final currentJob = _updateJob;
      if (currentJob != null && currentJob.taskId == taskId) {
        _updateJob = null;
      }
      updateError = _friendly(error);
      updateSnapshot = updateSnapshot?.copyWith(
        phase: DownloadPhase.failed,
        error: updateError,
      );
      rethrow;
    }
  }

  void cancelUpdateDownload() {
    if (!updateDownloading) return;
    _updateSeq++;
    _updateJob?.cancel();
    _updateJob = null;
    updateDownloading = false;
    updateError = '已取消更新下载';
    updateSnapshot = updateSnapshot?.copyWith(
      phase: DownloadPhase.cancelled,
      error: updateError,
    );
    _safeNotify();
  }

  Future<void> openDownloadedUpdate() async {
    final path = updateFilePath;
    if (path == null) return;
    if (isAndroid) {
      await NativeBridge.installApk(path: path);
    } else {
      await NativeBridge.openFile(path: path);
    }
  }

  /// 用户选择「跳过这个版本」。只跳过当前这一个，下个版本仍会提示。
  Future<void> skipUpdateVersion() async {
    final result = updateResult;
    if (result == null) return;
    settings.skippedVersion = result.latest;
    await _store.saveSettings(settings);
    _safeNotify();
  }

  /// 清掉跳过记录，下次启动会重新提示（设置页「恢复更新提示」用）。
  Future<void> clearSkippedVersion() async {
    settings.skippedVersion = null;
    await _store.saveSettings(settings);
    _safeNotify();
  }

  Future<void> clearHistory() async {
    history.clear();
    await _store.saveHistory(history);
    _emitNotice('历史记录已清空');
    _safeNotify();
  }

  Future<void> deleteHistoryEntry(HistoryEntry entry) async {
    history.removeWhere((e) => e.taskId == entry.taskId);
    await _store.saveHistory(history);
    _safeNotify();
  }

  Future<void> openHistoryFile(HistoryEntry entry) async {
    final ok = await NativeBridge.openFile(
      uri: entry.savedUri,
      path: entry.destPath,
    );
    if (ok) return;
    if (isAndroid &&
        await NativeBridge.openFolder(treeUri: entry.folderUri, path: null)) {
      _emitNotice('没有可打开此文件的应用，已打开所在文件夹');
    } else {
      _emitNotice('无法打开文件，请确认文件仍然存在');
    }
  }

  Future<void> openIsolatedFile(String path) async {
    if (path.isEmpty || !path.contains('.invalid-')) return;
    final ok = await NativeBridge.openFile(path: path);
    if (!ok) _emitNotice('无法打开隔离文件；可在所在目录中找到 .invalid- 文件');
  }

  Future<void> revealIsolatedFile(String path) async {
    if (path.isEmpty || !path.contains('.invalid-')) return;
    final ok = await NativeBridge.openFolder(path: path);
    if (!ok) _emitNotice('无法打开隔离文件所在目录');
  }

  Future<void> openHistoryFolder(HistoryEntry entry) async {
    final ok = await NativeBridge.openFolder(
      treeUri: entry.folderUri,
      path: isAndroid ? null : entry.destPath,
    );
    if (!ok) _emitNotice('无法打开文件夹');
  }

  Future<void> openCurrentFile() async {
    final current = snapshot;
    if (current == null || current.destPath.isEmpty) return;
    final ok = await NativeBridge.openFile(
      uri: current.savedUri,
      path: current.destPath,
    );
    if (ok) return;
    if (isAndroid &&
        await NativeBridge.openFolder(treeUri: lastFolderUri, path: null)) {
      _emitNotice('没有可打开此文件的应用，已打开所在文件夹');
    } else {
      _emitNotice('无法打开文件，请确认文件仍然存在');
    }
  }

  Future<void> openCurrentFolder() async {
    final current = snapshot;
    if (current == null) return;
    final ok = await NativeBridge.openFolder(
      treeUri: lastFolderUri,
      path: isAndroid ? null : current.destPath,
    );
    if (!ok) _emitNotice('无法打开文件夹');
  }

  String _basename(String path) {
    final slash = path.lastIndexOf(Platform.pathSeparator);
    final alt = path.lastIndexOf('/');
    final index = math.max(slash, alt);
    return index < 0 ? path : path.substring(index + 1);
  }

  String _friendly(Object error) {
    if (error is ProbeFailure) return error.message;
    final text = error.toString();
    if (text.contains('SocketException') || text.contains('网络')) {
      return '网络连接失败，请检查网络后重试';
    }
    if (text.contains('TimeoutException')) return '请求超时，请重试';
    if (text.startsWith('Exception: ')) return text.substring(11);
    return text;
  }

  @override
  void dispose() {
    _disposed = true;
    _notificationFlushTimer?.cancel();
    _notificationFlushTimer = null;
    downloadProgress.dispose();
    unawaited(_networkSub?.cancel() ?? Future<void>.value());
    if (_networkStatusOverride == null) unawaited(_networkStatus?.dispose());
    unawaited(_nativeSub?.cancel() ?? Future<void>.value());
    translation.dispose();
    aiSearch.dispose();
    super.dispose();
  }
}
