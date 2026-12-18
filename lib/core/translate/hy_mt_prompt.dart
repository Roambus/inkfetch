/// Hy-MT3-1.8B 的提示词构造、长文本切分与输出清理。
///
/// 这里只包含纯 Dart 逻辑，不依赖原生推理库，便于单元测试。
library;

import 'dart:math' as math;

/// 腾讯混元官方给出的 ZH<=>XX 翻译提示词模板。
String buildHyMtPromptText(String text, {String targetLang = 'zh'}) {
  final target = _targetLanguageNames[targetLang.toLowerCase()] ?? targetLang;
  return '将以下文本翻译为$target，注意只需要输出翻译后的结果，不要额外解释：\n\n$text';
}

/// 批量翻译提示词：用显式编号对齐每个段落。
///
/// 空行是正文里本来就可能出现的内容，模型合并/新增空行时旧解析器只能整批
/// 作废重来。显式编号让解析可以按编号回填，偶发漏段也只补缺失项。
String buildHyMtBatchPromptText(
  List<String> texts, {
  String targetLang = 'zh',
}) {
  final target = _targetLanguageNames[targetLang.toLowerCase()] ?? targetLang;
  final buffer = StringBuffer(
    '将以下编号文本逐段翻译为$target，不要额外解释。'
    '输出必须原样保留每个编号标记（例如 <<<1>>>），'
    '每个编号的译文紧跟在该标记之后，编号之间换行分隔：\n',
  );
  for (var i = 0; i < texts.length; i++) {
    buffer.write('\n<<<${i + 1}>>>\n${texts[i]}\n');
  }
  return buffer.toString();
}

final RegExp _batchMarkerPattern = RegExp(
  r'(?:<<<\s*(\d+)\s*>>>|\[\[\s*(\d+)\s*\]\]|【\s*(\d+)\s*】)',
);

/// 解析结构化批量输出，返回 `编号(0-based) -> 译文`。
///
/// 容错 `[[1]]`、`【1】` 等轻度变体与多余空行；重复编号保留后一个非空译文。
/// [completeLast] 为 false 时（流式推理中），最后一个编号后的内容可能还没
/// 生成完，不纳入结果，避免把半句话当成完整译文回调给界面。
Map<int, String> parseHyMtBatchOutputMap(
  String raw, {
  bool completeLast = true,
}) {
  final text = cleanHyMtOutput(raw)
      .replaceFirst(RegExp(r'^```[A-Za-z0-9_-]*\s*\n'), '')
      .replaceFirst(RegExp(r'\n```\s*$'), '');
  final matches = _batchMarkerPattern.allMatches(text).toList();
  if (matches.isEmpty) return const {};
  final result = <int, String>{};
  for (var i = 0; i < matches.length; i++) {
    final match = matches[i];
    if (!completeLast && i == matches.length - 1) break;
    final rawIndex = match.group(1) ?? match.group(2) ?? match.group(3);
    final oneBased = int.tryParse(rawIndex ?? '');
    if (oneBased == null || oneBased < 1) continue;
    final start = match.end;
    final end = i + 1 < matches.length ? matches[i + 1].start : text.length;
    final value = text.substring(start, end).trim();
    if (value.isEmpty) continue;
    result[oneBased - 1] = value;
  }
  return result;
}

/// 解析批量翻译结果。优先按显式编号提取；只有完全没有编号标记时才兼容旧版
/// 空行分隔输出。缺段或空段返回 null，由上层只重试缺失项。
List<String>? parseHyMtBatchOutput(String raw, int expected) {
  if (expected <= 0) return const [];
  final text = cleanHyMtOutput(raw);
  if (text.isEmpty) return null;
  final marked = parseHyMtBatchOutputMap(text);
  if (marked.isNotEmpty) {
    final values = <String>[];
    for (var i = 0; i < expected; i++) {
      final value = marked[i];
      if (value == null || value.isEmpty) return null;
      values.add(value);
    }
    return values;
  }
  var legacy = text
      .replaceFirst(RegExp(r'^```[A-Za-z0-9_-]*\s*\n'), '')
      .replaceFirst(RegExp(r'\n```\s*$'), '');
  final parts = legacy
      .split(RegExp(r'\r?\n[ \t]*\r?\n+'))
      .map((part) => part.trim())
      .where((part) => part.isNotEmpty)
      .toList();
  if (parts.length != expected) return null;
  return parts;
}

const Map<String, String> _targetLanguageNames = {
  'zh': '中文',
  'zh-hans': '中文',
  'zh-hant': '繁体中文',
  'en': '英语',
  'ja': '日语',
  'ko': '韩语',
  'fr': '法语',
  'de': '德语',
  'es': '西班牙语',
  'pt': '葡萄牙语',
  'it': '意大利语',
  'ru': '俄语',
  'ar': '阿拉伯语',
  'th': '泰语',
  'vi': '越南语',
  'tr': '土耳其语',
  'id': '印尼语',
  'ms': '马来语',
  'hi': '印地语',
  'nl': '荷兰语',
  'pl': '波兰语',
  'uk': '乌克兰语',
};

/// 生成到对话结束标记时立即停止，避免把特殊 token 带进译文。
const List<String> hyMtStopSequences = [
  '<｜hy_place▁holder▁no▁2｜>',
  '<｜hy_EOT｜>',
  '<｜hy_end▁of▁sentence｜>',
  '<｜hy_User｜>',
  '<｜hy_Assistant｜>',
];

const List<String> _instructionMarkers = [
  '不要额外解释：',
  'without additional explanation.',
];

final RegExp _specialTokenPattern = RegExp(r'<｜hy_[^｜]*｜>');

/// 清理模型输出：去掉可能复述的提示词、特殊 token 与首尾空白。
String cleanHyMtOutput(String raw) {
  var text = raw;
  var cut = 0;
  for (final marker in _instructionMarkers) {
    final index = text.lastIndexOf(marker);
    if (index >= 0 && index + marker.length > cut) {
      cut = index + marker.length;
    }
  }
  if (cut > 0) text = text.substring(cut);
  text = text.replaceAll(_specialTokenPattern, '');
  return text.trim();
}

/// 单个片段的最大字符数。超过后按句末标点切分，控制单次推理耗时与 KV 占用。
const int hyMtMaxSegmentChars = 1200;

/// 超长段落按句末标点拆成可控长度的片段；普通段落原样返回。
List<String> splitHyMtSegments(
  String text, {
  int maxChars = hyMtMaxSegmentChars,
}) {
  if (text.length <= maxChars) return [text];
  final segments = <String>[];
  var start = 0;
  while (start < text.length) {
    var end = math.min(text.length, start + maxChars);
    if (end < text.length) {
      // 避免把代理对拆成两半。
      final lastUnit = text.codeUnitAt(end - 1);
      if (lastUnit >= 0xD800 && lastUnit <= 0xDBFF) {
        end--;
      }
      final window = text.substring(start, end);
      var breakAt = -1;
      for (var i = window.length - 1; i > window.length ~/ 2; i--) {
        final char = window[i];
        if (char == '\n' ||
            char == '。' ||
            char == '！' ||
            char == '？' ||
            char == '；' ||
            char == '.' ||
            char == '!' ||
            char == '?' ||
            char == ';') {
          breakAt = i + 1;
          break;
        }
      }
      if (breakAt > 0) end = start + breakAt;
    }
    final segment = text.substring(start, end).trim();
    if (segment.isNotEmpty) segments.add(segment);
    start = end;
  }
  return segments.isEmpty ? [text] : segments;
}

/// 拼接多段译文：相邻 ASCII 单词之间补空格，中文标点之间不额外加空格。
String joinHyMtTranslated(List<String> parts) {
  final buffer = StringBuffer();
  for (final part in parts) {
    final value = part.trim();
    if (value.isEmpty) continue;
    if (buffer.isEmpty) {
      buffer.write(value);
      continue;
    }
    final previous = buffer.toString();
    final previousChar = previous[previous.length - 1];
    final nextChar = value[0];
    if (_isAsciiWordChar(previousChar) && _isAsciiWordChar(nextChar)) {
      buffer.write(' ');
    }
    buffer.write(value);
  }
  return buffer.toString();
}

bool _isAsciiWordChar(String char) {
  final code = char.codeUnitAt(0);
  return (code >= 48 && code <= 57) ||
      (code >= 65 && code <= 90) ||
      (code >= 97 && code <= 122);
}
