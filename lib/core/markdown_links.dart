/// GitHub README 中相对链接与图片的地址解析。
library;

String resolveGitHubMarkdownUrl({
  required String reference,
  required String owner,
  required String repo,
  required String branch,
  String? readmePath,
  bool image = false,
}) {
  final value = reference.trim();
  if (value.isEmpty) return value;
  final cleanBranch = Uri.encodeComponent(branch.isEmpty ? 'HEAD' : branch);
  if (value.startsWith('#')) {
    // MarkdownBody 不负责滚动到页内标题。把锚点带到 GitHub 的当前 README
    // 页面，至少让目录链接产生明确、可预期的导航，而不是点击毫无反应。
    final path = (readmePath ?? 'README.md').replaceAll('\\', '/');
    var anchor = value.substring(1);
    try {
      // flutter_markdown 可能已把中文锚点规范化为百分号编码；先解码，
      // 避免对 '%' 再编码一次（%E5 → %25E5）。
      anchor = Uri.decodeComponent(anchor);
    } on ArgumentError {
      // 畸形百分号转义按普通文本处理，最终仍由 encodeComponent 保证安全。
    }
    final fragment = anchor.isNotEmpty
        ? '#${Uri.encodeComponent(anchor).replaceAll('%20', '-')}'
        : '';
    return 'https://github.com/$owner/$repo/blob/$cleanBranch/$path$fragment';
  }
  final uri = Uri.tryParse(value);
  if (uri != null &&
      (uri.scheme == 'https' ||
          uri.scheme == 'http' ||
          uri.scheme == 'mailto')) {
    return value;
  }
  if (value.startsWith('//')) return 'https:$value';
  if (value.startsWith('/')) {
    final path = value.substring(1);
    return image
        ? 'https://raw.githubusercontent.com/$owner/$repo/$cleanBranch/$path'
        : 'https://github.com/$owner/$repo/blob/$cleanBranch/$path';
  }

  final parent = _posixParent(readmePath ?? 'README.md');
  final segments = <String>[...parent.split('/'), ...value.split('/')];
  final normalized = <String>[];
  for (final segment in segments) {
    if (segment.isEmpty || segment == '.') continue;
    if (segment == '..') {
      if (normalized.isNotEmpty) normalized.removeLast();
    } else {
      normalized.add(segment);
    }
  }
  final path = normalized.join('/');
  if (path.isEmpty) {
    return 'https://github.com/$owner/$repo/tree/$cleanBranch';
  }
  return image
      ? 'https://raw.githubusercontent.com/$owner/$repo/$cleanBranch/$path'
      : 'https://github.com/$owner/$repo/blob/$cleanBranch/$path';
}

String _posixParent(String path) {
  final normalized = path.replaceAll('\\', '/');
  final index = normalized.lastIndexOf('/');
  return index < 0 ? '' : normalized.substring(0, index);
}

bool isSafeExternalHttpUrl(String value) {
  final uri = Uri.tryParse(value.trim());
  return uri != null &&
      (uri.scheme == 'https' || uri.scheme == 'http') &&
      uri.host.isNotEmpty;
}
