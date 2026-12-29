import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../core/kv_store.dart';
import '../core/translate/offline_model.dart';
import '../core/translate/translation_cache.dart';
import '../core/translate/translation_engine.dart';
import '../core/translate/translation_service.dart';
import '../core/translate/translation_settings.dart';

/// 翻译设置、离线模型状态和翻译调用的共享控制器。
class TranslationController extends ChangeNotifier {
  final TranslationSettingsStore _settingsStore;
  late final OfflineModelManager _modelManager;
  late final TranslationService service;
  late final TranslationCache _cache;

  TranslationSettings settings = TranslationSettings();
  OfflineModelStatus modelStatus = const OfflineModelStatus(
    OfflineModelState.missing,
  );
  bool loaded = false;
  Future<void>? _loadFuture;
  Future<void>? _downloadFuture;
  OfflineDownloadCancelToken? _modelCancelToken;
  bool _downloading = false;

  /// 搜索需求→英文关键词的扩写记忆与并发合并。
  /// 同一句中文重复搜索时直接命中，不再重新请求公共翻译接口。
  static const String _queryExpansionSignature = 'query-expand|auto->en';
  final Map<String, String> _queryExpansionMemory = {};
  final Map<String, Future<String?>> _queryExpansionInFlight = {};

  /// 内置公共翻译复用的 HTTP 客户端：保留 TCP/TLS 连接池，连续搜索不同需求
  /// 或翻译多个分段时不必每次重新握手。由本控制器持有并在 dispose 关闭。
  http.Client? _ownedHttpClient;

  /// 测试可强制模拟移动端；默认按真实运行平台判断。
  final bool? mobileOverride;

  /// 移动端（Android/iOS）不再提供本地离线模型翻译。
  bool get isMobile =>
      mobileOverride ??
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS);

  TranslationController({
    KeyValueStore? store,
    TranslationSettingsStore? settingsStore,
    OfflineModelManager? modelManager,
    TranslationCache? cache,
    http.Client? apiClient,
    ApiEngineFactory? apiEngineFactory,
    OfflineEngineFactory? offlineEngineFactory,
    TranslationService? service,
    this.mobileOverride,
  }) : _settingsStore =
           settingsStore ?? TranslationSettingsStore(store: store) {
    _modelManager = modelManager ?? OfflineModelManager();
    _cache = cache ?? TranslationCache(store: store);
    final ownedClient = service == null && apiClient == null
        ? http.Client()
        : null;
    _ownedHttpClient = ownedClient;
    this.service =
        service ??
        TranslationService(
          store: store,
          modelManager: _modelManager,
          cache: _cache,
          apiClient: apiClient ?? ownedClient,
          apiEngineFactory: apiEngineFactory,
          offlineEngineFactory: offlineEngineFactory,
        );
  }

  bool get isDownloading => _downloading;

  Future<void> ensureLoaded() {
    if (loaded) return Future.value();
    if (_loadFuture != null) return _loadFuture!;
    final future = _load();
    _loadFuture = future;
    return future;
  }

  Future<void> _load() async {
    try {
      settings = await _settingsStore.load();
      if (isMobile) {
        // 移动端彻底移除离线翻译：旧版本保存的 offline 设置自动迁移到
        // 内置免密钥公共翻译，本地不保留 440MB 模型与推理运行时。
        if (settings.provider == TranslationProvider.offline) {
          settings.provider = TranslationProvider.publicWeb;
          await _settingsStore.save(settings);
        }
        modelStatus = const OfflineModelStatus(OfflineModelState.missing);
      } else {
        // 模型已整体切换为 Hy-MT3 1.25-bit，顺带删除旧 Hy-MT1.5 模型释放空间。
        await _modelManager.purgeLegacyModels();
        await refreshModelStatus(notify: false);
        _warmOfflineIfReady();
      }
    } finally {
      loaded = true;
      _loadFuture = null;
      notifyListeners();
    }
  }

  /// 用户主动选择离线翻译且模型已下载时，启动即后台加载模型。
  /// 这样首次点击「翻译」时直接推理，不再现场等待几百 MB 的模型装载。
  void _warmOfflineIfReady() {
    if (isMobile) return;
    if (settings.provider == TranslationProvider.offline &&
        modelStatus.state == OfflineModelState.ready) {
      unawaited(service.warmUpOffline());
    }
  }

  Future<void> saveSettings(TranslationSettings next) async {
    settings = next;
    await _settingsStore.save(next);
    _warmOfflineIfReady();
    notifyListeners();
  }

  Future<String> translateMarkdown({
    required String markdown,
    required String discriminator,
    TranslationCancelToken? cancelToken,
    void Function(String message)? onProgress,
    void Function(TranslationProgress progress)? onStructuredProgress,
    void Function(String translated)? onPartial,
  }) async {
    await ensureLoaded();
    if (settings.provider == TranslationProvider.offline) {
      if (isMobile) {
        throw const TranslationException('移动端已移除本地离线翻译，请改用内置公共翻译');
      }
      if (!await _modelManager.isReady()) {
        // 不再在点「翻译」时静默下载 1.3GB 模型；必须由用户在设置页
        // 明确点击下载并二次确认。
        throw const TranslationException(
          '离线翻译模型尚未下载，请在「设置 → 翻译」手动下载（约 1.3GB），'
          '或切换到内置公共翻译（免密钥）',
        );
      }
    }
    return service.translateMarkdown(
      markdown: markdown,
      settings: settings,
      discriminator: discriminator,
      cancelToken: cancelToken,
      onProgress: onProgress,
      onStructuredProgress: onStructuredProgress,
      onPartial: onPartial,
    );
  }

  /// 模型不可用时，用内置在线翻译把用户需求翻成英文短语，供 AI 搜索扩写
  /// 关键词；仅内置免密钥渠道支持，失败或超时返回 null（不阻塞搜索）。
  ///
  /// 结果按原文缓存到翻译记忆（进程内 + 磁盘），同一句需求再次搜索时
  /// 零网络、零等待；并发重复请求合并为一次在途请求，避免重复消耗额度。
  Future<String?> translateQueryToEnglish(String query) async {
    final trimmedQuery = query.trim();
    if (trimmedQuery.isEmpty) return null;
    try {
      await ensureLoaded();
      if (settings.provider != TranslationProvider.publicWeb) return null;
      if (settings.validationError() != null) return null;
      final cached = _queryExpansionMemory[trimmedQuery];
      if (cached != null && cached.isNotEmpty) return cached;
      try {
        final stored = await _cache.getParagraph(
          _queryExpansionSignature,
          trimmedQuery,
        );
        if (stored != null && stored.trim().isNotEmpty) {
          _queryExpansionMemory[trimmedQuery] = stored.trim();
          return stored.trim();
        }
      } catch (_) {}
      final pending = _queryExpansionInFlight[trimmedQuery];
      if (pending != null) return await pending;
      final future = _translateQueryFresh(trimmedQuery);
      _queryExpansionInFlight[trimmedQuery] = future;
      try {
        return await future;
      } finally {
        // 只有发起方负责清理自己的在途任务；并发加入者或缓存命中提前返回
        // 时不能把仍在进行的请求从表中删除，否则后续调用会重复发请求。
        if (identical(_queryExpansionInFlight[trimmedQuery], future)) {
          _queryExpansionInFlight.remove(trimmedQuery);
        }
      }
    } catch (_) {
      return null;
    }
  }

  Future<String?> _translateQueryFresh(String query) async {
    try {
      final translated = await service
          .translatePlainText(
            text: query,
            settings: settings,
            sourceLang: 'auto',
            targetLang: 'en',
            // 单次快速尝试：首选线路失败后立即走备用线路，总耗时仍受控。
            timeout: const Duration(milliseconds: 3500),
            maxAttempts: 1,
          )
          .timeout(const Duration(seconds: 8));
      final trimmed = translated.trim();
      if (trimmed.isEmpty) return null;
      _queryExpansionMemory[query] = trimmed;
      unawaited(_cache.putParagraph(_queryExpansionSignature, query, trimmed));
      return trimmed;
    } catch (_) {
      return null;
    }
  }

  Future<String> testConnection([TranslationSettings? candidate]) async {
    await ensureLoaded();
    return service.testConnection(candidate ?? settings);
  }

  Future<void> refreshModelStatus({bool notify = true}) async {
    if (_downloading) return;
    final ready = await _modelManager.isReady();
    final next = OfflineModelStatus(
      ready ? OfflineModelState.ready : OfflineModelState.missing,
      progress: ready ? 1 : null,
      message: ready ? '离线模型已就绪' : null,
    );
    if (modelStatus.state != next.state ||
        modelStatus.message != next.message) {
      modelStatus = next;
      if (notify) notifyListeners();
    }
    if (notify) _warmOfflineIfReady();
  }

  Future<void> downloadModel() async {
    await ensureLoaded();
    await _downloadModelOnce();
  }

  Future<void> _downloadModelOnce({void Function(String message)? onProgress}) {
    final existing = _downloadFuture;
    if (existing != null) return existing;
    final token = OfflineDownloadCancelToken();
    _modelCancelToken = token;
    final future = _runDownload(onProgress, token);
    _downloadFuture = future;
    return future.whenComplete(() {
      if (identical(_downloadFuture, future)) _downloadFuture = null;
      if (identical(_modelCancelToken, token)) _modelCancelToken = null;
    });
  }

  /// 取消正在进行的离线模型下载；已下载的分片会保留，下次可续传。
  void cancelModelDownload() {
    _modelCancelToken?.cancel();
  }

  Future<void> _runDownload(
    void Function(String message)? onProgress,
    OfflineDownloadCancelToken cancelToken,
  ) async {
    _downloading = true;
    modelStatus = const OfflineModelStatus(
      OfflineModelState.downloading,
      progress: 0,
      message: '准备下载模型',
    );
    notifyListeners();
    void report(OfflineModelStatus status) {
      modelStatus = status;
      notifyListeners();
      final progress = status.progress;
      if (status.state == OfflineModelState.downloading &&
          progress != null &&
          progress > 0) {
        onProgress?.call('正在下载离线模型 ${(progress * 100).round()}%');
      } else if (status.message != null) {
        onProgress?.call(status.message!);
      }
    }

    try {
      await _modelManager.download(onStatus: report, cancelToken: cancelToken);
      modelStatus = const OfflineModelStatus(
        OfflineModelState.ready,
        progress: 1,
        message: '离线模型已就绪',
      );
      notifyListeners();
      onProgress?.call('离线模型已就绪，正在翻译…');
      unawaited(service.warmUpOffline());
    } on TranslationException catch (error) {
      modelStatus = OfflineModelStatus(
        error.message.contains('已取消')
            ? OfflineModelState.paused
            : OfflineModelState.failed,
        message: error.message,
      );
      notifyListeners();
      rethrow;
    } catch (error) {
      modelStatus = OfflineModelStatus(
        OfflineModelState.failed,
        message: '离线模型下载失败：$error',
      );
      notifyListeners();
      rethrow;
    } finally {
      _downloading = false;
      notifyListeners();
    }
  }

  Future<void> deleteModel() async {
    service.resetOfflineEngine();
    await _modelManager.delete();
    modelStatus = const OfflineModelStatus(OfflineModelState.missing);
    notifyListeners();
  }

  Future<void> clearCache() {
    _queryExpansionMemory.clear();
    _queryExpansionInFlight.clear();
    return _cache.clear();
  }

  Future<int> cacheCount() => _cache.count();

  @override
  void dispose() {
    _ownedHttpClient?.close();
    _ownedHttpClient = null;
    service.dispose();
    super.dispose();
  }
}
