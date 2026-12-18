import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:llamadart/llamadart.dart';

import '../llm/local_llama.dart';
import 'hy_mt_prompt.dart';
import 'translation_engine.dart';

/// 离线 Hy-MT3-1.8B 翻译引擎。
///
/// 支持 1.25-bit（STQ1_0 三值量化，只有 CPU 内核）与 Q4_K_M（K-quants，
/// 支持 Vulkan/OpenCL GPU）两种 GGUF。Q4_K_M 优先使用 GPU 后端并自动回退
/// CPU；1.25-bit 固定 CPU + ARM NEON 内核。提示词、采样参数与停止标记按
/// 腾讯混元官方说明配置，逐段翻译；多条短文本合并成一次生成以大幅缩短长文档翻译时间。
class HyMtEngine implements TranslationEngine {
  final String modelDir;

  LlamaEngine? _engine;
  LocalLlamaLoad? _load;
  Future<LocalLlamaLoad>? _loading;
  bool _disposed = false;
  Future<void> _queue = Future<void>.value();

  HyMtEngine({required this.modelDir});

  @override
  String get displayName {
    final lower = modelDir.toLowerCase();
    return lower.contains('q4')
        ? '离线翻译（Hy-MT3-1.8B Q4_K_M · GPU）'
        : '离线翻译（Hy-MT3-1.8B 1.25-bit）';
  }

  /// 实际使用的推理设备描述，例如 `Vulkan · NVIDIA GeForce RTX 4070 SUPER`。
  String? get deviceLabel => _load?.deviceLabel;

  bool get usingGpu => _load?.usingGpu ?? false;

  /// 预加载模型并完成一次极短的推理，减少首次点击翻译时的冷启动等待。
  Future<void> warmUp() async {
    final load = await _ensureReady();
    if (_disposed) return;
    try {
      await _serialize(() async {
        if (_disposed || _engine == null) return;
        await _generate(
          load.engine,
          buildHyMtPromptText(
            'The quick brown fox jumps over the lazy dog.',
            targetLang: 'zh',
          ),
          maxTokens: 32,
          stopSequences: hyMtStopSequences,
        );
      });
    } catch (_) {
      // 预热失败不阻止后续翻译；真正翻译时仍会返回明确错误。
    }
  }

  Future<LocalLlamaLoad> _ensureReady() async {
    if (_disposed) {
      throw const TranslationException('离线翻译引擎已释放');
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
    final file = await _findModelFile();
    // STQ1_0（1.25-bit）只有 CPU 内核；Q4_K_M 等标准量化可走 Vulkan/OpenCL GPU。
    final isStq = file.path.toLowerCase().contains('1.25bit');
    try {
      final load = await loadLocalLlama(
        modelPath: file.path,
        contextSize: 4096,
        batchSize: 512,
        microBatchSize: 256,
        preferGpu: !isStq,
      );
      if (_disposed) {
        await load.engine.dispose();
        throw const TranslationException('离线翻译引擎已释放');
      }
      _load = load;
      _engine = load.engine;
      return load;
    } on TranslationException {
      rethrow;
    } catch (error) {
      throw TranslationException('离线模型加载失败：$error');
    }
  }

  Future<File> _findModelFile() async {
    final dir = Directory(modelDir);
    if (!await dir.exists()) {
      throw const TranslationException('离线模型目录不存在，请在设置中重新下载模型');
    }
    final candidates = <File>[];
    await for (final entity in dir.list(followLinks: false)) {
      if (entity is! File) continue;
      if (!entity.path.toLowerCase().endsWith('.gguf')) continue;
      if (await entity.length() == 0) continue;
      candidates.add(entity);
    }
    if (candidates.isEmpty) {
      throw const TranslationException('离线模型缺少 GGUF 模型文件，请在设置中重新下载模型');
    }
    candidates.sort((a, b) => a.path.compareTo(b.path));
    return candidates.first;
  }

  @override
  Future<List<String>> translate(
    List<String> texts, {
    String sourceLang = 'auto',
    String targetLang = 'zh',
  }) async {
    if (texts.isEmpty) return const [];
    await _ensureReady();
    return _serialize(() async {
      final engine = _engine;
      if (engine == null) {
        throw const TranslationException('离线翻译引擎已释放');
      }
      final parts = List<List<String>?>.filled(texts.length, null);
      final tasks = <_SegmentTask>[];
      for (var i = 0; i < texts.length; i++) {
        final source = texts[i].trim();
        if (source.isEmpty) continue;
        final segments = splitHyMtSegments(source);
        parts[i] = List<String>.filled(segments.length, '');
        for (var j = 0; j < segments.length; j++) {
          final segment = segments[j];
          tasks.add(
            _SegmentTask(
              textIndex: i,
              segmentIndex: j,
              text: segment,
              // 含换行的片段可能自带段落结构，单独翻译避免空行分隔错位。
              batchable: !segment.contains('\n'),
            ),
          );
        }
      }

      // 批量上限按 4096 上下文预留足够输入+输出 token 后统一，移动端不再
      // 额外缩到 6 段/900 字，减少模型调用次数与固定提示词开销。
      const maxBatchItems = 12;
      const maxBatchChars = 1800;
      var cursor = 0;
      while (cursor < tasks.length) {
        if (_disposed) {
          throw const TranslationException('离线翻译引擎已释放');
        }
        final first = tasks[cursor];
        if (!first.batchable) {
          final one = await _translateSegment(
            engine,
            first.text,
            targetLang: targetLang,
          );
          parts[first.textIndex]![first.segmentIndex] = one;
          cursor++;
          continue;
        }
        final batch = <_SegmentTask>[];
        var chars = 0;
        while (cursor < tasks.length) {
          final task = tasks[cursor];
          if (!task.batchable) break;
          final length = task.text.length;
          if (batch.isNotEmpty &&
              (batch.length >= maxBatchItems ||
                  chars + length > maxBatchChars)) {
            break;
          }
          batch.add(task);
          chars += length;
          cursor++;
        }
        final translated = await _translateBatch(engine, [
          for (final task in batch) task.text,
        ], targetLang: targetLang);
        for (var i = 0; i < batch.length; i++) {
          parts[batch[i].textIndex]![batch[i].segmentIndex] = translated[i];
        }
      }

      final joined = <String>[];
      for (var i = 0; i < texts.length; i++) {
        final source = texts[i].trim();
        if (source.isEmpty) {
          joined.add(texts[i]);
          continue;
        }
        final value = joinHyMtTranslated(parts[i] ?? const []);
        joined.add(value.isEmpty ? texts[i] : value);
      }
      return joined;
    });
  }

  Future<List<String>> _translateBatch(
    LlamaEngine engine,
    List<String> texts, {
    required String targetLang,
  }) async {
    if (texts.length == 1) {
      return [
        await _translateSegment(engine, texts.first, targetLang: targetLang),
      ];
    }
    try {
      final promptText = buildHyMtBatchPromptText(
        texts,
        targetLang: targetLang,
      );
      final totalChars = texts.fold<int>(0, (sum, text) => sum + text.length);
      final maxTokens = math.min(
        2048,
        math.max(160, (totalChars * 1.45).ceil() + 96),
      );
      final raw = await _generate(
        engine,
        promptText,
        maxTokens: maxTokens,
        stopSequences: hyMtStopSequences,
      );
      final parsed = parseHyMtBatchOutput(raw, texts.length);
      if (parsed != null) return parsed;
    } catch (_) {
      if (_disposed) {
        throw const TranslationException('离线翻译引擎已释放');
      }
      // 批量生成异常或解析失败时按批折半重试，保住上下文与速度；
      // 只有单段才回退逐段翻译。
    }
    if (texts.length == 2) {
      final first = await _translateSegment(
        engine,
        texts[0],
        targetLang: targetLang,
      );
      if (_disposed) {
        throw const TranslationException('离线翻译引擎已释放');
      }
      final second = await _translateSegment(
        engine,
        texts[1],
        targetLang: targetLang,
      );
      return [first, second];
    }
    final middle = texts.length ~/ 2;
    final left = await _translateBatch(
      engine,
      texts.sublist(0, middle),
      targetLang: targetLang,
    );
    if (_disposed) {
      throw const TranslationException('离线翻译引擎已释放');
    }
    final right = await _translateBatch(
      engine,
      texts.sublist(middle),
      targetLang: targetLang,
    );
    return [...left, ...right];
  }

  Future<String> _translateSegment(
    LlamaEngine engine,
    String text, {
    required String targetLang,
  }) async {
    try {
      final promptText = buildHyMtPromptText(text, targetLang: targetLang);
      final maxTokens = math.min(
        2048,
        math.max(64, (text.length * 1.6).ceil() + 24),
      );
      final raw = await _generate(
        engine,
        promptText,
        maxTokens: maxTokens,
        stopSequences: hyMtStopSequences,
      );
      return cleanHyMtOutput(raw);
    } on TranslationException {
      rethrow;
    } catch (error) {
      throw TranslationException('离线翻译失败：$error');
    }
  }

  Future<String> _generate(
    LlamaEngine engine,
    String promptText, {
    required int maxTokens,
    required List<String> stopSequences,
  }) async {
    final rendered = await engine.chatTemplate(
      [LlamaChatMessage.fromText(role: LlamaChatRole.user, text: promptText)],
      addAssistant: true,
      includeTokenCount: false,
    );
    final output = StringBuffer();
    final stream = engine.generate(
      rendered.prompt,
      params: GenerationParams(
        maxTokens: maxTokens,
        temp: 0.7,
        topK: 20,
        topP: 0.6,
        penalty: 1.05,
        stopSequences: stopSequences,
      ),
    );
    await for (final chunk in stream) {
      output.write(chunk);
    }
    return output.toString();
  }

  /// 同一个模型上下文一次只能执行一次生成，用串行队列保护并发调用。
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

  @override
  Future<void> dispose() async {
    _disposed = true;
    final loading = _loading;
    if (loading != null) {
      try {
        await loading;
      } catch (_) {}
    }
    final engine = _engine;
    _engine = null;
    _load = null;
    _loading = null;
    if (engine != null) {
      try {
        await engine.dispose();
      } catch (_) {}
    }
  }
}

class _SegmentTask {
  final int textIndex;
  final int segmentIndex;
  final String text;
  final bool batchable;

  const _SegmentTask({
    required this.textIndex,
    required this.segmentIndex,
    required this.text,
    required this.batchable,
  });
}
