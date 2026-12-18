import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

import '../kv_store.dart';
import 'api_translators.dart';
import 'language_detect.dart';
import 'markdown_translator.dart';
import 'hy_mt_engine.dart';
import 'offline_model.dart';
import 'translation_cache.dart';
import 'translation_engine.dart';
import 'translation_settings.dart';

typedef ApiEngineFactory = TranslationEngine Function(
  TranslationSettings settings,
);
typedef OfflineEngineFactory = TranslationEngine Function(
  String modelDirectory,
);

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
    return createApiEngine(settings, provider: provider, client: apiClient);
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
          offlineEngineFactory?.call(dir) ?? HyMtEngine(modelDir: dir);
      if (engine is HyMtEngine) {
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
    TranslationCancelToken? cancelToken,
    void Function(String message)? onProgress,
    void Function(TranslationProgress progress)? onStructuredProgress,
    void Function(String translated)? onPartial,
  }) async {
    cancelToken?.throwIfCancelled();
    if (markdown.trim().isEmpty || !needsChineseTranslation(markdown)) {
      return markdown;
    }
    final provider = settings.provider;
    final baseSignature = provider.isOnline
        ? _onlineSignature(settings)
        : _offlineSignature();
    final glossary = settings.glossary.trim();
    final signature = glossary.isEmpty
        ? baseSignature
        : '$baseSignature|g:${sha256.convert(utf8.encode(glossary))}';
    final key = _cacheKey(
      signature: signature,
      discriminator: discriminator,
      markdown: markdown,
    );
    final cached = await cache.get(key);
    if (cached != null) {
      onProgress?.call('已使用本地缓存的译文');
      onStructuredProgress?.call(
        TranslationProgress(
          phase: TranslationPhase.done,
          fromCache: true,
          totalChars: markdown.length,
          completedChars: markdown.length,
        ),
      );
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
      signature: signature,
      markdown: markdown,
      settings: settings,
      cancelToken: cancelToken,
      onProgress: onProgress,
      onStructuredProgress: onStructuredProgress,
      onPartial: (translated) => task.emitPartial(translated),
    );
    task = _RunningTranslation(future);
    if (onPartial != null) task.listeners.add(onPartial);
    _inFlight[key] = task;
    void onCancel() {
      if (identical(_inFlight[key], task)) _inFlight.remove(key);
    }

    cancelToken?.addListener(onCancel);
    try {
      return await future;
    } finally {
      cancelToken?.removeListener(onCancel);
      if (onPartial != null) task.listeners.remove(onPartial);
      if (identical(_inFlight[key], task)) {
        _inFlight.remove(key);
      }
    }
  }

  Future<String> _translateAndCache({
    required String key,
    required String signature,
    required String markdown,
    required TranslationSettings settings,
    TranslationCancelToken? cancelToken,
    void Function(String message)? onProgress,
    void Function(TranslationProgress progress)? onStructuredProgress,
    required void Function(String translated) onPartial,
  }) async {
    final provider = settings.provider;
    if (provider.isOnline) {
      final error = settings.validationError();
      if (error != null) throw TranslationException(error);
    } else {
      // Hy-MT3-1.8B 支持 100 余种语言互译；块级语言检测由 MarkdownTranslator 完成，
      // 已是中文的文档在入口处就会直接返回。
      // 已预热/加载过引擎时不必每次再探测模型文件。
      if (_offlineEngine == null && !await modelManager.isReady()) {
        throw const TranslationException(
          '离线翻译模型尚未下载，请在「设置 → 翻译」下载模型，或改用在线翻译 API',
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
        onStructuredProgress?.call(
          const TranslationProgress(phase: TranslationPhase.loadingModel),
        );
        engine = await _ensureOfflineEngine();
      }
      final sourceLang = isLikelyEnglish(markdown) ? 'en' : 'auto';
      onProgress?.call('正在翻译（${provider.shortLabel}）');
      Future<List<String>> batch(
        List<String> texts, {
        void Function(int index, String translated)? onTemplate,
      }) => _translateChunks(
        engine,
        texts,
        sourceLang: sourceLang,
        signature: signature,
        parallelism: provider.isOnline ? 3 : 1,
        // 离线引擎一次最多合并 12 段/1800 字；外层与内层使用同一上限，
        // 避免外层只给 3 段把引擎能力锁死。ComfyUI README 的调用次数从
        // 30 次降到 8 次左右。
        maxChunkItems: provider.isOnline ? 40 : 12,
        maxChunkChars: provider.isOnline ? 3200 : 1800,
        cancelToken: cancelToken,
        onProgress: onProgress,
        onTemplate: onTemplate,
      );
      final translated = await translateMarkdownDocument(
        markdown,
        (texts) => batch(texts),
        translateBatchPartial: provider.isOnline
            ? null
            : (texts, onOne) => batch(texts, onTemplate: onOne),
        onPartial: onPartial,
        onProgress: onProgress,
        onStructuredProgress: onStructuredProgress,
        cancelToken: cancelToken,
        // 首批 1 段让页面顶部内容最快出现，后续直接按引擎能力 12 段一批；
        // 流式段落回传由引擎在生成过程中逐段触发，不必靠缩小批次换首屏。
        firstBatchItems: 1,
        batchItems: 12,
      );
      final finalText = _applyGlossary(translated, settings.glossary);
      await cache.put(key, finalText);
      return finalText;
    } on TranslationException {
      rethrow;
    } catch (error) {
      throw TranslationException('翻译失败：$error');
    } finally {
      await onlineEngine?.dispose();
    }
  }

  /// 术语表：每行 `原文=译文`；对译文里仍保留的原文词做替换（专有名词
  /// 会被占位符原样保留，因此离线/在线都能可靠命中）。
  String _applyGlossary(String text, String glossary) {
    if (glossary.trim().isEmpty) return text;
    var result = text;
    for (final rawLine in glossary.split(RegExp(r'\r?\n'))) {
      final line = rawLine.trim();
      if (line.isEmpty) continue;
      final separator = line.indexOf('=');
      if (separator <= 0 || separator >= line.length - 1) continue;
      final source = line.substring(0, separator).trim();
      final target = line.substring(separator + 1).trim();
      if (source.isEmpty || target.isEmpty) continue;
      result = result.replaceAll(
        RegExp(RegExp.escape(source), caseSensitive: false),
        target,
      );
    }
    return result;
  }

  Future<int> cacheCount() => cache.count();

  Future<List<String>> _translateChunks(
    TranslationEngine engine,
    List<String> texts, {
    required String sourceLang,
    String? signature,
    int parallelism = 1,
    int maxChunkItems = 40,
    int maxChunkChars = 3200,
    TranslationCancelToken? cancelToken,
    void Function(String message)? onProgress,
    void Function(int index, String translated)? onTemplate,
  }) async {
    if (texts.isEmpty) return const [];
    final result = List<String>.filled(texts.length, '');
    final missing = <int>[];
    // 段落级翻译记忆：相同段落直接复用，不再请求引擎。
    for (var i = 0; i < texts.length; i++) {
      final cached = signature == null
          ? null
          : await cache.getParagraph(signature, texts[i]);
      if (cached != null && cached.isNotEmpty) {
        result[i] = cached;
      } else {
        missing.add(i);
      }
    }
    if (missing.isEmpty) return result;

    final chunks = <List<int>>[];
    var current = <int>[];
    var currentChars = 0;
    for (final index in missing) {
      final length = texts[index].length;
      if (current.isNotEmpty &&
          (current.length >= maxChunkItems ||
              currentChars + length > maxChunkChars)) {
        chunks.add(current);
        current = [];
        currentChars = 0;
      }
      current.add(index);
      currentChars += length;
    }
    if (current.isNotEmpty) chunks.add(current);

    var nextChunk = 0;
    var completedChunks = 0;
    var firstError = false;
    Future<void> translateWorker() async {
      while (true) {
        if (firstError) return;
        cancelToken?.throwIfCancelled();
        final index = nextChunk++;
        if (index >= chunks.length) return;
        final indices = chunks[index];
        final input = [for (final i in indices) texts[i]];
        List<String> output;
        Future<void> remember(int localIndex, String value) async {
          final globalIndex = indices[localIndex];
          if (result[globalIndex].isNotEmpty) return;
          result[globalIndex] = value;
          if (signature != null && value.trim().isNotEmpty) {
            unawaited(cache.putParagraph(signature, input[localIndex], value));
          }
          onTemplate?.call(globalIndex, value);
        }

        try {
          if (engine is HyMtEngine) {
            output = await engine.translateWithProgress(
              input,
              sourceLang: sourceLang,
              targetLang: 'zh',
              cancelToken: cancelToken,
              onSegment: (localIndex, value) {
                if (localIndex >= 0 && localIndex < indices.length) {
                  unawaited(remember(localIndex, value));
                }
              },
            );
          } else {
            output = await engine.translate(
              input,
              sourceLang: sourceLang,
              targetLang: 'zh',
            );
          }
        } on TranslationException {
          firstError = true;
          rethrow;
        } catch (error) {
          firstError = true;
          throw TranslationException('翻译失败：$error');
        }
        if (output.length != input.length) {
          firstError = true;
          throw const TranslationException('翻译服务返回的结果数量不一致');
        }
        for (var j = 0; j < indices.length; j++) {
          result[indices[j]] = output[j];
          if (signature != null && output[j].trim().isNotEmpty) {
            unawaited(cache.putParagraph(signature, input[j], output[j]));
          }
        }
        if (signature != null) {
          // 段落记忆异步落盘，不阻塞下一批推理与界面更新。
          for (var j = 0; j < indices.length; j++) {
            if (output[j].trim().isNotEmpty) {
              unawaited(cache.putParagraph(signature, input[j], output[j]));
            }
          }
        }
        completedChunks++;
        if (chunks.length > 1) {
          onProgress?.call('正在翻译 $completedChunks/${chunks.length}');
        }
      }
    }

    final workers = parallelism <= 1
        ? 1
        : (parallelism < chunks.length ? parallelism : chunks.length);
    if (workers <= 1) {
      await translateWorker();
    } else {
      // 在线引擎支持并发批次，缩短长文档总等待时间；结果仍按索引回填。
      final futures = <Future<void>>[];
      Object? error;
      for (var i = 0; i < workers; i++) {
        futures.add(
          translateWorker().catchError((Object e) {
            error ??= e;
          }),
        );
      }
      await Future.wait(futures);
      if (error != null) {
        if (error is TranslationException) throw error!;
        throw TranslationException('翻译失败：$error');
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
