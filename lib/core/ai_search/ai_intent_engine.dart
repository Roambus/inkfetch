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
      '你是 GitHub 仓库搜索的需求分析助手。你的首要任务不是逐字压缩用户原句，'
      '而是先真正理解用户想完成什么，再补全用户没明说但对搜索有用的技术表达。\n'
      '请按以下步骤分析用户输入：\n'
      '1. need：用一句中文完整复述用户真正想做的事；\n'
      '2. must_have / nice_to_have：拆出必须满足的能力、使用约束（例如本地、离线、'
      '免费、跨平台、指定编程语言）和加分项；\n'
      '3. concepts：把核心能力拆成 1-4 个能力组。每个能力组包含 facet（中文能力名）、'
      'zh（中文同义词/相关说法）、en（GitHub 项目名和 README 里常见的英文技术表达、'
      '近义词和相邻技术词，主动补全用户没说的行业术语），以及可选的 aliases'
      '（你确实知道的常见项目名，想不起来就留空数组，不要编造）；\n'
      '4. queries：给出 2-5 条互补的 GitHub 搜索表达，每条只负责一个召回目标，'
      '不要把多个能力用空格全 AND 在一起；每条带 scope（name_description 或 readme）。'
      '不要把“本地、离线、开源、免费”等约束塞进每条查询里。\n'
      '只输出一个合法 JSON 对象，不要 Markdown 代码块，不要解释。格式：\n'
      '{"need":"...","must_have":["..."],"nice_to_have":["..."],'
      '"concepts":[{"facet":"图像生成","zh":["生图","文生图"],'
      '"en":["image generation","text-to-image","stable diffusion"],"aliases":[]}],'
      '"queries":[{"q":"image generation","scope":"name_description"}],'
      '"intent":"...","zh":"中文关键词","en":"English keywords"}';

  /// 模型输出不是合法 JSON 时，用极短的修复提示再试一次。
  static const _repairPrompt =
      '上一次输出无法解析。请只输出一个合法 JSON 对象，不要 Markdown，不要解释。'
      '至少包含 need、must_have、concepts（facet/zh/en/aliases）和 queries（q/scope）。';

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
        Future<String> generateWith(String systemPrompt) async {
          final rendered = await engine.chatTemplate(
            [
              LlamaChatMessage.fromText(
                role: LlamaChatRole.system,
                text: systemPrompt,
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
              maxTokens: 320,
              temp: 0.15,
              topK: 20,
              topP: 0.8,
              penalty: 1.0,
              stopSequences: ['<|im_end|>', '<|endoftext|>'],
            ),
          )) {
            output.write(chunk);
          }
          return output.toString();
        }

        final first = parseModelOutput(await generateWith(_systemPrompt));
        if (first != null) return first;
        // 小模型偶尔会输出解释或截断；只做一次“只输出合法 JSON”的修复重试。
        final repaired = parseModelOutput(await generateWith(_repairPrompt));
        if (repaired != null) return repaired;
        return null;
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
