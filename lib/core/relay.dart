import 'dart:async';
import 'dart:convert';
import 'dart:io';

// 用户自己的中转服务器。
//
// 地址不写死在代码里：应用与仓库都不预置任何服务器地址，由用户在
// 「设置 → 加速服务器」里自己填写。填了才用，没填这条路径就安静退出——
// 不抛异常、不发请求、也不挡住 hosts 方案和下载。
//
// 用途限定得很死：**只做访问加速，不做下载中转**。
// 用户那台机器通常是 2 核 1.7G 的小机型，还跑着别的站点；
// 如果让它代理大文件下载，会瞬间打满带宽并拖垮那些站点。
//
// 所以：
//   - 只走小体积请求（api.github.com 的元数据、raw CDN 的小文本）；
//   - 服务端对 release/archive 路径直接返回 429（约定）；
//   - 客户端也只在「本机直连确实不行」时才考虑它，且必须先测速。
//
// 判断是否「值得用中转」的流程：
//   1. 测「本机 → 中转服务器」的往返延迟（拉一个约 2KB 的探针文件）；
//   2. 测「本机 → GitHub 直连」的往返延迟；
//   3. 只有中转明显更快时才用，否则不碰。

/// 请求中转时带的自定义头。
///
/// 它不是安全边界（客户端代码里必然可见），只是给服务端一个辨识标记，
/// 免得这个端点被扫描到后当成公开免费代理滥用。
/// 注意：这只是请求头的值，不是服务器地址。
const String kRelayToken = 'inkfetch-8f3a2c';

/// 探针文件名：由用户放在自己站点的根目录下，约 2KB。
const String kRelayProbeFile = 'relay-probe.txt';

/// 校验用户填写的中转地址。
///
/// 合法或留空返回 null；不合法返回一句能直接显示给用户的话。
/// 留空不算错——那只是「没配置」。
String? relayBaseUrlError(String? raw) {
  final text = (raw ?? '').trim();
  if (text.isEmpty) return null;
  if (text.contains(RegExp(r'\s'))) return '地址中间不要有空格';
  final uri = Uri.tryParse(text);
  if (uri == null) return '这个地址解析不了，检查一下拼写';
  final scheme = uri.scheme.toLowerCase();
  if (scheme != 'http' && scheme != 'https') {
    return '地址要以 http:// 或 https:// 开头';
  }
  if (uri.host.isEmpty) return '地址里缺少主机名';
  if (uri.hasQuery || uri.hasFragment) return '地址里不要带 ? 或 #';
  return null;
}

/// 把用户填写的地址整理成可用的基础地址；没填或不合法返回 null。
///
/// 只做两件必要的规整：去掉尾部斜杠、把协议名转小写。
/// 其余部分（主机、端口、路径前缀）原样保留，不替用户改写。
String? normalizeRelayBaseUrl(String? raw) {
  if (relayBaseUrlError(raw) != null) return null;
  var text = (raw ?? '').trim();
  if (text.isEmpty) return null;
  while (text.endsWith('/')) {
    text = text.substring(0, text.length - 1);
  }
  // 只把协议名转小写，其余部分原样保留（主机大小写、端口、路径前缀
  // 都可能对用户有意义的，不替他改写）。
  //
  // 注意不能靠 Uri.toString() 重建：那会把百分号编码之类的东西顺带
  // 规整一遍，用户填的路径前缀可能被改写成另一个地址。
  final colon = text.indexOf(':');
  if (colon > 0) {
    text = '${text.substring(0, colon).toLowerCase()}${text.substring(colon)}';
  }
  final uri = Uri.tryParse(text);
  if (uri == null || uri.host.isEmpty) return null;
  return text;
}

/// 探针地址：用户站点根下的一个固定小文件。未配置时为 null。
String? relayProbeUrl(String? baseUrl) {
  final base = normalizeRelayBaseUrl(baseUrl);
  return base == null ? null : '$base/$kRelayProbeFile';
}

/// 一次「测试连接」的结果。
///
/// 与 [RoundTrip] 的区别：这个是给用户看的——成功只给延迟，失败给一句
/// 能照着修的话，而不是 `SocketException` 这种原文。
class RelayTestResult {
  final bool ok;

  /// 成功时的往返延迟（毫秒）。
  final int? latencyMs;

  /// 失败原因。
  final String? error;

  const RelayTestResult({required this.ok, this.latencyMs, this.error});
}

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

  /// 用户是否填了中转地址。为 false 时其余字段只有占位值，
  /// 界面应当显示「未配置服务器」而不是「不可达」。
  final bool configured;

  const RelayAssessment({
    required this.toRelay,
    required this.toGithubDirect,
    this.configured = true,
  });

  /// 未配置服务器时的结论：不发起任何请求。
  factory RelayAssessment.unconfigured() => RelayAssessment(
    toRelay: const RoundTrip.failed('未配置服务器'),
    toGithubDirect: const RoundTrip.failed('未测量'),
    configured: false,
  );

  /// 中转是否可用（服务器在、探针拿得到）。
  bool get relayReachable =>
      configured && toRelay.ok && toRelay.bytes > 0;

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
    if (!configured) return '未配置服务器';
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
/// [baseUrl] 是用户填写的服务器地址。没填（或填错）时直接返回
/// [RelayAssessment.unconfigured]，**一个请求都不发**——不能让没配服务器的
/// 用户卡在一次注定失败的测速上。
///
/// 注意 [toGithubDirect] 的测量固定打 GitHub 的 API——那是「访问加速」
/// 最典型的场景（拉 release 元数据、查仓库信息）。不用它测下载，
/// 是因为中转本来就不代理下载。
Future<RelayAssessment> assessRelay({
  String? baseUrl,
  Duration timeout = const Duration(seconds: 8),
  String directUrl = 'https://api.github.com/meta',
}) async {
  final probeUrl = relayProbeUrl(baseUrl);
  if (probeUrl == null) return RelayAssessment.unconfigured();
  final relayFuture = measureRoundTrip(probeUrl, timeout: timeout);
  final directFuture = measureRoundTrip(directUrl, timeout: timeout);
  final toRelay = await relayFuture;
  final toDirect = await directFuture;
  return RelayAssessment(toRelay: toRelay, toGithubDirect: toDirect);
}

/// 通过中转请求一个 GitHub API 路径，返回解析后的 JSON。
///
/// 未配置服务器时返回 null（等同「这条路用不了」）。
/// 只在 [RelayAssessment.worthUsing] 为真时才该调用。
Future<Map<String, dynamic>?> fetchViaRelay(
  String path, {
  String? baseUrl,
  Duration timeout = const Duration(seconds: 10),
}) async {
  final base = normalizeRelayBaseUrl(baseUrl);
  if (base == null) return null;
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

/// 通过中转拉一个小文本（例如 hosts 列表）。未配置服务器时返回 null。
Future<String?> fetchTextViaRelay(
  String path, {
  String? baseUrl,
  Duration timeout = const Duration(seconds: 15),
}) async {
  final base = normalizeRelayBaseUrl(baseUrl);
  if (base == null) return null;
  final client = HttpClient()
    ..connectionTimeout = timeout
    ..userAgent = 'InkFetch/1.0';
  try {
    final url = '$base/gh/raw/${path.replaceFirst(RegExp(r'^/'), '')}';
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
