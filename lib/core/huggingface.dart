import 'dart:async';
import 'dart:convert';
import 'dart:io';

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

const String kHfOrigin = 'https://huggingface.co';

/// 默认 revision。
const String kHfDefaultRevision = 'main';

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

  const HfTreeResult({
    required this.entries,
    this.revision,
    this.error,
    this.statusCode,
  });

  bool get ok => error == null;
  List<HfTreeEntry> get files => hfFilesOnly(entries);
}

/// 拉取仓库文件树。
///
/// 不引入 http 包，直接用 `dart:io` 的 HttpClient。
Future<HfTreeResult> fetchHfTree({
  required String owner,
  required String repo,
  String revision = kHfDefaultRevision,
  HfRepoType type = HfRepoType.model,
  String origin = kHfOrigin,
  Duration timeout = const Duration(seconds: 15),
  HttpClient? client,
}) async {
  final ownClient = client == null;
  final http = client ??
      (HttpClient()
        ..connectionTimeout = timeout
        ..userAgent = 'InkFetch/2.0.0'
        ..findProxy = ((uri) => HttpClient.findProxyFromEnvironment(uri)));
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
        error: '仓库或分支不存在（404）',
      );
    }
    if (status == HttpStatus.forbidden) {
      await response.drain<void>().catchError((_) {});
      return HfTreeResult(
        entries: const [],
        statusCode: status,
        error: '访问被拒绝（403），可能需要登录或该仓库受限',
      );
    }
    if (status == HttpStatus.unauthorized) {
      await response.drain<void>().catchError((_) {});
      return HfTreeResult(
        entries: const [],
        statusCode: status,
        error: '需要授权（401），私有仓库暂不支持',
      );
    }
    if (status != HttpStatus.ok) {
      await response.drain<void>().catchError((_) {});
      return HfTreeResult(
        entries: const [],
        statusCode: status,
        error: '文件树获取失败（HTTP $status）',
      );
    }
    final body = await response
        .transform(utf8.decoder)
        .join()
        .timeout(timeout);
    final entries = parseHfTreeResponse(body);
    return HfTreeResult(
      entries: entries,
      revision: revision,
      statusCode: status,
    );
  } on TimeoutException {
    return const HfTreeResult(entries: [], error: '文件树获取超时');
  } on SocketException {
    return const HfTreeResult(entries: [], error: '网络连接失败');
  } catch (error) {
    return HfTreeResult(entries: const [], error: '文件树获取失败：$error');
  } finally {
    if (ownClient) http.close(force: true);
  }
}

/// 把 tree 结果转成可直接给 UI 的候选列表。
///
/// [limit] 限制数量：一个仓库可能有几千个文件，全塞进面板没法用。
/// 默认只给模型权重类文件；调用方想全给就传 `modelsOnly: false`。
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
          origin: origin,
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
