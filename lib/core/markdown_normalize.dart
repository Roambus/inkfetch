/// README 预处理：把 flutter_markdown_plus 无法渲染的 HTML 片段转换成等价
/// 的 Markdown，并提供折叠预览的切片工具。
library;

class MarkdownPreviewSlice {
  final String data;
  final bool truncated;

  const MarkdownPreviewSlice(this.data, this.truncated);
}

String normalizeGitHubMarkdown(String markdown) {
  if (markdown.isEmpty) return markdown;
  var source = markdown.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
  if (source.startsWith('\uFEFF')) source = source.substring(1);
  final lines = source.split('\n');
  final out = <String>[];
  final buffer = <String>[];
  String? fenceMarker;
  var inFence = false;

  void flush() {
    if (buffer.isEmpty) return;
    final converted = _normalizeHtmlBlock(buffer.join('\n'));
    if (converted.isNotEmpty) out.addAll(converted.split('\n'));
    buffer.clear();
  }

  for (final line in lines) {
    if (!inFence) {
      final open = RegExp(r'^\s{0,3}(`{3,}|~{3,})').firstMatch(line);
      if (open != null) {
        flush();
        inFence = true;
        fenceMarker = open.group(1)!;
        out.add(line);
      } else {
        buffer.add(line);
      }
    } else {
      out.add(line);
      final marker = fenceMarker!;
      final close = RegExp(r'^\s{0,3}(`{3,}|~{3,})\s*$').firstMatch(line);
      if (close != null &&
          close.group(1)![0] == marker[0] &&
          close.group(1)!.length >= marker.length) {
        inFence = false;
        fenceMarker = null;
      }
    }
  }
  flush();
  var result = out.join('\n');
  result = result.replaceAll(RegExp(r'<!--[\s\S]*?-->'), '');
  result = result.replaceAll(RegExp(r'\n{3,}'), '\n\n');
  result = result.trimRight();
  return markdown.endsWith('\n') ? '$result\n' : result;
}

String _normalizeHtmlBlock(String block) {
  if (!block.contains('<')) return block;

  // 先保护行内代码，避免 `a < b` 或 `<tag>` 示例被当作 HTML 改写。
  final protected = <String>[];
  var working = block.replaceAllMapped(
    RegExp(r'(`+)([^\n]*?)\1'),
    (match) {
      final index = protected.length;
      protected.add(match.group(0)!);
      return '\u0000INKCODE$index\u0000';
    },
  );

  working = working.replaceAll(RegExp(r'<!--[\s\S]*?-->'), '');
  working = working.replaceAllMapped(
    RegExp(r'<table\b[^>]*>[\s\S]*?</table>', caseSensitive: false),
    (match) => '\n\n${_convertHtmlTable(match.group(0)!)}',
  );
  working = working.replaceAllMapped(
    RegExp(r'<summary\b[^>]*>([\s\S]*?)</summary>', caseSensitive: false),
    (match) => '\n\n**${_convertInlineHtml(match.group(1)!.trim())}**\n\n',
  );
  working = working.replaceAll(
    RegExp(r'</?(?:details|picture)\b[^>]*>', caseSensitive: false),
    '\n',
  );
  working = working.replaceAll(
    RegExp(r'<source\b[^>]*?/?>', caseSensitive: false),
    '',
  );
  working = working.replaceAllMapped(
    RegExp(
      r'<h([1-6])\b[^>]*>([\s\S]*?)</h[1-6]>',
      caseSensitive: false,
    ),
    (match) {
      final level = int.parse(match.group(1)!);
      final inner = _convertInlineHtml(match.group(2)!);
      return '\n\n${'#' * level} ${inner.trim()}\n\n';
    },
  );
  working = working.replaceAll(
    RegExp(r'<hr\b[^>]*?/?>', caseSensitive: false),
    '\n\n---\n\n',
  );
  working = working.replaceAllMapped(
    RegExp(r'<li\b[^>]*>([\s\S]*?)</li>', caseSensitive: false),
    (match) => '\n- ${match.group(1)!.trim()}\n',
  );
  working = working.replaceAll(
    RegExp(r'</?(?:ul|ol)\b[^>]*>', caseSensitive: false),
    '\n',
  );
  working = _convertInlineHtml(working);
  // GitHub Alerts：把原始的 [!NOTE] 标记转为可见的中文标签。
  const alerts = <String, String>{
    'NOTE': '提示',
    'TIP': '技巧',
    'IMPORTANT': '重要',
    'WARNING': '警告',
    'CAUTION': '注意',
  };
  working = working.replaceAllMapped(
    RegExp(
      r'^(\s*>\s*)\[!(NOTE|TIP|IMPORTANT|WARNING|CAUTION)\]\s*$',
      caseSensitive: false,
      multiLine: true,
    ),
    (match) {
      final label = alerts[match.group(2)!.toUpperCase()] ?? match.group(2)!;
      return '${match.group(1)}**$label**';
    },
  );
  working = working.replaceAll(RegExp(r'\n{3,}'), '\n\n');
  var result = working;
  for (var i = 0; i < protected.length; i++) {
    result = result.replaceAll('\u0000INKCODE$i\u0000', protected[i]);
  }
  return result;
}

String _convertInlineHtml(String input) {
  var text = input;

  // <img> → ![alt](src)，支持单/双引号、无引号属性以及 &amp;。
  text = text.replaceAllMapped(
    RegExp(r'<img\b([^>]*?)/?>', caseSensitive: false),
    (match) {
      final attrs = _parseAttributes(match.group(1) ?? '');
      final src = (attrs['src'] ?? '').trim();
      if (src.isEmpty) return '';
      final alt = (attrs['alt'] ?? '')
          .replaceAll(RegExp(r'\s+'), ' ')
          .replaceAll('[', r'\[')
          .replaceAll(']', r'\]');
      final title = (attrs['title'] ?? '').replaceAll('"', r'\"');
      final destination =
          RegExp(r'[\s()]').hasMatch(src) ? '<$src>' : src;
      return title.isEmpty
          ? '![$alt]($destination)'
          : '![$alt]($destination "$title")';
    },
  );

  // <a href="...">inner</a> → [inner](href)
  text = text.replaceAllMapped(
    RegExp(
      r'<a\b([^>]*)>([\s\S]*?)</a>',
      caseSensitive: false,
    ),
    (match) {
      final attrs = _parseAttributes(match.group(1) ?? '');
      final href = (attrs['href'] ?? '').trim();
      final inner = match.group(2)!.trim();
      if (href.isEmpty) return inner;
      final destination =
          RegExp(r'[\s()]').hasMatch(href) ? '<$href>' : href;
      return '[$inner]($destination)';
    },
  );

  // <br> 转为 Markdown 硬换行。
  text = text.replaceAll(
    RegExp(r'<br\b[^>]*?/?>', caseSensitive: false),
    '  \n',
  );

  // 常见行内强调标签。
  const emphasis = <String, (String, String)>{
    'strong': ('**', '**'),
    'b': ('**', '**'),
    'em': ('*', '*'),
    'i': ('*', '*'),
    'del': ('~~', '~~'),
    's': ('~~', '~~'),
    'strike': ('~~', '~~'),
  };
  for (final entry in emphasis.entries) {
    final tag = entry.key;
    final (open, close) = entry.value;
    final pattern = RegExp(
      '<$tag\\b[^>]*>([\\s\\S]*?)</$tag>',
      caseSensitive: false,
    );
    for (var round = 0; round < 3; round++) {
      final next = text.replaceAllMapped(
        pattern,
        (match) => '$open${match.group(1)}$close',
      );
      if (next == text) break;
      text = next;
    }
  }

  for (final tag in const ['code', 'kbd', 'samp', 'tt']) {
    text = text.replaceAllMapped(
      RegExp('<$tag\\b[^>]*>([\\s\\S]*?)</$tag>', caseSensitive: false),
      (match) {
        final inner = match.group(1)!.trim();
        if (inner.contains('`')) return inner;
        return '`$inner`';
      },
    );
  }

  // 块级容器标签换成换行，保留内部文字与图片。
  text = text.replaceAll(
    RegExp(
      r'</?(?:p|div|center|section|article|header|footer|figure|figcaption|blockquote)\b[^>]*>',
      caseSensitive: false,
    ),
    '\n',
  );
  // 其余行内标签直接去掉标签，保留内容。
  text = text.replaceAll(
    RegExp(
      r'</?(?:span|font|small|big|u|mark|sub|sup|ins|abbr|time|label|tbody|thead|tfoot|tr|td|th|colgroup|col)\b[^>]*>',
      caseSensitive: false,
    ),
    '',
  );
  // 兜底移除剩余 HTML 标签；不会匹配 <https://...> 自动链接或 <user@host>。
  text = text.replaceAll(
    RegExp(
      r'</?[A-Za-z][A-Za-z0-9-]*(?:\s[^<>]*)?/?>',
      caseSensitive: false,
    ),
    '',
  );
  text = _decodeEntities(text);
  return text;
}

String _convertHtmlTable(String html) {
  html = html.replaceAll(
    RegExp(r'<colgroup\b[\s\S]*?</colgroup>', caseSensitive: false),
    '',
  );
  final rows = <List<String>>[];
  final rowMatches = RegExp(
    r'<tr\b[^>]*>([\s\S]*?)</tr>',
    caseSensitive: false,
  ).allMatches(html);
  for (final rowMatch in rowMatches) {
    final cells = <String>[];
    final cellMatches = RegExp(
      r'<(th|td)\b[^>]*>([\s\S]*?)</(?:th|td)>',
      caseSensitive: false,
    ).allMatches(rowMatch.group(1) ?? '');
    for (final cell in cellMatches) {
      var value = (cell.group(2) ?? '').replaceAll(
        RegExp(r'<br\b[^>]*?/?>', caseSensitive: false),
        ' ',
      );
      value = _convertInlineHtml(value);
      value = value
          .replaceAll(RegExp(r'\s*\n\s*'), ' ')
          .replaceAll('|', r'\|')
          .trim();
      cells.add(value);
    }
    if (cells.isNotEmpty) rows.add(cells);
  }
  if (rows.isEmpty) return '';
  var columns = 0;
  for (final row in rows) {
    if (row.length > columns) columns = row.length;
  }
  if (columns == 0) return '';

  String formatRow(List<String> cells) {
    final padded = [
      ...cells,
      for (var i = cells.length; i < columns; i++) '',
    ];
    return '| ${padded.join(' | ')} |';
  }

  final header = rows.first;
  final lines = <String>[
    formatRow(header),
    '| ${List<String>.filled(columns, '---').join(' | ')} |',
    for (var i = 1; i < rows.length; i++) formatRow(rows[i]),
  ];
  return lines.join('\n');
}

Map<String, String> _parseAttributes(String source) {
  final attrs = <String, String>{};
  final pattern = RegExp(
    r'''([A-Za-z_:][-A-Za-z0-9_:.]*)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`]+))''',
  );
  for (final match in pattern.allMatches(source)) {
    final name = match.group(1)!.toLowerCase();
    final value = match.group(2) ?? match.group(3) ?? match.group(4) ?? '';
    attrs[name] = _decodeEntities(value);
  }
  return attrs;
}

String _decodeEntities(String input) {
  return input
      .replaceAll('&nbsp;', ' ')
      .replaceAll('&amp;', '&')
      .replaceAll('&quot;', '"')
      .replaceAll('&#39;', "'")
      .replaceAll('&apos;', "'");
}

/// 取 README 开头一段作为折叠预览，并保证截断处的代码围栏是闭合的。
MarkdownPreviewSlice sliceMarkdownPreview(
  String markdown, {
  int maxChars = 620,
  int maxLines = 16,
}) {
  if (markdown.isEmpty) return MarkdownPreviewSlice(markdown, false);
  final lines = markdown.split('\n');
  final out = <String>[];
  var chars = 0;
  var contentLines = 0;
  var inFence = false;
  var fenceChar = '`';
  var fenceLength = 3;
  var truncated = false;

  for (var i = 0; i < lines.length; i++) {
    final line = lines[i];
    final trimmed = line.trim();
    final fence = RegExp(r'^\s{0,3}(`{3,}|~{3,})').firstMatch(line);
    final isContent = trimmed.isNotEmpty;
    final nextChars = chars + line.length + (out.isEmpty ? 0 : 1);
    final nextLines = contentLines + (isContent ? 1 : 0);
    if (out.isNotEmpty && (nextChars > maxChars || nextLines > maxLines)) {
      truncated = lines.skip(i).any((line) => line.trim().isNotEmpty);
      break;
    }
    if (out.isEmpty && line.length > maxChars) {
      out.add(_cutAtWordBoundary(line, maxChars));
      truncated = true;
      break;
    }
    out.add(line);
    if (fence != null) {
      final marker = fence.group(1)!;
      if (!inFence) {
        inFence = true;
        fenceChar = marker[0];
        fenceLength = marker.length;
      } else if (trimmed.startsWith(marker[0] * marker.length)) {
        inFence = false;
      }
    }
    chars = nextChars;
    if (isContent) contentLines++;
    if (chars >= maxChars) {
      truncated = lines.skip(i + 1).any((line) => line.trim().isNotEmpty);
      break;
    }
  }
  if (inFence) out.add(fenceChar * fenceLength);
  return MarkdownPreviewSlice(out.join('\n'), truncated);
}

String _cutAtWordBoundary(String line, int limit) {
  if (line.length <= limit) return line;
  final boundary = line.lastIndexOf(' ', limit);
  final cut = boundary > limit ~/ 2 ? boundary : limit;
  return line.substring(0, cut);
}
