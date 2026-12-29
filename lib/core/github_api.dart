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
/// 响应头里的额度是 5000/小时（不是未认证的 60/小时）。
///
/// ## 设计约束
///
/// 1. **直连优先，失败后延迟对冲**：直连先发；只有当直连在很短的对冲延迟
///    （默认 450ms；最近直连失败过则 120ms，最近成功过则 800ms）内没返回
///    或明确返回可重试错误（403/429/5xx/网络错误）时，才启动代理并发竞速。
///    这样正常网络下所有请求都只走直连，既省代理额度，也不会把用户 Token
///    泄露给第三方。
/// 2. **连接池复用**：`HttpClient` 全局复用（keep-alive 60s），不再每个请求
///    新建/强制关闭，省掉每次 TLS 握手（约 200–800ms）。
/// 3. **支持 Token 与限流可观测**：可选的 GitHub Token 只随直连通道发送
///    （`Authorization: Bearer ...`），不经过代理；响应头里的限流字段会被
///    解析到 [GitHubApiResponse]，供上层展示与降速提示。
/// 4. **只走元数据**：这里只用于 API JSON，不用于下载文件字节。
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

/// 用户配置的 GitHub Token（可选）。只用于直连 `api.github.com` 请求。
String? gitHubApiToken;

/// 设置/清除 GitHub Token（去掉首尾空白；空串视为未配置）。
void setGitHubApiToken(String? token) {
  final trimmed = token?.trim();
  gitHubApiToken = (trimmed == null || trimmed.isEmpty) ? null : trimmed;
}

/// 全局共享的 HTTP 连接池。
HttpClient? _sharedClient;

HttpClient _clientPool(Duration timeout) {
  final existing = _sharedClient;
  if (existing != null) return existing;
  return _sharedClient = HttpClient()
    ..connectionTimeout = timeout
    ..idleTimeout = const Duration(seconds: 60)
    ..maxConnectionsPerHost = 12
    ..userAgent = 'InkFetch/3.4.0-beta.11'
    ..findProxy = ((uri) => HttpClient.findProxyFromEnvironment(uri));
}

/// 测试或设置变更后可重置连接池（也用于让连接超时跟随最新设置）。
void resetGitHubApiClientPool() {
  _sharedClient?.close(force: true);
  _sharedClient = null;
  _lastDirectSuccessAt = null;
  _lastDirectFailureAt = null;
}

DateTime? _lastDirectSuccessAt;
DateTime? _lastDirectFailureAt;

/// 一次 API 访问的结果。
class GitHubApiResponse {
  /// HTTP 状态码；网络层失败时为 null。
  final int? statusCode;

  /// 响应正文；失败时为空串（403/429 会保留截断后的错误正文便于诊断）。
  final String body;

  /// 是否经由代理取得。
  final bool viaProxy;

  /// 网络层错误（超时 / DNS / 连接失败）；HTTP 层错误时为 null。
  final String? networkError;

  /// 直连是否被尝试过且失败。
  final bool directFailed;

  /// 限流剩余额度（来自响应头 `x-ratelimit-remaining`）。
  final int? rateLimitRemaining;

  /// 限流总额度（来自 `x-ratelimit-limit`）。
  final int? rateLimitLimit;

  /// 限流重置时间（UTC，来自 `x-ratelimit-reset` Unix 秒）。
  final DateTime? rateLimitReset;

  /// 限流所属资源（`core` / `search` 等）。
  final String? rateLimitResource;

  /// 服务端建议的重试等待（`Retry-After` 秒）。
  final int? retryAfterSeconds;

  /// 是否设置了认证 Token（只影响直连响应）。
  final bool authenticated;

  const GitHubApiResponse({
    this.statusCode,
    this.body = '',
    this.viaProxy = false,
    this.networkError,
    this.directFailed = false,
    this.rateLimitRemaining,
    this.rateLimitLimit,
    this.rateLimitReset,
    this.rateLimitResource,
    this.retryAfterSeconds,
    this.authenticated = false,
  });

  bool get ok => statusCode == HttpStatus.ok;

  /// 是否命中 GitHub 限流（主限流或二级限流）。
  bool get rateLimited =>
      statusCode == HttpStatus.tooManyRequests ||
      (statusCode == HttpStatus.forbidden &&
          (rateLimitRemaining == 0 ||
              body.toLowerCase().contains('rate limit')));

  /// 距限流重置还有多久（未知时返回 null）。
  Duration? rateLimitWait({DateTime? now}) {
    final reset = rateLimitReset;
    if (reset == null) return null;
    final wait = reset.difference(now ?? DateTime.now());
    return wait.isNegative ? Duration.zero : wait;
  }

  /// 解析成 JSON（Map / List 都可能）。
  dynamic get json {
    if (body.isEmpty) return null;
    try {
      return jsonDecode(body);
    } catch (_) {
      return null;
    }
  }
}

/// 把 `/rate_limit` 的响应转成设置页可读的 Token 验证结果。
///
/// 验证请求本身不消耗 GitHub API 额度；成功时展示当前 Token 对应的核心与
/// 搜索限额，401 明确提示 Token 无效，网络失败则说明无法连接直连。
String describeGitHubTokenCheck(GitHubApiResponse response) {
  if (response.networkError != null && response.networkError!.isNotEmpty) {
    return '无法连接 api.github.com：${response.networkError}';
  }
  if (response.statusCode == 401) {
    return 'Token 无效或已过期，请检查是否复制完整';
  }
  if (!response.ok) {
    return '验证失败（HTTP ${response.statusCode ?? '未知'}），请稍后重试';
  }
  final json = response.json;
  final resources = json is Map ? json['resources'] : null;
  if (resources is! Map) return 'Token 验证成功，但返回的额度信息无法解析';
  String? quota(String key, String unit) {
    final item = resources[key];
    if (item is! Map) return null;
    final limit = item['limit'];
    final remaining = item['remaining'];
    if (limit is! num || remaining is! num) return null;
    return '$remaining/${limit.toInt()} $unit';
  }

  final core = quota('core', '次/小时');
  final search = quota('search', '次/分钟');
  final parts = [
    if (core != null) '核心 $core',
    if (search != null) '搜索 $search',
  ];
  if (parts.isEmpty) return 'Token 验证成功';
  return 'Token 有效 · ${parts.join(' · ')}';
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

  /// 可注入的连接（测试用）。注入的连接不会被关闭或缓存。
  final HttpClient? client;

  /// 直连未返回时启动代理对冲的等待时间；null 时按近期通道健康自动选择。
  final Duration? hedgeDelay;

  const GitHubApiOptions({
    this.timeout = const Duration(seconds: 12),
    this.allowProxyFallback = true,
    this.client,
    this.hedgeDelay,
  });
}

/// 根据近期直连表现决定对冲延迟：失败过就更快兜底，成功过就更信任直连。
Duration _defaultHedgeDelay() {
  final now = DateTime.now();
  final lastFailure = _lastDirectFailureAt;
  if (lastFailure != null &&
      now.difference(lastFailure) < const Duration(seconds: 60)) {
    return const Duration(milliseconds: 120);
  }
  final lastSuccess = _lastDirectSuccessAt;
  if (lastSuccess != null &&
      now.difference(lastSuccess) < const Duration(seconds: 60)) {
    return const Duration(milliseconds: 800);
  }
  return const Duration(milliseconds: 450);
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

  // 直连优先 + 延迟对冲：
  //   1. 立即发直连；
  //   2. 对冲计时器到点或直连明确返回可重试失败（403/429/5xx/网络错误）时，
  //      启动所有代理并发请求；
  //   3. 任何一个通道成功（或 404/401 这类确定性响应）即可返回，其余丢弃。
  final completer = Completer<GitHubApiResponse>();
  var settled = false;
  var proxiesStarted = false;
  var pending = 0;
  final errors = <String>[];
  Timer? hedgeTimer;

  void settle(GitHubApiResponse response) {
    if (settled) return;
    settled = true;
    hedgeTimer?.cancel();
    completer.complete(response);
  }

  late void Function(GitHubApiResponse) handle;

  void startProxies() {
    if (proxiesStarted || settled) return;
    proxiesStarted = true;
    hedgeTimer?.cancel();
    for (final prefix in kGitHubApiProxyPrefixes) {
      pending++;
      _get('$prefix$directUrl', options, headers, viaProxy: true).then(
        handle,
        onError: (Object error) {
          pending--;
          errors.add('$error');
          if (pending <= 0) {
            settle(
              GitHubApiResponse(
                networkError: errors.isEmpty
                    ? 'GitHub 与备用通道均不可用'
                    : errors.join('；'),
                directFailed: true,
              ),
            );
          }
        },
      );
    }
    // 没有代理可用（列表为空）时直接收尾。
    if (pending == 0 && !settled) {
      settle(
        GitHubApiResponse(
          networkError: errors.isEmpty ? 'GitHub 与备用通道均不可用' : errors.join('；'),
          directFailed: true,
        ),
      );
    }
  }

  handle = (GitHubApiResponse response) {
    if (settled) return;
    pending--;
    if (response.ok) {
      if (!response.viaProxy) _lastDirectSuccessAt = DateTime.now();
      settle(response);
      return;
    }
    if (response.statusCode == 404 || response.statusCode == 401) {
      settle(response);
      return;
    }
    if (response.networkError != null) {
      if (!response.viaProxy) _lastDirectFailureAt = DateTime.now();
      errors.add(response.networkError!);
    }
    if (response.statusCode != null &&
        response.statusCode != 403 &&
        response.statusCode != 429 &&
        response.statusCode! < 500) {
      settle(response);
      return;
    }
    // 可重试失败（403/429/5xx）：立即启动代理对冲；403 的限流也可由
    // 代理的服务端额度恢复。
    if (!proxiesStarted) startProxies();
    if (pending <= 0) {
      settle(
        GitHubApiResponse(
          networkError: errors.isEmpty ? 'GitHub 与备用通道均不可用' : errors.join('；'),
          directFailed: true,
        ),
      );
    }
  };

  pending = 1;
  final hedgeDelay = options.hedgeDelay ?? _defaultHedgeDelay();
  hedgeTimer = Timer(hedgeDelay, startProxies);
  _get(directUrl, options, headers).then(
    handle,
    onError: (Object error) {
      pending--;
      errors.add('$error');
      if (!proxiesStarted) startProxies();
      if (pending <= 0) {
        settle(
          GitHubApiResponse(
            networkError: errors.isEmpty
                ? 'GitHub 与备用通道均不可用'
                : errors.join('；'),
            directFailed: true,
          ),
        );
      }
    },
  );
  return completer.future;
}

int? _intHeader(HttpHeaders headers, String name) {
  final raw = headers.value(name);
  if (raw == null) return null;
  return int.tryParse(raw.trim());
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
  final client = options.client ?? _clientPool(options.timeout);
  final hasToken = !viaProxy && gitHubApiToken != null;
  try {
    final request = await client
        .getUrl(Uri.parse(url))
        .timeout(options.timeout);
    request.headers.set(
      HttpHeaders.acceptHeader,
      'application/vnd.github+json',
    );
    request.headers.set('X-GitHub-Api-Version', '2022-11-28');
    for (final entry in headers.entries) {
      request.headers.set(entry.key, entry.value);
    }
    // Token 只随直连发送，绝不交给第三方转发节点。
    if (hasToken) {
      request.headers.set(
        HttpHeaders.authorizationHeader,
        'Bearer $gitHubApiToken',
      );
    }
    final response = await request.close().timeout(options.timeout);
    final status = response.statusCode;
    final rateRemaining = _intHeader(response.headers, 'x-ratelimit-remaining');
    final rateLimit = _intHeader(response.headers, 'x-ratelimit-limit');
    final rateResetEpoch = _intHeader(response.headers, 'x-ratelimit-reset');
    final rateResource = response.headers.value('x-ratelimit-resource');
    final retryAfter = _intHeader(response.headers, 'retry-after');
    String body;
    if (status == HttpStatus.ok) {
      body = await response
          .transform(utf8.decoder)
          .join()
          .timeout(options.timeout);
    } else {
      // 403/429 的正文包含限流原因，保留一小段便于诊断。
      try {
        final raw = await response
            .transform(utf8.decoder)
            .join()
            .timeout(options.timeout);
        body = raw.length > 600 ? raw.substring(0, 600) : raw;
      } catch (_) {
        body = '';
      }
    }
    return GitHubApiResponse(
      statusCode: status,
      body: body,
      viaProxy: viaProxy,
      rateLimitRemaining: rateRemaining,
      rateLimitLimit: rateLimit,
      rateLimitReset: rateResetEpoch == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(
              rateResetEpoch * 1000,
              isUtc: true,
            ),
      rateLimitResource: rateResource,
      retryAfterSeconds: retryAfter,
      authenticated: hasToken,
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
  }
}
