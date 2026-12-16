import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

import '../kv_store.dart';
import 'api_translators.dart';
import 'language_detect.dart';
import 'markdown_translator.dart';
import 'offline_model.dart';
import 'opus_mt_engine.dart';
import 'translation_cache.dart';
import 'translation_engine.dart';
import 'translation_settings.dart';

typedef ApiEngineFactory =
    TranslationEngine Function(TranslationSettings settings);
typedef OfflineEngineFactory =
    TranslationEngine Function(String modelDirectory);

class _RunningTranslation {
  final Future<String> future;
  String? latestPartial;
  final Set<void Function(String translated)> listeners = {};

  _RunningTranslation(this.future);

  void emitPartial(String translated) {
    latestPartial = translated;
    for (final listener in List.of(listeners)) {
      listener(translated);
    }
  }
}

class TranslationService {
  final OfflineModelManager modelManager;
  final TranslationCache cache;
  final http.Client? apiClient;
  final ApiEngineFactory? apiEngineFactory;
  final OfflineEngineFactory? offlineEngineFactory;

  TranslationEngine? _offlineEngine;
  Future<TranslationEngine>? _offlineEngineFuture;
  final Map<String, _RunningTranslation> _inFlight = {};

  TranslationService({
    KeyValueStore? store,
    OfflineModelManager? modelManager,
    TranslationCache? cache,
    this.apiClient,
    this.apiEngineFactory,
    this.offlineEngineFactory,
  }) : modelManager = modelManager ?? OfflineModelManager(),
       cache = cache ?? TranslationCache(store: store);

  TranslationEngine _buildOnlineEngine(
    TranslationSettings settings,
    TranslationProvider provider,
  ) {
    final factory = apiEngineFactory;
    if (factory != null) return factory(settings);
    return createApiEngine(
      settings,
      provider: provider,
      client: apiClient,
    );
  }

  /// 离线引擎常驻复用：加载一次模型后，后续翻译与预热都直接复用会话。
  Future<TranslationEngine> _ensureOfflineEngine() async {
    final existing = _offlineEngine;
    if (existing != null) return existing;
    final pending = _offlineEngineFuture;
    if (pending != null) return pending;
    final future = () async {
      final dir = await modelManager.modelDirectoryPath();
      final engine =
          offlineEngineFactory?.call(dir) ?? OpusMtOnnxEngine(modelDir: dir);
      if (engine is OpusMtOnnxEngine) {
        await engine.warmUp();
      }
      _offlineEngine = engine;
      return engine;
    }();
    _offlineEngineFuture = future;
    try {
      return await future;
    } catch (_) {
      _offlineEngineFuture = null;
      rethrow;
    }
  }

  /// 后台预加载离线模型会话（不下载模型、不抛错）。
  Future<void> warmUpOffline() async {
    try {
      if (!await modelManager.isReady()) return;
      await _ensureOfflineEngine();
    } catch (_) {
      // 预热失败不影响后续操作，真正翻译时会再次尝试并给出错误提示。
    }
  }

  /// 模型被删除或更换后释放已加载的离线会话。
  void resetOfflineEngine() {
    final engine = _offlineEngine;
    _offlineEngine = null;
    _offlineEngineFuture = null;
    if (engine != null) {
      unawaited(engine.dispose());
    }
  }

  String _offlineSignature() => 'offline:${modelManager.spec.id}';

  String _onlineSignature(TranslationSettings settings) {
    final provider = settings.provider;
    final extra = switch (provider) {
      TranslationProvider.openai =>
        '|${settings.openaiModel.trim()}|${settings.openaiBaseUrl.trim()}',
      TranslationProvider.libretranslate => '|${settings.libreUrl.trim()}',
      TranslationProvider.azure => '|${settings.azureEndpoint.trim()}',
      _ => '',
    };
    return 'api:${provider.name}$extra';
  }

  String _cacheKey({
    required String signature,
    required String discriminator,
    required String markdown,
  }) {
    final bytes = utf8.encode('$signature\n$discriminator\n$markdown');
    return sha256.convert(bytes).toString();
  }

  /// 将 Markdown 说明翻译为简体中文。仅调用用户固定选择的翻译源，不自动切换。
  ///
  /// [onPartial] 会在翻译过程中收到逐批更新后的 Markdown（尚未翻译的行暂时
  /// 保留原文），用于点击后立即展示已译内容。
  Future<String> translateMarkdown({
    required String markdown,
    required TranslationSettings settings,
    String discriminator = '',
    void Function(String message)? onProgress,
    void Function(String translated)? onPartial,
  }) async {
    if (markdown.trim().isEmpty || !needsChineseTranslation(markdown)) {
      return markdown;
    }
    final provider = settings.provider;
    final signature = provider.isOnline
        ? _onlineSignature(settings)
        : _offlineSignature();
    final key = _cacheKey(
      signature: signature,
      discriminator: discriminator,
      markdown: markdown,
    );
    final cached = await cache.get(key);
    if (cached != null) {
      onProgress?.call('已使用本地缓存的译文');
      return cached;
    }

    // 后台预取与用户点击可能同时请求同一份文档，复用同一个翻译任务，
    // 并把后续收到的分批译文转发给新加入的调用方。
    final existing = _inFlight[key];
    if (existing != null) {
      onProgress?.call('正在翻译（${provider.shortLabel}）');
      if (onPartial != null) {
        final latest = existing.latestPartial;
        if (latest != null) onPartial(latest);
        existing.listeners.add(onPartial);
      }
      try {
        return await existing.future;
      } finally {
        if (onPartial != null) existing.listeners.remove(onPartial);
      }
    }

    late final _RunningTranslation task;
    final future = _translateAndCache(
      key: key,
      markdown: markdown,
      settings: settings,
      onProgress: onProgress,
      onPartial: (translated) => task.emitPartial(translated),
    );
    task = _RunningTranslation(future);
    if (onPartial != null) task.listeners.add(onPartial);
    _inFlight[key] = task;
    try {
      return await future;
    } finally {
      if (onPartial != null) task.listeners.remove(onPartial);
      if (identical(_inFlight[key], task)) {
        _inFlight.remove(key);
      }
    }
  }

  Future<String> _translateAndCache({
    required String key,
    required String markdown,
    required TranslationSettings settings,
    void Function(String message)? onProgress,
    required void Function(String translated) onPartial,
  }) async {
    final provider = settings.provider;
    if (provider.isOnline) {
      final error = settings.validationError();
      if (error != null) throw TranslationException(error);
    } else {
      if (!isLikelyEnglish(markdown)) {
        throw const TranslationException(
          '离线模型目前仅支持英文译中文；当前说明不是英文，请在「设置 → 翻译」中选择在线翻译 API',
        );
      }
      if (!await modelManager.isReady()) {
        throw const TranslationException(
          '离线英译中模型尚未下载，请在「设置 → 翻译」下载模型，或改用在线翻译 API',
        );
      }
    }

    TranslationEngine? onlineEngine;
    try {
      final TranslationEngine engine;
      if (provider.isOnline) {
        onlineEngine = _buildOnlineEngine(settings, provider);
        engine = onlineEngine;
      } else {
        onProgress?.call('正在加载离线翻译模型');
        engine = await _ensureOfflineEngine();
      }
      final sourceLang = isLikelyEnglish(markdown) ? 'en' : 'auto';
      onProgress?.call('正在翻译（${provider.shortLabel}）');
      final translated = await translateMarkdownDocument(
        markdown,
        (texts) => _translateChunks(
          engine,
          texts,
          sourceLang: sourceLang,
          onProgress: onProgress,
        ),
        onPartial: onPartial,
      );
      await cache.put(key, translated);
      return translated;
    } on TranslationException {
      rethrow;
    } catch (error) {
      throw TranslationException('翻译失败：$error');
    } finally {
      await onlineEngine?.dispose();
    }
  }

  Future<List<String>> _translateChunks(
    TranslationEngine engine,
    List<String> texts, {
    required String sourceLang,
    void Function(String message)? onProgress,
  }) async {
    if (texts.isEmpty) return const [];
    final chunks = <List<int>>[];
    var current = <int>[];
    var currentChars = 0;
    for (var i = 0; i < texts.length; i++) {
      final length = texts[i].length;
      if (current.isNotEmpty &&
          (current.length >= 40 || currentChars + length > 3200)) {
        chunks.add(current);
        current = [];
        currentChars = 0;
      }
      current.add(i);
      currentChars += length;
    }
    if (current.isNotEmpty) chunks.add(current);

    final result = List<String>.filled(texts.length, '');
    for (var c = 0; c < chunks.length; c++) {
      final indices = chunks[c];
      final input = [for (final index in indices) texts[index]];
      List<String> output;
      try {
        output = await engine.translate(
          input,
          sourceLang: sourceLang,
          targetLang: 'zh',
        );
      } on TranslationException {
        rethrow;
      } catch (error) {
        throw TranslationException('翻译失败：$error');
      }
      if (output.length != input.length) {
        throw const TranslationException('翻译服务返回的结果数量不一致');
      }
      for (var j = 0; j < indices.length; j++) {
        result[indices[j]] = output[j];
      }
      if (chunks.length > 1) {
        onProgress?.call('正在翻译 ${c + 1}/${chunks.length}');
      }
    }
    return result;
  }

  /// 设置页「保存并测试」：用一句英文验证当前翻译源是否可用。
  Future<String> testConnection(TranslationSettings settings) async {
    final provider = settings.provider;
    if (provider.isOnline) {
      final error = settings.validationError();
      if (error != null) throw TranslationException(error);
    } else {
      if (!await modelManager.isReady()) {
        throw const TranslationException('离线模型尚未下载，请先下载模型');
      }
    }
    TranslationEngine? onlineEngine;
    try {
      final TranslationEngine engine;
      if (provider.isOnline) {
        onlineEngine = _buildOnlineEngine(settings, provider);
        engine = onlineEngine;
      } else {
        engine = await _ensureOfflineEngine();
      }
      final output = await engine.translate(
        ['Hello, world!'],
        sourceLang: 'en',
        targetLang: 'zh',
      );
      if (output.isEmpty || output.first.trim().isEmpty) {
        throw const TranslationException('翻译服务返回了空结果');
      }
      return output.first;
    } on TranslationException {
      rethrow;
    } catch (error) {
      throw TranslationException('测试失败：$error');
    } finally {
      await onlineEngine?.dispose();
    }
  }

  void dispose() {
    resetOfflineEngine();
    modelManager.dispose();
  }
}
