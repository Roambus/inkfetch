import 'huggingface.dart';
import 'mirror_strip.dart';
import 'models.dart';

/// 站点适配器（功能 A / C 的解析层）。
///
/// 设计目标是把「识别一条链接属于哪个站点、是什么资源」从
/// `url_parser.dart` 里拆出来，做成可扩展的适配器：
///
/// ```text
/// 输入 → 清洗 → 剥镜像前缀 → 找适配器 → 各站点自己解析 → ParsedUrl
/// ```
///
/// 加新站点只需要：
/// 1. 写一个 [SiteAdapter] 子类；
/// 2. 加进 [siteAdapters]；
/// 3. 在 [UrlKind] 里补类型（switch 会强制你处理）。
///
/// 这一层**不做任何网络请求**：纯字符串 → 结构。需要联网的东西
/// （HF 文件树、GitHub release 资产）放在各自模块里由 UI 主动调用。

/// Windows 与跨平台文件系统都不接受这些字符，统一替换为下划线。
final RegExp _illegalFilenameChars = RegExp(r'[<>:"|?*\x00-\x1F]');
final RegExp _reservedWindowsName = RegExp(
  r'^(con|prn|aux|nul|com[1-9]|lpt[1-9])$',
  caseSensitive: false,
);

/// 清洗成合法的文件名。
///
/// 保留原名是重要的：下载器的文件名会直接决定落盘路径。
String sanitizeFilename(String value, String fallback) {
  var decoded = value;
  try {
    decoded = Uri.decodeComponent(value);
  } catch (_) {}
  var base = decoded.split('/').last.split('\\').last.replaceAll('\u0000', '');
  base = base.replaceAll(_illegalFilenameChars, '_').trim();
  // Windows 不允许文件名以空格或点结尾。
  base = base.replaceAll(RegExp(r'[\s.]+$'), '');
  if (base.isEmpty || base == '.' || base == '..') return fallback;
  final dot = base.lastIndexOf('.');
  final stem = dot > 0 ? base.substring(0, dot) : base;
  if (_reservedWindowsName.hasMatch(stem)) base = '_$base';
  if (base.runes.length > 180) {
    return String.fromCharCodes(base.runes.take(180));
  }
  return base;
}

String encodePath(String path) => path
    .split('/')
    .map((s) => s.isEmpty ? s : Uri.encodeComponent(Uri.decodeComponent(s)))
    .join('/');

String repoName(String repo) =>
    repo.endsWith('.git') ? repo.substring(0, repo.length - 4) : repo;

List<String> uriSegments(Uri uri) =>
    uri.pathSegments.where((s) => s.isNotEmpty).toList();

/// 已知的 GitHub 域名。
const Set<String> kGitHubHosts = {
  'github.com',
  'www.github.com',
  'raw.githubusercontent.com',
  'codeload.github.com',
  'gist.githubusercontent.com',
  'gist.github.com',
};

/// 已知的 Hugging Face 域名。
///
/// `hf-mirror.com` 也算：它是 HF 的反向代理，路径结构与官方完全一致，
/// 用户在国内粘贴的很可能就是它。
const Set<String> kHuggingFaceHosts = {
  'huggingface.co',
  'www.huggingface.co',
  'hf-mirror.com',
  'www.hf-mirror.com',
};

/// 一个站点适配器。
abstract class SiteAdapter {
  const SiteAdapter();

  /// 适配器标识，用于日志与测试。
  String get id;

  /// 该链接是否归我管。只看域名，不解析路径。
  bool matches(Uri uri);

  /// 解析成结构化结果。
  ///
  /// 不认识的路径形态应抛 [UrlParseException]，而不是返回 half-baked 的结果：
  /// 上层会把「解析成功但字段为空」当成正常链接，最后在下载阶段莫名失败。
  ParsedUrl parse(Uri uri, String original);
}

/// GitHub 适配器。
class GitHubSiteAdapter extends SiteAdapter {
  const GitHubSiteAdapter();

  @override
  String get id => 'github';

  @override
  bool matches(Uri uri) => kGitHubHosts.contains(uri.host.toLowerCase());

  @override
  ParsedUrl parse(Uri uri, String original) {
    final host = uri.host.toLowerCase();
    final segments = uriSegments(uri);
    if (host == 'github.com' || host == 'www.github.com') {
      return _parseWeb(uri, segments, original);
    }
    if (host == 'raw.githubusercontent.com') {
      return _parseRaw(uri, segments, original);
    }
    if (host == 'codeload.github.com') {
      return _parseCodeload(uri, segments, original);
    }
    return _parseGist(uri, segments, original, host);
  }

  (String, String) _requireOwnerRepo(List<String> segments) {
    if (segments.length < 2) {
      throw UrlParseException('链接缺少 owner / repo 路径');
    }
    final owner = segments[0];
    final repo = repoName(segments[1]);
    if (owner.isEmpty || repo.isEmpty) {
      throw UrlParseException('owner / repo 不能为空');
    }
    return (owner, repo);
  }

  /// 仓库快照的候选：HEAD 一个，若已知分支再加一个。
  ///
  /// 放在这里而不是 UI 里，是为了让「候选」的概念只在一处定义：
  /// UI 只负责画，不负责拼 URL。
  List<ParseChoice> _repoChoices(
    String owner,
    String repo, {
    String? revision,
  }) {
    final ref = (revision == null || revision.isEmpty) ? 'HEAD' : revision;
    final refLabel = ref == 'HEAD' ? '默认分支' : ref;
    return [
      ParseChoice(
        resourceKind: UrlKind.archive,
        label: '$repo 快照（$refLabel）',
        subtitle: 'zip 压缩包 · codeload 与镜像并行下载',
        url: 'https://github.com/$owner/$repo/archive/$ref.zip',
        detail: ref,
      ),
      const ParseChoice(
        resourceKind: UrlKind.release,
        label: '从最新 Release 选择文件…',
        subtitle: '需要联网拉取资产列表',
        url: '',
        isNotice: true,
      ),
    ];
  }

  ParsedUrl _parseWeb(Uri uri, List<String> segments, String original) {
    final (owner, repo) = _requireOwnerRepo(segments);
    final repoUrl = 'https://github.com/$owner/$repo';
    final action = segments.length > 2 ? segments[2] : '';
    final encodedParts = uri.path.split('/');

    switch (action) {
      case 'blob':
      case 'raw':
        if (segments.length < 5) {
          throw UrlParseException('文件链接缺少分支或文件路径');
        }
        final gitRef = segments[3];
        final path = segments.sublist(4).join('/');
        final encodedTail = encodedParts.length >= 6
            ? encodedParts.sublist(5).join('/')
            : encodePath(path);
        return ParsedUrl(
          original: original,
          normalized:
              'https://raw.githubusercontent.com/$owner/$repo/'
              '${encodePath(gitRef)}/$encodedTail',
          kind: UrlKind.raw,
          owner: owner,
          repo: repo,
          gitRef: gitRef,
          path: path,
          filename: sanitizeFilename(segments.last, 'download.bin'),
          note: '已将网页文件链接转换为 raw 直链',
        );

      case 'releases':
        if (segments.length >= 4 &&
            segments[3] == 'download' &&
            segments.length >= 6) {
          final gitRef = segments[4];
          final asset = segments.sublist(5).join('/');
          return ParsedUrl(
            original: original,
            normalized:
                'https://github.com/$owner/$repo/releases/download/'
                '$gitRef/$asset',
            kind: UrlKind.release,
            owner: owner,
            repo: repo,
            gitRef: gitRef,
            path: asset,
            filename: sanitizeFilename(segments.last, 'release-asset.bin'),
            note: 'Release 资产：官方源与镜像并行下载',
          );
        }
        // 「这是某个仓库的 Release 页」→ 让用户决定下载什么。
        return ParsedUrl(
          original: original,
          normalized: '$repoUrl/archive/HEAD.zip',
          kind: UrlKind.archive,
          owner: owner,
          repo: repo,
          gitRef: 'HEAD',
          filename: '$repo-HEAD.zip',
          archiveFormat: 'zip',
          note: 'Release 页面链接已转为仓库 HEAD 压缩包',
          choice: _repoChoices(owner, repo),
          choiceReason: '这是一个仓库的 Release 页面。'
              '可以直接拉仓库快照，也可以从最新 Release 里挑文件。',
        );

      case 'archive':
        if (segments.length < 4) {
          throw UrlParseException('压缩包链接缺少分支或标签');
        }
        final String format;
        if (uri.path.endsWith('.tar.gz')) {
          format = 'tar.gz';
        } else if (uri.path.endsWith('.zip')) {
          format = 'zip';
        } else {
          throw UrlParseException('仅支持 .zip 或 .tar.gz 仓库压缩包');
        }
        var refPart = uri.path;
        final prefix = '/$owner/$repo/archive/';
        if (refPart.startsWith(prefix)) {
          refPart = refPart.substring(prefix.length);
        } else {
          refPart = segments.sublist(3).join('/');
        }
        if (refPart.endsWith('.$format')) {
          refPart = refPart.substring(0, refPart.length - format.length - 1);
        }
        if (refPart.isEmpty) {
          throw UrlParseException('压缩包链接缺少分支或标签');
        }
        final refTail = refPart.split('/').last;
        return ParsedUrl(
          original: original,
          normalized:
              'https://github.com/$owner/$repo/archive/$refPart.$format',
          kind: UrlKind.archive,
          owner: owner,
          repo: repo,
          gitRef: refPart,
          filename: '$repo-$refTail.$format',
          archiveFormat: format,
          note: '仓库归档将使用 codeload 与镜像并行下载',
        );

      case 'tree':
        final gitRef = segments.length > 3 ? segments[3] : 'HEAD';
        final archive = '$repoUrl/archive/$gitRef.zip';
        return ParsedUrl(
          original: original,
          normalized: archive,
          kind: UrlKind.archive,
          owner: owner,
          repo: repo,
          gitRef: gitRef,
          path: segments.length > 4 ? segments.sublist(4).join('/') : '',
          filename: '$repo-${sanitizeFilename(gitRef, 'HEAD')}.zip',
          archiveFormat: 'zip',
          note: '目录链接已自动转为仓库 ZIP 压缩包',
        );

      default:
        // 仓库根链接：这就是功能 A 的核心。
        //
        // 以前这里直接把链接变成 HEAD.zip，用户没有选择权。
        // 现在仍然给出 HEAD.zip 作为**默认值**（老的 UI 忽略 choice
        // 也能正常下载），但同时带上 choice，让新 UI 弹面板。
        return ParsedUrl(
          original: original,
          normalized: '$repoUrl/archive/HEAD.zip',
          kind: UrlKind.archive,
          owner: owner,
          repo: repo,
          gitRef: 'HEAD',
          filename: '$repo-HEAD.zip',
          archiveFormat: 'zip',
          note: '仓库链接已自动转为 HEAD ZIP 压缩包',
          choice: _repoChoices(owner, repo),
          choiceReason: '这是一个仓库。可以下载仓库快照，'
              '也可以从最新 Release 里挑一个文件。',
        );
    }
  }

  ParsedUrl _parseRaw(Uri uri, List<String> segments, String original) {
    final (owner, repo) = _requireOwnerRepo(segments);
    if (segments.length < 4) {
      throw UrlParseException('raw 链接缺少分支或文件路径');
    }
    final gitRef = segments[2];
    final path = segments.sublist(3).join('/');
    final encodedParts = uri.path.split('/');
    final encodedTail = encodedParts.length >= 5
        ? encodedParts.sublist(4).join('/')
        : encodePath(path);
    return ParsedUrl(
      original: original,
      normalized:
          'https://raw.githubusercontent.com/$owner/$repo/'
          '${encodePath(gitRef)}/$encodedTail',
      kind: UrlKind.raw,
      owner: owner,
      repo: repo,
      gitRef: gitRef,
      path: path,
      filename: sanitizeFilename(segments.last, 'download.bin'),
    );
  }

  ParsedUrl _parseCodeload(Uri uri, List<String> segments, String original) {
    final (owner, repo) = _requireOwnerRepo(segments);
    if (segments.length < 4) {
      throw UrlParseException('codeload 链接缺少格式或分支');
    }
    final format = segments[2];
    if (format != 'zip' && format != 'tar.gz') {
      throw UrlParseException('codeload 仅支持 zip / tar.gz');
    }
    final refPart = segments.sublist(3).join('/');
    final archive = 'https://github.com/$owner/$repo/archive/$refPart.$format';
    final refTail = refPart.split('/').last;
    return ParsedUrl(
      original: original,
      normalized: archive,
      kind: UrlKind.archive,
      owner: owner,
      repo: repo,
      gitRef: refPart,
      filename: '$repo-$refTail.$format',
      archiveFormat: format,
      note: 'codeload 链接已规范化',
    );
  }

  ParsedUrl _parseGist(
    Uri uri,
    List<String> segments,
    String original,
    String host,
  ) {
    if (host == 'gist.github.com') {
      if (segments.length < 2) {
        throw UrlParseException('Gist 链接缺少 ID');
      }
      final id = segments[1];
      return ParsedUrl(
        original: original,
        normalized: 'https://gist.githubusercontent.com/${segments[0]}/$id/raw',
        kind: UrlKind.gist,
        owner: segments[0],
        filename: 'gist-$id.txt',
        note: 'Gist 页面链接已转换为 raw 直链；多文件请使用具体 raw 地址',
      );
    }
    if (segments.length < 3) {
      throw UrlParseException('Gist raw 链接不完整');
    }
    final id = segments[1];
    return ParsedUrl(
      original: original,
      normalized: uri.toString(),
      kind: UrlKind.gist,
      owner: segments.first,
      path: segments.sublist(2).join('/'),
      filename: sanitizeFilename(segments.last, 'gist-$id.txt'),
    );
  }
}

/// Hugging Face 适配器（功能 C）。
class HuggingFaceSiteAdapter extends SiteAdapter {
  const HuggingFaceSiteAdapter();

  @override
  String get id => 'huggingface';

  @override
  bool matches(Uri uri) => kHuggingFaceHosts.contains(uri.host.toLowerCase());

  @override
  ParsedUrl parse(Uri uri, String original) {
    final segments = uriSegments(uri);
    if (segments.isEmpty) {
      throw UrlParseException('链接缺少仓库路径');
    }

    // 数据集与 Space 带前缀：/datasets/{owner}/{repo}/...
    var type = HfRepoType.model;
    var index = 0;
    final first = segments[0].toLowerCase();
    if (first == 'datasets') {
      type = HfRepoType.dataset;
      index = 1;
    } else if (first == 'spaces') {
      type = HfRepoType.space;
      index = 1;
    }

    if (segments.length <= index + 1) {
      throw UrlParseException('仓库链接缺少 owner / repo 路径');
    }
    final owner = segments[index];
    final repo = repoName(segments[index + 1]);
    if (owner.isEmpty || repo.isEmpty) {
      throw UrlParseException('owner / repo 不能为空');
    }

    final rest = segments.sublist(index + 2);
    final action = rest.isEmpty ? '' : rest[0];

    switch (action) {
      case 'resolve':
      case 'blob':
        if (rest.length < 3) {
          throw UrlParseException('文件链接缺少 revision 或文件路径');
        }
        final revision = rest[1];
        final path = rest.sublist(2).join('/');
        final resolveUrl = buildHfResolveUrl(
          owner: owner,
          repo: repo,
          revision: revision,
          path: path,
          type: type,
        );
        final isBlob = action == 'blob';
        return ParsedUrl(
          original: original,
          normalized: resolveUrl,
          kind: UrlKind.hfFile,
          site: SiteKind.huggingFace,
          hfRepoType: type,
          owner: owner,
          repo: repo,
          gitRef: revision,
          path: path,
          filename: sanitizeFilename(rest.last, 'download.bin'),
          note: isBlob
              ? '已将网页文件链接转换为 resolve 直链'
              : 'Hugging Face 文件直链',
        );

      case 'tree':
        final revision = rest.length > 1 ? rest[1] : kHfDefaultRevision;
        final path = rest.length > 2 ? rest.sublist(2).join('/') : '';
        return _repoRoot(
          uri: uri,
          original: original,
          owner: owner,
          repo: repo,
          type: type,
          revision: revision,
          path: path,
          note: '目录链接：请选择要下载的文件',
        );

      default:
        // 仓库根：没有直接可下的东西，必须让用户从文件树里选。
        return _repoRoot(
          uri: uri,
          original: original,
          owner: owner,
          repo: repo,
          type: type,
          revision: kHfDefaultRevision,
          path: '',
          note: '仓库链接：请从文件树中选择要下载的文件',
        );
    }
  }

  ParsedUrl _repoRoot({
    required Uri uri,
    required String original,
    required String owner,
    required String repo,
    required HfRepoType type,
    required String revision,
    required String path,
    required String note,
  }) {
    final prefix = type == HfRepoType.model ? '' : type.webPrefix;
    final webUrl = 'https://huggingface.co/$prefix$owner/$repo';
    return ParsedUrl(
      original: original,
      normalized: webUrl,
      kind: UrlKind.hfRepo,
      site: SiteKind.huggingFace,
      hfRepoType: type,
      owner: owner,
      repo: repo,
      gitRef: revision,
      path: path.isEmpty ? null : path,
      // 仓库本身没有单一文件名；用仓库名占位，真正下载时以所选文件为准。
      filename: '$repo.zip',
      note: note,
      // 注意：这里**没有** choice——文件树要联网拿，解析层不联网。
      // UI 看到 requiresSelectionBeforeDownload 后调用
      // huggingface.dart 的 fetchHfChoices 拉候选。
      choiceReason: '这是一个 ${type.label}仓库。'
          '需要先拉取文件树，再从中选择要下载的文件。',
    );
  }
}

/// 所有内置适配器。顺序即优先级（先匹配先得）。
const List<SiteAdapter> siteAdapters = [GitHubSiteAdapter(), HuggingFaceSiteAdapter()];

/// 找到能处理该链接的适配器；没有则返回 null。
SiteAdapter? adapterFor(Uri uri) {
  for (final adapter in siteAdapters) {
    if (adapter.matches(uri)) return adapter;
  }
  return null;
}

/// 清洗用户输入。
///
/// 允许直接粘贴 `github.com/a/b`、`hf-mirror.com/a/b`，
/// 甚至 `ghproxy.net/https://github.com/a/b`（没有协议）。
String cleanInput(String input) {
  var trimmed = input.trim();
  for (final quote in ['"', "'", '<', '>']) {
    trimmed = trimmed.replaceAll(quote, '');
  }
  trimmed = trimmed.trim();
  if (trimmed.isEmpty) return '';
  final lower = trimmed.toLowerCase();
  if (lower.startsWith('http://') || lower.startsWith('https://')) {
    return trimmed;
  }
  // 没写协议：首段看起来像域名就补 https。
  final slash = trimmed.indexOf('/');
  if (slash > 0) {
    final head = trimmed.substring(0, slash);
    if (head.contains('.') && !head.contains(' ')) {
      return 'https://$trimmed';
    }
  }
  return trimmed;
}

/// 解析入口：站点识别 + 镜像前缀剥离。
///
/// 流程：
/// 1. [cleanInput] 补协议/去引号；
/// 2. [stripMirrorPrefixes] 剥掉套在外面的镜像前缀（支持多层）；
/// 3. 按域名找适配器，交给它解析；
/// 4. 把「剥了几层」写回结果，供 UI 提示。
ParsedUrl parseSiteUrl(String input) {
  final cleaned = cleanInput(input);
  if (cleaned.isEmpty) {
    throw UrlParseException('请先输入下载链接');
  }

  // 先把镜像前缀剥掉。没剥到东西时不变。
  final stripped = stripMirrorPrefixes(cleaned);
  final target = stripped.url;

  final uri = Uri.tryParse(target);
  if (uri == null || uri.host.isEmpty) {
    throw UrlParseException('链接格式不正确，请粘贴完整的下载链接');
  }

  final adapter = adapterFor(uri);
  if (adapter == null) {
    final host = uri.host.toLowerCase();
    if (stripped.layers > 0) {
      // 剥了前缀还是不认识：多半是我方前缀表缺条目，
      // 这时候报「不支持该域名」比报「格式错误」更有用。
      throw UrlParseException(
        '无法识别剥离镜像后的链接：$host。'
        '请确认里面是 github.com 或 huggingface.co 链接',
      );
    }
    throw UrlParseException(
      '暂不支持该域名：$host。'
      '目前支持 github.com / raw.githubusercontent.com / huggingface.co',
    );
  }

  final parsed = adapter.parse(uri, cleaned);
  if (stripped.layers == 0) return parsed;

  // 记录剥了几层，UI 可以提示「已自动还原镜像链接」。
  return parsed.copyWith(
    strippedMirrors: stripped.layers,
    note: [
      if (parsed.note != null && parsed.note!.isNotEmpty) parsed.note,
      '已自动剥离 ${stripped.layers} 层镜像前缀',
    ].join(' · '),
    choiceReason: parsed.choiceReason,
  );
}

/// 把用户选中的 [ParseChoice] 变成可以直接探测/下载的 [ParsedUrl]。
///
/// UI 拿到 choice 后不该自己拼链接：不同站点的 URL 规则不一样
/// （GitHub 用 release tag，HF 用 revision + LFS resolve），
/// 让这一层统一处理，UI 只传回选中的对象。
ParsedUrl selectChoice(ParsedUrl base, ParseChoice choice) {
  if (!choice.selectable) {
    throw UrlParseException('该项只是提示，不能下载');
  }
  switch (choice.resourceKind) {
    case UrlKind.archive:
      final owner = base.owner;
      final repo = base.repo;
      if (owner == null || repo == null) {
        throw UrlParseException('缺少仓库信息，无法选择该压缩包');
      }
      final ref = choice.detail ?? 'HEAD';
      final refTail = ref == 'HEAD' ? 'HEAD' : ref.split('/').last;
      return ParsedUrl(
        original: base.original,
        normalized: choice.url,
        kind: UrlKind.archive,
        site: base.site,
        owner: owner,
        repo: repo,
        gitRef: ref,
        filename: '$repo-$refTail.zip',
        archiveFormat: 'zip',
        note: '已选择仓库快照（$ref）',
        strippedMirrors: base.strippedMirrors,
      );

    case UrlKind.release:
      final owner = base.owner;
      final repo = base.repo;
      if (owner == null || repo == null) {
        throw UrlParseException('缺少仓库信息，无法选择该 Release 资产');
      }
      final tag = choice.detail;
      final path = _releaseAssetPath(choice.url);
      return ParsedUrl(
        original: base.original,
        normalized: choice.url,
        kind: UrlKind.release,
        site: base.site,
        owner: owner,
        repo: repo,
        gitRef: tag,
        path: path,
        filename: sanitizeFilename(path ?? choice.label, 'release-asset.bin'),
        note: '已选择 Release 资产',
        strippedMirrors: base.strippedMirrors,
        // GitHub 在新版 release API 里直接给官方 digest，
        // 选中时带上，下载完成后就能比对而不必再查一次。
        expectedSha256: choice.sha256,
      );

    case UrlKind.hfFile:
      // HF 链接规则统一由适配器处理，避免两处拼 URL。
      final parsed = parseSiteUrl(choice.url);
      return parsed.copyWith(
        original: base.original,
        strippedMirrors: base.strippedMirrors,
        note: '已选择 Hugging Face 文件',
        // LFS 文件的 sha256 来自文件树，选中后直接带进下载校验。
        expectedSha256: choice.sha256,
      );

    // 这两个 kind 不会作为「选择项」出现：
    // raw / gist 是解析阶段就能确定的直链，hfRepo 本身不可下载。
    case UrlKind.raw:
    case UrlKind.gist:
    case UrlKind.hfRepo:
      throw UrlParseException('该选项不是可下载的资源');
  }
}

/// 从 `.../releases/download/{tag}/{path}` 里取出 `{path}`。
String? _releaseAssetPath(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null) return null;
  final segments = uriSegments(uri);
  for (var i = 0; i < segments.length - 1; i++) {
    if (segments[i] == 'download') {
      return segments.sublist(i + 2).join('/');
    }
  }
  return null;
}
