/// Markdown 感知的翻译。
///
/// 职责是把说明文本拆成「可以安全交给翻译引擎的部分」和「必须原样保留的
/// 部分」：
///
/// * 围栏代码块、行内代码、链接地址、图片、HTML 标签与徽章不翻译；
/// * 代码块内的注释单独提取，只替换注释正文，代码与注释符号保持原样；
/// * 专有名词、路径、版本号、命令行参数、全大写缩写用占位符保护；
/// * 翻译后校验占位符，若被引擎改写则退化为逐段翻译，保证结构不损坏。
library;

import 'language_detect.dart';
import 'translation_engine.dart';

typedef TranslateBatch = Future<List<String>> Function(List<String> texts);
typedef TranslateBatchPartial = Future<List<String>> Function(
  List<String> texts,
  void Function(int index, String translated) onOne,
);

Future<String> translateMarkdownDocument(
  String markdown,
  TranslateBatch translateBatch, {
  TranslateBatchPartial? translateBatchPartial,
  void Function(String markdown)? onPartial,
  void Function(String message)? onProgress,
  void Function(TranslationProgress progress)? onStructuredProgress,
  TranslationCancelToken? cancelToken,
  int firstBatchItems = 1,
  int batchItems = 12,
}) =>
    _MarkdownTranslator(
      translateBatch,
      translateBatchPartial: translateBatchPartial,
    ).run(
      markdown,
      onPartial: onPartial,
      onProgress: onProgress,
      onStructuredProgress: onStructuredProgress,
      cancelToken: cancelToken,
      firstBatchItems: firstBatchItems,
      batchItems: batchItems,
    );

class _Part {
  final String text;
  final bool literal;

  const _Part.literal(this.text) : literal = true;
  const _Part.text(this.text) : literal = false;
}

class _Unit {
  final int lineIndex;
  final List<int> dropLineIndexes;
  final List<_Part> parts;

  _Unit(this.lineIndex, List<_Part> rawParts, [this.dropLineIndexes = const []])
    : parts = _mergeLiterals(rawParts);

  /// 相邻 literal 合并成一个占位符：`**` 原来是两个 `*` literal，
  /// 合并后只占一个标记，既减少占位符数量也降低模型改写概率。
  static List<_Part> _mergeLiterals(List<_Part> raw) {
    final merged = <_Part>[];
    for (final part in raw) {
      if (part.literal && merged.isNotEmpty && merged.last.literal) {
        merged[merged.length - 1] = _Part.literal(merged.last.text + part.text);
      } else {
        merged.add(part);
      }
    }
    return merged;
  }

  String get template {
    var literalIndex = 0;
    final buffer = StringBuffer();
    for (final part in parts) {
      if (part.literal) {
        buffer.write(_tokenForIndex(literalIndex++));
      } else {
        buffer.write(part.text);
      }
    }
    return buffer.toString();
  }

  int get literalCount => parts.where((p) => p.literal).length;

  List<String> get textParts => [
    for (final part in parts)
      if (!part.literal) part.text,
  ];

  /// 占位符完整时恢复原文；返回 null 表示需要走逐段翻译的回退路径。
  String? restore(String translated) {
    final literals = [
      for (final part in parts)
        if (part.literal) part.text,
    ];
    for (var i = 0; i < literals.length; i++) {
      final token = _tokenForIndex(i);
      final count = _markerPattern(token).allMatches(translated).length;
      if (count == 0) return null;
      // 普通专名（YAML、GitHub 等）被引擎重复输出时仍可安全还原，例如
      // “A parser for YAML, a ... standard” 被译成“用于 YAML 的解析器，YAML 是…”。
      // 但 Markdown 标记、链接、URL、路径等结构 literal 必须严格只出现一次，
      // 否则宁可走逐段回退，也不能生成重复的链接或破坏格式。
      if (count > 1 && !_isRepeatableLiteral(literals[i])) return null;
    }
    // 记录原文模板里每个占位符两侧是否有空白。模型把英文译成中文时常吞掉
    // `GitHub **bold**` 这类强调标记前的空格，而 CommonMark 要求强调标记
    // 放在 ASCII 字母后时必须紧邻空白或标点才能解析，缺失时补回空格。
    final templateText = template;
    final spaceBefore = List<bool>.filled(literals.length, false);
    final spaceAfter = List<bool>.filled(literals.length, false);
    for (var i = 0; i < literals.length; i++) {
      final token = _tokenForIndex(i);
      final at = templateText.indexOf(token);
      if (at < 0) continue;
      spaceBefore[i] = at > 0 && _isWhitespace(templateText[at - 1]);
      final after = at + token.length;
      spaceAfter[i] =
          after < templateText.length && _isWhitespace(templateText[after]);
    }
    return translated.replaceAllMapped(_anyMarkerPattern, (match) {
      final index = _indexFromAlpha(match.group(1) ?? '');
      if (index == null || index < 0 || index >= literals.length) {
        return match.group(0) ?? '';
      }
      final literal = literals[index];
      var prefix = '';
      var suffix = '';
      if (_emphasisMarkerPattern.hasMatch(literal)) {
        if (spaceBefore[index] &&
            match.start > 0 &&
            !_isWhitespace(translated[match.start - 1])) {
          prefix = ' ';
        }
        if (spaceAfter[index] &&
            match.end < translated.length &&
            !_isWhitespace(translated[match.end])) {
          suffix = ' ';
        }
      }
      return '$prefix$literal$suffix';
    });
  }

  static bool _isWhitespace(String char) => char.trim().isEmpty;
}

final RegExp _emphasisMarkerPattern = RegExp(r'^(\*{1,3}|_{1,3}|~{2})$');

/// 允许在译文中安全重复的普通专名：只含字母数字及常见连接符，
/// 不含 Markdown 标记、斜杠、冒号或空白。
final RegExp _repeatableLiteralPattern = RegExp(
  r'^[A-Za-z0-9][A-Za-z0-9._+-]+$',
);

bool _isRepeatableLiteral(String literal) =>
    _repeatableLiteralPattern.hasMatch(literal);

/// 方括号字母占位符：`[`、`]` 与字母在各语言的 BPE 词表中很常见，
/// 模型更容易原样保留 `[INKPAX]`，减少占位符被改写导致整段退化为逐段翻译。
String _tokenForIndex(int index) => '[INKP${_alphaForIndex(index)}X]';

final RegExp _anyMarkerPattern = RegExp(r'\[\s*INKP([A-Z]+)X\s*\]');

RegExp _markerPattern(String token) {
  final inner = token.substring(1, token.length - 1);
  return RegExp('\\[\\s*${RegExp.escape(inner)}\\s*\\]');
}

String _alphaForIndex(int index) {
  var value = index;
  final buffer = StringBuffer();
  do {
    buffer.write(String.fromCharCode(65 + (value % 26)));
    value = value ~/ 26 - 1;
  } while (value >= 0);
  return buffer.toString().split('').reversed.join();
}

int? _indexFromAlpha(String value) {
  if (value.isEmpty) return null;
  var index = 0;
  for (final code in value.codeUnits) {
    if (code < 65 || code > 90) return null;
    index = index * 26 + (code - 64);
  }
  return index - 1;
}

class _MarkdownTranslator {
  final TranslateBatch _translate;
  final TranslateBatchPartial? _translatePartial;
  final List<String> _lines = [];
  final Set<int> _droppedLines = {};

  _MarkdownTranslator(
    this._translate, {
    TranslateBatchPartial? translateBatchPartial,
  }) : _translatePartial = translateBatchPartial;

  String _compose() {
    final out = <String>[];
    for (var i = 0; i < _lines.length; i++) {
      if (_droppedLines.contains(i)) continue;
      out.add(_lines[i]);
    }
    return out.join('\n');
  }

  Future<String> run(
    String markdown, {
    void Function(String markdown)? onPartial,
    void Function(String message)? onProgress,
    void Function(TranslationProgress progress)? onStructuredProgress,
    TranslationCancelToken? cancelToken,
    int firstBatchItems = 1,
    int batchItems = 12,
  }) async {
    final rawLines = markdown.split('\n');
    _lines
      ..clear()
      ..addAll(rawLines);
    _droppedLines.clear();
    final units = <_Unit>[];
    var inFence = false;
    var fenceChar = '`';
    var fenceLength = 3;
    var language = '';
    var blockCommentKind = _BlockComment.none;

    for (var i = 0; i < rawLines.length; i++) {
      final line = rawLines[i];
      if (!inFence) {
        final match = RegExp(r'^\s{0,3}(`{3,}|~{3,})(.*)$').firstMatch(line);
        if (match != null) {
          inFence = true;
          final marker = match.group(1)!;
          fenceChar = marker[0];
          fenceLength = marker.length;
          language = _fenceLanguage(match.group(2) ?? '');
          blockCommentKind = _BlockComment.none;
          continue;
        }
        if (_isLinkReferenceDefinition(line)) continue;
        // 连续的自然段软换行合并成一段再翻译，避免半句话被拆开译得零碎。
        if (_isPlainProseLine(line)) {
          final group = <int>[i];
          var merged = line.trim();
          var j = i + 1;
          while (j < rawLines.length &&
              _isPlainProseLine(rawLines[j]) &&
              !rawLines[j - 1].endsWith('  ')) {
            merged = '$merged ${rawLines[j].trim()}';
            group.add(j);
            j++;
          }
          if (group.length > 1) {
            final parts = _tokenizeProseLine(merged);
            if (parts != null && !_partsLookChinese(parts)) {
              final dropped = <int>[];
              for (final index in group.skip(1)) {
                dropped.add(index);
                _droppedLines.add(index);
              }
              units.add(_Unit(i, parts, dropped));
            }
            i = j - 1;
            continue;
          }
        }
        final parts = _tokenizeProseLine(line);
        if (parts != null && !_partsLookChinese(parts)) {
          units.add(_Unit(i, parts));
        }
      } else {
        final close = RegExp(r'^\s{0,3}(`{3,}|~{3,})\s*$').firstMatch(line);
        if (close != null &&
            close.group(1)![0] == fenceChar &&
            close.group(1)!.length >= fenceLength) {
          inFence = false;
          language = '';
          blockCommentKind = _BlockComment.none;
          continue;
        }
        final result = _tokenizeCodeLine(
          line,
          language: language,
          incomingBlock: blockCommentKind,
        );
        blockCommentKind = result.$2;
        if (result.$1 != null && !_partsLookChinese(result.$1!)) {
          units.add(_Unit(i, result.$1!));
        }
      }
    }

    if (units.isEmpty) return markdown;

    final templates = <String>[];
    final seen = <String>{};
    final unitsByTemplate = <String, List<_Unit>>{};
    for (final unit in units) {
      final template = unit.template;
      if (seen.add(template)) templates.add(template);
      unitsByTemplate.putIfAbsent(template, () => []).add(unit);
    }

    // 分批翻译模板：首批尽量小，让页面顶部内容最快出现在译文里；
    // 后续按较大批次处理，减少引擎调用次数。
    final totalTemplates = templates.length;
    final cumulativeChars = <int>[0];
    for (final template in templates) {
      cumulativeChars.add(cumulativeChars.last + template.length);
    }
    final totalChars = cumulativeChars.last;
    final totalStopwatch = Stopwatch()..start();
    var completedTemplates = 0;
    var retryCount = 0;
    void emitStructured(TranslationPhase phase) {
      final completedChars =
          cumulativeChars[completedTemplates.clamp(0, totalTemplates)];
      int? etaSeconds;
      // 首批（常只有 1 个模板）会经历建连和引擎首批延迟，若拿它按字符数
      // 直接外推，20 段文档刚译完 1 段就会显示“约剩 4 分钟”，实际 3 秒后
      // 就完成。至少完成 3 段且 25% 字符后才估算剩余时间，宁可不显示也
      // 不给用户错误预期。
      if (phase == TranslationPhase.translating &&
          completedTemplates >= 3 &&
          completedChars * 4 >= totalChars &&
          completedChars < totalChars) {
        final elapsedMs = totalStopwatch.elapsedMilliseconds;
        if (elapsedMs > 200) {
          final remainingChars = totalChars - completedChars;
          etaSeconds = (elapsedMs * remainingChars / completedChars / 1000)
              .ceil();
        }
      }
      onStructuredProgress?.call(
        TranslationProgress(
          phase: phase,
          completedTemplates: completedTemplates,
          totalTemplates: totalTemplates,
          completedChars: completedChars,
          totalChars: totalChars,
          elapsed: totalStopwatch.elapsed,
          etaSeconds: etaSeconds,
          retryCount: retryCount,
        ),
      );
    }

    emitStructured(TranslationPhase.translating);
    var cursor = 0;
    var batchIndex = 0;
    while (cursor < templates.length) {
      cancelToken?.throwIfCancelled();
      final batchSize = batchIndex == 0
          ? (firstBatchItems < 1 ? 1 : firstBatchItems)
          : (batchItems < 1 ? 1 : batchItems);
      final end = (cursor + batchSize).clamp(0, templates.length).toInt();
      final batch = templates.sublist(cursor, end);
      final batchStart = cursor;
      cursor = end;
      batchIndex++;

      final translated = _translatePartial != null
          ? await _translatePartial(batch, (index, value) {
              if (index < 0 || index >= batch.length) return;
              cancelToken?.throwIfCancelled();
              final affected = unitsByTemplate[batch[index]]!;
              var applied = false;
              for (final unit in affected) {
                final restored = unit.restore(value);
                if (restored != null) {
                  _lines[unit.lineIndex] = restored;
                  applied = true;
                }
              }
              if (applied) {
                completedTemplates = (batchStart + index + 1).clamp(
                  0,
                  totalTemplates,
                );
                emitStructured(TranslationPhase.translating);
                onPartial?.call(_compose());
              }
            })
          : await _translate(batch);
      if (translated.length != batch.length) {
        throw StateError('翻译结果数量与请求不一致');
      }

      final failed = <_Unit>[];
      for (var i = 0; i < batch.length; i++) {
        final affected = unitsByTemplate[batch[i]]!;
        for (final unit in affected) {
          final restored = unit.restore(translated[i]);
          if (restored != null) {
            _lines[unit.lineIndex] = restored;
          } else {
            failed.add(unit);
          }
        }
      }

      if (failed.isNotEmpty) {
        cancelToken?.throwIfCancelled();
        retryCount++;
        emitStructured(TranslationPhase.retrying);
        final texts = <String>[];
        for (final unit in failed) {
          texts.addAll(unit.textParts);
        }
        final fallback = await _translate(texts);
        if (fallback.length != texts.length) {
          throw StateError('逐段翻译结果数量与请求不一致');
        }
        var fallbackCursor = 0;
        for (final unit in failed) {
          final buffer = StringBuffer();
          for (final part in unit.parts) {
            if (part.literal) {
              buffer.write(part.text);
            } else {
              buffer.write(fallback[fallbackCursor++]);
            }
          }
          _lines[unit.lineIndex] = buffer.toString();
        }
      }

      completedTemplates = cursor;
      onProgress?.call('正在翻译 $cursor/${templates.length} 段');
      emitStructured(
        cursor >= templates.length
            ? TranslationPhase.done
            : TranslationPhase.translating,
      );
      if (onPartial != null && cursor < templates.length) {
        onPartial(_compose());
      }
    }

    if (completedTemplates >= totalTemplates) {
      emitStructured(TranslationPhase.done);
    }
    return _compose();
  }

  /// 块级语言检测：已经是中文正文的段落保留原文，避免中英混排的 README
  /// 把中文段落再次送去翻译；日文、韩文会因为假名/谚文被识别为需要翻译。
  static bool _partsLookChinese(List<_Part> parts) {
    final text = StringBuffer();
    for (final part in parts) {
      if (part.literal) continue;
      text.write(part.text);
    }
    return looksLikeChinese(text.toString());
  }

  /// 是否是可以与相邻行合并为一个段落的普通正文行。
  static bool _isPlainProseLine(String line) {
    final trimmed = line.trim();
    if (trimmed.isEmpty) return false;
    if (line.startsWith('    ') || line.startsWith('\t')) return false;
    if (trimmed.startsWith('#')) return false;
    if (trimmed.startsWith('>')) return false;
    if (trimmed.startsWith('|')) return false;
    if (trimmed.startsWith('<')) return false;
    if (trimmed.startsWith('![') || trimmed.startsWith('[![')) return false;
    if (RegExp(r'^(?:[-*+]|\d+[.)])\s+').hasMatch(trimmed)) return false;
    if (RegExp(r'^(`{3,}|~{3,})').hasMatch(trimmed)) return false;
    if (RegExp(r'^(?:---+|\*\*\*+|___+|=+)\s*$').hasMatch(trimmed)) {
      return false;
    }
    if (RegExp(r'^\[[^\]]+\]:').hasMatch(trimmed)) return false;
    if (trimmed.startsWith('<!--')) return false;
    return true;
  }

  static bool _isLinkReferenceDefinition(String line) =>
      RegExp(r'^\s{0,3}\[[^\]]+\]:\s*\S+').hasMatch(line);

  static String _fenceLanguage(String info) {
    final trimmed = info.trim();
    if (trimmed.isEmpty) return '';
    final first = trimmed.split(RegExp(r'\s+')).first.toLowerCase();
    // ```{.python} 这种写法也认。
    return first.replaceAll(RegExp(r'[{}.:]'), '');
  }

  List<_Part>? _tokenizeProseLine(String line) {
    if (line.trim().isEmpty) return null;
    // 纯表格分隔线、分割线、缩进空行无需翻译；支持任意语种的字母。
    if (!_hasLetter(line)) return null;
    final parts = <_Part>[];
    var index = 0;

    // 行首 Markdown 块标记原样保留。
    final prefix = RegExp(
      r'^(\s*(?:#{1,6}\s+|>\s*|(?:[-*+]|\d+[.)])\s+(?:\[[ xX]\]\s+)?)?)',
    ).firstMatch(line);
    if (prefix != null && prefix.group(0)!.isNotEmpty) {
      parts.add(_Part.literal(prefix.group(0)!));
      index = prefix.group(0)!.length;
    }

    final buffer = StringBuffer();
    void flushText() {
      if (buffer.isEmpty) return;
      final value = buffer.toString();
      buffer.clear();
      _appendProtectedText(parts, value);
    }

    while (index < line.length) {
      final char = line[index];

      // 反斜杠转义：保留转义序列，不翻译标点。
      if (char == '\\' && index + 1 < line.length) {
        final next = line[index + 1];
        if (RegExp(r'[\\`*_{}\[\]()#+\-.!>~|]').hasMatch(next)) {
          flushText();
          parts.add(_Part.literal(line.substring(index, index + 2)));
          index += 2;
          continue;
        }
      }

      // 行内代码、多反引号代码。
      if (char == '`') {
        var run = 1;
        while (index + run < line.length && line[index + run] == '`') {
          run++;
        }
        final fence = '`' * run;
        final close = line.indexOf(fence, index + run);
        if (close >= 0) {
          flushText();
          parts.add(_Part.literal(line.substring(index, close + run)));
          index = close + run;
          continue;
        }
      }

      // 图片：地址保持原样，alt 文本可翻译（徽章图标保持原文）。
      if (char == '!' && index + 1 < line.length && line[index + 1] == '[') {
        final end = _findClosingParenAfterBracket(line, index + 1);
        if (end != null) {
          flushText();
          final boundary = line.indexOf('](', index + 1);
          final alt = boundary > index
              ? line.substring(index + 2, boundary)
              : '';
          final altParts = alt.trim().isEmpty
              ? const <_Part>[]
              : _tokenizeInlineText(alt);
          final hasAltText = altParts.any(
            (p) => !p.literal && p.text.trim().isNotEmpty,
          );
          if (!hasAltText) {
            parts.add(_Part.literal(line.substring(index, end)));
          } else {
            parts.add(const _Part.literal('!['));
            parts.addAll(altParts);
            parts.add(_Part.literal(line.substring(boundary, end)));
          }
          index = end;
          continue;
        }
      }

      // 链接：保留 [ 与 ](url)，链接文字作为正文翻译。
      if (char == '[') {
        final boundary = line.indexOf('](', index + 1);
        if (boundary > index) {
          final end = _findMatchingParen(line, boundary + 1);
          if (end != null) {
            flushText();
            parts.add(const _Part.literal('['));
            final label = line.substring(index + 1, boundary);
            final labelParts = _tokenizeInlineText(label);
            if (labelParts.isEmpty) {
              parts.add(_Part.literal(label));
            } else {
              parts.addAll(labelParts);
            }
            parts.add(_Part.literal(line.substring(boundary, end)));
            index = end;
            continue;
          }
        }
      }

      // HTML 注释/标签、自动链接。
      if (char == '<') {
        final end = line.indexOf('>', index + 1);
        if (end > index) {
          flushText();
          parts.add(_Part.literal(line.substring(index, end + 1)));
          index = end + 1;
          continue;
        }
      }

      // 裸 URL / 邮箱。
      final rest = line.substring(index);
      final urlMatch = RegExp(
        r'^(?:https?://|www\.)[^\s<>()\[\]]+',
        caseSensitive: false,
      ).firstMatch(rest);
      if (urlMatch != null) {
        flushText();
        var url = urlMatch.group(0)!;
        // 句末标点通常不属于 URL。
        final trailing = RegExp(r'[.,;:!?]+$').firstMatch(url);
        if (trailing != null) {
          url = url.substring(0, url.length - trailing.group(0)!.length);
        }
        parts.add(_Part.literal(url));
        index += url.length;
        continue;
      }

      // Markdown 强调/删除线/表格竖线等标记原样保留。
      if (char == '|' ||
          char == '*' ||
          char == '~' ||
          char == '#' ||
          char == '>') {
        flushText();
        parts.add(_Part.literal(char));
        index++;
        continue;
      }
      if (char == '_') {
        final prev = index > 0 ? line[index - 1] : '';
        final next = index + 1 < line.length ? line[index + 1] : '';
        final insideWord =
            RegExp(r'[A-Za-z0-9]').hasMatch(prev) &&
            RegExp(r'[A-Za-z0-9]').hasMatch(next);
        if (!insideWord) {
          flushText();
          parts.add(const _Part.literal('_'));
          index++;
          continue;
        }
      }

      buffer.write(char);
      index++;
    }
    flushText();

    final hasText = parts.any((p) => !p.literal && p.text.trim().isNotEmpty);
    if (!hasText) return null;
    return parts;
  }

  List<_Part> _tokenizeInlineText(String text) {
    final buffer = StringBuffer();
    final parts = <_Part>[];
    void flush() {
      if (buffer.isEmpty) return;
      _appendProtectedText(parts, buffer.toString());
      buffer.clear();
    }

    var index = 0;
    while (index < text.length) {
      final char = text[index];
      if (char == '`') {
        var run = 1;
        while (index + run < text.length && text[index + run] == '`') {
          run++;
        }
        final fence = '`' * run;
        final close = text.indexOf(fence, index + run);
        if (close >= 0) {
          flush();
          parts.add(_Part.literal(text.substring(index, close + run)));
          index = close + run;
          continue;
        }
      }
      if (char == '[' ||
          char == '!' ||
          char == '*' ||
          char == '~' ||
          char == '|') {
        flush();
        parts.add(_Part.literal(char));
        index++;
        continue;
      }
      buffer.write(char);
      index++;
    }
    flush();
    return parts;
  }

  /// 把一段正文进一步切成「专有名词 literal」和「可翻译 text」。
  void _appendProtectedText(List<_Part> parts, String text) {
    if (text.isEmpty) return;
    final patterns = <RegExp>[
      // 邮箱、URL。
      RegExp(
        r'https?://[^\s<>()\[\]]+|www\.[^\s<>()\[\]]+|\S+@\S+\.\S+',
        caseSensitive: false,
      ),
      // 路径或 owner/repo（至少一个斜杠）。
      RegExp(r'(?:[A-Za-z0-9._-]+/)+[A-Za-z0-9._-]+'),
      // 文件名/域名样式：pubspec.yaml、main.dart、example.com。
      RegExp(r'\b[A-Za-z0-9_-]+\.[A-Za-z][A-Za-z0-9]{1,10}\b'),
      // 下划线标识符或全大写环境变量。
      RegExp(r'\b[A-Za-z][A-Za-z0-9]*_[A-Za-z0-9_]+\b'),
      // 版本号或 tag。
      RegExp(r'\bv?\d+\.\d+(?:\.\d+)?(?:[-+][A-Za-z0-9.-]+)?\b'),
      // 命令行参数（出现在空白或行首之后）。
      RegExp(r'(?:^|\s)(--?[A-Za-z][A-Za-z0-9_-]*)'),
      // 驼峰式专有名词（InkFetch、GitHub、JavaScript、macOS 等）。
      RegExp(r'\b[A-Za-z]*[a-z][A-Z][A-Za-z0-9]*\b'),
      // 全大写缩写（API、README、SHA 等）。
      RegExp(r'\b[A-Z][A-Z0-9]{2,}(?:[-_][A-Z0-9]+)*\b'),
      // 两字母技术缩写（PR/UI/CI 等）；排除常见英文介词/代词。
      RegExp(r'\b(?:PR|UI|UX|CI|CD|OS|DB|IO|AI|ID|IP|QA|AR|VR|2D|3D)\b'),
      // 常见技术专有名词固定写法。
      RegExp(
        r'\b(?:GitHub|GitLab|Flutter|Dart|Android|Windows|Linux|macOS|iOS|'
        r'JavaScript|TypeScript|Python|Rust|Golang|Docker|Kubernetes|'
        r'Node\.js|npm|Markdown|HTML|CSS|SQL|JSON|YAML|HTTP|HTTPS|API|CLI|SDK)\b',
      ),
    ];

    // 用一个合并的匹配区间列表，避免多个规则互相切碎同一片段。
    final spans = <(int, int)>[];
    for (final pattern in patterns) {
      for (final match in pattern.allMatches(text)) {
        var start = match.start;
        var end = match.end;
        // 参数规则带上前导空白时把空白留在正文里。
        if (match.groupCount >= 1 && match.group(1) != null) {
          final groupStart = text.indexOf(match.group(1)!, match.start);
          start = groupStart;
        }
        if (start >= end) continue;
        spans.add((start, end));
      }
    }
    if (spans.isEmpty) {
      parts.add(_Part.text(text));
      return;
    }
    spans.sort((a, b) => a.$1.compareTo(b.$1));
    final merged = <(int, int)>[];
    for (final span in spans) {
      if (merged.isEmpty || span.$1 >= merged.last.$2) {
        merged.add(span);
      } else if (span.$2 > merged.last.$2) {
        merged[merged.length - 1] = (merged.last.$1, span.$2);
      }
    }
    var cursor = 0;
    for (final span in merged) {
      if (span.$1 > cursor) {
        parts.add(_Part.text(text.substring(cursor, span.$1)));
      }
      parts.add(_Part.literal(text.substring(span.$1, span.$2)));
      cursor = span.$2;
    }
    if (cursor < text.length) {
      parts.add(_Part.text(text.substring(cursor)));
    }
  }

  int? _findMatchingParen(String line, int openIndex) {
    if (openIndex >= line.length || line[openIndex] != '(') return null;
    var depth = 0;
    for (var i = openIndex; i < line.length; i++) {
      final c = line[i];
      if (c == '\\') {
        i++;
        continue;
      }
      if (c == '(') depth++;
      if (c == ')') {
        depth--;
        if (depth == 0) return i + 1;
      }
    }
    return null;
  }

  int? _findClosingParenAfterBracket(String line, int openBracket) {
    final boundary = line.indexOf('](', openBracket + 1);
    if (boundary < 0) return null;
    return _findMatchingParen(line, boundary + 1);
  }

  static bool _hasLetter(String value) {
    for (final rune in value.runes) {
      if (_isLetterRune(rune)) return true;
    }
    return false;
  }

  static bool _isLetterRune(int rune) =>
      (rune >= 0x41 && rune <= 0x5A) ||
      (rune >= 0x61 && rune <= 0x7A) ||
      (rune >= 0x00C0 && rune <= 0x02AF) ||
      (rune >= 0x0370 && rune <= 0x1FFF) ||
      (rune >= 0x2E80 && rune <= 0x9FFF) ||
      (rune >= 0xA960 && rune <= 0xA97F) ||
      (rune >= 0xAC00 && rune <= 0xD7FF) ||
      (rune >= 0xF900 && rune <= 0xFAFF);

  // ── 代码块注释 ──────────────────────────────────────────────

  (List<_Part>?, _BlockComment) _tokenizeCodeLine(
    String line, {
    required String language,
    required _BlockComment incomingBlock,
  }) {
    final style = _commentStyle(language);
    if (style == _CommentStyle.none) return (null, incomingBlock);

    if (style == _CommentStyle.html) {
      return _tokenizeHtmlCommentLine(line, incomingBlock);
    }

    var block = incomingBlock;
    final parts = <_Part>[];
    final buffer = StringBuffer();
    var index = 0;

    // 多行块注释的续行常常以 ` * ` 开头，把它当作装饰原样保留。
    if (incomingBlock == _BlockComment.cBlock) {
      final star = RegExp(r'^(\s*\*\s?)').firstMatch(line);
      if (star != null) {
        buffer.write(star.group(0)!);
        index = star.end;
      }
    }

    void flushLiteral() {
      if (buffer.isEmpty) return;
      parts.add(_Part.literal(buffer.toString()));
      buffer.clear();
    }

    void addComment(
      String rawText,
      String prefixLiteral,
      String suffixLiteral,
    ) {
      final leading = RegExp(r'^\s*').firstMatch(rawText)!.group(0)!;
      final trailing = RegExp(r'\s*$').firstMatch(rawText)!.group(0)!;
      final core = rawText.trim();
      if (core.isEmpty ||
          !_hasTranslatableComment(core) ||
          _isDirectiveComment(core)) {
        flushLiteral();
        buffer
          ..write(prefixLiteral)
          ..write(rawText)
          ..write(suffixLiteral);
        return;
      }
      flushLiteral();
      parts.add(_Part.literal('$prefixLiteral$leading'));
      _appendProtectedText(parts, core);
      parts.add(_Part.literal('$trailing$suffixLiteral'));
    }

    while (index < line.length) {
      // C 风格块注释：进入或延续。
      if (block == _BlockComment.cBlock) {
        final end = line.indexOf('*/', index);
        if (end < 0) {
          flushLiteral();
          addComment(line.substring(index), '', '');
          index = line.length;
        } else {
          flushLiteral();
          addComment(line.substring(index, end), '', ' */');
          // 跳过 */，后续代码继续当作 literal。
          buffer.write('');
          index = end + 2;
          block = _BlockComment.none;
        }
        continue;
      }

      final char = line[index];
      // 字符串、字符字面量：原样跳过内容，避免把字符串里的 // 或 # 当注释。
      if (char == '"' || char == "'" || char == '`') {
        final quote = char;
        final start = index;
        index++;
        while (index < line.length) {
          if (line[index] == '\\' && quote != '`' && index + 1 < line.length) {
            index += 2;
            continue;
          }
          if (line[index] == quote) {
            index++;
            break;
          }
          index++;
        }
        buffer.write(line.substring(start, index));
        continue;
      }

      // SQL 行注释。
      if (style == _CommentStyle.sqlDash && line.startsWith('--', index)) {
        flushLiteral();
        addComment(line.substring(index + 2), '--', '');
        index = line.length;
        continue;
      }

      // 井号注释（Python/Shell/YAML 等）。
      if (style == _CommentStyle.hash && char == '#') {
        if (index == 0 && line.startsWith('#!')) {
          buffer.write('#');
          index++;
          continue;
        }
        // 普通代码里的 # 只有位于行首或空白后才算注释，避免颜色值 #fff。
        final atBoundary =
            index == 0 || RegExp(r'\s').hasMatch(line[index - 1]);
        if (atBoundary && !_hashDirective(line.substring(index))) {
          flushLiteral();
          addComment(line.substring(index + 1), '#', '');
          index = line.length;
          continue;
        }
      }

      // C 风格 // 或 /* */。
      if (style == _CommentStyle.cLike) {
        if (line.startsWith('//', index)) {
          flushLiteral();
          addComment(line.substring(index + 2), '//', '');
          index = line.length;
          continue;
        }
        if (line.startsWith('/*', index)) {
          final end = line.indexOf('*/', index + 2);
          flushLiteral();
          if (end < 0) {
            addComment(line.substring(index + 2), '/*', '');
            index = line.length;
            block = _BlockComment.cBlock;
          } else {
            addComment(line.substring(index + 2, end), '/*', ' */');
            index = end + 2;
          }
          continue;
        }
      }

      if (style == _CommentStyle.unknownHash) {
        // 无语言标记的代码块同时识别 `//`、`/* */` 和行首 `# ` 注释。
        if (line.startsWith('//', index)) {
          flushLiteral();
          addComment(line.substring(index + 2), '//', '');
          index = line.length;
          continue;
        }
        if (line.startsWith('/*', index)) {
          final end = line.indexOf('*/', index + 2);
          flushLiteral();
          if (end < 0) {
            addComment(line.substring(index + 2), '/*', '');
            index = line.length;
            block = _BlockComment.cBlock;
          } else {
            addComment(line.substring(index + 2, end), '/*', ' */');
            index = end + 2;
          }
          continue;
        }
        if (char == '#') {
          final trimmed = line.substring(index).trimLeft();
          if (trimmed.startsWith('# ') || trimmed == '#') {
            final atBoundary =
                index == 0 || RegExp(r'\s').hasMatch(line[index - 1]);
            if (atBoundary) {
              flushLiteral();
              addComment(line.substring(index + 1), '#', '');
              index = line.length;
              continue;
            }
          }
        }
      }

      buffer.write(char);
      index++;
    }

    flushLiteral();
    final hasText = parts.any((p) => !p.literal && p.text.trim().isNotEmpty);
    return (hasText ? parts : null, block);
  }

  (List<_Part>?, _BlockComment) _tokenizeHtmlCommentLine(
    String line,
    _BlockComment incomingBlock,
  ) {
    final open = line.indexOf('<!--');
    if (incomingBlock != _BlockComment.htmlBlock) {
      if (open < 0) return (null, _BlockComment.none);
      final close = line.indexOf('-->', open + 4);
      if (close < 0) {
        final inner = line.substring(open + 4);
        if (inner.trim().isEmpty) {
          return (null, _BlockComment.htmlBlock);
        }
        return (
          [
            _Part.literal(line.substring(0, open + 4)),
            ..._tokenizeInlineText(inner),
          ],
          _BlockComment.htmlBlock,
        );
      }
      final inner = line.substring(open + 4, close);
      if (!_hasTranslatableComment(inner)) return (null, _BlockComment.none);
      return (
        [
          _Part.literal(line.substring(0, open + 4)),
          ..._tokenizeInlineText(inner),
          _Part.literal(line.substring(close)),
        ],
        _BlockComment.none,
      );
    }
    final close = line.indexOf('-->');
    if (close < 0) {
      if (line.trim().isEmpty) return (null, _BlockComment.htmlBlock);
      return ([..._tokenizeInlineText(line)], _BlockComment.htmlBlock);
    }
    final inner = line.substring(0, close);
    if (!_hasTranslatableComment(inner)) return (null, _BlockComment.none);
    return (
      [..._tokenizeInlineText(inner), _Part.literal(line.substring(close))],
      _BlockComment.none,
    );
  }

  static bool _hashDirective(String value) {
    final s = value.trimLeft().toLowerCase();
    return s.startsWith('#include') ||
        s.startsWith('#define') ||
        s.startsWith('#if') ||
        s.startsWith('#endif') ||
        s.startsWith('#else') ||
        s.startsWith('#elif') ||
        s.startsWith('#undef') ||
        s.startsWith('#pragma') ||
        s.startsWith('#import') ||
        s.startsWith('#error') ||
        s.startsWith('#warning') ||
        s.startsWith('#line') ||
        s.startsWith('#region') ||
        s.startsWith('#endregion');
  }

  static final RegExp _directivePattern = RegExp(
    r'^(?:ignore|ignore_for_file|noqa|type\s*:\s*ignore|prettier-ignore|'
    r'@ts-ignore|@ts-expect-error|eslint-|dart format|region|endregion|'
    r'go:|nolint)',
    caseSensitive: false,
  );

  static bool _isDirectiveComment(String text) =>
      _directivePattern.hasMatch(text.trim());

  static bool _hasTranslatableComment(String text) {
    // 纯符号、分隔线、URL 等不当作可翻译注释。
    if (text.isEmpty) return false;
    var letters = 0;
    for (final rune in text.runes) {
      if (_isLetterRune(rune)) {
        letters++;
        if (letters >= 2) return true;
      }
    }
    return false;
  }

  static _CommentStyle _commentStyle(String language) {
    // 没写语言标记的代码块三种注释前缀都可能出现，不再默认只认 `//`。
    if (language.isEmpty) return _CommentStyle.unknownHash;
    const hash = {
      'python',
      'py',
      'python3',
      'sh',
      'bash',
      'zsh',
      'shell',
      'fish',
      'yaml',
      'yml',
      'ruby',
      'rb',
      'perl',
      'pl',
      'toml',
      'ini',
      'conf',
      'dockerfile',
      'makefile',
      'make',
      'r',
      'powershell',
      'ps1',
      'cmake',
      'nix',
      'elixir',
      'ex',
      'exs',
      'crystal',
    };
    const dash = {
      'sql',
      'mysql',
      'postgres',
      'postgresql',
      'sqlite',
      'lua',
      'haskell',
      'hs',
      'ada',
      'elm',
    };
    const html = {
      'html',
      'htm',
      'xml',
      'svg',
      'xaml',
      'vue',
      'svelte',
      'markdown',
      'md',
    };
    if (hash.contains(language)) return _CommentStyle.hash;
    if (dash.contains(language)) return _CommentStyle.sqlDash;
    if (html.contains(language)) return _CommentStyle.html;
    // 无语言标记或 C 系语言（js/ts/java/c/cpp/cs/go/rust/swift/kotlin/dart/php）。
    return _CommentStyle.cLike;
  }
}

enum _CommentStyle { cLike, hash, unknownHash, sqlDash, html, none }

enum _BlockComment { none, cBlock, htmlBlock }
