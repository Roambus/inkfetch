import 'dart:async';

import 'package:llamadart/llamadart.dart';

import '../llm/local_llama.dart';
import 'ai_intent_planner.dart';

/// 本地 Qwen3.5-0.8B 意图分析引擎。
///
/// 单次输出很短（十几个 token），GPU 上每次分析不到 150ms；同一模型上下文
/// 一次只能跑一次生成，用串行队列保护并发调用。
class AiIntentEngine {
  LocalLlamaLoad? _load;
  Future<LocalLlamaLoad>? _loading;
  bool _disposed = false;
  Future<void> _queue = Future<void>.value();
  String? _modelPath;

  static const _systemPrompt =
      '你是 GitHub 搜索助手。把用户的中文自然语言需求提炼成用于 GitHub 仓库搜索的核心词。'
      '只输出 JSON：{"intent":"...","zh":"中文关键词","en":"English keywords"}。'
      'zh/en 关键词用空格分隔，各 2-6 个词，优先输出仓库名和描述里常见的名词，'
      '去掉“工具、软件、请帮我”这类泛词，不要句子，不要解释。';

  /// 实际使用的推理设备描述，用于设置页展示。
  String? get deviceLabel => _load?.deviceLabel;

  bool get usingGpu => _load?.usingGpu ?? false;

  Future<void> warmUp() async {
    await _ensureReady();
  }

  Future<LocalLlamaLoad> _ensureReady() async {
    if (_disposed) {
      throw StateError('AI 搜索引擎已释放');
    }
    final existing = _load;
    if (existing != null) return existing;
    final future = _loading ??= _loadEngine();
    try {
      return await future;
    } catch (_) {
      if (identical(_loading, future)) _loading = null;
      rethrow;
    }
  }

  Future<LocalLlamaLoad> _loadEngine() async {
    final load = await loadLocalLlama(
      modelPath: _modelPath!,
      contextSize: 1024,
      batchSize: 256,
      microBatchSize: 128,
    );
    if (_disposed) {
      await load.engine.dispose();
      throw StateError('AI 搜索引擎已释放');
    }
    _load = load;
    return load;
  }

  /// 分析前必须先调用，指定要加载的 GGUF 文件路径。
  void attach(String modelPath) {
    _modelPath = modelPath;
  }

  /// 分析查询意图。模型加载或生成失败时返回 null，调用方回退启发式规划。
  Future<AiSearchPlan?> analyze(String query) async {
    if (_disposed) return null;
    if (_modelPath == null) return null;
    try {
      await _ensureReady();
    } catch (_) {
      return null;
    }
    return _serialize(() async {
      final engine = _load?.engine;
      if (engine == null) return null;
      try {
        final rendered = await engine.chatTemplate(
          [
            LlamaChatMessage.fromText(
              role: LlamaChatRole.system,
              text: _systemPrompt,
            ),
            LlamaChatMessage.fromText(role: LlamaChatRole.user, text: query),
          ],
          addAssistant: true,
          enableThinking: false,
          chatTemplateKwargs: const {'enable_thinking': false},
          includeTokenCount: false,
        );
        final output = StringBuffer();
        await for (final chunk in engine.generate(
          rendered.prompt,
          params: const GenerationParams(
            maxTokens: 96,
            temp: 0.1,
            topK: 20,
            topP: 0.8,
            penalty: 1.0,
            stopSequences: ['<|im_end|>', '<|endoftext|>'],
          ),
        )) {
          output.write(chunk);
        }
        return parseModelOutput(output.toString());
      } catch (_) {
        return null;
      }
    });
  }

  Future<T> _serialize<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    _queue = _queue.then((_) async {
      try {
        completer.complete(await action());
      } catch (error, stackTrace) {
        completer.completeError(error, stackTrace);
      }
    });
    return completer.future;
  }

  Future<void> dispose() async {
    _disposed = true;
    final loading = _loading;
    if (loading != null) {
      try {
        await loading;
      } catch (_) {}
    }
    final engine = _load;
    _load = null;
    _loading = null;
    if (engine != null) {
      try {
        await engine.engine.dispose();
      } catch (_) {}
    }
  }
}
