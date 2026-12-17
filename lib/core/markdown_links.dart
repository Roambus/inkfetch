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
  final cleanBranch = _encodeSegments(branch.trim().isEmpty ? 'HEAD' : branch.trim());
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
          uri.scheme == 'mailto' ||
          uri.scheme == 'data')) {
    return value;
  }
  if (value.startsWith('//')) return 'https:$value';

  // 相对路径按 README 所在目录解析；查询参数与页内锚点在原始 Markdown 中
  // 很常见（?raw=true、#section），不能把它们拼进文件名里。
  var pathPart = value;
  var suffix = '';
  final hashIndex = pathPart.indexOf('#');
  if (hashIndex >= 0) {
    suffix = pathPart.substring(hashIndex);
    pathPart = pathPart.substring(0, hashIndex);
  }
  final queryIndex = pathPart.indexOf('?');
  if (queryIndex >= 0) {
    final query = pathPart.substring(queryIndex);
    pathPart = pathPart.substring(0, queryIndex);
    if (!image) suffix = '$query$suffix';
  }

  String path;
  if (pathPart.startsWith('/')) {
    path = _normalizePosixPath(pathPart.substring(1));
  } else {
    final parent = _posixParent(readmePath ?? 'README.md');
    path = _normalizePosixPath('$parent/$pathPart');
  }
  if (path.isEmpty) {
    return 'https://github.com/$owner/$repo/tree/$cleanBranch';
  }
  final encodedPath = _encodeSegments(path);
  if (image) {
    return 'https://raw.githubusercontent.com/$owner/$repo/$cleanBranch/$encodedPath';
  }
  return 'https://github.com/$owner/$repo/blob/$cleanBranch/$encodedPath$suffix';
}

/// 返回 README 图片的候选 URL（按优先级排列）。
///
/// GitHub 的 raw 域名在部分网络下不可达，因此除了官方 raw 地址外，再提供
/// 代理 / CDN / 镜像回退；外部图床（shields.io 等）保持原样，不经过第三方。
List<String> resolveGitHubMarkdownImageUrls({
  required String reference,
  required String owner,
  required String repo,
  required String branch,
  String? readmePath,
}) {
  final value = reference
      .trim()
      .replaceAll('&amp;', '&')
      .replaceAll('&quot;', '"');
  if (value.isEmpty) return const [];
  final cleanBranch = _encodeSegments(branch.trim().isEmpty ? 'HEAD' : branch.trim());
  final candidates = <String>[];
  void add(String url) {
    if (url.isNotEmpty && !candidates.contains(url)) candidates.add(url);
  }

  void addRepoImage(String encodedPath) {
    final raw =
        'https://raw.githubusercontent.com/$owner/$repo/$cleanBranch/$encodedPath';
    add(raw);
    add('https://gh-proxy.com/$raw');
    add(
      'https://cdn.jsdelivr.net/gh/$owner/$repo@$cleanBranch/$encodedPath',
    );
    add('https://raw.gitmirror.com/$owner/$repo/$cleanBranch/$encodedPath');
  }

  final normalized = value.startsWith('//') ? 'https:$value' : value;
  final uri = Uri.tryParse(normalized);
  if (uri != null && (uri.scheme == 'http' || uri.scheme == 'https')) {
    if (uri.host == 'raw.githubusercontent.com') {
      add(normalized);
      add('https://gh-proxy.com/$normalized');
      add('https://raw.gitmirror.com${uri.path}');
      return candidates;
    }
    if (uri.host == 'github.com' || uri.host == 'www.github.com') {
      final segments = uri.pathSegments;
      // https://github.com/owner/repo/blob/<branch>/<path>?raw=true
      // 或 https://github.com/owner/repo/raw/<branch>/<path>
      if (segments.length >= 5 &&
          segments[0] == owner &&
          segments[1] == repo &&
          (segments[2] == 'raw' || segments[2] == 'blob')) {
        final branchSegments = branch.trim().isEmpty
            ? const ['HEAD']
            : branch.trim().split('/');
        final start = 3 + branchSegments.length;
        if (segments.length > start) {
          final imagePath = segments.sublist(start).join('/');
          final rawPath = _encodeSegments(
            Uri.decodeComponent(imagePath),
          );
          addRepoImage(rawPath);
          return candidates;
        }
      }
      add(normalized);
      add('https://gh-proxy.com/$normalized');
      return candidates;
    }
    // 外部图床：只尝试原始地址。
    add(normalized);
    return candidates;
  }
  if (value.startsWith('data:')) {
    add(value);
    return candidates;
  }

  // 相对路径或根相对路径。
  final resolved = resolveGitHubMarkdownUrl(
    reference: value,
    owner: owner,
    repo: repo,
    branch: branch,
    readmePath: readmePath,
    image: true,
  );
  final prefix =
      'https://raw.githubusercontent.com/$owner/$repo/$cleanBranch/';
  if (resolved.startsWith(prefix)) {
    addRepoImage(resolved.substring(prefix.length));
  } else {
    add(resolved);
  }
  return candidates;
}

String _encodeSegments(String path) {
  return path.split('/').map((segment) {
    if (segment.isEmpty) return segment;
    var decoded = segment;
    try {
      decoded = Uri.decodeComponent(segment);
    } on ArgumentError {
      // 含畸形 % 的片段按原样编码。
    }
    return Uri.encodeComponent(decoded);
  }).join('/');
}

String _normalizePosixPath(String path) {
  final normalized = <String>[];
  for (final segment in path.replaceAll('\\', '/').split('/')) {
    if (segment.isEmpty || segment == '.') continue;
    if (segment == '..') {
      if (normalized.isNotEmpty) normalized.removeLast();
    } else {
      normalized.add(segment);
    }
  }
  return normalized.join('/');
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
