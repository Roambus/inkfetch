import 'dart:convert';
import 'dart:math' as math;

/// OPUS-MT 使用的 SentencePiece Unigram 分词器（读取 HuggingFace
/// tokenizer.json）。纯 Dart 实现，避免引入原生 SentencePiece 依赖。
class OpusTokenizer {
  final List<String> _pieces;
  final List<double> _scores;
  final Map<String, int> _pieceToId;
  final int unkId;
  final int eosId;
  final int padId;
  final int? targetTokenId;
  final int? decoderStartId;
  final int maxPieceLength;

  /// 按词缓存分词结果：说明文档里大量重复单词（the/and/下载等），
  /// 避免每次都对同一个词重新跑一遍 Viterbi。
  final Map<String, List<int>> _wordCache = {};

  OpusTokenizer._(
    this._pieces,
    this._scores,
    this._pieceToId, {
    required this.unkId,
    required this.eosId,
    required this.padId,
    required this.targetTokenId,
    required this.decoderStartId,
    required this.maxPieceLength,
  });

  factory OpusTokenizer.fromJsonString(String source) {
    final json = jsonDecode(source);
    if (json is! Map<String, dynamic>) {
      throw const FormatException('tokenizer.json 格式不正确');
    }
    final model = json['model'];
    if (model is! Map<String, dynamic>) {
      throw const FormatException('tokenizer.json 缺少 model');
    }
    final pieces = <String>[];
    final scores = <double>[];
    final pieceToId = <String, int>{};
    final vocab = model['vocab'];
    if (vocab is List) {
      for (var i = 0; i < vocab.length; i++) {
        final entry = vocab[i];
        if (entry is List && entry.length >= 2) {
          final piece = entry[0].toString();
          final score = entry[1] is num ? (entry[1] as num).toDouble() : 0.0;
          pieces.add(piece);
          scores.add(score);
          pieceToId[piece] = i;
        } else if (entry is String) {
          pieces.add(entry);
          scores.add(0);
          pieceToId[entry] = i;
        }
      }
    } else if (vocab is Map) {
      final entries = vocab.entries.toList()
        ..sort((a, b) => (a.value as num).compareTo(b.value as num));
      for (final entry in entries) {
        final id = (entry.value as num).toInt();
        while (pieces.length <= id) {
          pieces.add('');
          scores.add(0);
        }
        pieces[id] = entry.key.toString();
        scores[id] = 0;
        pieceToId[entry.key.toString()] = id;
      }
    }
    if (pieces.isEmpty) {
      throw const FormatException('tokenizer.json 词表为空');
    }
    var added = <Map<String, dynamic>>[];
    final rawAdded = json['added_tokens'];
    if (rawAdded is List) {
      added = rawAdded.whereType<Map<String, dynamic>>().toList();
    }
    int? idOf(String token) {
      final fromVocab = pieceToId[token];
      if (fromVocab != null) return fromVocab;
      for (final item in added) {
        if (item['content'] == token && item['id'] is num) {
          return (item['id'] as num).toInt();
        }
      }
      return null;
    }

    final unkId =
        (model['unk_id'] is num ? (model['unk_id'] as num).toInt() : null) ??
        idOf('<unk>') ??
        1;
    final eosId = idOf('</s>') ?? 0;
    final padId = idOf('<pad>') ?? eosId;
    final targetId = idOf('>>cmn_Hans<<');
    // 大多数 Marian 模型的 decoder_start_token_id 是 pad id。
    final decoderStart = idOf('<pad>') ?? targetId ?? padId;
    var maxLen = 1;
    for (final piece in pieces) {
      if (piece.length > maxLen) maxLen = piece.length;
    }
    return OpusTokenizer._(
      pieces,
      scores,
      pieceToId,
      unkId: unkId,
      eosId: eosId,
      padId: padId,
      targetTokenId: targetId,
      decoderStartId: decoderStart,
      maxPieceLength: math.min(maxLen, 64),
    );
  }

  int get vocabSize => _pieces.length;

  /// 编码单句英文。源文本按空白切词，每个词前加 SentencePiece 的 `▁`。
  ///
  /// 注意：opus-mt-en-zh 是英→中双语模型，源端不需要也不应添加
  /// `>>cmn_Hans<<` 目标语言标记。实测加上该标记会让短句译文明显跑偏
  /// （例如 "Hello, world!" 变成「世间之旅，你好！」），不加时则为
  /// 「你好，世界！」。
  List<int> encode(String text) {
    final normalized = _normalizeWhitespace(text).trim();
    final ids = <int>[];
    if (normalized.isNotEmpty) {
      for (final word in normalized.split(' ')) {
        if (word.isEmpty) continue;
        ids.addAll(_encodeWord(word));
      }
    }
    ids.add(eosId);
    return ids;
  }

  String decode(List<int> ids) {
    final buffer = StringBuffer();
    for (final id in ids) {
      if (id == eosId || id == padId) continue;
      if (id < 0 || id >= _pieces.length) continue;
      final piece = _pieces[id];
      if (piece == '<unk>' || piece == '<pad>' || piece == '</s>') continue;
      buffer.write(piece);
    }
    var text = buffer.toString().replaceAll('▁', ' ').trim();
    // SentencePiece 解码会在中文与标点之间留下多余空格，统一清理。
    text = text.replaceAll(RegExp(r'\s+'), ' ');
    // 中文字符之间不需要空格。
    text = text.replaceAllMapped(
      RegExp(
        r'([\u3400-\u9fff])\s+(?=[\u3400-\u9fff\u3000-\u303f\uff00-\uffef])',
      ),
      (m) => m.group(1)!,
    );
    // 标点前不留空格（兼容半角与全角标点）。
    text = text.replaceAllMapped(
      RegExp(r'\s+([,.!?;:，。！？；：、）》】」』”’])'),
      (m) => m.group(1)!,
    );
    text = text.replaceAllMapped(
      RegExp(r'([（《【「『“‘])\s+'),
      (m) => m.group(1)!,
    );
    // 中文后面的半角标点统一转成全角；重复标点收敛为一个（"..." 保留省略号）。
    text = text.replaceAllMapped(
      RegExp(r'([\u3400-\u9fff])([,.;:!?]+)'),
      (m) {
        final marks = m.group(2)!;
        if (marks.length >= 2 && marks.split('').every((c) => c == '.')) {
          return '${m.group(1)}……';
        }
        final converted = StringBuffer();
        String? last;
        for (var i = 0; i < marks.length; i++) {
          final mark = switch (marks[i]) {
            ',' => '，',
            '.' => '。',
            ';' => '；',
            ':' => '：',
            '!' => '！',
            '?' => '？',
            _ => marks[i],
          };
          if (mark == last) continue;
          converted.write(mark);
          last = mark;
        }
        return '${m.group(1)}$converted';
      },
    );
    // 收敛连续重复的全角标点。
    text = text.replaceAllMapped(
      RegExp(r'([，。！？；：])\1+'),
      (m) => m.group(1)!,
    );
    // 顿号与中文标点后不保留多余空格。
    text = text.replaceAll(RegExp(r'、\s+'), '、');
    text = text.replaceAllMapped(
      RegExp(r'([，。！？；：])\s+(?=[\u3400-\u9fff])'),
      (m) => m.group(1)!,
    );
    // 中文与英文/数字之间保留一个空格，其余多余空白收拢。
    text = text.replaceAll(RegExp(r' {2,}'), ' ').trim();
    return text;
  }

  String _normalizeWhitespace(String input) =>
      input.replaceAll(RegExp(r'\s+'), ' ');

  List<int> _encodeWord(String word) {
    final cached = _wordCache[word];
    if (cached != null) return cached;
    final text = '▁$word';
    final n = text.length;
    final bestScore = List<double>.filled(n + 1, double.negativeInfinity);
    final bestIds = List<List<int>?>.filled(n + 1, null);
    bestScore[0] = 0;
    bestIds[0] = const [];

    for (var i = 0; i < n; i++) {
      if (bestScore[i] == double.negativeInfinity) continue;
      final maxEnd = math.min(n, i + maxPieceLength);
      var hasPiece = false;
      for (var j = i + 1; j <= maxEnd; j++) {
        final sub = text.substring(i, j);
        final id = _pieceToId[sub];
        if (id == null) continue;
        hasPiece = true;
        final score = bestScore[i] + _scores[id];
        if (score > bestScore[j]) {
          bestScore[j] = score;
          bestIds[j] = [...?bestIds[i], id];
        }
      }
      if (!hasPiece) {
        // 没有词表片段时用 unk 占位，保证能继续往后切。
        if (bestIds[i + 1] == null) {
          bestScore[i + 1] = bestScore[i] - 100;
          bestIds[i + 1] = [...?bestIds[i], unkId];
        }
      } else if (bestIds[i + 1] == null) {
        // 至少让下一个位置可达，供后续片段接续。
        final charId = _pieceToId[text[i]] ?? unkId;
        bestScore[i + 1] = bestScore[i] + _scores[charId] - 20;
        bestIds[i + 1] = [...?bestIds[i], charId];
      }
    }
    final result = bestIds[n] ?? [unkId];
    _wordCache[word] = result;
    return result;
  }
}
