import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'mirror_strip.dart' show huggingFaceHostsAfterStrip, kCanonicalHfHost;
import 'models.dart';

/// Hugging Face 支持（功能 C）里所有「跟网络打交道」的部分。
///
/// 解析层（`site_parser.dart`）只做纯字符串处理，不碰网络；这里负责：
/// * 仓库文件树 API
/// * resolve / blob 链接拼装
/// * LFS 大文件的重定向行为说明与 URL 归一
///
/// ## 关于 LFS 与 Range（实测结论，别改坏）
///
/// HF 的 `/resolve/` 链接对 LFS 文件会返回 **302 到 CDN**
/// （当前后端是 Xet：`https://cas-bridge.xethub.hf.co/...`，历史上曾是
/// `cdn-lfs.huggingface.co`）。关键点是 **重定向之后 Range 仍然有效**：
///
/// * `dart:io` 的 `HttpClient` 默认 `followRedirects = true`，
/// * 并且**会保留原始请求头**（Range 与 Accept-Encoding 都在），
/// * 跟随之后拿到的是 `206 Partial Content` +
///   正确的 `Content-Range: bytes start-end/total`。
///
/// 实测数据（2026-12，`tool/hf_range_probe.dart`）：
///
/// ```text
/// model.safetensors Range: bytes=1000-2023
///   => 302 -> cas-bridge.xethub.hf.co
///   => 206, Content-Range: bytes 1000-2023/548105171, body=1024 字节
/// ```
///
/// 所以 HF 的大文件**可以**走多源分片，与 GitHub 一致。
///
/// 有一个必须注意的例外：**非 LFS 的小文件**（例如 `config.json`）
/// 会被 HF 用 `Content-Encoding: gzip` 返回，并且**忽略 Range** 直接
/// 回 200 全量。那种文件既不能分片、也不能按 Content-Length 校验，
/// 只能整段下载。见 [isLfsFile] / [HfTreeEntry.supportsRange]。

/// 单个 tree 条目的上限保护：避免某个巨型仓库把内存吃光。
const int kHfMaxTreeEntries = 20000;

/// HF resolve 直链的构造规则。
///
/// 模型：`https://huggingface.co/{owner}/{repo}/resolve/{rev}/{path}`
/// 数据集：`https://huggingface.co/datasets/{owner}/{repo}/resolve/{rev}/{path}`
String buildHfResolveUrl({
  required String owner,
  required String repo,
  required String revision,
  required String path,
  HfRepoType type = HfRepoType.model,
  String origin = kHfOrigin,
}) {
  final prefix = type == HfRepoType.model ? '' : type.webPrefix;
  return '$origin/$prefix$owner/$repo/resolve/'
      '${_encodeRev(revision)}/${_encodePath(path)}';
}

/// 仓库文件树 API 地址。
String buildHfTreeApiUrl({
  required String owner,
  required String repo,
  required String revision,
  HfRepoType type = HfRepoType.model,
  bool recursive = true,
  String origin = kHfOrigin,
}) {
  final recursivePart = recursive ? '?recursive=true' : '';
  return '$origin/api/${type.apiPrefix}/$owner/$repo/tree/'
      '${_encodeRev(revision)}$recursivePart';
}

/// 仓库元数据 API（用于确认仓库存在、取默认分支）。
String buildHfRepoApiUrl({
  required String owner,
  required String repo,
  HfRepoType type = HfRepoType.model,
  String origin = kHfOrigin,
}) => '$origin/api/${type.apiPrefix}/$owner/$repo';

/// Hugging Face 官方站点。
///
/// 大量测试与旧代码引用这个常量，**保留**。但代码内部不再把它当成唯一
/// 可用的「文件树 API 原点」——见 [kHfOrigins]。
const String kHfOrigin = 'https://huggingface.co';

/// 文件树 API 的有序 origin 候选：官方在前，镜像按实测质量排在后。
///
/// 为什么需要回退：实测（2026-12）本机到 `huggingface.co` 直接超时，而
/// 三个反代的 `/api/{type}/{owner}/{repo}/tree/{rev}` 返回的 JSON 与官方
/// 完全一致（27 个文件逐条相同）。只认官方的后果是「文件明明在仓库里，
/// 面板却说拉不到」——这正是「选不了文件」故障的根因。
///
/// 排序依据（实测）：
/// * `hf-mirror.net` 最稳（连续 200、约 0.7s），放第一个镜像；
/// * `aifasthub.com` 可用（LFS 会 302 到 CDN，tree API 正常）；
/// * `hf-mirror.com` 经常 429 限流（连测 5 次全 429），所以排最后，
///   只在前两个都不行时才有机会被用到。
///
/// **只用于「去哪儿拉文件树」**。真正的下载候选 URL 一律用官方 host
/// 拼装（原因见 [buildHfFileChoices] 的注释），镜像表由 `mirrors.dart`
/// 从规范 host 重新展开。
const List<String> kHfOrigins = <String>[
  kHfOrigin,
  'https://hf-mirror.net',
  'https://aifasthub.com',
  'https://hf-mirror.com',
];

/// 计算一次文件树请求实际要尝试的 origin 序列（保序、去重、去尾斜杠）。
///
/// 输入优先级从高到低：
/// 1. [origins] 非空 → 原样使用；
/// 2. [origin] 非空 → **只用它**。这是单值旧接口的语义：显式指定就必须
///    精确，测试注入与自建节点依赖这一点，不能偷偷在后面接公网镜像，
///    否则「本地假服务器失败」会被真实镜像成功掩盖；
/// 3. 都没给 → [kHfOrigins]（官方 + 镜像回退）。
///
/// 去重按规范化后的字符串做：`https://a.com` 与 `https://a.com/` 是同一个
/// origin，重复尝试只会白等一次超时。
List<String> resolveHfOrigins({String? origin, List<String>? origins}) {
  final List<String> raw;
  if (origins != null && origins.isNotEmpty) {
    raw = origins;
  } else if (origin != null) {
    raw = <String>[origin];
  } else {
    raw = kHfOrigins;
  }
  final seen = <String>{};
  final chain = <String>[];
  for (final item in raw) {
    final value = item.trim();
    if (value.isEmpty) continue;
    final normalized = value.endsWith('/')
        ? value.substring(0, value.length - 1)
        : value;
    if (normalized.isEmpty) continue;
    if (seen.add(normalized)) chain.add(normalized);
  }
  return chain;
}

/// 默认 revision。
const String kHfDefaultRevision = 'main';

String _stripTrailingSlash(String value) =>
    value.endsWith('/') ? value.substring(0, value.length - 1) : value;

/// 把任意 HF 镜像 origin 归一成**官方** origin。
///
/// 规则：**识别用镜像 host，存储与派生一律用官方 host**（官方 host 定义在
/// `mirror_strip.dart` 的 `kCanonicalHfHost`，这里等价于 [kHfOrigin]）。
///
/// 为什么必须归一：多源候选是**从 `ParsedUrl.normalized` 的 host 派生**的
/// （`mirrors.dart` 的 `domainReplace` 分支拿 normalized 的 host 做替换，
/// 展开整张 HF 镜像表）。如果候选 URL 里留着用户粘贴的镜像 host，
/// 「官方源」就会指向该镜像本身，镜像表又从它换出一批同一域名的地址，
/// 结果是同一批地址被当成多个源，多源退化成单源。
///
/// 非 HF 的 host（测试用的本地假服务器、自建反代）原样保留：
/// 那是有意的显式指定，不该被悄悄改写。
String normalizeHfOrigin(String origin) {
  final value = _stripTrailingSlash(origin.trim());
  final uri = Uri.tryParse(value);
  if (uri == null || uri.host.isEmpty) return value;
  final host = uri.host.toLowerCase();
  // 官方域名族：huggingface.co / www.huggingface.co / hf.co。
  if (host == kCanonicalHfHost ||
      host == 'www.$kCanonicalHfHost' ||
      host == 'hf.co' ||
      host == 'www.hf.co') {
    return kHfOrigin;
  }
  // 已知 HF 镜像：全部导向官方 host。
  if (huggingFaceHostsAfterStrip.contains(host)) return kHfOrigin;
  return value;
}

String _encodePath(String path) => path
    .split('/')
    .map((s) => s.isEmpty ? s : Uri.encodeComponent(s))
    .join('/');

/// revision 里可能带 `/`（分支名），逐段编码。
String _encodeRev(String rev) => _encodePath(rev);

/// tree API 的一个条目。
class HfTreeEntry {
  /// 仓库内相对路径，例如 `onnx/decoder_model.onnx`。
  final String path;

  /// `file` 或 `directory`。
  final String type;

  /// 字节数；目录为 0。
  final int size;

  /// 是否走 LFS（大文件）。
  final bool isLfs;

  /// LFS 的 sha256（`lfs.oid`）；非 LFS 为 null。
  final String? lfsSha256;

  /// 普通文件的 git blob sha1；用于去重/校验，不用于下载校验。
  final String? oid;

  const HfTreeEntry({
    required this.path,
    required this.type,
    required this.size,
    required this.isLfs,
    this.lfsSha256,
    this.oid,
  });

  bool get isFile => type == 'file';
  bool get isDirectory => type == 'directory';

  /// 文件名（最后一段）。
  String get name {
    final slash = path.lastIndexOf('/');
    return slash < 0 ? path : path.substring(slash + 1);
  }

  /// 父目录（没有则为空串）。
  String get directory {
    final slash = path.lastIndexOf('/');
    return slash < 0 ? '' : path.substring(0, slash);
  }

  /// 这个文件能不能走分片。
  ///
  /// LFS 文件走 CDN，Range 有效；普通小文件会被 gzip 且忽略 Range，
  /// 只能整段下载。目录不算文件，直接 false。
  bool get supportsRange => isFile && isLfs;

  /// 期望的 SHA-256。只有 LFS 文件才有（HF 在 `lfs.oid` 里给的就是
  /// 文件内容的 sha256），普通文件没有——别拿 git blob oid 冒充。
  String? get expectedSha256 => isLfs ? lfsSha256 : null;

  factory HfTreeEntry.fromJson(Map<String, dynamic> json) {
    final lfs = json['lfs'];
    String? lfsSha;
    var lfsSize = 0;
    if (lfs is Map) {
      final oid = lfs['oid'];
      if (oid is String && oid.isNotEmpty) lfsSha = oid;
      final s = lfs['size'];
      if (s is num) lfsSize = s.toInt();
    }
    final rawSize = json['size'];
    final size = rawSize is num ? rawSize.toInt() : lfsSize;
    final type = json['type'] as String? ?? 'file';
    final oid = json['oid'];
    return HfTreeEntry(
      path: json['path'] as String? ?? '',
      type: type,
      size: size,
      isLfs: lfs != null,
      lfsSha256: lfsSha,
      oid: oid is String ? oid : null,
    );
  }
}

/// 解析 tree API 的 JSON 响应。
///
/// HF 在条目多时返回的是**流式 JSON**（一行一个 JSON 对象，不是数组），
/// 在条目少时返回普通数组。两种都要吃。
List<HfTreeEntry> parseHfTreeResponse(String body) {
  final trimmed = body.trim();
  if (trimmed.isEmpty) return const [];

  // 普通数组。
  //
  // 注意不能只看首字符就认定是标准数组：HF 在条目多时返回的「流式」
  // 响应也常常被包在一对方括号里，并且**最后一项后面带逗号**
  // （`[...{...},\n]`），标准 jsonDecode 会直接抛 FormatException。
  // 所以这里失败后要回落到逐行解析，而不是把整个文件树判死。
  if (trimmed.startsWith('[')) {
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is List) {
        return [
          for (final entry in decoded)
            if (entry is Map<String, dynamic>) HfTreeEntry.fromJson(entry),
        ].take(kHfMaxTreeEntries).toList();
      }
    } on FormatException {
      // 落到下面的逐行解析。
    }
  }

  // 流式：每行一个对象。末尾可能有 `]` 之类的噪声，跳过解析失败的行。
  final entries = <HfTreeEntry>[];
  for (final line in const LineSplitter().convert(trimmed)) {
    final text = line.trim();
    if (text.isEmpty || text == '[' || text == ']') continue;
    // 行尾可能带逗号（包在数组里的流式响应）。
    final cleaned = text.endsWith(',')
        ? text.substring(0, text.length - 1)
        : text;
    try {
      final decoded = jsonDecode(cleaned);
      if (decoded is Map<String, dynamic>) {
        entries.add(HfTreeEntry.fromJson(decoded));
      }
    } catch (_) {
      // 单行坏掉不该让整棵树失败。
      continue;
    }
    if (entries.length >= kHfMaxTreeEntries) break;
  }
  return entries;
}

/// 只要文件条目（去掉目录）。
List<HfTreeEntry> hfFilesOnly(List<HfTreeEntry> entries) =>
    entries.where((e) => e.isFile).toList();

/// 把 tree 条目按扩展名粗分组，方便 UI 默认只显示权重文件。
const List<String> kHfModelExtensions = [
  '.safetensors',
  '.bin',
  '.pt',
  '.pth',
  '.onnx',
  '.tflite',
  '.msgpack',
  '.h5',
  '.gguf',
  '.ckpt',
];

bool looksLikeHfModelFile(String path) {
  final lower = path.toLowerCase();
  return kHfModelExtensions.any(lower.endsWith);
}

/// 排序：模型权重优先，然后按大小降序，最后按路径。
List<HfTreeEntry> sortHfFiles(List<HfTreeEntry> files) {
  final sorted = files.toList();
  sorted.sort((a, b) {
    final aModel = looksLikeHfModelFile(a.path);
    final bModel = looksLikeHfModelFile(b.path);
    if (aModel != bModel) return aModel ? -1 : 1;
    if (a.size != b.size) return b.size.compareTo(a.size);
    return a.path.compareTo(b.path);
  });
  return sorted;
}

/// tree API 的结果或失败原因。
class HfTreeResult {
  final List<HfTreeEntry> entries;
  final String? revision;
  final String? error;

  /// HTTP 状态码，便于 UI 区分 404 / 403 / 网络错误。
  final int? statusCode;

  /// 实际成功的那一个 origin（多 origin 回退时用来诊断/测试）。
  final String? origin;

  const HfTreeResult({
    required this.entries,
    this.revision,
    this.error,
    this.statusCode,
    this.origin,
  });

  bool get ok => error == null;
  List<HfTreeEntry> get files => hfFilesOnly(entries);
}

/// 拉取仓库文件树，**多 origin 依次回退**。
///
/// 不引入 http 包，直接用 `dart:io` 的 HttpClient。
///
/// 回退规则（只有「明确失败」才换下一个 origin）：
/// * 超时 / `SocketException`（含 DNS、连接被拒、TLS 失败）→ 换下一个；
/// * 429 / 5xx / 401 / 403 及其它非 200 → 换下一个；
/// * **404 立即返回**：那是「仓库或分支不存在」的确定结论，换 origin 只会
///   把同一个 404 再问三遍，白等三倍时间。
///
/// 全部 origin 都失败时，错误信息里必须写清「试过哪些 origin、各自为什么
/// 失败」——否则用户只看到「文件树获取失败」，完全没法判断是自己网络、
/// 仓库权限还是镜像本身挂了。
Future<HfTreeResult> fetchHfTree({
  required String owner,
  required String repo,
  String revision = kHfDefaultRevision,
  HfRepoType type = HfRepoType.model,
  String? origin,
  List<String>? origins,
  Duration timeout = const Duration(seconds: 15),
  HttpClient? client,
}) async {
  final chain = resolveHfOrigins(origin: origin, origins: origins);
  if (chain.isEmpty) {
    return const HfTreeResult(entries: [], error: '没有可用的 Hugging Face 站点');
  }
  final ownClient = client == null;
  final http =
      client ??
      (HttpClient()
        ..connectionTimeout = timeout
        ..userAgent = 'InkFetch/2.0.0'
        ..findProxy = ((uri) => HttpClient.findProxyFromEnvironment(uri)));
  final failures = <String>[];
  // 回退链的每一跳要用**递减的超时**，而不是都等满 timeout。
  //
  // 实测：官方 huggingface.co 在某些网络下是「连不上静默超时」的——等满
  // 15 秒才发现它不行，然后才轮到镜像，用户体感就是「点开仓库卡了十几秒
  // 才出文件列表」。既然它后面还有 3 个镜像兜底，就没必要在第一个身上
  // 花这么多耐心：第一跳给 1/3，之后逐跳缩短，最后两跳给较短值。
  //
  // 反过来，如果链上只有一个 origin（用户显式指定了自建节点），就**不能**
  // 缩短——那是唯一的路，等久一点也比报错好。
  final timeouts = _originTimeouts(
    chain.length,
    full: timeout,
    explicitlyNarrow: origin != null || (origins != null && origins.isNotEmpty),
  );
  try {
    for (var i = 0; i < chain.length; i++) {
      final candidate = chain[i];
      final result = await _fetchHfTreeOnce(
        http: http,
        owner: owner,
        repo: repo,
        revision: revision,
        type: type,
        origin: candidate,
        timeout: timeouts[i],
      );
      if (result.ok) {
        return HfTreeResult(
          entries: result.entries,
          revision: revision,
          statusCode: result.statusCode,
          origin: candidate,
        );
      }
      // 404 = 仓库/分支确实不存在。继续换 origin 没有意义，立即收口。
      if (result.statusCode == HttpStatus.notFound) {
        return HfTreeResult(
          entries: const [],
          statusCode: HttpStatus.notFound,
          origin: candidate,
          error: _withTriedOrigins(result.error, failures, chain),
        );
      }
      failures.add(
        '${_displayOrigin(candidate)}：'
        '${result.error ?? 'HTTP ${result.statusCode ?? '未知'}'}',
      );
    }
    return HfTreeResult(
      entries: const [],
      origin: chain.last,
      error: _allOriginsFailedMessage(failures, chain),
    );
  } finally {
    if (ownClient) http.close(force: true);
  }
}

/// 为回退链的每一跳分配超时。
///
/// 规则：
/// * 只有一个 origin → 全给 [full]，没有后备就没有资格不耐烦；
/// * 显式指定了 origin 链（[explicitlyNarrow]）→ 也按多跳递减处理，
///   但首跳仍给较大值，因为指定者通常知道自己给的是什么；
/// * 默认链（官方 + 3 个镜像）→ 首跳 [full] 的 1/3（官方常常是静默超时，
///   不该让它吃掉整个等待预算），后续每跳再略缩。
///
/// 最低不低于 3 秒：低于这个值，正常但较慢的镜像也会被误判为失败，
/// 反而把可用的源跳过。
List<Duration> _originTimeouts(
  int count, {
  required Duration full,
  required bool explicitlyNarrow,
}) {
  if (count <= 1) return [full];
  final floorMs = 3000;
  final fullMs = full.inMilliseconds;
  final firstMs = explicitlyNarrow
      ? (fullMs * 2 ~/ 3)
      : (fullMs ~/ 3);
  final list = <Duration>[];
  for (var i = 0; i < count; i++) {
    // 逐跳递减：第一跳最长，后面依次缩到 floor 附近。
    final factor = i == 0 ? 1.0 : (1.0 - i * 0.15).clamp(0.5, 1.0);
    final ms = (firstMs * factor).round();
    list.add(Duration(milliseconds: ms < floorMs ? floorMs : ms));
  }
  return list;
}

/// 单次请求：只问一个 origin，不重试。所有分支都返回 [HfTreeResult]，
/// 不向上抛（网络异常是常态，必须转成可展示的原因）。
Future<HfTreeResult> _fetchHfTreeOnce({
  required HttpClient http,
  required String owner,
  required String repo,
  required String revision,
  required HfRepoType type,
  required String origin,
  required Duration timeout,
}) async {
  try {
    final url = buildHfTreeApiUrl(
      owner: owner,
      repo: repo,
      revision: revision,
      type: type,
      origin: origin,
    );
    final request = await http.getUrl(Uri.parse(url)).timeout(timeout);
    request.headers.set(HttpHeaders.acceptHeader, 'application/json');
    final response = await request.close().timeout(timeout);
    final status = response.statusCode;
    if (status == HttpStatus.notFound) {
      await response.drain<void>().catchError((_) {});
      return HfTreeResult(
        entries: const [],
        statusCode: status,
        origin: origin,
        error: '仓库或分支不存在（404）',
      );
    }
    if (status == HttpStatus.tooManyRequests) {
      await response.drain<void>().catchError((_) {});
      return HfTreeResult(
        entries: const [],
        statusCode: status,
        origin: origin,
        error: '请求过多被限流（429）',
      );
    }
    if (status == HttpStatus.forbidden) {
      await response.drain<void>().catchError((_) {});
      return HfTreeResult(
        entries: const [],
        statusCode: status,
        origin: origin,
        error: '访问被拒绝（403），可能需要登录或该仓库受限',
      );
    }
    if (status == HttpStatus.unauthorized) {
      await response.drain<void>().catchError((_) {});
      return HfTreeResult(
        entries: const [],
        statusCode: status,
        origin: origin,
        error: '需要授权（401），私有仓库暂不支持',
      );
    }
    if (status != HttpStatus.ok) {
      await response.drain<void>().catchError((_) {});
      return HfTreeResult(
        entries: const [],
        statusCode: status,
        origin: origin,
        error: 'HTTP $status',
      );
    }
    final body = await response.transform(utf8.decoder).join().timeout(timeout);
    final entries = parseHfTreeResponse(body);
    return HfTreeResult(
      entries: entries,
      revision: revision,
      statusCode: status,
      origin: origin,
    );
  } on TimeoutException {
    return HfTreeResult(entries: const [], origin: origin, error: '超时');
  } on SocketException catch (error) {
    return HfTreeResult(
      entries: const [],
      origin: origin,
      error: '网络连接失败（${error.osError?.message ?? error.message}）',
    );
  } catch (error) {
    return HfTreeResult(entries: const [], origin: origin, error: '$error');
  }
}

/// 展示用的短 origin：去掉 scheme，只留 host，错误信息里不至于太长。
String _displayOrigin(String origin) {
  final uri = Uri.tryParse(origin);
  if (uri == null || uri.host.isEmpty) return origin;
  return uri.host;
}

String _allOriginsFailedMessage(List<String> failures, List<String> chain) {
  final hosts = chain.map(_displayOrigin).join('、');
  return '文件树获取失败：已尝试 $hosts 共 ${chain.length} 个站点均不可用'
      '（${failures.join('；')}）';
}

String _withTriedOrigins(
  String? error,
  List<String> failures,
  List<String> chain,
) {
  if (failures.isEmpty) return error ?? '文件树获取失败';
  return '$error（依次尝试过 ${chain.map(_displayOrigin).join('、')}：'
      '${failures.join('；')}）';
}

/// 把 tree 结果转成可直接给 UI 的候选列表。
///
/// [limit] 限制数量：一个仓库可能有几千个文件，全塞进面板没法用。
/// 默认只给模型权重类文件；调用方想全给就传 `modelsOnly: false`。
///
/// **候选 URL 的 host 一律归一成官方 host**（[origin] 只是「文件树是从哪个
/// 站点拉到的」，不决定下载地址）：
///
/// * 用户粘的是 `https://hf-mirror.net/o/r` → 候选仍是
///   `https://huggingface.co/o/r/resolve/...`；
/// * 理由见 [normalizeHfOrigin]：多源表是从 normalized 的 host 派生的，
///   留镜像 host 会让官方源指向镜像、多源退化成单源；
/// * 未知 host（测试用的本地假服务器、真正自建的反代）原样保留——
///   那是有意的显式指定，不是「用户粘贴的公共镜像」。
List<ParseChoice> buildHfFileChoices({
  required HfTreeResult tree,
  required String owner,
  required String repo,
  required String revision,
  HfRepoType type = HfRepoType.model,
  String origin = kHfOrigin,
  int limit = 200,
  bool modelsOnly = true,
}) {
  final canonicalOrigin = normalizeHfOrigin(origin);
  var files = tree.files;
  if (modelsOnly) {
    final models = files.where((f) => looksLikeHfModelFile(f.path)).toList();
    // 一个权重都没有时（例如纯 config 仓库）不要给空面板，退回全部文件。
    if (models.isNotEmpty) files = models;
  }
  files = sortHfFiles(files);
  final selected = files.take(limit).toList();
  return [
    for (final file in selected)
      ParseChoice(
        resourceKind: UrlKind.hfFile,
        label: file.name,
        subtitle: [
          _humanSize(file.size),
          if (file.isLfs) 'LFS',
          if (file.directory.isNotEmpty) file.directory,
        ].join(' · '),
        url: buildHfResolveUrl(
          owner: owner,
          repo: repo,
          revision: revision,
          path: file.path,
          type: type,
          origin: canonicalOrigin,
        ),
        size: file.size > 0 ? file.size : null,
        detail: file.path,
        sha256: file.expectedSha256,
      ),
  ];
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

/// 判断一个 HF 文件是否可能走分片。
///
/// 纯函数版本，给没有 tree 信息的场景（用户直接粘了一条 resolve 链接）
/// 兜底用：扩展名像是大文件就乐观认为可分片——真正的结论由探测阶段
/// 的 206 响应决定，这里只是给 UI 一个预期值。
bool mightSupportRange(String path) => looksLikeHfModelFile(path);
