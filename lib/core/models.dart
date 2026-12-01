/// 解析 `Content-Range: bytes 0-1023/1048576` 响应头。
/// 返回 (起始字节, 结束字节, 总大小)，总大小为 `*` 或缺失时返回 null。
(int, int, int?)? parseContentRange(String value) {
  if (!value.startsWith('bytes ')) return null;
  final rest = value.substring(6);
  final slash = rest.indexOf('/');
  if (slash < 0) return null;
  final rangePart = rest.substring(0, slash);
  final totalPart = rest.substring(slash + 1);
  final dash = rangePart.indexOf('-');
  if (dash < 0) return null;
  final start = int.tryParse(rangePart.substring(0, dash).trim());
  final end = int.tryParse(rangePart.substring(dash + 1).trim());
  if (start == null || end == null) return null;
  final total = totalPart.trim() == '*' ? null : int.tryParse(totalPart.trim());
  return (start, end, total);
}

/// 资源类型。
///
/// 新增站点时在这里加一个值，所有 switch 都必须覆盖到（Dart 的
/// 穷尽性检查会报错，正好当清单用）。
///
/// 约定：
/// * 一个 kind 描述「这个链接最终是什么可下载的东西」，不是「来自哪个站」；
/// * 站点信息在 [ParsedUrl.site] 与 [ParsedUrl.owner] / `repo` 上；
/// * GitHub 仓库根链接仍然产出 [archive]（HEAD zip 作为默认回退），
///   但它会带上 [ParsedUrl.choice]，表示「请先让用户选」。
enum UrlKind {
  /// GitHub raw 单文件。
  raw,

  /// GitHub Release 资产。
  release,

  /// 仓库压缩包（GitHub 归档 / HEAD zip）。
  archive,

  /// GitHub Gist。
  gist,

  /// Hugging Face 单文件（`/resolve/{rev}/{path}` 直链）。
  hfFile,

  /// Hugging Face 仓库本身：需要先选文件，本身不可直接下载。
  hfRepo,
}

/// 链接所属站点。
enum SiteKind { github, huggingFace }

enum MirrorKind {
  official,
  codeload,
  prefix,
  rawHost,
  jsDelivr,
  statically,
  gitHack,
  domainReplace,
}

enum ProbeStatus { healthy, noRange, failed }

/// Hugging Face 仓库类型。文件树 API 与下载链接前缀都取决于它。
enum HfRepoType {
  model,
  dataset,

  /// Space（应用）。只列出用法，暂不做文件树。
  space;

  /// 该类型的 URL 路径前缀（`/models`、`/datasets`、`/spaces`）。
  String get apiPrefix => switch (this) {
    HfRepoType.model => 'models',
    HfRepoType.dataset => 'datasets',
    HfRepoType.space => 'spaces',
  };

  /// 网页链接前缀；模型不带前缀。
  String get webPrefix => switch (this) {
    HfRepoType.model => '',
    HfRepoType.dataset => 'datasets/',
    HfRepoType.space => 'spaces/',
  };

  String get label => switch (this) {
    HfRepoType.model => '模型',
    HfRepoType.dataset => '数据集',
    HfRepoType.space => 'Space',
  };
}

/// 一个「需要用户先做选择」的候选项。
///
/// 解析层只负责产出它，不负责展示；UI 拿到 [ParseChoice] 列表自己渲染。
/// 每个候选都自带可以直接喂回解析层的 [url]，UI 不需要知道怎么拼链接。
class ParseChoice {
  /// 该候选最终是什么资源。选完后调用方可直接按它处理。
  ///
  /// 这里刻意**复用** [UrlKind]，而不是另开一个「选择项种类」枚举：
  /// 两个枚举表达同一件事，早晚会漂移（archive 与 releaseAsset 本来就
  /// 一一对应 UrlKind.archive / UrlKind.release）。唯一多出来的是
  /// 「只是一条提示、不可下载」的情况，用 [isNotice] 表达。
  final UrlKind resourceKind;

  /// 主标题，例如「main 分支快照」「v1.2.3 · app-linux-x64.tar.gz」。
  final String label;

  /// 副标题，例如「128.4 MB · Release 资产」。
  final String subtitle;

  /// 选中后应交给下载流程的链接。
  ///
  /// 对 Release 资产是资产直链；
  /// 对仓库快照是归档链接；
  /// 对 Hugging Face 文件是 resolve 直链。
  final String url;

  /// 预计字节数；未知时为 null。
  final int? size;

  /// 补充信息：release 的 tag、分支名、HF 的 revision 等。
  final String? detail;

  /// 已知的 SHA-256（十六进制，小写）。
  ///
  /// 目前只有 Hugging Face 的 LFS 文件能提前拿到（`lfs.oid` 就是文件
  /// 内容的 sha256）。选中该项后会把值带进 [ParsedUrl.expectedSha256]，
  /// 下载完成后直接比对，不需要额外查 API。
  final String? sha256;

  /// 是否只是一条提示（例如「没有 release」），不可选中、不可下载。
  final bool isNotice;

  const ParseChoice({
    required this.resourceKind,
    required this.label,
    required this.subtitle,
    required this.url,
    this.size,
    this.detail,
    this.sha256,
    this.isNotice = false,
  });

  /// 是否可下载。
  bool get selectable => !isNotice;
}
enum DownloadPhase {
  downloading,
  paused,
  verifying,
  completed,
  failed,
  cancelled,
}

class UrlParseException implements Exception {
  final String message;
  UrlParseException(this.message);
  @override
  String toString() => message;
}

class ParsedUrl {
  final String original;
  final String normalized;
  final UrlKind kind;
  final String? owner;
  final String? repo;
  final String? gitRef;
  final String? path;
  final String filename;
  final String? archiveFormat;
  final String? note;

  /// 链接来自哪个站点。老数据（持久化过的历史）没有这个字段，按 GitHub 处理。
  final SiteKind site;

  /// Hugging Face 仓库类型；GitHub 链接为 null。
  final HfRepoType? hfRepoType;

  /// 剥掉的镜像前缀层数：0 表示本来就是原始链接。
  final int strippedMirrors;

  /// 若要用户先做选择，这里是候选列表；否则为 null。
  ///
  /// 非 null 时 [normalized] 仍然是一个**可用的默认值**，所以老的 UI
  /// 即使忽略 [choice] 也能继续工作，只是不给用户选择权。
  final List<ParseChoice>? choice;

  /// 给选择面板用的原因说明，例如「这是个仓库，请选择要下载什么」。
  final String? choiceReason;

  /// 解析阶段就能确定的期望 SHA-256（十六进制）。
  ///
  /// 只有 Hugging Face 的 LFS 文件会有：HF 在文件树的 `lfs.oid` 里直接
  /// 给出文件内容的 sha256。GitHub 的 Release 资产 digest 需要请求 API，
  /// 由探测阶段去拿（见 `probe.dart` 的 `_releaseDigest`），不在这里。
  final String? expectedSha256;

  const ParsedUrl({
    required this.original,
    required this.normalized,
    required this.kind,
    this.owner,
    this.repo,
    this.gitRef,
    this.path,
    required this.filename,
    this.archiveFormat,
    this.note,
    this.site = SiteKind.github,
    this.hfRepoType,
    this.strippedMirrors = 0,
    this.choice,
    this.choiceReason,
    this.expectedSha256,
  });

  /// 是否需要用户在下载前做一次选择（决定 UI 是否弹面板）。
  bool get needsUserChoice => choice != null && choice!.isNotEmpty;

  /// 可以真正下载的候选；纯提示项不算。
  List<ParseChoice> get downloadableChoices => (choice ?? const [])
      .where((c) => c.selectable)
      .toList();

  /// 这个链接是否根本没有直接可下的内容（例如 HF 仓库根链接）。
  ///
  /// 为 true 时 [normalized] 不是文件地址，不能直接 probe / 下载。
  bool get requiresSelectionBeforeDownload =>
      kind == UrlKind.hfRepo && !needsUserChoice;

  ParsedUrl copyWith({
    String? original,
    String? normalized,
    UrlKind? kind,
    String? owner,
    String? repo,
    String? gitRef,
    String? path,
    String? filename,
    String? archiveFormat,
    String? note,
    SiteKind? site,
    HfRepoType? hfRepoType,
    int? strippedMirrors,
    List<ParseChoice>? choice,
    String? choiceReason,
    String? expectedSha256,
  }) {
    return ParsedUrl(
      original: original ?? this.original,
      normalized: normalized ?? this.normalized,
      kind: kind ?? this.kind,
      owner: owner ?? this.owner,
      repo: repo ?? this.repo,
      gitRef: gitRef ?? this.gitRef,
      path: path ?? this.path,
      filename: filename ?? this.filename,
      archiveFormat: archiveFormat ?? this.archiveFormat,
      note: note ?? this.note,
      site: site ?? this.site,
      hfRepoType: hfRepoType ?? this.hfRepoType,
      strippedMirrors: strippedMirrors ?? this.strippedMirrors,
      choice: choice ?? this.choice,
      choiceReason: choiceReason ?? this.choiceReason,
      expectedSha256: expectedSha256 ?? this.expectedSha256,
    );
  }

  Map<String, dynamic> toJson() => {
    'original': original,
    'normalized': normalized,
    'kind': kind.name,
    'owner': owner,
    'repo': repo,
    'gitRef': gitRef,
    'path': path,
    'filename': filename,
    'archiveFormat': archiveFormat,
    'note': note,
    'site': site.name,
    'hfRepoType': hfRepoType?.name,
    'strippedMirrors': strippedMirrors,
    if (choice != null)
      'choice': [
        for (final c in choice!)
          {
            'resourceKind': c.resourceKind.name,
            'label': c.label,
            'subtitle': c.subtitle,
            'url': c.url,
            'size': c.size,
            'detail': c.detail,
            'sha256': c.sha256,
            'isNotice': c.isNotice,
          },
      ],
    'choiceReason': choiceReason,
    'expectedSha256': expectedSha256,
  };

  factory ParsedUrl.fromJson(Map<String, dynamic> json) => ParsedUrl(
    original: json['original'] as String? ?? '',
    normalized: json['normalized'] as String? ?? '',
    kind: UrlKind.values.firstWhere(
      (k) => k.name == json['kind'],
      orElse: () => UrlKind.raw,
    ),
    owner: json['owner'] as String?,
    repo: json['repo'] as String?,
    gitRef: json['gitRef'] as String?,
    path: json['path'] as String?,
    filename: json['filename'] as String? ?? 'download.bin',
    archiveFormat: json['archiveFormat'] as String?,
    note: json['note'] as String?,
    site: SiteKind.values.firstWhere(
      (s) => s.name == json['site'],
      orElse: () => SiteKind.github,
    ),
    hfRepoType: json['hfRepoType'] == null
        ? null
        : HfRepoType.values.firstWhere(
            (t) => t.name == json['hfRepoType'],
            orElse: () => HfRepoType.model,
          ),
    strippedMirrors: json['strippedMirrors'] as int? ?? 0,
    choice: (json['choice'] as List<dynamic>?) == null
        ? null
        : [
            for (final entry in json['choice'] as List<dynamic>)
              if (entry is Map<String, dynamic>)
                ParseChoice(
                  label: entry['label'] as String? ?? '',
                  subtitle: entry['subtitle'] as String? ?? '',
                  url: entry['url'] as String? ?? '',
                  resourceKind: UrlKind.values.firstWhere(
                    (k) => k.name == entry['resourceKind'],
                    orElse: () => UrlKind.raw,
                  ),
                  size: entry['size'] as int?,
                  detail: entry['detail'] as String?,
                  sha256: entry['sha256'] as String?,
                  isNotice: entry['isNotice'] as bool? ?? false,
                ),
          ],
    choiceReason: json['choiceReason'] as String?,
    expectedSha256: json['expectedSha256'] as String?,
  );
}

class MirrorSpec {
  final String id;
  final String name;
  final MirrorKind kind;
  final String base;
  final Set<UrlKind> supports;
  final int maxConns;
  final int priority;
  final bool experimental;
  final String lane;

  const MirrorSpec({
    required this.id,
    required this.name,
    required this.kind,
    required this.base,
    required this.supports,
    required this.maxConns,
    required this.priority,
    required this.experimental,
    required this.lane,
  });
}

class SourceCandidate {
  final String id;
  final String name;
  final String url;
  final String lane;
  final int maxConns;
  final int priority;
  final bool experimental;

  const SourceCandidate({
    required this.id,
    required this.name,
    required this.url,
    required this.lane,
    required this.maxConns,
    required this.priority,
    required this.experimental,
  });
}

class SourceProbe {
  final String id;
  final String name;
  final String url;
  final String lane;
  ProbeStatus status;
  final int? httpStatus;
  bool supportsRange;
  final int? totalSize;
  final String? contentType;
  final String? etag;
  final int latencyMs;
  final int speedBps;
  final String? firstHash;
  bool? identityOk;
  double score;
  final int maxConns;
  String? error;
  final bool experimental;

  SourceProbe({
    required this.id,
    required this.name,
    required this.url,
    required this.lane,
    required this.status,
    this.httpStatus,
    required this.supportsRange,
    this.totalSize,
    this.contentType,
    this.etag,
    required this.latencyMs,
    required this.speedBps,
    this.firstHash,
    this.identityOk,
    required this.score,
    required this.maxConns,
    this.error,
    required this.experimental,
  });

  bool get usable => status != ProbeStatus.failed && (identityOk ?? true);

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'url': url,
    'lane': lane,
    'status': status.name,
    'httpStatus': httpStatus,
    'supportsRange': supportsRange,
    'totalSize': totalSize,
    'contentType': contentType,
    'etag': etag,
    'latencyMs': latencyMs,
    'speedBps': speedBps,
    'firstHash': firstHash,
    'identityOk': identityOk,
    'score': score,
    'maxConns': maxConns,
    'error': error,
    'experimental': experimental,
  };

  factory SourceProbe.fromJson(Map<String, dynamic> json) => SourceProbe(
    id: json['id'] as String? ?? '',
    name: json['name'] as String? ?? '',
    url: json['url'] as String? ?? '',
    lane: json['lane'] as String? ?? '',
    status: ProbeStatus.values.firstWhere(
      (s) => s.name == json['status'],
      orElse: () => ProbeStatus.failed,
    ),
    httpStatus: json['httpStatus'] as int?,
    supportsRange: json['supportsRange'] as bool? ?? false,
    totalSize: json['totalSize'] as int?,
    contentType: json['contentType'] as String?,
    etag: json['etag'] as String?,
    latencyMs: json['latencyMs'] as int? ?? 0,
    speedBps: json['speedBps'] as int? ?? 0,
    firstHash: json['firstHash'] as String?,
    identityOk: json['identityOk'] as bool?,
    score: (json['score'] as num?)?.toDouble() ?? 0.0,
    maxConns: json['maxConns'] as int? ?? 4,
    error: json['error'] as String?,
    experimental: json['experimental'] as bool? ?? false,
  );
}

class SiteAllocation {
  final String id;
  final String name;
  final String url;
  final String lane;
  final int connections;
  final double score;
  final int speedBps;
  final int maxConns;

  const SiteAllocation({
    required this.id,
    required this.name,
    required this.url,
    required this.lane,
    required this.connections,
    required this.score,
    required this.speedBps,
    required this.maxConns,
  });

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'url': url,
    'lane': lane,
    'connections': connections,
    'score': score,
    'speedBps': speedBps,
    'maxConns': maxConns,
  };

  factory SiteAllocation.fromJson(Map<String, dynamic> json) => SiteAllocation(
    id: json['id'] as String? ?? '',
    name: json['name'] as String? ?? '',
    url: json['url'] as String? ?? '',
    lane: json['lane'] as String? ?? '',
    connections: json['connections'] as int? ?? 1,
    score: (json['score'] as num?)?.toDouble() ?? 0.0,
    speedBps: json['speedBps'] as int? ?? 0,
    maxConns: json['maxConns'] as int? ?? 4,
  );
}

class ThreadPlan {
  final int totalConnections;
  final int chunkSize;
  final int chunkCount;
  final List<SiteAllocation> sites;
  final bool singleStream;
  final String reason;

  const ThreadPlan({
    required this.totalConnections,
    required this.chunkSize,
    required this.chunkCount,
    required this.sites,
    required this.singleStream,
    required this.reason,
  });

  Map<String, dynamic> toJson() => {
    'totalConnections': totalConnections,
    'chunkSize': chunkSize,
    'chunkCount': chunkCount,
    'sites': sites.map((s) => s.toJson()).toList(),
    'singleStream': singleStream,
    'reason': reason,
  };

  factory ThreadPlan.fromJson(Map<String, dynamic> json) => ThreadPlan(
    totalConnections: json['totalConnections'] as int? ?? 0,
    chunkSize: json['chunkSize'] as int? ?? 0,
    chunkCount: json['chunkCount'] as int? ?? 0,
    sites: (json['sites'] as List<dynamic>? ?? [])
        .map((e) => SiteAllocation.fromJson(e as Map<String, dynamic>))
        .toList(),
    singleStream: json['singleStream'] as bool? ?? false,
    reason: json['reason'] as String? ?? '',
  );
}

class ProbeReport {
  final ParsedUrl parsed;
  final List<SourceProbe> sources;
  final int testedCount;
  final int usableCount;
  final int rangeCount;
  final int? totalSize;
  final String? baselineHash;
  final ThreadPlan plan;
  final String? expectedSha256;
  final int probedMs;

  const ProbeReport({
    required this.parsed,
    required this.sources,
    required this.testedCount,
    required this.usableCount,
    required this.rangeCount,
    required this.totalSize,
    required this.baselineHash,
    required this.plan,
    required this.expectedSha256,
    required this.probedMs,
  });

  Map<String, dynamic> toJson() => {
    'parsed': parsed.toJson(),
    'sources': sources.map((s) => s.toJson()).toList(),
    'testedCount': testedCount,
    'usableCount': usableCount,
    'rangeCount': rangeCount,
    'totalSize': totalSize,
    'baselineHash': baselineHash,
    'plan': plan.toJson(),
    'expectedSha256': expectedSha256,
    'probedMs': probedMs,
  };

  factory ProbeReport.fromJson(Map<String, dynamic> json) => ProbeReport(
    parsed: ParsedUrl.fromJson(json['parsed'] as Map<String, dynamic>),
    sources: (json['sources'] as List<dynamic>? ?? [])
        .map((e) => SourceProbe.fromJson(e as Map<String, dynamic>))
        .toList(),
    testedCount: json['testedCount'] as int? ?? 0,
    usableCount: json['usableCount'] as int? ?? 0,
    rangeCount: json['rangeCount'] as int? ?? 0,
    totalSize: json['totalSize'] as int?,
    baselineHash: json['baselineHash'] as String?,
    plan: ThreadPlan.fromJson(json['plan'] as Map<String, dynamic>? ?? {}),
    expectedSha256: json['expectedSha256'] as String?,
    probedMs: json['probedMs'] as int? ?? 0,
  );
}

class SiteProgress {
  final String id;
  final String name;
  final String lane;
  final int connections;
  int speedBps;
  int bytes;
  int errors;
  bool disabled;

  SiteProgress({
    required this.id,
    required this.name,
    required this.lane,
    required this.connections,
    this.speedBps = 0,
    this.bytes = 0,
    this.errors = 0,
    this.disabled = false,
  });

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'lane': lane,
    'connections': connections,
    'speedBps': speedBps,
    'bytes': bytes,
    'errors': errors,
    'disabled': disabled,
  };
}

class DownloadSnapshot {
  final String taskId;
  final DownloadPhase phase;
  final String filename;
  final String destPath;
  final int downloaded;
  final int total;
  final int speedBps;
  final int? etaSecs;
  final int elapsedMs;
  final List<SiteProgress> sites;
  final List<int> chunkMap;
  final int chunkSize;
  final String? sha256;
  final String? error;
  final String? savedUri;
  final double progress;

  /// 是否已与 GitHub 官方 digest 比对通过（仅 Release 资产可能为 true）。
  final bool shaVerified;

  const DownloadSnapshot({
    required this.taskId,
    required this.phase,
    required this.filename,
    required this.destPath,
    required this.downloaded,
    required this.total,
    required this.speedBps,
    required this.etaSecs,
    required this.elapsedMs,
    required this.sites,
    required this.chunkMap,
    required this.chunkSize,
    required this.sha256,
    required this.error,
    required this.savedUri,
    required this.progress,
    this.shaVerified = false,
  });

  DownloadSnapshot copyWith({
    DownloadPhase? phase,
    String? destPath,
    int? downloaded,
    int? total,
    int? speedBps,
    int? etaSecs,
    int? elapsedMs,
    List<SiteProgress>? sites,
    List<int>? chunkMap,
    int? chunkSize,
    String? sha256,
    String? error,
    String? savedUri,
    double? progress,
    bool? shaVerified,
  }) {
    return DownloadSnapshot(
      taskId: taskId,
      phase: phase ?? this.phase,
      filename: filename,
      destPath: destPath ?? this.destPath,
      downloaded: downloaded ?? this.downloaded,
      total: total ?? this.total,
      speedBps: speedBps ?? this.speedBps,
      etaSecs: etaSecs ?? this.etaSecs,
      elapsedMs: elapsedMs ?? this.elapsedMs,
      sites: sites ?? this.sites,
      chunkMap: chunkMap ?? this.chunkMap,
      chunkSize: chunkSize ?? this.chunkSize,
      sha256: sha256 ?? this.sha256,
      error: error ?? this.error,
      savedUri: savedUri ?? this.savedUri,
      progress: progress ?? this.progress,
      shaVerified: shaVerified ?? this.shaVerified,
    );
  }
}

/// 留有断点续传状态的未完成任务，应用重启后可继续下载。
class IncompleteTask {
  final String url;
  final String destPath;
  final String filename;
  final int total;
  final int downloaded;
  final int chunkCount;
  final int completedChunks;

  const IncompleteTask({
    required this.url,
    required this.destPath,
    required this.filename,
    required this.total,
    required this.downloaded,
    required this.chunkCount,
    required this.completedChunks,
  });

  double get progress =>
      total > 0 ? (downloaded / total).clamp(0.0, 1.0).toDouble() : 0.0;
}

class HistoryEntry {
  final String taskId;
  final String filename;
  final String url;
  final String destPath;
  final String? savedUri;
  final String? folderUri;
  final int total;
  final int downloaded;
  final int speedBps;
  final String? sha256;
  final String status;
  final DateTime createdAt;
  final DateTime? finishedAt;
  final String? error;

  const HistoryEntry({
    required this.taskId,
    required this.filename,
    required this.url,
    required this.destPath,
    this.savedUri,
    this.folderUri,
    required this.total,
    required this.downloaded,
    required this.speedBps,
    this.sha256,
    required this.status,
    required this.createdAt,
    this.finishedAt,
    this.error,
  });

  Map<String, dynamic> toJson() => {
    'taskId': taskId,
    'filename': filename,
    'url': url,
    'destPath': destPath,
    'savedUri': savedUri,
    'folderUri': folderUri,
    'total': total,
    'downloaded': downloaded,
    'speedBps': speedBps,
    'sha256': sha256,
    'status': status,
    'createdAt': createdAt.toIso8601String(),
    'finishedAt': finishedAt?.toIso8601String(),
    'error': error,
  };

  factory HistoryEntry.fromJson(Map<String, dynamic> json) => HistoryEntry(
    taskId: json['taskId'] as String? ?? '',
    filename: json['filename'] as String? ?? '',
    url: json['url'] as String? ?? '',
    destPath: json['destPath'] as String? ?? '',
    savedUri: json['savedUri'] as String?,
    folderUri: json['folderUri'] as String?,
    total: json['total'] as int? ?? 0,
    downloaded: json['downloaded'] as int? ?? 0,
    speedBps: json['speedBps'] as int? ?? 0,
    sha256: json['sha256'] as String?,
    status: json['status'] as String? ?? 'completed',
    createdAt:
        DateTime.tryParse(json['createdAt'] as String? ?? '') ?? DateTime.now(),
    finishedAt: json['finishedAt'] == null
        ? null
        : DateTime.tryParse(json['finishedAt'] as String),
    error: json['error'] as String?,
  );
}

class AppSettings {
  int maxConnections;
  String theme;
  String? downloadDir;
  String? androidTreeUri;
  String? androidTreeName;
  List<String> disabledMirrors;
  bool deepProbeAll;
  bool verifySha;
  bool autoSaveToSelectedFolder;

  /// 用户选择「跳过这个版本」时记下的版本号。
  ///
  /// 只记一个版本：跳过了 2.6.0，等 2.7.0 发布时仍然会提示。
  /// 不做「永远不再检查」——那样用户会一直停留在旧版本而毫不知情。
  String? skippedVersion;

  /// 上次成功检查到线上版本的时间（ISO 8601），用于设置页显示。
  String? lastUpdateCheck;

  /// 用户自己填写的加速（中转）服务器地址，例如 `https://relay.example.com`。
  ///
  /// 默认 null，也就是**不预置任何地址**：应用不自带服务器，仓库里也没有。
  /// 没填时所有中转相关功能都走「未配置」分支——不发请求、不报错、
  /// 不影响下载与 hosts 方案。
  String? relayBaseUrl;

  AppSettings({
    this.maxConnections = 32,
    this.theme = 'system',
    this.downloadDir,
    this.androidTreeUri,
    this.androidTreeName,
    this.disabledMirrors = const [],
    this.deepProbeAll = false,
    this.verifySha = true,
    this.autoSaveToSelectedFolder = true,
    this.skippedVersion,
    this.lastUpdateCheck,
    this.relayBaseUrl,
  });

  Map<String, dynamic> toJson() => {
    'maxConnections': maxConnections,
    'theme': theme,
    'downloadDir': downloadDir,
    'androidTreeUri': androidTreeUri,
    'androidTreeName': androidTreeName,
    'disabledMirrors': disabledMirrors,
    'deepProbeAll': deepProbeAll,
    'verifySha': verifySha,
    'autoSaveToSelectedFolder': autoSaveToSelectedFolder,
    'skippedVersion': skippedVersion,
    'lastUpdateCheck': lastUpdateCheck,
    'relayBaseUrl': relayBaseUrl,
  };

  factory AppSettings.fromJson(Map<String, dynamic> json) => AppSettings(
    maxConnections: json['maxConnections'] as int? ?? 32,
    theme: json['theme'] as String? ?? 'system',
    downloadDir: json['downloadDir'] as String?,
    androidTreeUri: json['androidTreeUri'] as String?,
    androidTreeName: json['androidTreeName'] as String?,
    disabledMirrors: (json['disabledMirrors'] as List<dynamic>? ?? [])
        .map((e) => e.toString())
        .toList(),
    deepProbeAll: json['deepProbeAll'] as bool? ?? false,
    verifySha: json['verifySha'] as bool? ?? true,
    autoSaveToSelectedFolder: json['autoSaveToSelectedFolder'] as bool? ?? true,
    skippedVersion: json['skippedVersion'] as String?,
    lastUpdateCheck: json['lastUpdateCheck'] as String?,
    // 老版本存下来的 JSON 里没有这个键：读成 null 就是「未配置」。
    relayBaseUrl: json['relayBaseUrl'] as String?,
  );
}
