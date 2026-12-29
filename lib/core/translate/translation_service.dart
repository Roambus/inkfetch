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
  /// 短文本扩写（AI 搜索把中文需求翻成英文关键词）复用的公共翻译引擎。
  ///
  /// 每次 `translatePlainText` 都新建引擎会丢掉首选失败冷却、MyMemory
  /// 额度耗尽标记与搜狗会话，导致同一会话里每次搜索都重复等待首选对冲、
  /// 重复请求已失效的额度并重新抓取搜狗页面参数。
  TranslationEngine? _plainTextEngine;
  String? _plainTextEngineKey;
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
    void handleAbort() {
      final engine = onlineEngine;
      if (engine is AbortableTranslationEngine) {
        (engine as AbortableTranslationEngine).abort();
      }
    }

    cancelToken?.addListener(handleAbort);
    try {
      cancelToken?.throwIfCancelled();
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
      final online = provider.isOnline;
      // 在线渠道：一批 24 段（= 3 个并发 worker × 每批 8 段），配合流式
      // 部分回传，首屏 1 段出现后其余段落每完成一个 8 段小块就刷新一次。
      final batchSize = online ? 24 : 12;
      Future<List<String>> batch(
        List<String> texts, {
        void Function(int index, String translated)? onTemplate,
      }) => _translateChunks(
        engine,
        texts,
        sourceLang: sourceLang,
        signature: signature,
        parallelism: online ? 3 : 1,
        maxChunkItems: online ? 8 : 12,
        maxChunkChars: online ? 1600 : 1800,
        cancelToken: cancelToken,
        onProgress: onProgress,
        onTemplate: onTemplate,
      );
      final translated = await translateMarkdownDocument(
        markdown,
        (texts) => batch(texts),
        // 在线渠道也启用部分回传：每个 chunk 完成即更新已译段落。
        translateBatchPartial: (texts, onOne) =>
            batch(texts, onTemplate: onOne),
        onPartial: onPartial,
        onProgress: onProgress,
        onStructuredProgress: onStructuredProgress,
        cancelToken: cancelToken,
        firstBatchItems: 1,
        batchItems: batchSize,
      );
      cancelToken?.throwIfCancelled();
      final finalText = _applyGlossary(translated, settings.glossary);
      await cache.put(key, finalText);
      return finalText;
    } on TranslationException {
      if (cancelToken?.isCancelled ?? false) {
        throw const TranslationException('已取消翻译');
      }
      rethrow;
    } catch (error) {
      if (cancelToken?.isCancelled ?? false) {
        throw const TranslationException('已取消翻译');
      }
      throw TranslationException('翻译失败：$error');
    } finally {
      cancelToken?.removeListener(handleAbort);
      await onlineEngine?.dispose();
    }
  }

  static final RegExp _glossaryProtected = RegExp(
    r'```[\s\S]*?```|`[^`\n]*`|https?://[^\s)>\]]+|<[^>\n]+|\]\([^)\n]*\)',
  );

  /// 术语表：每行 `原文=译文`。
  ///
  /// 只替换 Markdown 正文：代码块、行内代码、链接地址与 HTML 标签内原样保留；
  /// 纯英文/数字术语按词边界匹配（避免 `Cat` 命中 `Category`），含大写字母的
  /// 术语区分大小写；替换使用占位符一轮完成，避免译名被后续条目二次替换。
  String _applyGlossary(String text, String glossary) {
    if (glossary.trim().isEmpty) return text;
    final terms = <(String, String, bool)>[];
    for (final rawLine in glossary.split(RegExp(r'\r?\n'))) {
      final line = rawLine.trim();
      if (line.isEmpty) continue;
      final separator = line.indexOf('=');
      if (separator <= 0 || separator >= line.length - 1) continue;
      final source = line.substring(0, separator).trim();
      final target = line.substring(separator + 1).trim();
      if (source.isEmpty || target.isEmpty) continue;
      final hasUpper = source.contains(RegExp(r'[A-Z]'));
      terms.add((source, target, hasUpper));
    }
    if (terms.isEmpty) return text;
    // 长词优先，避免短词先吞掉长术语的一部分。
    terms.sort((a, b) => b.$1.length.compareTo(a.$1.length));

    String replaceSegment(String segment) {
      var result = segment;
      final tokens = <String, String>{};
      var tokenIndex = 0;
      for (final (source, target, caseSensitive) in terms) {
        final isWordLike = RegExp(r'^[A-Za-z0-9_][A-Za-z0-9_ .+\-]*$')
            .hasMatch(source);
        final pattern = isWordLike
            ? RegExp(
                '(?<![A-Za-z0-9_])${RegExp.escape(source)}(?![A-Za-z0-9_])',
                caseSensitive: caseSensitive,
              )
            : RegExp(RegExp.escape(source), caseSensitive: caseSensitive);
        result = result.replaceAllMapped(pattern, (_) {
          final token = '\uE000G${tokenIndex++}\uE001';
          tokens[token] = target;
          return token;
        });
      }
      if (tokens.isEmpty) return result;
      tokens.forEach((token, target) {
        result = result.replaceAll(token, target);
      });
      return result;
    }

    final buffer = StringBuffer();
    var cursor = 0;
    for (final match in _glossaryProtected.allMatches(text)) {
      if (match.start > cursor) {
        buffer.write(replaceSegment(text.substring(cursor, match.start)));
      }
      buffer.write(match.group(0));
      cursor = match.end;
    }
    if (cursor < text.length) {
      buffer.write(replaceSegment(text.substring(cursor)));
    }
    return buffer.toString();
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
    cancelToken?.throwIfCancelled();
    final result = List<String>.filled(texts.length, '');
    final missing = <int>[];
    // 段落级翻译记忆：一次批量读取（首次加载后全走内存），命中即跳过引擎。
    final cachedParagraphs = signature == null
        ? null
        : await cache.getParagraphs(signature, texts);
    for (var i = 0; i < texts.length; i++) {
      final cached = cachedParagraphs?[i];
      if (cached != null && cached.isNotEmpty) {
        result[i] = cached;
        onTemplate?.call(i, cached);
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
        final streamedIndices = <int>{};
        List<String> output;
        void remember(int localIndex, String value) {
          final globalIndex = indices[localIndex];
          if (result[globalIndex].isNotEmpty) return;
          result[globalIndex] = value;
          streamedIndices.add(globalIndex);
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
                  remember(localIndex, value);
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
          cancelToken?.throwIfCancelled();
        } on TranslationException {
          firstError = true;
          rethrow;
        } catch (error) {
          firstError = true;
          if (cancelToken?.isCancelled ?? false) {
            throw const TranslationException('已取消翻译');
          }
          throw TranslationException('翻译失败：$error');
        }
        if (output.length != input.length) {
          firstError = true;
          throw const TranslationException('翻译服务返回的结果数量不一致');
        }
        final toCache = <String, String>{};
        for (var j = 0; j < indices.length; j++) {
          final globalIndex = indices[j];
          result[globalIndex] = output[j];
          if (signature != null && output[j].trim().isNotEmpty) {
            toCache[input[j]] = output[j];
          }
          // 在线引擎没有流式回调，一个 chunk 返回后立即回传；离线已由
          // onSegment 流式回传过的段不再重复回调。
          if (onTemplate != null && !streamedIndices.contains(globalIndex)) {
            onTemplate(globalIndex, output[j]);
          }
        }
        // 每个 chunk 只批量写一次段落记忆，去掉了此前“流式写一次 +
        // 结尾重复写两次”的三份重复落盘。
        if (signature != null && toCache.isNotEmpty) {
          unawaited(cache.putParagraphs(signature, toCache));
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

  /// 短文本翻译（如把中文搜索需求翻成英文关键词扩写）。仅在线渠道可用。
  Future<String> translatePlainText({
    required String text,
    required TranslationSettings settings,
    String sourceLang = 'auto',
    String targetLang = 'en',
    Duration timeout = const Duration(seconds: 10),
    int maxAttempts = 3,
  }) async {
    if (!settings.provider.isOnline) {
      throw const TranslationException('离线翻译不支持短文本关键词扩写');
    }
    final error = settings.validationError();
    if (error != null) throw TranslationException(error);
    // 内置公共翻译可以针对短查询关闭多次重试：首选线路失败时立刻降级
    // 到 MyMemory，避免 3 次重试 × 长超时把搜索扩写拖到几十秒。
    final factory = apiEngineFactory;
    final TranslationEngine engine;
    var disposeEngine = true;
    if (factory != null) {
      engine = factory(settings);
    } else if (settings.provider == TranslationProvider.publicWeb) {
      final key = 'publicWeb|${timeout.inMilliseconds}|$maxAttempts';
      final existing = _plainTextEngine;
      if (existing != null && _plainTextEngineKey == key) {
        engine = existing;
      } else {
        if (existing != null) unawaited(existing.dispose());
        engine = PublicWebTranslator(
          settings,
          client: apiClient,
          timeout: timeout,
          maxAttempts: maxAttempts,
        );
        _plainTextEngine = engine;
        _plainTextEngineKey = key;
      }
      // 引擎常驻复用，由 dispose() 统一释放；不能在这里每次关闭。
      disposeEngine = false;
    } else {
      engine = createApiEngine(
        settings,
        provider: settings.provider,
        client: apiClient,
        timeout: timeout,
      );
    }
    try {
      final output = await engine.translate(
        [text],
        sourceLang: sourceLang,
        targetLang: targetLang,
      );
      return output.isEmpty ? '' : output.first;
    } finally {
      if (disposeEngine) await engine.dispose();
    }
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
    final plainTextEngine = _plainTextEngine;
    _plainTextEngine = null;
    _plainTextEngineKey = null;
    if (plainTextEngine != null) unawaited(plainTextEngine.dispose());
    modelManager.dispose();
  }
}
