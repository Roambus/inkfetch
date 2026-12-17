import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_onnxruntime/flutter_onnxruntime.dart';

import 'opus_tokenizer.dart';
import 'translation_engine.dart';

/// 离线 OPUS-MT 英译中引擎。模型包解压后包含：
/// encoder_model_quantized.onnx、decoder_last_logits_quantized.onnx、
/// tokenizer.json、config.json（可选）。
///
/// 新版解码器只输出最后一个时间步的 logits（形状 [1, 1, vocab]），
/// 避免每步把整段序列的 logits 与 present 张量都搬回 Dart 侧；
/// 同时兼容旧版 decoder_model_quantized.onnx。
class OpusMtOnnxEngine implements TranslationEngine {
  final String modelDir;
  OpusTokenizer? _tokenizer;
  OrtSession? _encoder;
  OrtSession? _decoder;
  int _decoderStartId = 65000;
  int _eosId = 0;
  Future<void>? _initializing;
  bool _disposed = false;

  /// 单句最多 256 个源 token，避免超长文本拖垮移动端。
  static const int _maxInputTokens = 256;

  /// 单次解码最多输出多少个 token。
  static const int _maxOutputTokens = 160;

  /// 单个翻译片段的目标 token 上限。短段落整句送进模型，语义更完整；
  /// 只有超过该长度才继续拆分，避免把句子切碎导致译文零乱。
  static const int _segmentTokenLimit = 80;
  static const int _clauseTokenLimit = 60;

  OpusMtOnnxEngine({required this.modelDir});

  @override
  String get displayName => '离线英译中（OPUS-MT）';

  /// 预加载模型与分词器，避免用户点击翻译时才承担首次加载耗时。
  Future<void> warmUp() => _ensureReady();

  Future<void> _ensureReady() {
    if (_disposed) {
      return Future.error(const TranslationException('离线翻译引擎已释放'));
    }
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
    final optimizedDecoder = File(_path('decoder_last_logits_quantized.onnx'));
    final legacyDecoder = File(_path('decoder_model_quantized.onnx'));
    File? decoderFile;
    if (await optimizedDecoder.exists()) {
      decoderFile = optimizedDecoder;
    } else if (await legacyDecoder.exists()) {
      decoderFile = legacyDecoder;
    }
    if (!await encoderFile.exists() || decoderFile == null) {
      throw const TranslationException('离线模型文件不完整，请在设置中重新下载模型');
    }
    try {
      final ort = OnnxRuntime();
      final threads = Platform.numberOfProcessors >= 4
          ? 4
          : Platform.numberOfProcessors;
      final sessionConfigs = <String, String>{};
      if (Platform.isAndroid) {
        // 部分 Android ARM 设备上 KleidiAI 在动态形状推理时内存会持续增长，
        // 导致进程被系统杀掉；关闭后可避免推理过程中闪退。
        sessionConfigs['mlas.disable_kleidiai'] = '1';
      }
      final options = OrtSessionOptions(
        intraOpNumThreads: threads,
        sessionConfigs: sessionConfigs,
      );
      _encoder = await ort.createSession(encoderFile.path, options: options);
      _decoder = await ort.createSession(decoderFile.path, options: options);
    } catch (error) {
      throw TranslationException('离线模型加载失败：$error');
    }
  }

  String _path(String name) => '$modelDir${Platform.pathSeparator}$name';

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
      result.add(await _translateText(text, tokenizer));
    }
    return result;
  }

  /// 长段落按句子 / 从句拆开分别解码：既限制单次解码长度（解码计算随序列
  /// 长度平方增长），也让首段结果更快产出。
  Future<String> _translateText(String text, OpusTokenizer tokenizer) async {
    final source = text.trim();
    if (source.isEmpty) return text;
    final segments = _splitSegments(source, tokenizer);
    if (segments.length == 1) {
      return _translateSegment(source, tokenizer);
    }
    final translatedParts = <String>[];
    for (final segment in segments) {
      final translated = (await _translateSegment(segment, tokenizer)).trim();
      if (translated.isEmpty) continue;
      translatedParts.add(translated);
    }
    final joined = _joinTranslated(translatedParts);
    return joined.isEmpty ? source : joined;
  }

  static String _joinTranslated(List<String> parts) {
    if (parts.isEmpty) return '';
    final buffer = StringBuffer(parts.first);
    for (var i = 1; i < parts.length; i++) {
      final previous = buffer.toString();
      final next = parts[i];
      if (previous.isEmpty) {
        buffer.write(next);
        continue;
      }
      final previousChar = previous[previous.length - 1];
      final nextChar = next[0];
      final needsSpace =
          _isAsciiWordChar(previousChar) && _isAsciiWordChar(nextChar);
      if (needsSpace) buffer.write(' ');
      buffer.write(next);
    }
    return buffer.toString();
  }

  static bool _isAsciiWordChar(String char) {
    final code = char.codeUnitAt(0);
    return (code >= 48 && code <= 57) ||
        (code >= 65 && code <= 90) ||
        (code >= 97 && code <= 122);
  }

  /// 按句末标点切分，再按从句 / 单词拆分过长的部分，保证每段编码长度可控。
  List<String> _splitSegments(String text, OpusTokenizer tokenizer) {
    final sentences = _splitSentences(text);
    final segments = <String>[];
    for (final sentence in sentences) {
      final trimmedSentence = sentence.trim();
      if (trimmedSentence.isEmpty) continue;
      final encoded = tokenizer.encode(trimmedSentence);
      if (encoded.length <= _segmentTokenLimit) {
        segments.add(trimmedSentence);
        continue;
      }
      for (final piece in _splitLongSentence(trimmedSentence, tokenizer)) {
        if (piece.isNotEmpty) segments.add(piece);
      }
    }
    if (segments.isEmpty) return [text];
    return segments;
  }

  List<String> _splitSentences(String text) {
    final result = <String>[];
    var start = 0;
    var i = 0;
    while (i < text.length) {
      final char = text[i];
      final isBoundary = char == '.' ||
          char == '!' ||
          char == '?' ||
          char == ';' ||
          char == '。' ||
          char == '！' ||
          char == '？' ||
          char == '；';
      if (isBoundary) {
        // 英文句点后需跟空白才算句子结束，避免拆开 3.4.0、e.g. 等内容。
        var end = i + 1;
        while (end < text.length && text[end] == '.') {
          end++;
        }
        final hasSpace = end < text.length && _isWhitespace(text[end]);
        final atEnd = end >= text.length;
        if (hasSpace || atEnd) {
          if (char == '.' && _looksLikeAbbreviation(text, start, i)) {
            i = end;
            continue;
          }
          result.add(text.substring(start, end).trim());
          while (end < text.length && _isWhitespace(text[end])) {
            end++;
          }
          start = end;
          i = end;
          continue;
        }
      }
      i++;
    }
    if (start < text.length) {
      final tail = text.substring(start).trim();
      if (tail.isNotEmpty) result.add(tail);
    }
    return result;
  }

  static bool _isWhitespace(String char) =>
      char == ' ' || char == '\t' || char == '\n' || char == '\r';

  static const _abbreviations = {
    'e.g',
    'i.e',
    'etc',
    'vs',
    'mr',
    'mrs',
    'ms',
    'dr',
    'prof',
    'sr',
    'jr',
    'st',
    'no',
    'fig',
    'al',
    'approx',
  };

  static bool _looksLikeAbbreviation(String text, int start, int dotIndex) {
    if (dotIndex <= 0) return false;
    if (dotIndex + 1 < text.length && !_isWhitespace(text[dotIndex + 1])) {
      return true;
    }
    var wordStart = dotIndex - 1;
    while (wordStart >= start && _isLetter(text[wordStart])) {
      wordStart--;
    }
    final word = text.substring(wordStart + 1, dotIndex).toLowerCase();
    if (word.isEmpty) return false;
    if (word.length == 1) {
      // U.S.、a. 这类单字母缩写不单独成句；但 "I." 也可能用于句子（罕见）。
      return true;
    }
    return _abbreviations.contains(word);
  }

  static bool _isLetter(String char) {
    final code = char.codeUnitAt(0);
    return (code >= 65 && code <= 90) || (code >= 97 && code <= 122);
  }

  List<String> _splitLongSentence(String sentence, OpusTokenizer tokenizer) {
    final clauses = <String>[];
    var start = 0;
    var i = 0;
    void flushClause(int end) {
      final clause = sentence.substring(start, end).trim();
      if (clause.isNotEmpty) clauses.add(clause);
      start = end;
    }

    while (i < sentence.length) {
      final char = sentence[i];
      if (char == ',' || char == '，' || char == ':' || char == '：') {
        flushClause(i + 1);
        i++;
        while (i < sentence.length && _isWhitespace(sentence[i])) {
          i++;
        }
        start = i;
        continue;
      }
      i++;
    }
    if (start < sentence.length) flushClause(sentence.length);

    final pieces = <String>[];
    for (final clause in clauses) {
      if (tokenizer.encode(clause).length <= _clauseTokenLimit) {
        pieces.add(clause);
        continue;
      }
      // 从句仍然过长时按空白切分，逐词累加到接近上限。
      final words = clause.split(RegExp(r'\s+'));
      var current = <String>[];
      for (final word in words) {
        current.add(word);
        final candidate = current.join(' ');
        if (tokenizer.encode(candidate).length > _clauseTokenLimit &&
            current.length > 1) {
          current.removeLast();
          pieces.add(current.join(' '));
          current = [word];
        }
      }
      if (current.isNotEmpty) pieces.add(current.join(' '));
    }
    return pieces;
  }

  Future<String> _translateSegment(String text, OpusTokenizer tokenizer) async {
    final source = text.trim();
    if (source.isEmpty) return '';
    var inputIds = tokenizer.encode(source);
    if (inputIds.length > _maxInputTokens) {
      inputIds = [...inputIds.take(_maxInputTokens - 1), tokenizer.eosId];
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
    final maxOutput = (_maxOutputTokens < seqLen * 3
            ? _maxOutputTokens
            : seqLen * 3)
        .clamp(24, _maxOutputTokens)
        .toInt();
    // encoder_attention_mask 在整段解码过程中不变，只创建一次并复用，
    // 避免每个 token 都额外走一次 Tensor 创建与通道传输。
    final decoderMask = await OrtValue.fromList(
      Int64List.fromList(List<int>.filled(seqLen, 1)),
      [1, seqLen],
    );
    try {
      for (var step = 0; step < maxOutput; step++) {
        final decoderInput = await OrtValue.fromList(
          Int64List.fromList(decoderIds),
          [1, decoderIds.length],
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
        }
        try {
          // v3 解码器会直接输出 next_token（模型内完成 argmax），不再需要把
          // 65k 个 logits 传回 Dart 逐个比较；旧模型自动回退兼容。
          OrtValue? nextTokenValue;
          for (final entry in outputs.entries) {
            if (entry.key == 'next_token') {
              nextTokenValue = entry.value;
              break;
            }
          }
          int bestId;
          if (nextTokenValue != null) {
            final values = await nextTokenValue.asFlattenedList();
            if (values.isEmpty) break;
            bestId = (values.first as num).toInt();
          } else {
            final logitsEntry = outputs.entries.firstWhere(
              (entry) => entry.key == 'logits_last',
              orElse: () => outputs.entries.firstWhere(
                (entry) => entry.key == 'logits',
                orElse: () => outputs.entries.first,
              ),
            );
            final logits = logitsEntry.value;
            final flat = await logits.asFlattenedList();
            final vocabSize = tokenizer.vocabSize;
            // 新版解码器只返回最后一步 logits；旧版返回整段序列。
            final offset = flat.length <= vocabSize
                ? 0
                : (decoderIds.length - 1) * vocabSize;
            bestId = _decoderStartId;
            var bestValue = double.negativeInfinity;
            for (var i = 0; i < vocabSize; i++) {
              final value = (flat[offset + i] as num).toDouble();
              if (value > bestValue) {
                bestValue = value;
                bestId = i;
              }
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
      await decoderMask.dispose();
      for (final output in encoderOut.values) {
        await output.dispose();
      }
    }
    if (generated.isEmpty) return '';
    return tokenizer.decode(generated);
  }

  @override
  Future<void> dispose() async {
    _disposed = true;
    try {
      await _encoder?.close();
      await _decoder?.close();
    } catch (_) {
      // 释放失败不影响退出。
    }
    _encoder = null;
    _decoder = null;
    _initializing = null;
  }
}
