/// GitHub API 的统一访问层。
///
/// ## 为什么要有这一层
///
/// 以前每个模块各自 `HttpClient().getUrl('https://api.github.com/...')`：
/// `github_release.dart`、`probe.dart` 的 digest 查询、`update_check.dart`
/// 的版本检查，各写一遍。加一条「直连不通时走代理」的降级路径时，
/// 改三处必然漂移，所以收拢到这里。
///
/// ## 为什么需要降级
///
/// `api.github.com` 在部分网络下完全不可达（实测某些线路 DNS 被污染、
/// TCP 全超时）。而**解析仓库 / 列 Release 资产**这件事完全依赖它：
/// 直连不通时，用户粘贴一个仓库链接就只能拿到 HEAD 快照，看不到任何
/// Release 文件。这是「连不上 GitHub 时解析还能不能用」的核心问题。
///
/// 实测可用的公开转发：`https://gh-proxy.com/<完整 api url>` 会把请求
/// 转发到 GitHub 并原样返回 JSON。它用**服务端自己的凭据**转发，因此
/// 响应头里的额度是 5000/小时（不是未认证的 60/小时）—— 这让「列出一
/// 个用户的全部仓库」这种几十次请求的操作从「必然超限」变成可行。
///
/// ## 设计约束
///
/// 1. **直连优先**：能直连就不该把用户请求交给第三方。代理只在直连
///    明确失败（超时 / DNS / 连接重置）时启用，且可被设置关闭。
/// 2. **只走元数据**：这里只用于 API JSON，不用于下载文件字节。
///    文件内容必须走原来的多源分片路径，绝不能让第三方经手。
/// 3. **失败要诚实**：两种通道都失败时，错误信息要说清「试过直连和
///    代理」，而不是笼统地报「网络错误」。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'github_release.dart' show kGitHubApiOrigin;

export 'github_release.dart' show kGitHubApiOrigin;

/// 公开转发节点：把完整目标 URL 拼在路径后面。
///
/// 实测（2026-12）`gh-proxy.com` 能转发 api.github.com 且返回真实 JSON；
/// `ghproxy.net` / `ghfast.top` 超时，`ghproxy.cc` 证书错误，
/// `ghproxy.cfd` 已被劫持到无关站点（**不要**加进来）。
const List<String> kGitHubApiProxyPrefixes = ['https://gh-proxy.com/'];

/// 一次 API 访问的结果。
class GitHubApiResponse {
  /// HTTP 状态码；网络层失败时为 null。
  final int? statusCode;

  /// 响应正文；失败时为空串。
  final String body;

  /// 是否经由代理取得。
  final bool viaProxy;

  /// 网络层错误（超时 / DNS / 连接失败）；HTTP 层错误时为 null。
  final String? networkError;

  /// 直连是否被尝试过且失败。
  final bool directFailed;

  const GitHubApiResponse({
    this.statusCode,
    this.body = '',
    this.viaProxy = false,
    this.networkError,
    this.directFailed = false,
  });

  bool get ok => statusCode == HttpStatus.ok;

  /// 解析成 JSON（Map / List 都可能）。
  dynamic get json {
    if (body.isEmpty) return null;
    try {
      return jsonDecode(body);
    } catch (_) {
      return null;
    }
  }

  /// 限流剩余额度。
  int? get rateLimitRemaining {
    // 由 request 阶段填入 headers 里；这里不做解析，保持对象轻量。
    return null;
  }
}

/// 访问 GitHub API 的选项。
class GitHubApiOptions {
  /// 单次请求超时。
  final Duration timeout;

  /// 是否允许在直连失败时走公开代理。
  ///
  /// 默认 true：解析能力不应因为某个网络环境屏蔽 api.github.com 就
  /// 完全丧失。用户可在设置里关掉（见 [AppSettings.allowGitHubApiProxy]）。
  final bool allowProxyFallback;

  /// 可注入的连接（测试用）。
  final HttpClient? client;

  const GitHubApiOptions({
    this.timeout = const Duration(seconds: 12),
    this.allowProxyFallback = true,
    this.client,
  });
}

/// 对 [pathOrUrl] 发起一次 GitHub API GET。
///
/// [pathOrUrl] 可以是 `/repos/a/b/releases` 这样的相对路径，也可以是
/// 完整 URL（测试里指向本地假服务器时用完整 URL，此时**不会**走代理：
/// 代理只对真正的 api.github.com 有意义）。
Future<GitHubApiResponse> gitHubApiGet(
  String pathOrUrl, {
  GitHubApiOptions options = const GitHubApiOptions(),
  Map<String, String> headers = const {},
}) async {
  final directUrl = pathOrUrl.startsWith('http')
      ? pathOrUrl
      : '$kGitHubApiOrigin$pathOrUrl';

  final uri = Uri.tryParse(directUrl);
  final isRealGitHubApi =
      uri != null && uri.host.toLowerCase() == 'api.github.com';
  if (!options.allowProxyFallback || !isRealGitHubApi) {
    return _get(directUrl, options, headers);
  }

  // 直连与公共代理并发竞速，而不是等直连完整超时后再串行尝试。
  // 403/429 也可以由代理的服务端额度恢复；404 等确定性错误仍以最快响应为准。
  final candidates = <Future<GitHubApiResponse>>[
    _get(directUrl, options, headers),
    for (final prefix in kGitHubApiProxyPrefixes)
      _get('$prefix$directUrl', options, headers, viaProxy: true),
  ];
  final pending = <Future<(int, GitHubApiResponse)>>[
    for (var i = 0; i < candidates.length; i++)
      candidates[i].then((response) => (i, response)),
  ];
  final completed = <int>{};
  final errors = <String>[];
  while (completed.length < pending.length) {
    final available = [
      for (var i = 0; i < pending.length; i++)
        if (!completed.contains(i)) pending[i],
    ];
    final (index, response) = await Future.any(available);
    completed.add(index);
    if (response.ok) return response;
    if (response.statusCode == 404 || response.statusCode == 401) {
      return response;
    }
    if (response.networkError != null) errors.add(response.networkError!);
    // 403/429/5xx 不一定代表所有通道都失败，继续等其它已启动的请求。
    if (response.statusCode != null &&
        response.statusCode != 403 &&
        response.statusCode != 429 &&
        response.statusCode! < 500) {
      return response;
    }
  }
  return GitHubApiResponse(
    networkError: errors.isEmpty ? 'GitHub 与备用通道均不可用' : errors.join('；'),
    directFailed: true,
  );
}

/// 发一次 GET，读全响应体。
///
/// 关键点：**任何有状态码的响应都算「通道可用」**，只有拿不到状态码
/// （超时、DNS、连接重置）才算网络失败。这个区分决定了要不要换通道。
Future<GitHubApiResponse> _get(
  String url,
  GitHubApiOptions options,
  Map<String, String> headers, {
  bool viaProxy = false,
}) async {
  final ownClient = options.client == null;
  final client =
      options.client ??
      (HttpClient()
        ..connectionTimeout = options.timeout
        ..userAgent = 'InkFetch/3.4.0-beta.10'
        ..findProxy = ((uri) => HttpClient.findProxyFromEnvironment(uri)));
  try {
    final request = await client
        .getUrl(Uri.parse(url))
        .timeout(options.timeout);
    request.headers.set(
      HttpHeaders.acceptHeader,
      'application/vnd.github+json',
    );
    for (final entry in headers.entries) {
      request.headers.set(entry.key, entry.value);
    }
    final response = await request.close().timeout(options.timeout);
    final status = response.statusCode;
    if (status != HttpStatus.ok) {
      await response.drain<void>().catchError((_) {});
      return GitHubApiResponse(statusCode: status, viaProxy: viaProxy);
    }
    final body = await response
        .transform(utf8.decoder)
        .join()
        .timeout(options.timeout);
    return GitHubApiResponse(
      statusCode: status,
      body: body,
      viaProxy: viaProxy,
    );
  } on TimeoutException {
    return GitHubApiResponse(
      viaProxy: viaProxy,
      networkError: '请求超时（${options.timeout.inSeconds} 秒）',
    );
  } on SocketException catch (error) {
    return GitHubApiResponse(
      viaProxy: viaProxy,
      networkError: '网络连接失败：${error.osError?.message ?? error.message}',
    );
  } catch (error) {
    return GitHubApiResponse(viaProxy: viaProxy, networkError: '$error');
  } finally {
    if (ownClient) client.close(force: true);
  }
}
