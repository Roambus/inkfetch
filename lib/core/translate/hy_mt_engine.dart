import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:llamadart/llamadart.dart';

import 'hy_mt_prompt.dart';
import 'translation_engine.dart';

/// 离线 Hy-MT1.5-1.8B（2-bit IQ2_M GGUF）翻译引擎。
///
/// 通过 llamadart 调用 llama.cpp 在本机推理；提示词、采样参数与停止标记
/// 按腾讯混元官方说明配置，逐段翻译为简体中文。
class HyMtEngine implements TranslationEngine {
  final String modelDir;

  LlamaEngine? _engine;
  Future<LlamaEngine>? _loading;
  bool _disposed = false;
  Future<void> _queue = Future<void>.value();

  HyMtEngine({required this.modelDir});

  @override
  String get displayName => '离线翻译（Hy-MT1.5-1.8B 2-bit）';

  /// 预加载模型，减少首次翻译等待。
  Future<void> warmUp() async {
    await _ensureReady();
  }

  Future<LlamaEngine> _ensureReady() async {
    if (_disposed) {
      throw const TranslationException('离线翻译引擎已释放');
    }
    final existing = _engine;
    if (existing != null) return existing;
    final future = _loading ??= _loadEngine();
    try {
      return await future;
    } catch (_) {
      if (identical(_loading, future)) _loading = null;
      rethrow;
    }
  }

  Future<LlamaEngine> _loadEngine() async {
    final file = await _findModelFile();
    try {
      final cores = Platform.numberOfProcessors;
      final maxThreads = Platform.isAndroid || Platform.isIOS ? 4 : 8;
      final threads = math.max(1, math.min(maxThreads, cores));
      final engine = await LlamaEngine.load(
        LlamaModel(ModelSource.path(file.path)),
        params: ModelParams(
          contextSize: 4096,
          device: ComputeDevice.cpu,
          gpuLayers: 0,
          numberOfThreads: threads,
          numberOfThreadsBatch: threads,
          batchSize: 512,
          microBatchSize: 256,
        ),
      );
      if (_disposed) {
        await engine.dispose();
        throw const TranslationException('离线翻译引擎已释放');
      }
      _engine = engine;
      return engine;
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
      final result = <String>[];
      for (final text in texts) {
        final source = text.trim();
        if (source.isEmpty) {
          result.add(text);
          continue;
        }
        final segments = splitHyMtSegments(source);
        final translated = <String>[];
        for (final segment in segments) {
          if (_disposed) {
            throw const TranslationException('离线翻译引擎已释放');
          }
          translated.add(
            await _translateSegment(
              engine,
              segment,
              targetLang: targetLang,
            ),
          );
        }
        final joined = joinHyMtTranslated(translated);
        result.add(joined.isEmpty ? text : joined);
      }
      return result;
    });
  }

  Future<String> _translateSegment(
    LlamaEngine engine,
    String text, {
    required String targetLang,
  }) async {
    try {
      final promptText = buildHyMtPromptText(text, targetLang: targetLang);
      final rendered = await engine.chatTemplate(
        [
          LlamaChatMessage.fromText(
            role: LlamaChatRole.user,
            text: promptText,
          ),
        ],
        addAssistant: false,
        includeTokenCount: false,
      );
      final maxTokens = math.min(
        2048,
        math.max(64, (text.length * 1.6).ceil() + 24),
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
          stopSequences: hyMtStopSequences,
        ),
      );
      await for (final chunk in stream) {
        output.write(chunk);
      }
      return cleanHyMtOutput(output.toString());
    } on TranslationException {
      rethrow;
    } catch (error) {
      throw TranslationException('离线翻译失败：$error');
    }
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
    _loading = null;
    if (engine != null) {
      try {
        await engine.dispose();
      } catch (_) {}
    }
  }
}
