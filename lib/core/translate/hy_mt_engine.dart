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
  }) => translateWithProgress(texts, targetLang: targetLang);

  /// 批量翻译并在单个段落完成时回调，用于 12 段大批次下的流式交付。
  Future<List<String>> translateWithProgress(
    List<String> texts, {
    String sourceLang = 'auto',
    String targetLang = 'zh',
    TranslationCancelToken? cancelToken,
    void Function(int index, String translated)? onSegment,
  }) async {
    if (texts.isEmpty) return const [];
    cancelToken?.throwIfCancelled();
    await _ensureReady();
    cancelToken?.throwIfCancelled();
    return _serialize(() async {
      cancelToken?.throwIfCancelled();
      final engine = _engine;
      if (engine == null) {
        throw const TranslationException('离线翻译引擎已释放');
      }
      final parts = List<List<String>?>.filled(texts.length, null);
      final emitted = <int>{};
      void emitIfComplete(int textIndex) {
        final segments = parts[textIndex];
        if (segments == null || segments.any((s) => s.isEmpty)) return;
        if (!emitted.add(textIndex)) return;
        final value = joinHyMtTranslated(segments);
        if (value.isNotEmpty) onSegment?.call(textIndex, value);
      }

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
              // 含换行的片段可能自带段落结构，单独翻译避免编号分隔错位。
              batchable: !segment.contains('\n'),
            ),
          );
        }
      }

      const maxBatchItems = 12;
      const maxBatchChars = 1800;
      var cursor = 0;
      while (cursor < tasks.length) {
        if (_disposed) {
          throw const TranslationException('离线翻译引擎已释放');
        }
        cancelToken?.throwIfCancelled();
        final first = tasks[cursor];
        if (!first.batchable) {
          final one = await _translateSegment(
            engine,
            first.text,
            targetLang: targetLang,
            cancelToken: cancelToken,
          );
          parts[first.textIndex]![first.segmentIndex] = one;
          emitIfComplete(first.textIndex);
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
        final translated = await _translateBatch(
          engine,
          [for (final task in batch) task.text],
          targetLang: targetLang,
          cancelToken: cancelToken,
          onSegment: (i, value) {
            final task = batch[i];
            parts[task.textIndex]![task.segmentIndex] = value;
            emitIfComplete(task.textIndex);
          },
        );
        for (var i = 0; i < batch.length; i++) {
          parts[batch[i].textIndex]![batch[i].segmentIndex] = translated[i];
          emitIfComplete(batch[i].textIndex);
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
    TranslationCancelToken? cancelToken,
    void Function(int index, String translated)? onSegment,
  }) async {
    cancelToken?.throwIfCancelled();
    if (texts.length == 1) {
      final one = await _translateSegment(
        engine,
        texts.first,
        targetLang: targetLang,
        cancelToken: cancelToken,
      );
      onSegment?.call(0, one);
      return [one];
    }
    final results = List<String?>.filled(texts.length, null);
    final emitted = <int>{};
    void emitMissingFrom(Map<int, String> marked) {
      for (var i = 0; i < texts.length; i++) {
        final value = marked[i];
        if (value == null || value.isEmpty || results[i] != null) continue;
        results[i] = value;
        if (emitted.add(i)) onSegment?.call(i, value);
      }
    }

    Future<void> attempt(
      List<int> indices, {
      required bool lowTemp,
      required bool allowPartialEmit,
    }) async {
      final input = [for (final i in indices) texts[i]];
      cancelToken?.throwIfCancelled();
      final promptText = buildHyMtBatchPromptText(
        input,
        targetLang: targetLang,
      );
      final totalChars = input.fold<int>(0, (sum, t) => sum + t.length);
      final maxTokens = math.min(
        2048,
        math.max(160, (totalChars * 1.45).ceil() + 96),
      );
      final raw = await _generate(
        engine,
        promptText,
        maxTokens: maxTokens,
        stopSequences: hyMtStopSequences,
        temp: lowTemp ? 0.15 : 0.25,
        cancelToken: cancelToken,
        onToken: allowPartialEmit
            ? (partial) {
                if (_disposed) return;
                final marked = parseHyMtBatchOutputMap(
                  partial,
                  completeLast: false,
                );
                for (final entry in marked.entries) {
                  final local = entry.key;
                  if (local < 0 || local >= indices.length) continue;
                  final global = indices[local];
                  if (results[global] != null) continue;
                  results[global] = entry.value;
                  if (emitted.add(global)) onSegment?.call(global, entry.value);
                }
              }
            : null,
      );
      final marked = parseHyMtBatchOutputMap(raw);
      final mapped = <int, String>{};
      for (final entry in marked.entries) {
        if (entry.key >= 0 && entry.key < indices.length) {
          mapped[indices[entry.key]] = entry.value;
        }
      }
      emitMissingFrom(mapped);
    }

    // 第一次批量：结构化编号输出 + 较低温度，解析失败时保留已完整回调的段。
    final all = [for (var i = 0; i < texts.length; i++) i];
    var firstFailed = false;
    try {
      await attempt(all, lowTemp: false, allowPartialEmit: true);
    } on TranslationException {
      if (_disposed || (cancelToken?.isCancelled ?? false)) rethrow;
      firstFailed = true;
    } catch (_) {
      if (_disposed) {
        throw const TranslationException('离线翻译引擎已释放');
      }
      if (cancelToken?.isCancelled ?? false) {
        throw const TranslationException('已取消翻译');
      }
      firstFailed = true;
    }
    var missing = [
      for (var i = 0; i < texts.length; i++)
        if (results[i] == null) i,
    ];
    if (missing.isEmpty) return results.cast<String>();

    if (firstFailed && missing.length == texts.length) {
      throw const TranslationException('离线翻译失败：批量生成异常');
    }

    // 只补缺失项：一个缺失时单段短调用；多个缺失时再做一次低温批量，
    // 最坏仍缺则逐段补齐。已成功段绝不再让模型生成。
    if (missing.length == 1) {
      final index = missing.first;
      final value = await _translateSegment(
        engine,
        texts[index],
        targetLang: targetLang,
        temp: 0.15,
        cancelToken: cancelToken,
      );
      results[index] = value;
      if (emitted.add(index)) onSegment?.call(index, value);
    } else {
      try {
        await attempt(missing, lowTemp: true, allowPartialEmit: false);
      } on TranslationException {
        if (_disposed || (cancelToken?.isCancelled ?? false)) rethrow;
      } catch (_) {
        if (_disposed) {
          throw const TranslationException('离线翻译引擎已释放');
        }
        if (cancelToken?.isCancelled ?? false) {
          throw const TranslationException('已取消翻译');
        }
      }
      missing = [
        for (var i = 0; i < texts.length; i++)
          if (results[i] == null) i,
      ];
      for (final index in missing) {
        if (_disposed) {
          throw const TranslationException('离线翻译引擎已释放');
        }
        final value = await _translateSegment(
          engine,
          texts[index],
          targetLang: targetLang,
          temp: 0.15,
          cancelToken: cancelToken,
        );
        results[index] = value;
        if (emitted.add(index)) onSegment?.call(index, value);
      }
    }
    return results.cast<String>();
  }

  Future<String> _translateSegment(
    LlamaEngine engine,
    String text, {
    required String targetLang,
    double temp = 0.7,
    TranslationCancelToken? cancelToken,
  }) async {
    cancelToken?.throwIfCancelled();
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
        temp: temp,
        cancelToken: cancelToken,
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
    double temp = 0.7,
    TranslationCancelToken? cancelToken,
    void Function(String partial)? onToken,
  }) async {
    cancelToken?.throwIfCancelled();
    final rendered = await engine.chatTemplate(
      [LlamaChatMessage.fromText(role: LlamaChatRole.user, text: promptText)],
      addAssistant: true,
      includeTokenCount: false,
    );
    cancelToken?.throwIfCancelled();
    final output = StringBuffer();
    final stream = engine.generate(
      rendered.prompt,
      params: GenerationParams(
        maxTokens: maxTokens,
        temp: temp,
        topK: 20,
        topP: 0.6,
        penalty: 1.05,
        stopSequences: stopSequences,
      ),
    );
    await for (final chunk in stream) {
      cancelToken?.throwIfCancelled();
      output.write(chunk);
      onToken?.call(output.toString());
    }
    return output.toString();
  }

  /// 同一个模型上下文一次只能执行一次生成，用串行队列保护并发调用。
  ///
  /// 排队期间已经取消的任务不会再启动推理，直接跳过并让后面的新任务执行。
  Future<T> _serialize<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    _queue = _queue.then((_) async {
      try {
        if (_disposed) {
          throw const TranslationException('离线翻译引擎已释放');
        }
        completer.complete(await action());
      } catch (error, stackTrace) {
        if (!completer.isCompleted) {
          completer.completeError(error, stackTrace);
        }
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
