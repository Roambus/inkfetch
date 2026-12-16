import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'models.dart';

/// GitHub Release 资产拉取（功能 A 的联网部分）。
///
/// 解析层（`site_parser.dart`）只产出「这是个仓库，请选择」的意图，
/// 具体有哪些 release 资产必须联网拿。这里负责那一步，并把各种失败
/// 翻译成 UI 能直接展示的原因：
///
/// * **404** —— 仓库不存在，或者该仓库一个 release 都没有；
/// * **403** —— 多半是 API 限流（未登录每小时 60 次），看
///   `X-RateLimit-Remaining` 与 `X-RateLimit-Reset`；
/// * **网络失败** —— 超时、DNS、连接被重置。
///
/// 为什么不用 GitHub token：这是个本地下载器，不该要求用户配置凭据。
/// 未认证的 60 次/小时对「偶尔解析一条链接」完全够用，真撞上限流时
/// 明确告诉用户「等 X 分钟」比偷偷失败好。

const String kGitHubApiOrigin = 'https://api.github.com';

/// 一次拉多少条 release 用来挑「最新的那个」。
///
/// `/releases/latest` 只认「最新的非预发布、非草稿」，一个仓库如果把
/// 最新的版本标记成 prerelease，或者干脆全是 prerelease，它会回 404——
/// 但仓库明明有资产。那种时候退一步拉列表，自己挑。
const int _releaseListPageSize = 20;

/// 一个 release 资产。
class GitHubReleaseAsset {
  /// 文件名，例如 `app-linux-x64.tar.gz`。
  final String name;

  /// 字节数。
  final int size;

  /// 浏览器可下载的直链。
  final String downloadUrl;

  /// GitHub 提供的摘要，形如 `sha256:abc…`；旧资产可能为 null。
  ///
  /// 这是官方 digest，比下载后自己算更有说服力：能证明「文件确实是
  /// 发布者上传的那一份」。
  final String? digest;

  /// GitHub 资产 ID；同 tag 替换资产时会变化。
  final String? id;

  /// 资产最后更新时间，作为 ID 缺失时的补充身份。
  final DateTime? updatedAt;

  /// 下载次数，用于排序（大家都下的那个通常就是想要的）。
  final int downloadCount;

  const GitHubReleaseAsset({
    required this.name,
    required this.size,
    required this.downloadUrl,
    this.digest,
    this.id,
    this.updatedAt,
    this.downloadCount = 0,
  });

  /// 用于断点恢复比较的稳定资产身份。
  String? get resumeIdentity {
    final parts = <String>[
      if (id != null && id!.isNotEmpty) 'id:$id',
      if (updatedAt != null) 'updated:${updatedAt!.toUtc().toIso8601String()}',
    ];
    return parts.isEmpty ? null : parts.join('|');
  }

  /// 期望的 SHA-256（十六进制）；没有则为 null。
  String? get sha256 {
    final d = digest;
    if (d == null) return null;
    final lower = d.toLowerCase();
    if (lower.startsWith('sha256:')) {
      final value = d.substring(7).trim().toLowerCase();
      return value.isEmpty ? null : value;
    }
    return null;
  }

  factory GitHubReleaseAsset.fromJson(Map<String, dynamic> json) {
    final size = json['size'];
    final count = json['download_count'];
    return GitHubReleaseAsset(
      name: json['name'] as String? ?? '',
      size: size is num ? size.toInt() : 0,
      downloadUrl: json['browser_download_url'] as String? ?? '',
      digest: json['digest'] as String?,
      id: json['id']?.toString(),
      updatedAt: DateTime.tryParse(json['updated_at'] as String? ?? ''),
      downloadCount: count is num ? count.toInt() : 0,
    );
  }
}

/// 一个 release。
class GitHubRelease {
  /// tag 名，例如 `v1.2.3`。
  final String tag;

  /// 展示用标题（可能为空）。
  final String name;

  final bool prerelease;

  final bool draft;

  final DateTime? publishedAt;

  final List<GitHubReleaseAsset> assets;

  /// Release 说明正文（Markdown），没有说明时为空字符串。
  final String body;

  const GitHubRelease({
    required this.tag,
    required this.name,
    required this.prerelease,
    required this.assets,
    this.draft = false,
    this.publishedAt,
    this.body = '',
  });

  String get displayName => name.trim().isEmpty ? tag : name;

  factory GitHubRelease.fromJson(Map<String, dynamic> json) => GitHubRelease(
    tag: json['tag_name'] as String? ?? '',
    name: json['name'] as String? ?? '',
    prerelease: json['prerelease'] as bool? ?? false,
    draft: json['draft'] as bool? ?? false,
    publishedAt: DateTime.tryParse(json['published_at'] as String? ?? ''),
    body: json['body'] as String? ?? '',
    assets: [
      for (final asset in (json['assets'] as List<dynamic>? ?? []))
        if (asset is Map<String, dynamic>) GitHubReleaseAsset.fromJson(asset),
    ],
  );
}

/// 拉取 release 的结果。
class GitHubReleaseResult {
  /// 成功时非 null。
  final GitHubRelease? release;

  /// 失败原因（可直接展示给用户）；成功时为 null。
  final String? error;

  /// HTTP 状态码，便于 UI 区分不同情况。
  final int? statusCode;

  /// 是否因为限流失败。
  final bool rateLimited;

  /// 限流额度剩余次数（`X-RateLimit-Remaining`）。
  final int? rateLimitRemaining;

  /// 限流何时恢复（`X-RateLimit-Reset`，已转成本地时间）。
  final DateTime? rateLimitResetAt;

  /// 是否根本没有 release（404 且仓库存在）。
  final bool noRelease;

  const GitHubReleaseResult({
    this.release,
    this.error,
    this.statusCode,
    this.rateLimited = false,
    this.rateLimitRemaining,
    this.rateLimitResetAt,
    this.noRelease = false,
  });

  bool get ok => release != null && error == null;

  /// 把结果变成可给 UI 的选择项列表。
  ///
  /// 失败时返回**一条不可选的提示**，而不是空列表：面板上空空如也
  /// 用户会以为是卡了，明确说出「没有 release / 被限流」才有用。
  List<ParseChoice> toChoices() {
    final r = release;
    if (r == null || error != null) {
      return [
        ParseChoice(
          resourceKind: UrlKind.release,
          label: '无法获取 Release 资产',
          subtitle: error ?? '未知错误',
          url: '',
          isNotice: true,
        ),
      ];
    }
    // 空名字 / 空链接的资产是脏数据（API 偶尔会返回），
    // 放进面板就是一个点了会失败的条目。
    final assets = r.assets
        .where((a) => a.name.isNotEmpty && a.downloadUrl.isNotEmpty)
        .toList();
    if (assets.isEmpty) {
      return [
        ParseChoice(
          resourceKind: UrlKind.release,
          label: '${r.displayName} 没有可下载的资产',
          subtitle: '该 Release 只发布了源码，可以改用仓库快照',
          url: '',
          isNotice: true,
        ),
      ];
    }
    // 下载次数多的排前面：通常就是用户要找的那个包。
    assets.sort((a, b) => b.downloadCount.compareTo(a.downloadCount));
    return [
      for (final asset in assets)
        ParseChoice(
          resourceKind: UrlKind.release,
          label: asset.name,
          subtitle: [
            _humanSize(asset.size),
            if (asset.downloadCount > 0)
              '${_humanCount(asset.downloadCount)} 次下载',
            if (asset.sha256 != null) 'SHA-256',
          ].join(' · '),
          url: asset.downloadUrl,
          size: asset.size > 0 ? asset.size : null,
          detail: r.tag,
          sha256: asset.sha256,
          releaseAssetId: asset.id,
          releaseUpdatedAt: asset.updatedAt,
          releaseAssetIdentity: asset.resumeIdentity,
        ),
    ];
  }
}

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

/// 一次 API 请求的原始结果，内部用。
class _ApiPage {
  final int status;
  final String body;
  final int? rateLimitRemaining;
  final DateTime? rateLimitResetAt;

  const _ApiPage({
    required this.status,
    required this.body,
    this.rateLimitRemaining,
    this.rateLimitResetAt,
  });

  bool get ok => status == HttpStatus.ok;

  dynamic get json {
    if (body.isEmpty) return null;
    try {
      return jsonDecode(body);
    } catch (_) {
      return null;
    }
  }
}

/// 拉取一个仓库的 release。
///
/// * [tag] 给了就拉**这一版**（`/releases/tags/{tag}`）；
/// * 没给就拉最新的一版（`/releases/latest`），并在它返回 404 时
///   退到 `/releases` 列表里自己挑最上面那个——仓库把最新版标成
///   prerelease（或全是 prerelease）时，`/latest` 会 404，
///   但文件明明在那儿，不该告诉用户「没有发布任何 Release」。
///
/// 处理四种情况：
/// * 200 → 解析资产；
/// * 404 → 没有 release（或仓库不存在，两者对用户来说下一步都一样：
///   只能下仓库快照）；
/// * 403 + `X-RateLimit-Remaining: 0` → 限流，告诉用户多久后恢复；
/// * 其他（网络失败/5xx）→ 通用失败信息。
Future<GitHubReleaseResult> fetchGitHubRelease({
  required String owner,
  required String repo,
  String? tag,
  String apiOrigin = kGitHubApiOrigin,
  Duration timeout = const Duration(seconds: 12),
  HttpClient? client,
}) async {
  final ownClient = client == null;
  final http =
      client ??
      (HttpClient()
        ..connectionTimeout = timeout
        ..userAgent = 'InkFetch/2.0.0'
        ..findProxy = ((uri) => HttpClient.findProxyFromEnvironment(uri)));
  try {
    if (tag != null && tag.isNotEmpty) {
      final page = await _getJson(
        http,
        '$apiOrigin/repos/$owner/$repo/releases/tags/${Uri.encodeComponent(tag)}',
        timeout,
      );
      final failure = _failureFor(page, requestedTag: tag);
      if (failure != null) return failure;
      final json = page.json;
      if (json is! Map<String, dynamic>) {
        return _unparseable(page);
      }
      final release = GitHubRelease.fromJson(json);
      if (release.tag.isEmpty) {
        return GitHubReleaseResult(
          statusCode: page.status,
          noRelease: true,
          error: '找不到 Release $tag',
        );
      }
      return GitHubReleaseResult(
        release: release,
        statusCode: page.status,
        rateLimitRemaining: page.rateLimitRemaining,
      );
    }

    final latest = await _getJson(
      http,
      '$apiOrigin/repos/$owner/$repo/releases/latest',
      timeout,
    );
    if (latest.ok) {
      final json = latest.json;
      if (json is! Map<String, dynamic>) return _unparseable(latest);
      final release = GitHubRelease.fromJson(json);
      if (release.assets.isEmpty && release.tag.isEmpty) {
        return GitHubReleaseResult(
          statusCode: latest.status,
          noRelease: true,
          error: '该仓库没有发布任何 Release',
        );
      }
      return GitHubReleaseResult(
        release: release,
        statusCode: latest.status,
        rateLimitRemaining: latest.rateLimitRemaining,
      );
    }

    // 限流 / 鉴权 / 5xx：重试列表也没有意义，直接按原错误返回。
    if (latest.status != HttpStatus.notFound) {
      return _failureFor(latest) ?? _unparseable(latest);
    }

    // `/latest` 404：可能是真的没有 release，也可能只是「最新的是预发布」。
    // 拉一次列表来区分这两种情况。
    final list = await _getJson(
      http,
      '$apiOrigin/repos/$owner/$repo/releases?per_page=$_releaseListPageSize',
      timeout,
    );
    if (list.ok) {
      final decoded = list.json;
      if (decoded is List) {
        final releases = [
          for (final item in decoded)
            if (item is Map<String, dynamic>) GitHubRelease.fromJson(item),
        ].where((r) => !r.draft && r.tag.isNotEmpty).toList();
        if (releases.isNotEmpty) {
          // 列表按发布时间从新到旧，取第一个即可。
          return GitHubReleaseResult(
            release: releases.first,
            statusCode: list.status,
            rateLimitRemaining: list.rateLimitRemaining,
          );
        }
        return GitHubReleaseResult(
          statusCode: list.status,
          noRelease: true,
          error: '该仓库没有发布任何 Release',
          rateLimitRemaining: list.rateLimitRemaining,
        );
      }
    }
    // 列表也拿不到（例如限流）：用它的错误，比「404 没有 Release」准确。
    if (!list.ok && list.status != HttpStatus.notFound) {
      return _failureFor(list) ?? _unparseable(list);
    }
    return GitHubReleaseResult(
      statusCode: HttpStatus.notFound,
      noRelease: true,
      error: '该仓库没有发布 Release，或者仓库不存在',
      rateLimitRemaining: latest.rateLimitRemaining,
    );
  } on TimeoutException {
    return const GitHubReleaseResult(error: '拉取 Release 超时，请检查网络');
  } on SocketException {
    return const GitHubReleaseResult(error: '网络连接失败，无法访问 GitHub');
  } catch (error) {
    return GitHubReleaseResult(error: '拉取 Release 失败：$error');
  } finally {
    if (ownClient) http.close(force: true);
  }
}

/// 拉最新 Release（[fetchGitHubRelease] 的简写，保留给既有调用方与测试）。
Future<GitHubReleaseResult> fetchLatestGitHubRelease({
  required String owner,
  required String repo,
  String apiOrigin = kGitHubApiOrigin,
  Duration timeout = const Duration(seconds: 12),
  HttpClient? client,
}) => fetchGitHubRelease(
  owner: owner,
  repo: repo,
  apiOrigin: apiOrigin,
  timeout: timeout,
  client: client,
);

/// 发一次 GET，读全响应体。
Future<_ApiPage> _getJson(HttpClient http, String url, Duration timeout) async {
  final request = await http.getUrl(Uri.parse(url)).timeout(timeout);
  request.headers.set(HttpHeaders.acceptHeader, 'application/vnd.github+json');
  final response = await request.close().timeout(timeout);
  final remaining = int.tryParse(
    response.headers.value('x-ratelimit-remaining') ?? '',
  );
  DateTime? resetAt;
  final resetEpoch = int.tryParse(
    response.headers.value('x-ratelimit-reset') ?? '',
  );
  if (resetEpoch != null) {
    resetAt = DateTime.fromMillisecondsSinceEpoch(
      resetEpoch * 1000,
      isUtc: true,
    ).toLocal();
  }
  final status = response.statusCode;
  if (status != HttpStatus.ok) {
    await response.drain<void>().catchError((_) {});
    return _ApiPage(
      status: status,
      body: '',
      rateLimitRemaining: remaining,
      rateLimitResetAt: resetAt,
    );
  }
  final body = await response.transform(utf8.decoder).join().timeout(timeout);
  return _ApiPage(
    status: status,
    body: body,
    rateLimitRemaining: remaining,
    rateLimitResetAt: resetAt,
  );
}

/// 把非 200 的响应翻译成用户能读的失败原因；200 返回 null。
GitHubReleaseResult? _failureFor(_ApiPage page, {String? requestedTag}) {
  if (page.ok) return null;
  final remaining = page.rateLimitRemaining;
  final resetAt = page.rateLimitResetAt;
  switch (page.status) {
    case HttpStatus.notFound:
      return GitHubReleaseResult(
        statusCode: 404,
        noRelease: true,
        error: requestedTag == null
            ? '该仓库没有发布 Release，或者仓库不存在'
            : '找不到 Release $requestedTag',
        rateLimitRemaining: remaining,
      );
    case HttpStatus.forbidden:
      final limited = remaining == 0;
      return GitHubReleaseResult(
        statusCode: 403,
        rateLimited: limited,
        rateLimitRemaining: remaining,
        rateLimitResetAt: resetAt,
        error: limited
            ? _rateLimitMessage(resetAt)
            : 'GitHub 拒绝访问（403），可能是仓库已关闭或需要授权',
      );
    case HttpStatus.unauthorized:
      return const GitHubReleaseResult(
        statusCode: 401,
        error: 'GitHub 需要授权（401），私有仓库暂不支持',
      );
    case 429:
      return GitHubReleaseResult(
        statusCode: 429,
        rateLimited: true,
        rateLimitRemaining: remaining,
        rateLimitResetAt: resetAt,
        error: _rateLimitMessage(resetAt),
      );
    default:
      return GitHubReleaseResult(
        statusCode: page.status,
        error: 'GitHub API 返回 HTTP ${page.status}',
        rateLimitRemaining: remaining,
      );
  }
}

GitHubReleaseResult _unparseable(_ApiPage page) => GitHubReleaseResult(
  statusCode: page.status,
  error: 'GitHub 返回了无法解析的数据',
  rateLimitRemaining: page.rateLimitRemaining,
);

String _rateLimitMessage(DateTime? resetAt) {
  if (resetAt == null) {
    return 'GitHub API 调用次数已用完（未登录每小时 60 次），请稍后再试';
  }
  final wait = resetAt.difference(DateTime.now());
  if (wait.isNegative) {
    return 'GitHub API 调用次数已用完，配额应该已经恢复，请重试';
  }
  final minutes = wait.inMinutes;
  final when = minutes <= 1 ? '不到 1 分钟' : '约 $minutes 分钟';
  return 'GitHub API 调用次数已用完（未登录每小时 60 次），$when后恢复';
}

/// 从仓库链接拿到 Release 的候选（可直接喂给 UI 面板）。
///
/// [tag] 为空时取最新一版；给了就只列那一版。
Future<List<ParseChoice>> fetchReleaseChoices({
  required String owner,
  required String repo,
  String? tag,
  String apiOrigin = kGitHubApiOrigin,
  Duration timeout = const Duration(seconds: 12),
  HttpClient? client,
}) async {
  final result = await fetchGitHubRelease(
    owner: owner,
    repo: repo,
    tag: tag,
    apiOrigin: apiOrigin,
    timeout: timeout,
    client: client,
  );
  return result.toChoices();
}

/// 把仓库解析结果 + Release 资产合并成一个完整的选择面板数据。
///
/// 传进 `parseSiteUrl` 的结果（kind == archive 且带 choice 的那种），
/// 返回「仓库快照 + Release 资产」的合并列表。UI 一步到位。
Future<List<ParseChoice>> buildRepoChoicePanel({
  required ParsedUrl parsed,
  String apiOrigin = kGitHubApiOrigin,
  Duration timeout = const Duration(seconds: 12),
  HttpClient? client,
}) async {
  final owner = parsed.owner;
  final repo = parsed.repo;
  if (owner == null || repo == null) {
    throw UrlParseException('缺少仓库信息，无法列出可下载内容');
  }
  final snapshotChoices = parsed.downloadableChoices
      .where((c) => c.resourceKind == UrlKind.archive)
      .toList();
  final releaseChoices = await fetchReleaseChoices(
    owner: owner,
    repo: repo,
    tag: parsed.releaseTag,
    apiOrigin: apiOrigin,
    timeout: timeout,
    client: client,
  );
  return [...snapshotChoices, ...releaseChoices];
}
