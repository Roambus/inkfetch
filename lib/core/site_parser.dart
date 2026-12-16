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

/// GitHub 的「保留首段」：这些词出现在路径第一段时，表示的是**系统页面**，
/// 而不是 `owner/repo` 里的 owner。
///
/// 来源与用途：
/// * 列表来自 GitHub 站点自身的路由（`settings`、`marketplace`、
///   `notifications`、`orgs`、`users`、`sponsors`…）以及它长期保留、
///   不分配给账号的词；
/// * 用途只有一个：在把 URL 拆成 owner / repo **之前**做一次否决。
///   否则 `/topics/flutter` 会被拆成 `owner=topics, repo=flutter`，
///   `/settings/profile` 会被拆成 `owner=settings, repo=profile`，
///   产出的结果看起来完整、实际请求必然 404——这种「成功解析出坏链接」
///   比直接报错更难排查。
///
/// 判定细节：
/// * 只比对**第一段**，且大小写不敏感（GitHub 账号名不区分大小写）；
/// * `/orgs/{org}`、`/users/{user}` 虽然首段命中本表，但第二段是真实
///   账号名，由调用方先拦下来当用户主页处理，不走这里的报错分支；
/// * **刻意不收录**实测真实存在的账号名：`git`（`git/git` 是 GitHub
///   官方仓库）、`communities`、`customer-stories`。把真实 owner 当保留字
///   会把正常仓库链接误杀，这比漏判更糟——漏判只会得到一个 404，
///   误杀则让用户完全没法下那个仓库。
///   （实测方式：`GET https://api.github.com/users/{name}`，404 即不是账号。）
const Set<String> kGitHubReservedFirstSegments = {
  'settings',
  'marketplace',
  'notifications',
  'explore',
  'topics',
  'trending',
  'sponsors',
  'features',
  'pricing',
  'about',
  'apps',
  'login',
  'join',
  'new',
  'organizations',
  'orgs',
  'users',
  'collections',
  'events',
  'stars',
  'dashboard',
  'codespaces',
  'search',
  'site',
  'security',
  'enterprise',
  'solutions',
  'resources',
  'readme',
  'pages',
  'discussions',
  'edu',
  'mobile',
  'gist',
  'issues',
  'pulls',
  'account',
  'contact',
  'nonprofit',
  'open-source',
  'education',
  'team',
  'premium-support',
};

/// 已知的 Hugging Face 域名。
///
/// 除了官方域名，还包括几个**路径结构与官方完全一致**的反向代理：
/// 用户在国内粘贴的往往就是它们。判定「是不是 HF 站点」必须把这些
/// 也算上，否则粘贴镜像链接会被当成通用直链，失去整张 HF 镜像表。
///
/// 新增镜像时这里和 `mirror_strip.dart` 的 `huggingFaceHostsAfterStrip`
/// 要一起加：前者管「识别」，后者管「剥前缀后确认落回已知站点」。
const Set<String> kHuggingFaceHosts = {
  'huggingface.co',
  'www.huggingface.co',
  'hf.co',
  'hf-mirror.com',
  'www.hf-mirror.com',
  // 实测（2026-12）小文件与 LFS 都原生支持 Range、且 LFS 不跳转，
  // 是目前质量最好的镜像；它的 /api/ 文件树也是三个镜像里最稳的。
  'hf-mirror.net',
  'www.hf-mirror.net',
  // 延迟最低的一个；LFS 会 302 到 us.aws.cdn.hf.co（实测可达）。
  'aifasthub.com',
  'www.aifasthub.com',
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

  /// 用户 / 组织主页。
  ///
  /// 主页本身没有可下载的东西，它是一份「仓库清单」的入口。解析层不联网，
  /// 所以这里**不设** [ParsedUrl.choice]：真正的仓库列表要由上层调用
  /// `github_user.dart` 的 fetchUserRepos 去拉。
  ///
  /// [ParsedUrl.kind] 用 [UrlKind.githubUser] 而不是 archive，是因为
  /// 「还要再选一层」这件事必须显式表达：用户页 → 仓库 → 版本 → 资产，
  /// 比普通仓库链接多一层，UI 不能把它当已经选好的结果直接开下。
  ParsedUrl _userPage(String owner, String original) {
    return ParsedUrl(
      original: original,
      normalized: 'https://github.com/$owner',
      kind: UrlKind.githubUser,
      owner: owner,
      // 占位文件名：用户页没有单一文件，真正下载时以选中的仓库 / 资产为准。
      filename: '$owner.json',
      note: '这是 $owner 的 GitHub 主页，本身不可直接下载',
      choiceReason:
          '这是用户 / 组织主页。需要先列出该账号的仓库，'
          '再从某个仓库里选择要下载的内容。',
    );
  }

  ParsedUrl _parseWeb(Uri uri, List<String> segments, String original) {
    // 分类前移：先判断「这条路径根本不可能是 owner/repo」，再去拆 owner。
    //
    // 必须放在 _requireOwnerRepo **之前**：一旦拆出 owner/repo，后面的每个
    // 分支都会默认它是仓库，`/topics/flutter` 这种系统页面就会变成一个
    // 「owner=topics, repo=flutter」的假仓库——解析成功、请求必然 404，
    // 这种半成品比直接报错难排查得多。
    //
    // 顺序也要注意：只有一段时才有「用户主页」的可能；两段以上才谈得上
    // 「首段是系统保留字」。两段以上的正常仓库解析优先级不受影响。
    if (segments.isNotEmpty) {
      final first = segments[0].toLowerCase();
      if (segments.length == 1) {
        if (kGitHubReservedFirstSegments.contains(first)) {
          throw UrlParseException(
            '这是 GitHub 的系统页面（/$first），不是仓库，'
            '请粘贴具体的仓库链接',
          );
        }
        // 只有一段且不是保留字：这是用户 / 组织主页。
        return _userPage(segments[0], original);
      }
      if (first == 'orgs' || first == 'users') {
        // `/orgs/{org}`、`/users/{user}` 是账号主页的另一种写法，
        // 第二段才是真正的 owner。后面跟什么子页面都不影响这一点。
        final owner = segments[1];
        if (owner.isEmpty) {
          throw UrlParseException('账号主页链接缺少用户名');
        }
        return _userPage(owner, original);
      }
      if (kGitHubReservedFirstSegments.contains(first)) {
        throw UrlParseException(
          '这是 GitHub 的系统页面（/$first），不是仓库，'
          '请粘贴具体的仓库链接',
        );
      }
    }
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
        // `/releases/download/{tag}/{file}`：资产直链。
        //
        // 边界：GitHub 的资产路径最少 6 段。不足 6 段（例如
        // `/releases/download/v1`）说明用户只复制到 tag，文件名被截掉了——
        // 这不是可下载的资产地址。以前这种链接会掉进下面的「Release 页面」
        // 分支，tag 被拼成 `download/v1`，产出一个必然 404 的 releaseTag。
        // 宁可在这里明确报错，也不要给一个看起来正常、下载时才炸的结果。
        if (segments.length >= 4 && segments[3] == 'download') {
          if (segments.length < 6) {
            throw UrlParseException(
              'Release 资产链接不完整：缺少文件名。'
              '请粘贴到具体文件（…/releases/download/{tag}/{文件名}）',
            );
          }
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
        // `/releases/tag/v1.2.3`：用户点开的是**某一版**的页面。
        // 之前这里一律当「最新 Release」处理，tag 被悄悄丢掉，
        // 于是用户明明在 v1.2.3 的页面上，看到的却是 latest 的文件。
        //
        // `/releases/expanded_assets/v1.2.3` 是 GitHub 新版页面上
        // 「资产列表」的展开接口（前端异步拉的就是它），语义等于同一版
        // 的 Release 页面，所以也按「这一版」处理，而不是把
        // `expanded_assets/v1.2.3` 当成 tag。
        final tag = _tagFrom(segments);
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
          releaseTag: tag,
          note: tag == null
              ? 'Release 页面链接已转为仓库 HEAD 压缩包'
              : 'Release $tag 页面链接已转为仓库 HEAD 压缩包',
          choice: _repoChoices(owner, repo),
          choiceReason: tag == null
              ? '这是一个仓库的 Release 页面。'
                    '可以直接拉仓库快照，也可以从最新 Release 里挑文件。'
              : '这是仓库 $tag 的 Release 页面。'
                    '可以直接拉仓库快照，也可以从这一版里挑文件。',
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
          choiceReason:
              '这是一个仓库。可以下载仓库快照，'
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
          note: isBlob ? '已将网页文件链接转换为 resolve 直链' : 'Hugging Face 文件直链',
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
      choiceReason:
          '这是一个 ${type.label}仓库。'
          '需要先拉取文件树，再从中选择要下载的文件。',
    );
  }
}

/// 所有内置适配器。顺序即优先级（先匹配先得）。
const List<SiteAdapter> siteAdapters = [
  GitHubSiteAdapter(),
  HuggingFaceSiteAdapter(),
];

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
    // 认不出站点不再拒绝：任意 http(s) 直链都能当成「通用单文件」下载。
    //
    // 这里**不**复用下面那段 `copyWith` 追加 note 的逻辑：通用结果的
    // note 在构造时就写好了（含「已剥离 N 层」），再追加一次会变成
    // 「…已自动剥离 1 层镜像前缀 · 已自动剥离 1 层镜像前缀」。
    return _genericParsed(uri, target, cleaned, stripped.layers);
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

/// 未知站点的文件名推断。
///
/// 只用 URL 的 path 部分，规则：
/// * 取最后一段；以 `/` 结尾（目录形式）或没有 path → 回退名；
/// * 传**原始（仍带百分号编码）**的段给 [sanitizeFilename]：解码由它
///   统一负责，这里再解一次就成了双重解码（`a%2520b` 会变 `a b`）；
/// * 查询参数不进文件名（`uri.path` 本身就不含 `?a=b`）；
/// * 没有扩展名的链接（`/download`）仍用最后一段，扩展名可以运行时
///   从 Content-Disposition 学到，但那是下载器的事，解析层拿不到。
String _genericFilename(Uri uri) {
  const fallback = 'download.bin';
  final path = uri.path;
  if (path.isEmpty || path.endsWith('/')) return fallback;
  final raw = path.split('/').last;
  if (raw.isEmpty) return fallback;
  return sanitizeFilename(raw, fallback);
}

/// 兜底解析：把认不出站点的链接变成一个「通用单文件直链」结果。
///
/// 为什么允许任意站点：这个工具的价值是「多镜像分片下载」，GitHub / HF
/// 只是恰好有镜像可用的两类；任意 CDN / 网盘直链同样值得用同一套
/// 分片与校验逻辑。拒绝它们等于把用户推回单线程浏览器。
///
/// 注意这里**只认 http(s)**：`ftp://`、`file://` 之类无法被下游的
/// HttpClient 下载，放进流程里只会在探测阶段变成一个莫名其妙的失败，
/// 不如在解析阶段就说清楚。
ParsedUrl _genericParsed(
  Uri uri,
  String target,
  String original,
  int strippedLayers,
) {
  final scheme = uri.scheme.toLowerCase();
  if (scheme != 'http' && scheme != 'https') {
    throw UrlParseException(
      scheme.isEmpty
          ? '链接缺少 http:// 或 https:// 前缀'
          : '只支持 http:// 或 https:// 链接（当前是 $scheme://）',
    );
  }
  return ParsedUrl(
    original: original,
    // 保留剥离后的原样字符串（含查询参数）：很多直链靠 query 里的签名
    // 授权，重排或丢掉 query 会直接 403。
    normalized: target,
    kind: UrlKind.generic,
    site: SiteKind.other,
    filename: _genericFilename(uri),
    strippedMirrors: strippedLayers,
    note: strippedLayers > 0
        ? '已自动剥离 $strippedLayers 层镜像前缀 · 通用直链，将直接下载'
        : '通用直链，将直接下载',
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

  // 用户页是「三层选择」的第一层：选中的是某个**仓库**，不是文件。
  //
  // 必须在这里先拦下来，不能让它进下面的 switch：用户页的仓库条目
  // resourceKind 是 [UrlKind.archive]（仓库快照就是它的默认下载形态），
  // 而 archive 分支要求 base.owner / base.repo 都存在——用户页没有 repo，
  // 会直接抛「缺少仓库信息」，用户刚选中仓库就卡死。
  //
  // 处理方式：把选中的 URL 重新走一遍解析。仓库链接的规则（镜像前缀、
  // Release 页面语义、默认分支）只该有一份实现，这里不自己拼 URL。
  // 结果是：普通仓库 → 返回带 choice 的 archive 结果（UI 据
  // [ParsedUrl.chainSelection] 与 remoteChoicesPending 继续第二轮选择）；
  // 万一选中的是具体文件 → 直接得到可直接下载的结果。
  if (base.kind == UrlKind.githubUser) {
    final target = choice.url.isNotEmpty
        ? choice.url
        : 'https://github.com/${base.owner ?? ''}/${choice.label}';
    final parsed = parseSiteUrl(target);
    return parsed.copyWith(
      original: base.original,
      strippedMirrors: base.strippedMirrors,
      note: parsed.needsUserChoice || parsed.remoteChoicesPending
          ? '已选择仓库 ${parsed.owner}/${parsed.repo}，请继续选择要下载的内容'
          : '已选择 ${parsed.owner}/${parsed.repo}',
    );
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
        releaseTag: tag,
        releaseAssetIdentity:
            choice.releaseAssetIdentity ??
            [
              if (choice.releaseAssetId != null) 'id:${choice.releaseAssetId}',
              if (choice.releaseUpdatedAt != null)
                'updated:${choice.releaseUpdatedAt!.toUtc().toIso8601String()}',
            ].join('|'),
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

    case UrlKind.githubUser:
      // 只有「拿一个用户页结果去选一个非仓库条目」才会走到这里
      // （base 是用户页的正常情况已在上面提前返回）。仓库条目本身
      // 不该被当成可下载资产，明确报错而不是返回半成品。
      throw UrlParseException('请先选择具体的仓库，再选择要下载的内容');

    // 这几个 kind 不会作为「选择项」出现：
    // raw / gist / generic 是解析阶段就能确定的直链，hfRepo 本身不可下载。
    case UrlKind.raw:
    case UrlKind.gist:
    case UrlKind.generic:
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

/// 从 `/releases/tag/{tag}`、`/releases/expanded_assets/{tag}` 或
/// `/releases/{tag}` 里取出 tag。
///
/// GitHub 两种写法都有（`/releases/tag/v1` 是现在的规范形式，
/// 早年分享出来的链接可能少了 `tag` 这一段）。只有一个 release 的
/// 仓库还会用 `/releases/latest`，那不是具体版本，返回 null；
/// `/releases/page/2` 是分页，也不能当版本。
///
/// **只取一段**，不把尾部拼起来：以前用 `sublist(index).join('/')`，
/// 于是 `/releases/download/v1`（缺文件名）会得到 tag=`download/v1`、
/// `/releases/expanded_assets/v1` 会得到 tag=`expanded_assets/v1`，
/// 两者拿去查 API 都必然 404。tag 本身也可能含斜杠（`release/1.0`），
/// 但那种写法在 GitHub 的 releases 路径里不可区分，取第一段是更安全
/// 的默认——真正的 tag 会由 API 列出来给用户选。
String? _tagFrom(List<String> segments) {
  if (segments.length < 4) return null;
  if (segments[3] == 'tag') {
    if (segments.length < 5) return null;
    return _validTag(segments[4]);
  }
  if (segments[3] == 'expanded_assets') {
    // 新版 Release 页面的资产展开接口，第二段才是 tag。
    if (segments.length < 5) return null;
    return _validTag(segments[4]);
  }
  return _validTag(segments[3]);
}

/// 这些不是版本号，而是 `/releases` 下的固定路径段。
String? _validTag(String raw) {
  if (raw.isEmpty) return null;
  if (raw == 'latest' ||
      raw == 'page' ||
      raw == 'download' ||
      raw == 'expanded_assets' ||
      raw == 'tag') {
    return null;
  }
  return raw;
}
