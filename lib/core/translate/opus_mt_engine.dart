import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_onnxruntime/flutter_onnxruntime.dart';

import 'opus_tokenizer.dart';
import 'translation_engine.dart';

/// 离线 OPUS-MT 英译中引擎。模型包解压后包含：
/// encoder_model_quantized.onnx、decoder_model_quantized.onnx、tokenizer.json、
/// config.json（可选）。
class OpusMtOnnxEngine implements TranslationEngine {
  final String modelDir;
  OpusTokenizer? _tokenizer;
  OrtSession? _encoder;
  OrtSession? _decoder;
  int _decoderStartId = 65000;
  int _eosId = 0;
  Future<void>? _initializing;
  final int _maxOutputTokens = 192;

  OpusMtOnnxEngine({required this.modelDir});

  @override
  String get displayName => '离线英译中（OPUS-MT）';

  Future<void> _ensureReady() {
    return _initializing ??= _init();
  }

  Future<void> _init() async {
    final tokenizerFile = File(_path('tokenizer.json'));
    if (!await tokenizerFile.exists()) {
      throw const TranslationException('离线模型缺少分词器文件，请在设置中重新下载模型');
    }
    final tokenizer = OpusTokenizer.fromJsonString(
      await tokenizerFile.readAsString(),
    );
    _tokenizer = tokenizer;
    _eosId = tokenizer.eosId;
    _decoderStartId = tokenizer.decoderStartId ?? 65000;
    final configFile = File(_path('config.json'));
    if (await configFile.exists()) {
      try {
        final config = jsonDecode(await configFile.readAsString());
        if (config is Map<String, dynamic>) {
          if (config['decoder_start_token_id'] is num) {
            _decoderStartId = (config['decoder_start_token_id'] as num).toInt();
          }
          if (config['eos_token_id'] is num) {
            _eosId = (config['eos_token_id'] as num).toInt();
          }
        }
      } catch (_) {
        // 配置损坏时使用 tokenizer/默认值。
      }
    }
    final encoderFile = File(_path('encoder_model_quantized.onnx'));
    final decoderFile = File(_path('decoder_model_quantized.onnx'));
    if (!await encoderFile.exists() || !await decoderFile.exists()) {
      throw const TranslationException('离线模型文件不完整，请在设置中重新下载模型');
    }
    try {
      final ort = OnnxRuntime();
      _encoder = await ort.createSession(
        encoderFile.path,
        options: OrtSessionOptions(intraOpNumThreads: 2),
      );
      _decoder = await ort.createSession(
        decoderFile.path,
        options: OrtSessionOptions(intraOpNumThreads: 2),
      );
    } catch (error) {
      throw TranslationException('离线模型加载失败：$error');
    }
  }

  String _path(String name) =>
      '$modelDir${Platform.pathSeparator}$name';

  @override
  Future<List<String>> translate(
    List<String> texts, {
    String sourceLang = 'auto',
    String targetLang = 'zh',
  }) async {
    if (texts.isEmpty) return const [];
    await _ensureReady();
    final tokenizer = _tokenizer!;
    final result = <String>[];
    for (final text in texts) {
      result.add(await _translateOne(text, tokenizer));
    }
    return result;
  }

  Future<String> _translateOne(String text, OpusTokenizer tokenizer) async {
    final source = text.trim();
    if (source.isEmpty) return text;
    var inputIds = tokenizer.encode(source);
    // 单句最多 256 个源 token，避免超长文本拖垮移动端。
    if (inputIds.length > 256) {
      inputIds = [...inputIds.take(255), tokenizer.eosId];
    }
    final seqLen = inputIds.length;
    final inputTensor = await OrtValue.fromList(
      Int64List.fromList(inputIds),
      [1, seqLen],
    );
    final maskTensor = await OrtValue.fromList(
      Int64List.fromList(List<int>.filled(seqLen, 1)),
      [1, seqLen],
    );
    final encoderOut = await _encoder!.run({
      'input_ids': inputTensor,
      'attention_mask': maskTensor,
    });
    await inputTensor.dispose();
    await maskTensor.dispose();

    final hiddenEntry = encoderOut.entries.firstWhere(
      (entry) => entry.key == 'last_hidden_state',
      orElse: () => encoderOut.entries.first,
    );
    final hidden = hiddenEntry.value;
    final generated = <int>[];
    final decoderIds = <int>[_decoderStartId];
    try {
      for (var step = 0; step < _maxOutputTokens; step++) {
        final decoderInput = await OrtValue.fromList(
          Int64List.fromList(decoderIds),
          [1, decoderIds.length],
        );
        final decoderMask = await OrtValue.fromList(
          Int64List.fromList(List<int>.filled(seqLen, 1)),
          [1, seqLen],
        );
        final Map<String, OrtValue> outputs;
        try {
          outputs = await _decoder!.run({
            'encoder_attention_mask': decoderMask,
            'input_ids': decoderInput,
            'encoder_hidden_states': hidden,
          });
        } finally {
          await decoderInput.dispose();
          await decoderMask.dispose();
        }
        try {
          final logitsEntry = outputs.entries.firstWhere(
            (entry) => entry.key == 'logits',
            orElse: () => outputs.entries.first,
          );
          final logits = logitsEntry.value;
          final flat = await logits.asFlattenedList();
          final vocabSize = tokenizer.vocabSize;
          final offset = (decoderIds.length - 1) * vocabSize;
          var bestId = _decoderStartId;
          var bestValue = double.negativeInfinity;
          for (var i = 0; i < vocabSize; i++) {
            final value = (flat[offset + i] as num).toDouble();
            if (value > bestValue) {
              bestValue = value;
              bestId = i;
            }
          }
          if (bestId == _eosId) break;
          generated.add(bestId);
          decoderIds.add(bestId);
        } finally {
          for (final output in outputs.values) {
            await output.dispose();
          }
        }
      }
    } finally {
      for (final output in encoderOut.values) {
        await output.dispose();
      }
    }
    if (generated.isEmpty) return '';
    return tokenizer.decode(generated);
  }

  @override
  Future<void> dispose() async {
    try {
      await _encoder?.close();
      await _decoder?.close();
    } catch (_) {
      // 释放失败不影响退出。
    }
    _encoder = null;
    _decoder = null;
  }
}
