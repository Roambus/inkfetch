import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';

import '../core/discovery.dart';
import '../core/downloader.dart';
import '../core/format.dart';
import '../core/mirrors.dart';
import '../core/models.dart';
import '../core/platform.dart';
import '../core/probe.dart';
import '../core/relay.dart';
import '../core/resume_store.dart';
import '../core/site_parser.dart';
import '../core/storage.dart';
import '../core/update_check.dart';
import '../core/url_parser.dart';

/// 用户主动取消更新下载时由下载结果转成的内部信号，
/// 用于让自动重试逻辑识别「不该再试」的失败。
class _UpdateCancelled implements Exception {
  const _UpdateCancelled();
}

class AppController extends ChangeNotifier {
  final AppStore _store;

  AppController({AppStore? store, ResumeStore? resume})
    : _store = store ?? AppStore(),
      // Windows 上续传状态写注册表，其他平台仍旧写下载目录里的 `.octopart`。
      // 测试可以注入文件实现，免得在测试里碰平台通道。
      _resume = resume ?? defaultResumeStore();

  /// Windows 上续传状态写注册表，其他平台仍旧写下载目录里的 `.octopart`。
  final ResumeStore _resume;

  bool get _registryResume => _resume is RegistryResumeStore;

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

  /// 更新包探测可单独注入；未设置时复用 [probeSourcesOverride] 或真实探测。
  Future<ProbeReport> Function(ParsedUrl parsed)? updateProbeOverride;

  /// 测试可覆盖更新包临时目录，避免依赖平台 path_provider。
  Future<Directory> Function()? updateTemporaryDirectoryOverride;

  /// Android 平台能力可在主机测试中替换；默认走 MethodChannel。
  Future<PickedDirectory?> Function()? directoryPickerOverride;
  Future<bool> Function({required String path})? apkInstallerOverride;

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
  int _searchSeq = 0;
  int _repositorySeq = 0;

  ParsedUrl? parsed;
  ProbeReport? report;
  String? reportUrl;
  bool probing = false;
  String probeMessage = '';
  bool preparing = false;
  String preparationMessage = '正在准备下载…';
  int _preparationSeq = 0;
  int _probeSeq = 0;
  String? probeError;
  DateTime? _probedAt;

  DownloadJob? _job;

  /// 正在跑的这一次下载。
  ///
  /// 单独留着是为了「删除任务」能等它真正收手：只调 cancel 不够，
  /// 文件句柄还开着的时候在 Windows 上删不掉文件。
  Future<DownloadResult>? _jobFuture;

  /// 已经被用户丢弃的任务 id。
  ///
  /// 丢弃的流程是「先让下载停下来，再删文件」。下载那边停下来之后
  /// 还会走一段收尾流程（写历史、刷新界面），这里用这个标记告诉它：
  /// 这个任务已经被删了，别再把它复活到界面上。
  String? _discardedTaskId;

  DownloadSnapshot? snapshot;
  bool downloading = false;
  bool _disposed = false;

  /// 等待下载的链接队列，应用重启后仍会恢复。
  List<String> queuedUrls = [];

  /// 可以续传的未完成任务，应用重启后仍会恢复。
  List<IncompleteTask> incompleteTasks = [];

  bool copyingToFolder = false;
  double copyProgress = 0.0;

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
  String currentAppVersion = '3.3.1';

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
  bool _queueRunning = false;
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
    unawaited(NativeBridge.loadAndroidAbi());
    try {
      final info = await PackageInfo.fromPlatform();
      currentAppVersion = info.version;
    } catch (_) {}
    try {
      final (loadedSettings, loadedHistory, loadedQueue) = await _store.load();
      settings = loadedSettings;
      history = loadedHistory;
      queuedUrls = loadedQueue;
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
    initialized = true;
    _initializing = false;
    _safeNotify();
    if (isAndroid) unawaited(_verifyAndroidDirectoryAccess());
    await refreshIncompleteTasks();
    // 首屏之后再查版本：它不影响任何本地功能，不该跟启动抢时间。
    unawaited(
      Future<void>.delayed(const Duration(seconds: 2), () async {
        if (!_disposed) await checkUpdate();
      }),
    );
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
      if (event['type'] != 'copyProgress') return;
      final done = (event['done'] as num?)?.toDouble() ?? 0.0;
      final total = (event['total'] as num?)?.toDouble() ?? 0.0;
      copyProgress = total > 0
          ? (done / total).clamp(0.0, 1.0).toDouble()
          : 0.0;
      _safeNotify();
    }, onError: (_) {});
  }

  void _safeNotify() {
    if (!_disposed) notifyListeners();
  }

  void _emitNotice(String message) {
    notice = message;
    noticeSeq++;
    _safeNotify();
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
  Future<void> search([String? raw]) async {
    final query = (raw ?? urlInput).trim();
    if (query.isEmpty) {
      discoveryError = '输入项目名、owner/repo 或文件链接';
      _safeNotify();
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
    setResolvedUrl(target);
    await startDownload();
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

  Future<ProbeReport?> probe({bool silent = false, bool force = false}) async {
    if (probing || downloading) return null;
    if (!force && report != null && reportUrl != null && _probedAt != null) {
      try {
        final current = parseGitHubUrl(urlInput);
        if (current.normalized == reportUrl &&
            DateTime.now().difference(_probedAt!).inMinutes < 2) {
          if (!silent) _emitNotice('已使用最近 2 分钟的测试结果');
          return report;
        }
      } catch (_) {}
    }
    final resolvedTarget = parsed?.normalized == urlInput.trim()
        ? parsed
        : null;
    final probeSeq = ++_probeSeq;
    probeError = null;
    report = null;
    reportUrl = null;
    parsed = null;
    probeMessage = '正在解析链接…';
    probing = true;
    _safeNotify();

    try {
      final parsedUrl = resolvedTarget ?? parseGitHubUrl(urlInput);
      if (probeSeq != _probeSeq) return null;
      parsed = parsedUrl;
      _safeNotify();
      final tested = probeSourcesOverride != null
          ? await probeSourcesOverride!(parsedUrl)
          : await probeSources(
              parsedUrl,
              ProbeOptions(
                maxTotalConnections: settings.maxConnections,
                probeBytes: settings.deepProbeAll ? 1024 * 1024 : 128 * 1024,
              ),
              disabledMirrors: settings.disabledMirrors,
              onProgress: (message) {
                if (probeSeq != _probeSeq) return;
                probeMessage = message;
                _safeNotify();
              },
            );
      if (probeSeq != _probeSeq) return null;
      report = tested;
      reportUrl = parsedUrl.normalized;
      _probedAt = DateTime.now();
      probeMessage = '';
      if (!silent) {
        final plan = tested.plan;
        _emitNotice(
          '测试完成：${tested.usableCount} 个可用源，'
          '${plan.totalConnections} 条连接',
        );
      }
      return tested;
    } catch (error) {
      if (probeSeq != _probeSeq) return null;
      probeError = error is UrlParseException
          ? error.message
          : _friendly(error);
      probeMessage = '';
      if (!silent) _emitNotice(probeError!);
      return null;
    } finally {
      if (probeSeq == _probeSeq) {
        probing = false;
        _safeNotify();
      }
    }
  }

  String _newTaskId() {
    _taskSeq = (_taskSeq + 1) % 100000;
    return 'task-${DateTime.now().millisecondsSinceEpoch}-$_taskSeq';
  }

  Future<void> startDownload() async {
    if (preparing || probing) return;
    if (downloading) {
      // 正在下载时再次点击，把链接加入队列而不是直接丢弃。
      final trimmed = urlInput.trim();
      if (trimmed.isNotEmpty) _enqueue(trimmed);
      return;
    }

    final preparationSeq = ++_preparationSeq;
    final taskId = _newTaskId();
    final startedAt = DateTime.now();
    final trimmedUrl = urlInput.trim();
    String filename = '准备下载';
    try {
      final preview = parsed?.normalized == trimmedUrl
          ? parsed
          : parseGitHubUrl(trimmedUrl);
      filename = preview?.filename ?? '准备下载';
    } catch (_) {
      // 真正的错误由下面的 probe 阶段给出，这里先保证任务卡有可读名称。
    }

    // 在第一个 await 之前建立任务卡并切换视图，点击后下一帧就有反馈。
    preparing = true;
    preparationMessage = '正在解析链接与可用下载源…';
    snapshot = DownloadSnapshot(
      taskId: taskId,
      phase: DownloadPhase.preparing,
      filename: filename,
      destPath: '',
      downloaded: 0,
      total: 0,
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
    tabIndex = 0;
    downloadSection = 1;
    _safeNotify();

    ProbeReport? current = report;
    if (current == null || reportUrl != parsed?.normalized) {
      current = await probe(silent: true);
      if (preparationSeq != _preparationSeq) return;
      if (current == null) {
        await _failPreparation(probeError ?? '请先输入有效的下载链接');
        return;
      }
    }
    if (current.plan.totalConnections == 0 || current.plan.sites.isEmpty) {
      await _failPreparation('没有可用下载源，请稍后重试或检查镜像设置');
      return;
    }

    final resolvedFilename = current.parsed.filename;
    filename = resolvedFilename;
    preparationMessage = '已找到 ${current.plan.sites.length} 个下载源，正在创建任务…';
    snapshot = DownloadSnapshot(
      taskId: taskId,
      phase: DownloadPhase.preparing,
      filename: filename,
      destPath: '',
      downloaded: 0,
      total: current.totalSize ?? 0,
      speedBps: 0,
      etaSecs: null,
      elapsedMs: 0,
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
      progress: 0,
    );
    _safeNotify();

    String destPath;
    try {
      destPath = await _prepareDestination(filename);
    } catch (error) {
      if (preparationSeq != _preparationSeq) return;
      await _failPreparation('无法创建下载目录：$error');
      return;
    }
    if (preparationSeq != _preparationSeq) return;

    preparationMessage = '正在连接下载源…';
    downloading = true;
    snapshot = snapshot?.copyWith(destPath: destPath);
    _safeNotify();

    final job = DownloadJob(
      taskId: taskId,
      parsed: current.parsed,
      report: current,
      destPath: destPath,
      maxConnections: settings.maxConnections,
      verifySha: settings.verifySha,
      resumeStore: _resume,
      onUpdate: (value) {
        snapshot = value;
        _safeNotify();
      },
    );
    _job = job;
    preparing = false;
    lastFolderUri = settings.androidTreeUri;

    if (isAndroid) {
      unawaited(NativeBridge.startDownloadNotification(title: filename));
    }

    DownloadResult result;
    final running = job.run();
    _jobFuture = running;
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
      if (isAndroid) unawaited(NativeBridge.stopDownloadNotification());
      _job = null;
      _jobFuture = null;
    }

    // 用户在下载过程中把这个任务删掉了：不要再写历史、不要再把快照
    // 复活——那个文件已经不存在了，界面上留着它只会显示一份已经删掉的
    // 下载进度。
    if (_discardedTaskId == taskId) {
      _discardedTaskId = null;
      downloading = false;
      preparing = false;
      _safeNotify();
      await refreshIncompleteTasks();
      unawaited(_startNextQueued());
      return;
    }

    var finalPath = destPath;
    String? savedUri;
    var saveNote = result.error;

    if (result.success && isAndroid && settings.androidTreeUri != null) {
      _copyCancelled = false;
      copyingToFolder = true;
      copyProgress = 0.0;
      _safeNotify();
      SavedFile? saved;
      try {
        saved = await NativeBridge.saveToTree(
          srcPath: destPath,
          treeUri: settings.androidTreeUri!,
          fileName: filename,
        );
      } finally {
        copyingToFolder = false;
        copyProgress = 0.0;
      }
      if (saved != null) {
        finalPath = '${settings.androidTreeName ?? '已选文件夹'}/${saved.name}';
        savedUri = saved.uri;
        try {
          await File(destPath).delete();
        } catch (_) {}
      } else if (_copyCancelled) {
        saveNote = '已取消复制，文件保留在应用目录';
        _emitNotice(saveNote);
      } else {
        saveNote = '复制到所选文件夹失败，文件暂存在应用目录';
        _emitNotice(saveNote);
      }
    }

    final completed = result.success;
    final entry = HistoryEntry(
      taskId: taskId,
      filename: filename,
      url: current.parsed.normalized,
      destPath: finalPath,
      savedUri: savedUri,
      folderUri: settings.androidTreeUri,
      total: result.total,
      downloaded: result.success ? result.total : (snapshot?.downloaded ?? 0),
      speedBps: result.averageSpeedBps,
      sha256: result.sha256,
      status: result.cancelled
          ? 'cancelled'
          : (completed ? 'completed' : 'failed'),
      createdAt: startedAt,
      finishedAt: DateTime.now(),
      error: result.cancelled ? null : saveNote,
    );
    history.insert(0, entry);
    if (history.length > AppStore.historyLimit) {
      history = history.sublist(0, AppStore.historyLimit);
    }
    unawaited(_store.saveHistory(history));

    if (snapshot != null) {
      snapshot = snapshot!.copyWith(
        destPath: finalPath,
        savedUri: savedUri,
        error: result.error,
        shaVerified: result.shaVerified,
      );
    }
    downloading = false;
    if (result.cancelled) {
      _emitNotice('下载已取消，未完成的分片已保留，可在下方继续');
    } else if (completed) {
      _emitNotice(
        '下载完成：${humanBytes(result.total)}，'
        '${humanSpeed(result.averageSpeedBps)}',
      );
    } else {
      _emitNotice(result.error ?? '下载失败');
    }
    _safeNotify();

    await refreshIncompleteTasks();
    unawaited(_startNextQueued());
  }

  Future<void> _failPreparation(String message) async {
    preparing = false;
    probing = false;
    probeMessage = '';
    downloading = false;
    snapshot = snapshot?.copyWith(phase: DownloadPhase.failed, error: message);
    _emitNotice(message);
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

  void _enqueue(String url) {
    final trimmed = url.trim();
    if (trimmed.isEmpty) return;
    if (queuedUrls.contains(trimmed)) {
      _emitNotice('该链接已在下载队列中');
      return;
    }
    if (!queuedUrls.contains(trimmed)) {
      queuedUrls.add(trimmed);
      unawaited(_store.saveQueue(queuedUrls));
      _emitNotice('已加入下载队列（第 ${queuedUrls.length} 个）');
    }
  }

  Future<void> _startNextQueued() async {
    if (_queueRunning ||
        downloading ||
        preparing ||
        probing ||
        queuedUrls.isEmpty) {
      return;
    }
    _queueRunning = true;
    try {
      while (queuedUrls.isNotEmpty && !downloading && !_disposed) {
        final next = queuedUrls.removeAt(0);
        unawaited(_store.saveQueue(queuedUrls));
        urlInput = next;
        report = null;
        reportUrl = null;
        parsed = null;
        probeError = null;
        probeMessage = '';
        _safeNotify();
        await startDownload();
      }
    } finally {
      _queueRunning = false;
      _safeNotify();
    }
  }

  Future<void> cancelQueued(int index) async {
    if (index < 0 || index >= queuedUrls.length) return;
    final removed = queuedUrls.removeAt(index);
    await _store.saveQueue(queuedUrls);
    _emitNotice('已移出队列：${_basename(removed)}');
  }

  Future<void> clearQueue() async {
    if (queuedUrls.isEmpty) return;
    queuedUrls.clear();
    await _store.saveQueue(queuedUrls);
    _emitNotice('下载队列已清空');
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

  Future<void> resumeIncomplete(IncompleteTask task) async {
    if (downloading) {
      _enqueue(task.url);
      return;
    }
    urlInput = task.url;
    report = null;
    reportUrl = null;
    parsed = null;
    probeError = null;
    probeMessage = '';
    _safeNotify();
    await startDownload();
  }

  /// 删掉一个未完成任务。
  ///
  /// 正在下载的那个不能直接删文件——句柄还开着，Windows 上删不掉。
  /// 这种情况改走「丢弃当前任务」：先让下载停下来，再删。
  ///
  /// 别的未完成任务不受下载影响，照常删。
  Future<void> deleteIncomplete(IncompleteTask task) async {
    final current = snapshot;
    if (current != null &&
        (downloading || preparing) &&
        _samePath(current.destPath, task.destPath)) {
      await discardCurrentTask();
      return;
    }
    try {
      await File(task.destPath).delete();
    } catch (_) {}
    await _resume.remove(task.destPath);
    await refreshIncompleteTasks();
    _emitNotice('已删除未完成文件');
  }

  /// 丢掉当前任务：停掉下载、删掉半成品与续传状态，界面回到「没有任务」。
  ///
  /// 暂停中的任务同样走这条路。暂停只是把传输停住：文件句柄还开着，
  /// 任务也还占着界面上的位置——用户点了删除，就该真的删干净，
  /// 而不是继续显示原来的下载进度。
  ///
  /// 顺序很重要：**先**让下载停下来并等它收手（关掉句柄），**再**删文件。
  /// 反过来的话，Windows 上会删不掉（文件被占用），界面却已经显示
  /// 「已删除」，留下一份删不掉也看不见的半成品。
  Future<void> discardCurrentTask() async {
    final current = snapshot;
    if (current == null) return;
    final path = current.destPath;
    if (downloading || preparing) {
      _discardedTaskId = current.taskId;
      await _stopActiveJob();
    }
    if (path.isNotEmpty) {
      try {
        await File(path).delete();
      } catch (_) {}
      await _resume.remove(path);
    }
    // 任务没了，就不该还占着「在下载」——否则界面上会一直显示一个
    // 已经删掉的任务。
    downloading = false;
    preparing = false;
    snapshot = null;
    await refreshIncompleteTasks();
    _emitNotice('已删除未完成文件');
    _safeNotify();
  }

  /// 停掉当前下载，并等它真正收手。
  ///
  /// 只调 [DownloadJob.cancel] 是不够的：job 还在跑，文件句柄还开着，
  /// 这时候删文件在 Windows 上会失败。必须等到 [DownloadJob.run] 返回，
  /// 它才会关掉句柄。
  Future<void> _stopActiveJob() async {
    final job = _job;
    final pending = _jobFuture;
    if (job == null) {
      // 还没进入下载阶段（正在准备）：把准备流程取消掉就行。
      if (preparing) {
        _preparationSeq++;
        _probeSeq++;
        preparing = false;
        probing = false;
        probeMessage = '';
      }
      return;
    }
    job.cancel();
    if (pending != null) {
      try {
        await pending;
      } catch (_) {}
    }
  }

  /// 两个路径是不是同一个文件。
  bool _samePath(String a, String b) {
    if (a.isEmpty || b.isEmpty) return false;
    if (a == b) return true;
    return a.replaceAll('/', '\\').toLowerCase() ==
        b.replaceAll('/', '\\').toLowerCase();
  }

  Future<void> deleteCurrentPartial() async {
    await discardCurrentTask();
  }

  Future<void> cancelFolderCopy() async {
    if (!isAndroid || !copyingToFolder) return;
    _copyCancelled = true;
    await NativeBridge.cancelFolderCopy();
  }

  void pauseDownload() {
    _job?.pause();
    _safeNotify();
  }

  void resumeDownload() {
    _job?.resume();
    _safeNotify();
  }

  void cancelDownload() {
    if (preparing) {
      _preparationSeq++;
      _probeSeq++;
      preparing = false;
      probing = false;
      probeMessage = '';
      snapshot = snapshot?.copyWith(
        phase: DownloadPhase.cancelled,
        error: '已取消准备，未开始写入文件',
      );
      _safeNotify();
      return;
    }
    _job?.cancel();
    _safeNotify();
  }

  void clearTask() {
    if (downloading || preparing) return;
    snapshot = null;
    report = null;
    reportUrl = null;
    parsed = null;
    probeError = null;
    _safeNotify();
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
    unawaited(_nativeSub?.cancel() ?? Future<void>.value());
    super.dispose();
  }
}
