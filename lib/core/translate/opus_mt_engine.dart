import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_onnxruntime/flutter_onnxruntime.dart';

import 'opus_tokenizer.dart';
import 'translation_engine.dart';

/// 离线 OPUS-MT 英译中引擎。
///
/// 模型目录支持两种形态：
/// * v4：`decoder_kv_quantized.onnx`，带 KV Cache 的合并解码器。逐 token 解码
///   时不再重复计算历史 token，且把多段文本打包成一个批次一次解码，吞吐量
///   可提升一个数量级；模型内直接输出 next_token，避免把 65k logits 传回 Dart。
/// * v3 兼容：`decoder_last_logits_quantized.onnx` / `decoder_model_quantized.onnx`，
///   逐 token 全量重算，仅作为旧模型包的兜底。
class OpusMtOnnxEngine implements TranslationEngine {
  final String modelDir;
  OpusTokenizer? _tokenizer;
  OrtSession? _encoder;
  OrtSession? _decoder;
  OrtSession? _kvDecoder;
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

  static const int _kvLayers = 6;
  static const int _kvHeads = 8;
  static const int _kvHeadDim = 64;

  /// 复用预填充阶段的零值缓存输入，避免每个批次重复创建平台张量。
  final Map<int, Map<String, OrtValue>> _dummyPastByBatch = {};
  OrtValue? _cacheFlagFalse;
  OrtValue? _cacheFlagTrue;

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
    final kvDecoder = File(_path('decoder_kv_quantized.onnx'));
    final optimizedDecoder = File(_path('decoder_last_logits_quantized.onnx'));
    final legacyDecoder = File(_path('decoder_model_quantized.onnx'));
    File? decoderFile;
    final useKv = await kvDecoder.exists();
    if (useKv) {
      decoderFile = kvDecoder;
    } else if (await optimizedDecoder.exists()) {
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
      final encoder = await ort.createSession(
        encoderFile.path,
        options: options,
      );
      final decoder = await ort.createSession(
        decoderFile.path,
        options: options,
      );
      _encoder = encoder;
      if (useKv) {
        _kvDecoder = decoder;
      } else {
        _decoder = decoder;
      }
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
    if (_kvDecoder != null) {
      return _translateTextsKv(texts, tokenizer);
    }
    final result = <String>[];
    for (final text in texts) {
      result.add(await _translateText(text, tokenizer));
    }
    return result;
  }

  int get _kvBatchSize {
    // 批量越大，每步固定开销摊得越薄；同时 KV Cache 会随批大小线性占用内存，
    // 移动端取保守值，桌面端（4 核以上）取 16。
    if (Platform.isAndroid || Platform.isIOS) return 6;
    final cores = Platform.numberOfProcessors;
    return cores >= 4 ? 16 : 8;
  }

  /// v4 批量翻译：把所有输入文本拆成片段后按长度分桶，整批送入编码器与
  /// 带 KV Cache 的解码器；同一批共享一次逐 token 解码循环。
  Future<List<String>> _translateTextsKv(
    List<String> texts,
    OpusTokenizer tokenizer,
  ) async {
    final plans = List<List<int>?>.filled(texts.length, null);
    final jobs = <_KvJob>[];
    for (var i = 0; i < texts.length; i++) {
      final source = texts[i].trim();
      if (source.isEmpty) continue;
      final segments = _splitSegments(source, tokenizer);
      final indexes = <int>[];
      for (final segment in segments) {
        var ids = tokenizer.encode(segment);
        if (ids.length > _maxInputTokens) {
          ids = [...ids.take(_maxInputTokens - 1), tokenizer.eosId];
        }
        indexes.add(jobs.length);
        jobs.add(_KvJob(segment, ids));
      }
      plans[i] = indexes;
    }
    if (jobs.isEmpty) return texts;

    final results = List<String>.filled(jobs.length, '');
    // 按长度排序后分桶，尽量让同一批里各序列输出长度接近，减少填充浪费。
    final order = [for (var i = 0; i < jobs.length; i++) i]
      ..sort((a, b) => jobs[a].ids.length.compareTo(jobs[b].ids.length));
    final batchSize = _kvBatchSize;
    for (var start = 0; start < order.length; start += batchSize) {
      final end = math.min(start + batchSize, order.length);
      final group = order.sublist(start, end);
      final outputs = await _decodeKvBatch(jobs, group, tokenizer);
      for (var i = 0; i < group.length; i++) {
        results[group[i]] = outputs[i];
      }
    }

    final translated = <String>[];
    for (var i = 0; i < texts.length; i++) {
      final plan = plans[i];
      if (plan == null) {
        translated.add(texts[i]);
        continue;
      }
      final parts = <String>[];
      for (final index in plan) {
        final part = results[index].trim();
        if (part.isNotEmpty) parts.add(part);
      }
      if (parts.isEmpty) {
        translated.add(texts[i].trim());
        continue;
      }
      final joined = _joinTranslated(parts);
      translated.add(joined.isEmpty ? texts[i].trim() : joined);
    }
    return translated;
  }

  Future<Map<String, OrtValue>> _dummyPast(int batch) async {
    final cached = _dummyPastByBatch[batch];
    if (cached != null) return cached;
    final created = <String, OrtValue>{};
    final length = batch * _kvHeads * _kvHeadDim;
    final zeros = Float32List(length);
    try {
      for (var layer = 0; layer < _kvLayers; layer++) {
        for (final kind in const ['decoder.key', 'decoder.value', 'encoder.key', 'encoder.value']) {
          final name = 'past_key_values.$layer.$kind';
          created[name] = await OrtValue.fromList(
            zeros,
            [batch, _kvHeads, 1, _kvHeadDim],
          );
        }
      }
    } catch (_) {
      await _disposeAll(created.values);
      rethrow;
    }
    _dummyPastByBatch[batch] = created;
    return created;
  }

  Future<OrtValue> _cacheFlag(bool value) async {
    if (value) {
      return _cacheFlagTrue ??= await OrtValue.fromList([true], [1]);
    }
    return _cacheFlagFalse ??= await OrtValue.fromList([false], [1]);
  }

  /// 一批片段的完整编码 + KV Cache 解码。返回与 [group] 对齐的译文。
  Future<List<String>> _decodeKvBatch(
    List<_KvJob> jobs,
    List<int> group,
    OpusTokenizer tokenizer,
  ) async {
    final batch = group.length;
    final idLists = [for (final index in group) jobs[index].ids];
    var seqLen = 1;
    for (final ids in idLists) {
      if (ids.length > seqLen) seqLen = ids.length;
    }
    final padId = tokenizer.padId;
    final inputData = Int64List(batch * seqLen)..fillRange(0, batch * seqLen, padId);
    final maskData = Int64List(batch * seqLen);
    for (var b = 0; b < batch; b++) {
      final ids = idLists[b];
      final offset = b * seqLen;
      for (var t = 0; t < ids.length; t++) {
        inputData[offset + t] = ids[t];
        maskData[offset + t] = 1;
      }
    }

    OrtValue? inputIds;
    OrtValue? attentionMask;
    OrtValue? encoderHidden;
    final encoderExtra = <OrtValue>[];
    final encoderPast = <String, OrtValue>{};
    var decoderPast = <String, OrtValue>{};
    final generated = List.generate(batch, (_) => <int>[]);
    final finished = List<bool>.filled(batch, false);
    var doneCount = 0;
    try {
      inputIds = await OrtValue.fromList(inputData, [batch, seqLen]);
      attentionMask = await OrtValue.fromList(maskData, [batch, seqLen]);
      final encoderOutputs = await _encoder!.run({
        'input_ids': inputIds,
        'attention_mask': attentionMask,
      });
      await inputIds.dispose();
      inputIds = null;
      for (final entry in encoderOutputs.entries) {
        if (encoderHidden == null && entry.key == 'last_hidden_state') {
          encoderHidden = entry.value;
        } else if (encoderHidden == null) {
          encoderHidden = entry.value;
        } else {
          encoderExtra.add(entry.value);
        }
      }
      if (encoderHidden == null) {
        throw const TranslationException('离线模型编码器没有返回隐藏状态');
      }

      final decoderStart = Int64List(batch)..fillRange(0, batch, _decoderStartId);
      final startTokens = await OrtValue.fromList(decoderStart, [batch, 1]);
      final dummyPast = await _dummyPast(batch);
      final prefillInputs = <String, OrtValue>{
        'encoder_attention_mask': attentionMask,
        'input_ids': startTokens,
        'encoder_hidden_states': encoderHidden,
        'use_cache_branch': await _cacheFlag(false),
        ...dummyPast,
      };
      final Map<String, OrtValue> prefillOutputs;
      try {
        prefillOutputs = await _kvDecoder!.run(prefillInputs);
      } finally {
        await startTokens.dispose();
      }
      var nextTokens = await _takeNextTokens(prefillOutputs, batch);
      for (var layer = 0; layer < _kvLayers; layer++) {
        final decKey = prefillOutputs.remove('present.$layer.decoder.key');
        final decValue = prefillOutputs.remove('present.$layer.decoder.value');
        final encKey = prefillOutputs.remove('present.$layer.encoder.key');
        final encValue = prefillOutputs.remove('present.$layer.encoder.value');
        if (decKey == null || decValue == null || encKey == null || encValue == null) {
          await _disposeAll(prefillOutputs.values);
          throw const TranslationException('离线模型缺少 KV Cache 输出');
        }
        decoderPast['past_key_values.$layer.decoder.key'] = decKey;
        decoderPast['past_key_values.$layer.decoder.value'] = decValue;
        encoderPast['past_key_values.$layer.encoder.key'] = encKey;
        encoderPast['past_key_values.$layer.encoder.value'] = encValue;
      }
      await _disposeAll(prefillOutputs.values);

      final maxSource = seqLen;
      final maxOutput = (_maxOutputTokens < maxSource * 3
              ? _maxOutputTokens
              : maxSource * 3)
          .clamp(24, _maxOutputTokens)
          .toInt();

      for (var b = 0; b < batch; b++) {
        final token = nextTokens[b];
        if (token == _eosId) {
          finished[b] = true;
          doneCount++;
        } else {
          generated[b].add(token);
        }
      }

      final cacheFlagTrue = await _cacheFlag(true);
      for (var step = 1; step < maxOutput && doneCount < batch; step++) {
        final stepTokens = Int64List(batch);
        for (var b = 0; b < batch; b++) {
          stepTokens[b] = finished[b] ? _eosId : nextTokens[b];
        }
        final stepInput = await OrtValue.fromList(stepTokens, [batch, 1]);
        final stepInputs = <String, OrtValue>{
          'encoder_attention_mask': attentionMask,
          'input_ids': stepInput,
          'encoder_hidden_states': encoderHidden,
          'use_cache_branch': cacheFlagTrue,
          ...encoderPast,
          ...decoderPast,
        };
        final stepOutputs = await _kvDecoder!.run(stepInputs);
        await stepInput.dispose();

        final nextDecoderPast = <String, OrtValue>{};
        Object? missing;
        for (var layer = 0; layer < _kvLayers; layer++) {
          final decKey = stepOutputs.remove('present.$layer.decoder.key');
          final decValue = stepOutputs.remove('present.$layer.decoder.value');
          if (decKey == null || decValue == null) {
            missing = 'present.$layer.decoder';
            if (decKey != null) await decKey.dispose();
            if (decValue != null) await decValue.dispose();
            continue;
          }
          nextDecoderPast['past_key_values.$layer.decoder.key'] = decKey;
          nextDecoderPast['past_key_values.$layer.decoder.value'] = decValue;
        }
        // then 分支里 encoder present 只是占位常量，直接释放，不覆盖首步真实缓存。
        for (var layer = 0; layer < _kvLayers; layer++) {
          final encKey = stepOutputs.remove('present.$layer.encoder.key');
          final encValue = stepOutputs.remove('present.$layer.encoder.value');
          if (encKey != null) await encKey.dispose();
          if (encValue != null) await encValue.dispose();
        }
        // 旧的自注意力缓存已不再需要。
        await _disposeAll(decoderPast.values);
        decoderPast = nextDecoderPast;
        if (missing != null) {
          throw const TranslationException('离线模型推理输出不完整');
        }
        nextTokens = await _takeNextTokens(stepOutputs, batch);
        for (var b = 0; b < batch; b++) {
          if (finished[b]) continue;
          final token = nextTokens[b];
          if (token == _eosId) {
            finished[b] = true;
            doneCount++;
          } else {
            generated[b].add(token);
          }
        }
      }
    } finally {
      if (inputIds != null) await inputIds.dispose();
      if (attentionMask != null) await attentionMask.dispose();
      if (encoderHidden != null) await encoderHidden.dispose();
      await _disposeAll(encoderExtra);
      await _disposeAll(encoderPast.values);
      await _disposeAll(decoderPast.values);
    }

    return [
      for (var b = 0; b < batch; b++)
        generated[b].isEmpty ? '' : tokenizer.decode(generated[b]),
    ];
  }

  /// 从输出里取出 next_token 并释放该张量；返回每行的 token。
  Future<List<int>> _takeNextTokens(
    Map<String, OrtValue> outputs,
    int batch,
  ) async {
    final value = outputs.remove('next_token');
    if (value == null) {
      throw const TranslationException('离线模型没有返回 next_token');
    }
    try {
      final flat = await value.asFlattenedList();
      return [
        for (var i = 0; i < batch; i++)
          i < flat.length ? (flat[i] as num).toInt() : _eosId,
      ];
    } finally {
      await value.dispose();
    }
  }

  Future<void> _disposeAll(Iterable<OrtValue> values) async {
    for (final value in values) {
      try {
        await value.dispose();
      } catch (_) {
        // 释放失败不影响后续流程。
      }
    }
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

  /// v3 兼容路径：无 KV Cache，每步重算整段解码序列。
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
      await _kvDecoder?.close();
      await _decoder?.close();
    } catch (_) {
      // 释放失败不影响退出。
    }
    for (final map in _dummyPastByBatch.values) {
      await _disposeAll(map.values);
    }
    _dummyPastByBatch.clear();
    if (_cacheFlagFalse != null) await _cacheFlagFalse!.dispose();
    if (_cacheFlagTrue != null) await _cacheFlagTrue!.dispose();
    _cacheFlagFalse = null;
    _cacheFlagTrue = null;
    _encoder = null;
    _kvDecoder = null;
    _decoder = null;
    _initializing = null;
  }
}

class _KvJob {
  final String text;
  final List<int> ids;

  const _KvJob(this.text, this.ids);
}
