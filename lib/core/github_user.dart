import 'dart:io';

import 'github_api.dart';
import 'github_release.dart';
import 'models.dart';

/// 「最新稳定版 + 最新预览版」的成对结果。
///
/// ## 为什么要成对
///
/// GitHub 把版本分成 stable / prerelease 两个通道，但接口只提供
/// 「取一个最新」：`/releases/latest` 明确**只返回非预发布**的那个。
/// 于是「有稳定版也有预览版」这个最常见的情况，老实现只能看到稳定版，
/// 预览版被彻底忽略（用户想下 rc / nightly 时看不到）。
///
/// 反过来的坑同样存在：直接拉 `/releases` 列表取第一条，会把
/// `v16.6.0-canary.2` 当成「最新版本」，而那根本不是稳定版。
///
/// 所以这里一次扫一批，**分别**挑出两个通道各自的第一条。
class ReleaseChannels {
  final GitHubRelease? stable;
  final GitHubRelease? preview;

  /// 扫到的原始条目数（用于判断「是不是没有更多了」）。
  final int scanned;

  /// 网络/接口错误；成功时为 null。
  final String? error;

  /// 是否因为限流失败。
  final bool rateLimited;

  /// 限流恢复时间。
  final DateTime? rateLimitResetAt;

  /// 本次是否经由代理取得。
  final bool viaProxy;

  const ReleaseChannels({
    this.stable,
    this.preview,
    this.scanned = 0,
    this.error,
    this.rateLimited = false,
    this.rateLimitResetAt,
    this.viaProxy = false,
  });

  bool get ok => error == null;

  bool get hasAny => stable != null || preview != null;

  /// 取某个通道的版本。
  GitHubRelease? of(ReleaseChannel channel) =>
      channel == ReleaseChannel.stable ? stable : preview;

  /// 是否两个通道都空，且不是错误 —— 即「这个仓库真的没有 Release」。
  bool get empty => error == null && !hasAny;
}

/// 一次拉取多少个 Release 用来找两个通道的「最新」。
///
/// 不能取小：实测 `vercel/next.js` 的前 3 条全是 canary，第一个稳定版在
/// 第 4 位；`electron/electron`、`zed-industries/zed` 也是第 2 位。取 1~2
/// 会把「有稳定版」误判成「没有稳定版」。20~30 足够覆盖 canary 密集的
/// 仓库，再多只是白拉数据（单条 release JSON 约 30KB）。
const int kReleaseScanPageSize = 30;

/// 拉取一个仓库的最新稳定版与最新预览版。
///
/// 策略：**一次** `GET /releases?per_page=30`，本地扫两个通道。
///
/// 为什么不用 `/releases/latest` + 列表两次请求：那样每个仓库要 2 次
/// API，而用户页场景要遍历几十个仓库，未认证额度（60/小时）立刻打光；
/// 且 `/releases/latest` 拿不到预览版，仍然得扫列表。
///
/// 边界处理：
/// * 列表里全是 prerelease → stable 为 null，preview 有值；
/// * 列表里全是 stable → preview 为 null；
/// * 一条都没有 → 两者皆 null 且 [ReleaseChannels.empty] 为 true；
/// * 扫完 [pageSize] 条仍没看到 stable（极端仓库）→ 补一次
///   `/releases/latest`，多花一次请求换取正确性。
Future<ReleaseChannels> fetchReleaseChannels({
  required String owner,
  required String repo,
  String apiOrigin = kGitHubApiOrigin,
  Duration timeout = const Duration(seconds: 12),
  bool allowProxyFallback = true,
  HttpClient? client,
  int pageSize = kReleaseScanPageSize,
}) async {
  final options = GitHubApiOptions(
    timeout: timeout,
    allowProxyFallback: allowProxyFallback,
    client: client,
  );
  final origin = apiOrigin == kGitHubApiOrigin ? '' : apiOrigin;
  final url = origin.isEmpty
      ? '/repos/$owner/$repo/releases?per_page=$pageSize'
      : '$origin/repos/$owner/$repo/releases?per_page=$pageSize';

  final response = await gitHubApiGet(url, options: options);
  if (response.networkError != null) {
    return ReleaseChannels(error: response.networkError);
  }
  if (response.statusCode == HttpStatus.forbidden ||
      response.statusCode == 429) {
    return ReleaseChannels(
      error: 'GitHub API 调用次数已用完，请稍后再试',
      rateLimited: true,
      viaProxy: response.viaProxy,
    );
  }
  if (response.statusCode == HttpStatus.notFound) {
    // 仓库不存在，与「没有 release」对使用者来说下一步一样。
    return ReleaseChannels(error: '仓库不存在或没有发布任何 Release');
  }
  if (!response.ok) {
    return ReleaseChannels(
      error: 'GitHub API 返回 HTTP ${response.statusCode}',
      viaProxy: response.viaProxy,
    );
  }

  final decoded = response.json;
  // 正常情况是 List。但有些转发层 / 自建反代会把「只有一个 release」的
  // 响应简化成单个对象返回；把它当成「长度为 1 的列表」比直接报
  // 「无法解析」更接近用户意图，也不会掩盖真正的格式错误。
  final List<dynamic> items;
  if (decoded is List) {
    items = decoded;
  } else if (decoded is Map<String, dynamic>) {
    items = [decoded];
  } else {
    return ReleaseChannels(error: 'GitHub 返回了无法解析的数据');
  }

  GitHubRelease? stable;
  GitHubRelease? preview;
  var scanned = 0;
  for (final item in items) {
    if (item is! Map<String, dynamic>) continue;
    final release = GitHubRelease.fromJson(item);
    // 草稿永远不该出现在候选里：它对公众根本不存在。
    if (release.draft || release.tag.isEmpty) continue;
    scanned++;
    if (release.prerelease) {
      preview ??= release;
    } else {
      stable ??= release;
    }
    if (stable != null && preview != null) break;
  }

  // 极端情况：扫了一页都没有稳定版。可能是 canary 太密集，也可能仓库
  // 真的没发过稳定版。补查一次 `/latest` 来区分——它专门回答这个问题。
  if (stable == null) {
    final latest = await _fetchLatest(
      owner: owner,
      repo: repo,
      apiOrigin: apiOrigin,
      options: options,
    );
    if (latest != null && !latest.draft && !latest.prerelease) {
      stable = latest;
    }
  }

  return ReleaseChannels(
    stable: stable,
    preview: preview,
    scanned: scanned,
    viaProxy: response.viaProxy,
  );
}

/// 只取 `/releases/latest`；失败返回 null（这是补充查询，失败不该盖掉
/// 我们已经拿到的预览版）。
Future<GitHubRelease?> _fetchLatest({
  required String owner,
  required String repo,
  required String apiOrigin,
  required GitHubApiOptions options,
}) async {
  final origin = apiOrigin == kGitHubApiOrigin ? '' : apiOrigin;
  final url = origin.isEmpty
      ? '/repos/$owner/$repo/releases/latest'
      : '$origin/repos/$owner/$repo/releases/latest';
  final response = await gitHubApiGet(url, options: options);
  if (!response.ok) return null;
  final json = response.json;
  if (json is! Map<String, dynamic>) return null;
  final release = GitHubRelease.fromJson(json);
  return release.tag.isEmpty ? null : release;
}

/// 把两个通道的结果变成可给面板的选择项。
///
/// **只有两个通道都存在时才加分组标题**。理由：
/// * 绝大多数仓库只有稳定版（没有预览版），这时加一条「稳定版 · v1.2.3」
///   的分组标题纯属噪音，还会让面板少一层可用空间；
/// * 更重要的是它破坏了「清单里每一项都能下载」这个既有约定 ——
///   分组标题是提示行，不可选，UI 与 CLI 都按「全是可选项」处理过度。
///
/// 只有稳定版与预览版**同时存在**时才有歧义，也才需要标题来区分。
List<ParseChoice> channelsToChoices(
  ReleaseChannels channels, {
  required String repo,
}) {
  if (channels.error != null) {
    return [
      ParseChoice(
        resourceKind: UrlKind.release,
        label: '无法获取 Release',
        subtitle: channels.error!,
        url: '',
        isNotice: true,
      ),
    ];
  }
  if (!channels.hasAny) {
    return [
      ParseChoice(
        resourceKind: UrlKind.release,
        label: '$repo 没有可下载的 Release',
        subtitle: '该仓库只发布了源码，可以改用仓库快照',
        url: '',
        isNotice: true,
      ),
    ];
  }

  final hasBoth = channels.stable != null && channels.preview != null;
  // 两个通道都没有任何资产（只发布了源码）：与其并排显示两条
  // 「这一版没有可下载的资产」，不如收成一条说明，把版面留给
  // 本地就能确定的仓库快照。
  var anyAssets = false;
  for (final channel in ReleaseChannel.values) {
    final release = channels.of(channel);
    if (release == null) continue;
    if (_sortedAssets(release).isNotEmpty) {
      anyAssets = true;
      break;
    }
  }
  if (!anyAssets) {
    final tags = [
      if (channels.stable != null) channels.stable!.tag,
      if (channels.preview != null) channels.preview!.tag,
    ];
    return [
      ParseChoice(
        resourceKind: UrlKind.release,
        label: 'Release 未附带可下载文件',
        subtitle: '${tags.join(' / ')} 只发布了源码，可以改用仓库快照',
        url: '',
        isNotice: true,
      ),
    ];
  }
  final out = <ParseChoice>[];
  for (final channel in ReleaseChannel.values) {
    final release = channels.of(channel);
    if (release == null) continue;
    final assets = _sortedAssets(release);
    // 什么时候需要分组标题：
    // * 两个通道都有 → 必须标题才能分清哪个文件来自哪条通道；
    // * 只有预览版 → 也必须标题：得让用户看见「这是预览版」，
    //   否则他会把 beta 当成正式版下走；
    // * 只有稳定版 → 不加。绝大多数仓库是这种，加标题纯属噪音，
    //   而且会破坏「清单里每一项都能下载」这个既有约定。
    final needsHeader = hasBoth || channel == ReleaseChannel.preview;
    if (!needsHeader) {
      for (final asset in assets) {
        out.add(_assetChoice(asset, release));
      }
      continue;
    }
    final groupKey = '${release.tag}#${channel.name}';
    // 这一版一个资产都没有：单独占一条提示，别让它静默消失。
    out.add(
      ParseChoice(
        resourceKind: UrlKind.release,
        label: '${channel.label} · ${release.displayName}',
        subtitle: assets.isEmpty
            ? '这一版没有可下载的资产'
            : '${assets.length} 个文件'
                  '${release.publishedAt == null ? '' : ' · ${_date(release.publishedAt!)}'}',
        url: '',
        isNotice: true,
        group: groupKey,
        channel: channel,
        detail: release.tag,
      ),
    );
    for (final asset in assets) {
      out.add(_assetChoice(asset, release, group: groupKey, channel: channel));
    }
  }
  return out;
}

List<GitHubReleaseAsset> _sortedAssets(GitHubRelease release) {
  final assets = release.assets
      .where((a) => a.name.isNotEmpty && a.downloadUrl.isNotEmpty)
      .toList();
  // 下载次数多的排前面：通常就是用户要找的那个包。
  assets.sort((a, b) => b.downloadCount.compareTo(a.downloadCount));
  return assets;
}

ParseChoice _assetChoice(
  GitHubReleaseAsset asset,
  GitHubRelease release, {
  String? group,
  ReleaseChannel? channel,
}) => ParseChoice(
  resourceKind: UrlKind.release,
  label: asset.name,
  subtitle: [
    _humanSize(asset.size),
    if (asset.downloadCount > 0) '${_humanCount(asset.downloadCount)} 次下载',
    if (asset.sha256 != null) 'SHA-256',
  ].join(' · '),
  url: asset.downloadUrl,
  size: asset.size > 0 ? asset.size : null,
  detail: release.tag,
  sha256: asset.sha256,
  group: group,
  channel: channel,
);

String _date(DateTime value) =>
    '${value.year}-${value.month.toString().padLeft(2, '0')}-'
    '${value.day.toString().padLeft(2, '0')}';

String _humanSize(int bytes) {
  if (bytes <= 0) return '未知大小';
  const units = ['B', 'KB', 'MB', 'GB', 'TB'];
  double value = bytes.toDouble();
  var unit = 0;
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit++;
  }
  if (unit == 0) return '$bytes B';
  final digits = value >= 100 ? 0 : (value >= 10 ? 1 : 2);
  return '${value.toStringAsFixed(digits)} ${units[unit]}';
}

String _humanCount(int count) {
  if (count >= 1000000) {
    return '${(count / 1000000).toStringAsFixed(1)}M';
  }
  if (count >= 1000) return '${(count / 1000).toStringAsFixed(1)}K';
  return '$count';
}

/// 一个用户的仓库条目。
class GitHubUserRepo {
  final String name;
  final String fullName;
  final bool archived;
  final bool fork;
  final bool isPrivate;
  final int sizeKb;
  final String defaultBranch;
  final DateTime? pushedAt;
  final String htmlUrl;

  const GitHubUserRepo({
    required this.name,
    required this.fullName,
    required this.archived,
    required this.fork,
    required this.isPrivate,
    required this.sizeKb,
    required this.defaultBranch,
    this.pushedAt,
    required this.htmlUrl,
  });

  /// 是否值得去查它的 Release。
  ///
  /// 实测（neovim，30 个仓库）：13 个 archived、5 个 fork。归档仓库不会
  /// 再有新版本，fork 是别人的代码复制——两者都不该占用户的 API 额度
  /// 和屏幕空间。**不要**用 `has_downloads` 过滤：实测该字段恒为 false
  /// （连 neovim 自己都是），用它筛会把所有仓库筛掉。
  bool get worthChecking => !archived && !fork && !isPrivate && sizeKb > 0;

  factory GitHubUserRepo.fromJson(Map<String, dynamic> json) => GitHubUserRepo(
    name: json['name'] as String? ?? '',
    fullName: json['full_name'] as String? ?? '',
    archived: json['archived'] as bool? ?? false,
    fork: json['fork'] as bool? ?? false,
    isPrivate: json['private'] as bool? ?? false,
    sizeKb: (json['size'] as num?)?.toInt() ?? 0,
    defaultBranch: json['default_branch'] as String? ?? 'main',
    pushedAt: DateTime.tryParse(json['pushed_at'] as String? ?? ''),
    htmlUrl: json['html_url'] as String? ?? '',
  );
}

/// 拉取用户/组织的仓库列表结果。
class GitHubUserRepos {
  final String owner;

  /// 全部仓库（含 archived / fork，调用方自己决定怎么展示）。
  final List<GitHubUserRepo> repos;

  /// 错误原因。
  final String? error;

  /// 是否还有下一页（仓库超过 100 个时）。
  final bool hasMore;

  final bool viaProxy;

  const GitHubUserRepos({
    required this.owner,
    this.repos = const [],
    this.error,
    this.hasMore = false,
    this.viaProxy = false,
  });

  bool get ok => error == null;

  /// 值得展开查 Release 的那些。
  List<GitHubUserRepo> get candidates =>
      repos.where((r) => r.worthChecking).toList();

  /// 被过滤掉的数量（用于界面上说明「隐藏了 N 个」）。
  int get skipped => repos.length - candidates.length;
}

/// 列出用户/组织的仓库。
///
/// 用 `/users/{owner}/repos` 而不是先判断账号类型：实测它对**组织也返回
/// 200**（`/orgs/{owner}/repos` 对普通用户则 404），所以这一个端点覆盖
/// 两种情况，省掉一次「这是用户还是组织」的探测请求。
Future<GitHubUserRepos> fetchUserRepos({
  required String owner,
  String apiOrigin = kGitHubApiOrigin,
  Duration timeout = const Duration(seconds: 12),
  bool allowProxyFallback = true,
  HttpClient? client,
  int perPage = 100,
}) async {
  final options = GitHubApiOptions(
    timeout: timeout,
    allowProxyFallback: allowProxyFallback,
    client: client,
  );
  final origin = apiOrigin == kGitHubApiOrigin ? '' : apiOrigin;
  final path =
      '/users/$owner/repos?per_page=$perPage&sort=pushed&type=owner';
  final url = origin.isEmpty ? path : '$origin$path';

  final response = await gitHubApiGet(url, options: options);
  if (response.networkError != null) {
    return GitHubUserRepos(owner: owner, error: response.networkError);
  }
  if (response.statusCode == HttpStatus.notFound) {
    return GitHubUserRepos(owner: owner, error: '用户 $owner 不存在');
  }
  if (response.statusCode == HttpStatus.forbidden ||
      response.statusCode == 429) {
    return GitHubUserRepos(
      owner: owner,
      error: 'GitHub API 调用次数已用完，请稍后再试',
    );
  }
  if (!response.ok) {
    return GitHubUserRepos(
      owner: owner,
      error: 'GitHub API 返回 HTTP ${response.statusCode}',
      viaProxy: response.viaProxy,
    );
  }
  final decoded = response.json;
  if (decoded is! List) {
    return GitHubUserRepos(owner: owner, error: 'GitHub 返回了无法解析的数据');
  }
  final repos = <GitHubUserRepo>[
    for (final item in decoded)
      if (item is Map<String, dynamic>) GitHubUserRepo.fromJson(item),
  ];
  return GitHubUserRepos(
    owner: owner,
    repos: repos,
    // per_page 拉满就认为可能还有下一页。不能靠「返回不足 100 就没了」
    // 之外的信息：GitHub 静默截断超过 100 的 per_page，不报错。
    hasMore: repos.length >= perPage,
    viaProxy: response.viaProxy,
  );
}
