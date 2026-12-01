import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'endpoints.dart';

export 'endpoints.dart'
    show kRelayBaseUrl, kRelayToken, kRelayConfigured, kRelayProbeUrl;

// 用户的阿里云中转。
//
// 用途限定得很死：**只做访问加速，不做下载中转**。
// 那台机器是 2 核 1.7G 的小机型，还跑着用户自己的其它站点；
// 如果让它代理大文件下载，会瞬间打满带宽并拖垮那些站点。
//
// 所以：
//   - 只走小体积请求（api.github.com 的元数据、raw CDN 的小文本）；
//   - 服务端对 release/archive 路径直接返回 429（已配置）；
//   - 客户端也只在「本机直连确实不行」时才考虑它，且必须先测速。
//
// 判断是否「值得用中转」的流程：
//   1. 测「本机 → 中转服务器」的往返延迟（拉一个约 2KB 的探针文件）；
//   2. 测「本机 → GitHub 直连」的往返延迟；
//   3. 只有中转明显更快时才用，否则不碰。
//
// 中转的地址与口令都不写死在源码里，由编译期注入
// （`INKFETCH_RELAY_URL` / `INKFETCH_RELAY_TOKEN`，见 endpoints.dart）。
// 未注入时 [kRelayConfigured] 为 false，界面应隐藏加速入口。
//
// 口令本身不是安全边界（客户端代码里必然可见），服务端的
// GitHub 主机名白名单才是；口令只用来防止端点被扫到后当免费代理。

/// 服务端放的探针文件路径（约 2KB）。
const String kRelayProbePath = '/download/../../var/www/relay/probe.txt';

/// 一次 HTTP 往返的测量结果。
class RoundTrip {
  /// 总耗时（毫秒）；失败为 null。
  final int? totalMs;

  /// 收到的字节数。
  final int bytes;

  /// 失败原因。
  final String? error;

  const RoundTrip({required this.totalMs, required this.bytes, this.error});

  bool get ok => totalMs != null;

  const RoundTrip.failed(String reason)
    : totalMs = null,
      bytes = 0,
      error = reason;
}

/// 测一次到指定 URL 的完整往返（含 TLS 与首包）。
///
/// 用途是**比较线路快慢**，不是测带宽——所以我们只需要
/// 「拿到一个已知小文件要多久」，这与用户刷网页的实际体感最接近。
Future<RoundTrip> measureRoundTrip(
  String url, {
  Map<String, String>? headers,
  Duration timeout = const Duration(seconds: 8),
}) async {
  final client = HttpClient()
    ..connectionTimeout = timeout
    ..userAgent = 'InkFetch/1.0';
  final stopwatch = Stopwatch()..start();
  try {
    final request = await client.getUrl(Uri.parse(url)).timeout(timeout);
    headers?.forEach(request.headers.set);
    final response = await request.close().timeout(timeout);
    if (response.statusCode < 200 || response.statusCode >= 400) {
      await response.drain<void>().catchError((_) {});
      stopwatch.stop();
      return RoundTrip(
        totalMs: stopwatch.elapsedMilliseconds,
        bytes: 0,
        error: 'HTTP ${response.statusCode}',
      );
    }
    final bytes = await response.fold<int>(
      0,
      (sum, chunk) => sum + chunk.length,
    ).timeout(timeout);
    stopwatch.stop();
    return RoundTrip(totalMs: stopwatch.elapsedMilliseconds, bytes: bytes);
  } catch (error) {
    stopwatch.stop();
    return RoundTrip.failed(_short(error));
  } finally {
    client.close(force: true);
  }
}

/// 中转与直连的对比结论。
class RelayAssessment {
  /// 本机 → 中转服务器的往返。
  final RoundTrip toRelay;

  /// 本机 → GitHub 直连的往返。
  final RoundTrip toGithubDirect;

  const RelayAssessment({
    required this.toRelay,
    required this.toGithubDirect,
  });

  /// 「没有配置服务器」这一种情形。
  ///
  /// 与「服务器不可达」必须区分开：前者是用户还没填地址（去设置里填就有），
  /// 后者是填了但连不上（要排网络）。界面上的提示完全不同。
  factory RelayAssessment.unconfigured() => const RelayAssessment(
    toRelay: RoundTrip.failed('未配置服务器'),
    toGithubDirect: RoundTrip.failed('未检测'),
  );

  /// 是否属于「还没填服务器」而不是「填了但坏了」。
  bool get isUnconfigured => toRelay.error == '未配置服务器';

  /// 中转是否可用（服务器在、探针拿得到）。
  bool get relayReachable => toRelay.ok && toRelay.bytes > 0;

  /// 是否值得启用中转。
  ///
  /// 门槛同样定 10%：中转多一跳，若不比直连快一截就没意义，
  /// 还占用了用户自己服务器的带宽。
  bool get worthUsing {
    if (!relayReachable) return false;
    final relayMs = toRelay.totalMs!;
    final direct = toGithubDirect;
    if (!direct.ok) return true; // 直连不通 → 中转是「从不能用到能用」
    final directMs = direct.totalMs!;
    if (directMs <= 0) return false;
    final improvement = (directMs - relayMs) / directMs * 100;
    return improvement >= 10.0;
  }

  /// 相对直连的提升百分比；无法计算时为 null。
  double? get improvementPercent {
    if (!relayReachable) return null;
    final relayMs = toRelay.totalMs!;
    final direct = toGithubDirect;
    if (!direct.ok || direct.totalMs == null || direct.totalMs! <= 0) {
      return null;
    }
    return (direct.totalMs! - relayMs) / direct.totalMs! * 100;
  }

  String get summary {
    // 「没填服务器」与「填了但连不上」是两件完全不同的事：
    // 前者要去设置里填地址，后者要查网络或服务器。提示必须分开。
    if (isUnconfigured) return '未配置服务器';
    if (!relayReachable) {
      return '中转服务器不可达，不使用';
    }
    if (!toGithubDirect.ok) {
      return '直连 GitHub 不通，可用中转（${toRelay.totalMs}ms）';
    }
    final value = improvementPercent;
    if (value == null) return '无法比较';
    if (value >= 10) {
      return '中转比直连快 ${value.toStringAsFixed(0)}%';
    }
    return '中转没有优势（${value >= 0 ? '+' : ''}${value.toStringAsFixed(0)}%），不使用';
  }
}

/// 评估是否该用中转。
///
/// 注意 [toGithubDirect] 的测量固定打 GitHub 的 API——那是「访问加速」
/// 最典型的场景（拉 release 元数据、查仓库信息）。不用它测下载，
/// 是因为中转本来就不代理下载。
Future<RelayAssessment> assessRelay({
  Duration timeout = const Duration(seconds: 8),
  String directUrl = 'https://api.github.com/meta',
  /// 用户手填的服务器地址；给了就用它，没给才用编译期注入的那个。
  String? baseUrl,
}) async {
  // 探针地址的优先级：调用方显式指定的 baseUrl > 编译期注入的站点。
  //
  // 支持前者是为了让用户在设置里手填自己的服务器——仓库不预置任何地址，
  // 想让中转生效就必须有一个来处：要么编译期注入，要么用户自己填。
  //
  // 用 relayProbeUrl 而不是自己拼字符串：它会过一遍格式校验，
  // 用户填了「垃圾」或空串时返回 null，避免拼出无效 URL 去打网络。
  final probe = baseUrl == null
      ? kRelayProbeUrl
      : relayProbeUrl(baseUrl) ?? kRelayProbeUrl;
  if (probe == null) {
    // 两个来源都没有地址：直接返回「未配置」，一个请求都不发。
    //
    // 这里曾经去测直连（想顺手给个对照数据），但那等于让「没填服务器的
    // 用户」在每次测速时白等一次 GitHub 往返——而他根本用不到中转。
    // 未配置就该立刻返回，界面据此提示「去设置里填」。
    return RelayAssessment.unconfigured();
  }
  final relayFuture = measureRoundTrip(probe, timeout: timeout);
  final directFuture = measureRoundTrip(directUrl, timeout: timeout);
  final toRelay = await relayFuture;
  final toDirect = await directFuture;
  return RelayAssessment(toRelay: toRelay, toGithubDirect: toDirect);
}

/// 去掉末尾斜杠，避免拼出 `//relay-probe.txt`。
String _trimTrailingSlash(String value) {
  var v = value.trim();
  while (v.endsWith('/')) {
    v = v.substring(0, v.length - 1);
  }
  return v;
}

/// 拼出某个服务器下的探针地址；地址为空或格式不对时返回 null。
String? relayProbeUrl(String? baseUrl) {
  final normalized = normalizeRelayBaseUrl(baseUrl);
  if (normalized == null) return null;
  return '$normalized/relay-probe.txt';
}

/// 一次「测试连接」的结果。
///
/// 单独做一个类型而不是返回 (bool, String)：界面上要同时显示
/// 「通没通」「多快」「为什么没通」，元组装不下又不自解释。
class RelayTestResult {
  final bool ok;

  /// 通了的话，一次探针往返的毫秒数。
  final int? latencyMs;

  /// 没通的原因。
  final String? error;

  const RelayTestResult({required this.ok, this.latencyMs, this.error});
}

/// 校验并规整用户填的服务器地址。
///
/// 返回 null 表示「没填」（不算错误，只是没配置）；非 null 表示这条字符串
/// 是错误说明。写成这个形状是为了让界面能直接显示「还差什么」。
String? relayBaseUrlError(String? value) {
  final text = (value ?? '').trim();
  if (text.isEmpty) return null;

  // 中间带空白的一律拒绝：用户多半是把两段粘一起了，
  // Uri.tryParse 对这种情况可能只取前半段，看起来「能用」但连错地方。
  if (RegExp(r'\s').hasMatch(text)) return '地址里不能有空格';

  final uri = Uri.tryParse(text);
  if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
    return '要带 http:// 或 https://';
  }
  final scheme = uri.scheme.toLowerCase();
  if (scheme != 'http' && scheme != 'https') {
    return '只支持 http 与 https';
  }
  // 中转是「根地址 + 固定路径」的拼法，带查询串或井号会让拼接出错。
  if (uri.hasQuery) return '不要带查询参数（? 后面的部分）';
  if (uri.hasFragment) return '不要带 # 后面的部分';
  return null;
}

/// 把用户填的地址规整成可直接拼接的形式：去空白、去末尾斜杠、协议小写。
String? normalizeRelayBaseUrl(String? value) {
  if (relayBaseUrlError(value) != null) return null;
  final text = (value ?? '').trim();
  if (text.isEmpty) return null;
  // 只把协议段转小写，路径大小写原样保留（有些服务的路径区分大小写）。
  final colon = text.indexOf('://');
  final normalized = colon > 0
      ? '${text.substring(0, colon).toLowerCase()}${text.substring(colon)}'
      : text;
  return _trimTrailingSlash(normalized);
}

/// 通过中转请求一个 GitHub API 路径，返回解析后的 JSON。
///
/// 只在 [RelayAssessment.worthUsing] 为真时才该调用。
Future<Map<String, dynamic>?> fetchViaRelay(
  String path, {
  Duration timeout = const Duration(seconds: 10),
  /// 用户手填的服务器地址；给了就用它，没给才用编译期注入的那个。
  String? baseUrl,
}) async {
  final base = normalizeRelayBaseUrl(baseUrl) ?? kRelayBaseUrl;
  if (base == null || kRelayToken.isEmpty) return null;
  final client = HttpClient()
    ..connectionTimeout = timeout
    ..userAgent = 'InkFetch/1.0';
  try {
    final url = '$base/gh/api/${path.replaceFirst(RegExp(r'^/'), '')}';
    final request = await client.getUrl(Uri.parse(url)).timeout(timeout);
    request.headers.set('X-InkFetch-Relay', kRelayToken);
    final response = await request.close().timeout(timeout);
    if (response.statusCode != HttpStatus.ok) {
      await response.drain<void>().catchError((_) {});
      return null;
    }
    final text = await utf8.decoder.bind(response).join().timeout(timeout);
    final decoded = jsonDecode(text);
    return decoded is Map<String, dynamic> ? decoded : null;
  } catch (_) {
    return null;
  } finally {
    client.close(force: true);
  }
}

/// 通过中转拉一个小文本（例如 hosts 列表）。
Future<String?> fetchTextViaRelay(
  String path, {
  Duration timeout = const Duration(seconds: 15),
  /// 用户手填的服务器地址；给了就用它，没给才用编译期注入的那个。
  String? baseUrl,
}) async {
  final base = normalizeRelayBaseUrl(baseUrl) ?? kRelayBaseUrl;
  if (base == null || kRelayToken.isEmpty) return null;
  final client = HttpClient()
    ..connectionTimeout = timeout
    ..userAgent = 'InkFetch/1.0';
  try {
    final url =
        '$base/gh/raw/${path.replaceFirst(RegExp(r'^/'), '')}';
    final request = await client.getUrl(Uri.parse(url)).timeout(timeout);
    request.headers.set('X-InkFetch-Relay', kRelayToken);
    final response = await request.close().timeout(timeout);
    if (response.statusCode != HttpStatus.ok) {
      await response.drain<void>().catchError((_) {});
      return null;
    }
    // 注意：这里不能用 utf8.decoder.bind(response).join()。
    // 转发过来的响应可能带 chunked 编码且没有 content-length，
    // 直接按流读取会等到连接关闭才结束；服务器那边
    // proxy_buffering 也会让它看起来"没有数据"。
    // 改成逐块累积再解码，并且一旦拿到足够的字节就返回。
    final bytes = <int>[];
    await for (final chunk in response.timeout(timeout)) {
      bytes.addAll(chunk);
      // hosts 列表不到 16KB，超过就说明拿全了或有异常，都可以停了。
      if (bytes.length > 256 * 1024) break;
    }
    if (bytes.isEmpty) return null;
    return utf8.decode(bytes, allowMalformed: true);
  } catch (_) {
    return null;
  } finally {
    client.close(force: true);
  }
}

String _short(Object error) {
  final text = error.toString().replaceAll('\n', ' ');
  return text.length <= 60 ? text : '${text.substring(0, 60)}…';
}
