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

  TranslationController({
    KeyValueStore? store,
    TranslationSettingsStore? settingsStore,
    OfflineModelManager? modelManager,
    TranslationCache? cache,
    http.Client? apiClient,
    ApiEngineFactory? apiEngineFactory,
    OfflineEngineFactory? offlineEngineFactory,
    TranslationService? service,
  }) : _settingsStore =
           settingsStore ?? TranslationSettingsStore(store: store) {
    _modelManager = modelManager ?? OfflineModelManager();
    _cache = cache ?? TranslationCache(store: store);
    this.service =
        service ??
        TranslationService(
          store: store,
          modelManager: _modelManager,
          cache: _cache,
          apiClient: apiClient,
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
      // 模型已整体切换为 Hy-MT3 1.25-bit，顺带删除旧 Hy-MT1.5 模型释放空间。
      await _modelManager.purgeLegacyModels();
      await refreshModelStatus(notify: false);
      _warmOfflineIfReady();
    } finally {
      loaded = true;
      _loadFuture = null;
      notifyListeners();
    }
  }

  /// 用户默认走离线翻译且模型已下载时，启动即后台加载模型。
  /// 这样首次点击「翻译」时直接推理，不再现场等待几百 MB 的模型装载。
  void _warmOfflineIfReady() {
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
    if (settings.provider == TranslationProvider.offline &&
        !await _modelManager.isReady()) {
      // 模型按需下载：首次点击离线翻译时自动下载，完成后立即继续翻译。
      onProgress?.call('首次使用离线翻译，正在准备模型…');
      onStructuredProgress?.call(
        const TranslationProgress(phase: TranslationPhase.preparing),
      );
      await _downloadModelOnce(onProgress: onProgress);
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

  Future<void> clearCache() => _cache.clear();

  Future<int> cacheCount() => _cache.count();

  @override
  void dispose() {
    service.dispose();
    super.dispose();
  }
}
