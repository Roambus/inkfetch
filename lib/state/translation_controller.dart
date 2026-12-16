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
      await refreshModelStatus(notify: false);
    } finally {
      loaded = true;
      _loadFuture = null;
      notifyListeners();
    }
  }

  Future<void> saveSettings(TranslationSettings next) async {
    settings = next;
    await _settingsStore.save(next);
    notifyListeners();
  }

  Future<String> translateMarkdown({
    required String markdown,
    required String discriminator,
    void Function(String message)? onProgress,
  }) async {
    await ensureLoaded();
    return service.translateMarkdown(
      markdown: markdown,
      settings: settings,
      discriminator: discriminator,
      onProgress: onProgress,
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
  }

  Future<void> downloadModel() async {
    if (_downloading) return;
    await ensureLoaded();
    _downloading = true;
    modelStatus = const OfflineModelStatus(
      OfflineModelState.downloading,
      progress: 0,
      message: '准备下载模型',
    );
    notifyListeners();
    try {
      await _modelManager.download(
        onStatus: (status) {
          modelStatus = status;
          notifyListeners();
        },
      );
      modelStatus = const OfflineModelStatus(
        OfflineModelState.ready,
        progress: 1,
        message: '离线模型已就绪',
      );
    } on TranslationException catch (error) {
      modelStatus = OfflineModelStatus(
        OfflineModelState.failed,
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
    await _modelManager.delete();
    modelStatus = const OfflineModelStatus(OfflineModelState.missing);
    notifyListeners();
  }

  Future<void> clearCache() => _cache.clear();

  @override
  void dispose() {
    service.dispose();
    super.dispose();
  }
}
