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
  List<int> encode(String text) {
    final normalized = _normalizeWhitespace(text).trim();
    final ids = <int>[];
    if (targetTokenId != null) ids.add(targetTokenId!);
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
    // 中文标点前后不留空格。
    text = text.replaceAllMapped(
      RegExp(r'\s+([，。！？；：、）》】」』”’])'),
      (m) => m.group(1)!,
    );
    text = text.replaceAllMapped(
      RegExp(r'([（《【「『“‘])\s+'),
      (m) => m.group(1)!,
    );
    // 中文后面的半角标点统一转成全角，并去掉标点前的空格。
    text = text.replaceAllMapped(
      RegExp(r'([\u3400-\u9fff])\s*([,.;:!?])'),
      (m) {
        final mark = switch (m.group(2)!) {
          ',' => '，',
          '.' => '。',
          ';' => '；',
          ':' => '：',
          '!' => '！',
          '?' => '？',
          _ => m.group(2)!,
        };
        return '${m.group(1)}$mark';
      },
    );
    // 中文与英文/数字之间保留一个空格，其余多余空白收拢。
    text = text.replaceAll(RegExp(r' {2,}'), ' ').trim();
    return text;
  }

  String _normalizeWhitespace(String input) =>
      input.replaceAll(RegExp(r'\s+'), ' ');

  List<int> _encodeWord(String word) {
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
    return bestIds[n] ?? [unkId];
  }
}
