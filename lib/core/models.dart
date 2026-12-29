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

  /// 任意站点的单个文件直链（通用下载）。
  ///
  /// 与 [raw] 的区别在「归属」而不在「形态」：
  /// * [raw] 是 **GitHub 专用**的，含义是「raw.githubusercontent.com 上的
  ///   文件」，因此可以套 jsDelivr / raw 域名替换 / ghproxy 前缀这一整套
  ///   GitHub 镜像规则（见 `mirrors.dart` 的 `_rawOnly`）；
  /// * [generic] 是 **站点无关**的：我们只知道「这是一条 http(s) 直链，
  ///   指向一个文件」，不知道也不该假设它背后是哪个站点，所以不能套用
  ///   任何 GitHub 镜像的 URL 拼接规则（拼出来必然是无效地址）。
  ///
  /// 一个链接永远不会同时是 raw 和 generic：能认出 GitHub 就还是 [raw]，
  /// 只有在适配器认不出来时才兜底成 generic。
  generic,

  /// GitHub 用户 / 组织主页：本身不可下载，要先列出该账号的仓库，
  /// 再从某个仓库的稳定版 / 预览版里选文件。
  ///
  /// 与 [archive] 的区别在于「几层选择」：仓库链接最多两层（快照 /
  /// Release 资产），用户页是三层（仓库 → 版本 → 资产）。因此它的
  /// [ParsedUrl.choice] 即使非空也**不代表可以下载**，UI 必须继续往下走。
  githubUser,
}

/// 首段一致性校验使用的固定前缀长度（64KB）。
///
/// 为什么固定长度而不是「哈希整个探测样本」：不同来源的样本长度可能并不
/// 一样——IP 源固定取 64KB，镜像源按设置取 128KB / 512KB，候选池补测
/// 可能取更小。哈希整个样本时，同一份内容的两个源会因为样本长度不同而
/// 算出完全不同的哈希，于是好源被误判成「内容不一致」而隔离掉。
///
/// 固定前缀之后，只要样本长度不小于前缀长度，哈希就一定可比。
const int kIdentityPrefixBytes = 64 * 1024;

/// 链接所属站点。
enum SiteKind {
  github,

  huggingFace,

  /// 非 GitHub / Hugging Face 的站点。
  ///
  /// 只表示「不是我们内置适配器的两家」，不表示「http(s)」，也不表示
  /// 「认不出来」。和 [UrlKind.generic] 配对出现：通用直链的站点就是它。
  /// 单独存在的意义是让 UI / 探测层有一个明确的判据去做「不要套 GitHub
  /// 镜像」这类决策，而不必去字符串比对 url。
  other,
}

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

/// Release 的版本通道。
///
/// GitHub 用一个 `prerelease` 布尔量区分稳定版与预览版，但两者是
/// **并列**的两条「最新」，不是「新旧」关系：一个仓库完全可以既有
/// 最新稳定版、又有更新的预览版。所以解析结果里要分别给出，不能
/// 只挑一个。
enum ReleaseChannel {
  /// 稳定版（`prerelease == false`）。
  stable,

  /// 预览版（`prerelease == true`）：alpha / beta / rc / nightly 之类。
  preview;

  String get label => switch (this) {
    ReleaseChannel.stable => '稳定版',
    ReleaseChannel.preview => '预览版',
  };
}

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

  /// 分组标题，用于「用户页 → 多个仓库」这种两层清单。
  ///
  /// 非 null 时这一行是**仓库标题**（可展开/收起），它本身不可下载；
  /// 同一 [group] 的子项挂在它下面。为 null 表示普通候选或不属于任何组。
  ///
  /// 为什么复用 [ParseChoice] 而不新建树形模型：这个清单是要被序列化
  /// 进历史记录的（见 [ParsedUrl.toJson]），扁平列表加一个分组键比
  /// 嵌套结构更容易保持向后兼容。
  final String? group;

  /// 该候选属于哪个版本通道；null 表示与版本无关（例如仓库快照）。
  ///
  /// 用来把「最新稳定版」与「最新预览版」分开呈现。GitHub 的
  /// `prerelease` 标志直接映射到这里。
  final ReleaseChannel? channel;

  /// GitHub 资产 ID 与更新时间；仅用于识别同 tag 下的资产替换。
  final String? releaseAssetId;
  final DateTime? releaseUpdatedAt;

  /// 已构造好的资产身份（可包含 ID 与更新时间）。
  final String? releaseAssetIdentity;

  const ParseChoice({
    required this.resourceKind,
    required this.label,
    required this.subtitle,
    required this.url,
    this.size,
    this.detail,
    this.sha256,
    this.isNotice = false,
    this.group,
    this.channel,
    this.releaseAssetId,
    this.releaseUpdatedAt,
    this.releaseAssetIdentity,
  });

  /// 是否可下载。
  bool get selectable => !isNotice;

  /// 是否是一个分组的标题行（不可下载，只负责把子项归拢起来）。
  bool get isGroupHeader => isNotice && group != null && url.isEmpty;
}

enum DownloadPhase {
  preparing,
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

  /// 用户粘的是某个具体 Release 页面（`/releases/tag/v1.2.3`）时的 tag。
  ///
  /// 有值时列资产要拉**这个 tag**，而不是「latest」：用户点开的是哪一版，
  /// 就该看到哪一版的文件。为 null 表示没指定，按最新 Release 处理。
  final String? releaseTag;

  /// 同 tag 下资产被替换时用于让旧断点失效；未知时保持 null。
  final String? releaseAssetIdentity;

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
    this.releaseTag,
    this.releaseAssetIdentity,
  });

  /// 用于断点身份比较的 Release 标识；资产 ID/更新时间优先于 tag。
  String? get releaseResumeIdentity {
    final asset = releaseAssetIdentity;
    if (asset != null && asset.isNotEmpty) {
      return '${releaseTag ?? ''}|$asset';
    }
    return releaseTag;
  }

  /// 是否需要用户在下载前做一次选择（决定 UI 是否弹面板）。
  bool get needsUserChoice => choice != null && choice!.isNotEmpty;

  /// 可以真正下载的候选；纯提示项不算。
  List<ParseChoice> get downloadableChoices =>
      (choice ?? const []).where((c) => c.selectable).toList();

  /// 这个链接是否根本没有直接可下的内容（例如 HF 仓库根链接）。
  ///
  /// 为 true 时 [normalized] 不是文件地址，不能直接 probe / 下载。
  bool get requiresSelectionBeforeDownload =>
      kind == UrlKind.hfRepo || kind == UrlKind.githubUser;

  /// 候选列表需要联网才能得到。
  ///
  /// 解析层不联网，所以仓库 / Release 页面 / HF 仓库这类链接解析完
  /// 只有一个「待拉取」的标记，真正的文件清单要由 UI（或 CLI）调用
  /// `remote_choices.dart` 去取。取回来之前 [choice] 里只有本地就能
  /// 确定的项（仓库快照）和提示行。
  ///
  /// 判断依据是「解析层有没有产出选择意图」，而不是「是不是 archive」：
  /// 用户直接粘 `/archive/main.zip` 时也属于 archive，但那是一个明确的
  /// 单文件，不该为此多打一次 API。
  bool get remoteChoicesPending =>
      (kind == UrlKind.archive && (choice?.isNotEmpty ?? false)) ||
      kind == UrlKind.githubUser ||
      requiresSelectionBeforeDownload;

  /// 这个结果本身是不是「还要再选一层」的中间态（用户页 → 仓库 → 资产）。
  ///
  /// UI 用它决定「选完之后要不要接着弹下一个面板」。普通仓库链接只需
  /// 一次选择，用户页需要两次；不区分的话，用户选完仓库就会被当成
  /// 已经选好，最后悄悄下了一个仓库快照。
  ///
  /// 判据就是「选出来的东西仍然是仓库」：用户页选项的资源类型是
  /// [UrlKind.archive]，选中后得到的是一个**新的带 choice 的仓库结果**，
  /// 调用方据此再走一轮即可，不需要额外的标志位。
  bool get chainSelection => kind == UrlKind.githubUser;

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
    String? releaseTag,
    String? releaseAssetIdentity,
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
      releaseTag: releaseTag ?? this.releaseTag,
      releaseAssetIdentity: releaseAssetIdentity ?? this.releaseAssetIdentity,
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
            'group': c.group,
            'channel': c.channel?.name,
            'releaseAssetId': c.releaseAssetId,
            'releaseUpdatedAt': c.releaseUpdatedAt?.toIso8601String(),
            'releaseAssetIdentity': c.releaseAssetIdentity,
          },
      ],
    'choiceReason': choiceReason,
    'expectedSha256': expectedSha256,
    'releaseTag': releaseTag,
    'releaseAssetIdentity': releaseAssetIdentity,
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
                  // 老历史记录里没有这两个键：读成 null 即为「无分组、
                  // 无版本通道」，与加字段之前的行为一致。
                  group: entry['group'] as String?,
                  channel: entry['channel'] == null
                      ? null
                      : ReleaseChannel.values.firstWhere(
                          (c) => c.name == entry['channel'],
                          orElse: () => ReleaseChannel.stable,
                        ),
                  releaseAssetId: entry['releaseAssetId']?.toString(),
                  releaseUpdatedAt: DateTime.tryParse(
                    entry['releaseUpdatedAt'] as String? ?? '',
                  ),
                  releaseAssetIdentity:
                      entry['releaseAssetIdentity'] as String?,
                ),
          ],
    choiceReason: json['choiceReason'] as String?,
    expectedSha256: json['expectedSha256'] as String?,
    releaseTag: json['releaseTag'] as String?,
    releaseAssetIdentity: json['releaseAssetIdentity'] as String?,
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

/// 候选池里的一个下载源。
///
/// 候选池回答的是「开局没用上的源，等会儿能不能顶上」这个问题。
/// 它有两种状态：
///
///   * [probe] 非空：探测阶段已经测过，首段哈希也与基准源比对通过，
///     可以**立刻**启用，不需要额外的网络往返——这是最理想的候选；
///   * [probe] 为空：长尾 / 实验源，探测阶段根本没测过，属于「储备」。
///     需要时先补测一次，通过校验才能启用。
///
/// 两种状态都要过首段哈希校验这道铁律：把错误页或旧版本拼进结果，
/// 比慢更糟。
class PoolCandidate {
  final String id;
  final String name;
  final String url;
  final String lane;
  final int maxConns;
  final int priority;
  final bool experimental;

  /// 已探测的结果。为 null 表示这个源还没测过（储备状态）。
  final SourceProbe? probe;

  const PoolCandidate({
    required this.id,
    required this.name,
    required this.url,
    required this.lane,
    required this.maxConns,
    required this.priority,
    required this.experimental,
    this.probe,
  });

  /// 是否已经具备启用条件：测过了，且首段哈希与基准源一致。
  bool get ready {
    final result = probe;
    if (result == null) return false;
    if (result.status == ProbeStatus.failed) return false;
    return result.identityOk == true;
  }

  /// 还原成探测层的候选描述，供按需补测使用。
  SourceCandidate toCandidate() => SourceCandidate(
    id: id,
    name: name,
    url: url,
    lane: lane,
    maxConns: maxConns,
    priority: priority,
    experimental: experimental,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'url': url,
    'lane': lane,
    'maxConns': maxConns,
    'priority': priority,
    'experimental': experimental,
    'probe': probe?.toJson(),
  };

  factory PoolCandidate.fromJson(Map<String, dynamic> json) => PoolCandidate(
    id: json['id'] as String? ?? '',
    name: json['name'] as String? ?? '',
    url: json['url'] as String? ?? '',
    lane: json['lane'] as String? ?? '',
    maxConns: json['maxConns'] as int? ?? 4,
    priority: json['priority'] as int? ?? 100,
    experimental: json['experimental'] as bool? ?? false,
    probe: json['probe'] == null
        ? null
        : SourceProbe.fromJson(json['probe'] as Map<String, dynamic>),
  );
}

/// 候选池：开局没被选中、但下载过程中可能顶上的备用下载源。
///
/// 三段划分对应三种不同的处置：
///
///   * [ready]：已测且已校验，坏了直接换一个，不用等网络；
///   * [standby]：还没测过的长尾 / 实验源，需要时补测再决定；
///   * [rejected]：测过但失败或与基准源不一致，永远不再启用。
class CandidatePool {
  /// 已探测且通过一致性校验，可立即启用。
  final List<PoolCandidate> ready;

  /// 未探测的长尾 / 实验源，需要时按需补测。
  final List<PoolCandidate> standby;

  /// 探测失败或与基准源不一致，不再考虑。
  final List<PoolCandidate> rejected;

  const CandidatePool({
    this.ready = const [],
    this.standby = const [],
    this.rejected = const [],
  });

  /// 池子里还有没有值得一试的源。
  bool get isEmpty => ready.isEmpty && standby.isEmpty;

  /// 可用候选总数（不含已否决的）。
  int get size => ready.length + standby.length;

  Map<String, dynamic> toJson() => {
    'ready': ready.map((c) => c.toJson()).toList(),
    'standby': standby.map((c) => c.toJson()).toList(),
    'rejected': rejected.map((c) => c.toJson()).toList(),
  };

  factory CandidatePool.fromJson(Map<String, dynamic> json) => CandidatePool(
    ready: (json['ready'] as List<dynamic>? ?? [])
        .map((e) => PoolCandidate.fromJson(e as Map<String, dynamic>))
        .toList(),
    standby: (json['standby'] as List<dynamic>? ?? [])
        .map((e) => PoolCandidate.fromJson(e as Map<String, dynamic>))
        .toList(),
    rejected: (json['rejected'] as List<dynamic>? ?? [])
        .map((e) => PoolCandidate.fromJson(e as Map<String, dynamic>))
        .toList(),
  );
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
  final String? lastModified;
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
    this.lastModified,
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
    'lastModified': lastModified,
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
    lastModified: json['lastModified'] as String?,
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

  /// 探测阶段的响应耗时；用于初始化超时策略，后续由真实样本更新。
  final int latencyMs;

  const SiteAllocation({
    required this.id,
    required this.name,
    required this.url,
    required this.lane,
    required this.connections,
    required this.score,
    required this.speedBps,
    required this.maxConns,
    this.latencyMs = 120,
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
    'latencyMs': latencyMs,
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
    latencyMs: json['latencyMs'] as int? ?? 120,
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

  /// 候选池：开局没被选中、但下载过程中可以顶上来的备用源。
  ///
  /// 为什么单独存而不是让下载器自己再算一遍：探测阶段的信息（首段哈希
  /// 校验结果、实测速度）在这里是最完整的，等下载开始再重新推导只会
  /// 得到「哪些源没被选中」这个更弱的信息——校验结论就丢了。
  final CandidatePool pool;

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
    this.pool = const CandidatePool(),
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
    'pool': pool.toJson(),
  };

  ProbeReport copyWith({String? expectedSha256}) => ProbeReport(
    parsed: parsed,
    sources: sources,
    testedCount: testedCount,
    usableCount: usableCount,
    rangeCount: rangeCount,
    totalSize: totalSize,
    baselineHash: baselineHash,
    plan: plan,
    expectedSha256: expectedSha256 ?? this.expectedSha256,
    probedMs: probedMs,
    pool: pool,
  );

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
    pool: json['pool'] == null
        ? const CandidatePool()
        : CandidatePool.fromJson(json['pool'] as Map<String, dynamic>),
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

  /// 是否由候选池在下载过程中启用（不是开局的计划里就有的源）。
  final bool promoted;

  /// 还在跑，但被降权：实测速度落后于其它源，只分到少量连接。
  final bool throttled;

  SiteProgress({
    required this.id,
    required this.name,
    required this.lane,
    required this.connections,
    this.speedBps = 0,
    this.bytes = 0,
    this.errors = 0,
    this.disabled = false,
    this.promoted = false,
    this.throttled = false,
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
    'promoted': promoted,
    'throttled': throttled,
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

  /// 候选池里「已测好、随时能顶上」的源数量。
  final int poolReady;

  /// 候选池里「还没测、需要时再补测」的储备源数量。
  final int poolStandby;

  /// 本次下载过程中由候选池顶上来过的源数量。
  final int promotedSites;

  /// 是否检测到「整体网络变慢」（所有源同时掉速，而不是某个源慢）。
  ///
  /// 这时正确反应是换源 / 加备用源，而不是逐源降权——后者只会更慢。
  final bool globalDegraded;

  /// 本次下载已经发起过多少次「重复下载」（抢占）。
  ///
  /// 抢占是慢源的兜底：持有者长时间不传数据时，另一条连接把剩下那段
  /// 重新拉一遍，谁先下完算谁的。这个计数让「抢占到底有没有出手」
  /// 可观测——不靠猜，也不用去数重复的 HTTP 请求。
  final int stealRuns;

  /// 恢复版本无法完全确认等非致命提示；与失败错误分开显示。
  final String? notice;

  /// 校验阶段已读取的字节和总字节；非校验阶段为 null。
  final int? verifiedBytes;
  final int? verifyTotalBytes;
  final int? verifySpeedBps;
  final int? verifyEtaSecs;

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
    this.globalDegraded = false,
    this.poolReady = 0,
    this.poolStandby = 0,
    this.promotedSites = 0,
    this.stealRuns = 0,
    this.notice,
    this.verifiedBytes,
    this.verifyTotalBytes,
    this.verifySpeedBps,
    this.verifyEtaSecs,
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
    bool? globalDegraded,
    int? poolReady,
    int? poolStandby,
    int? promotedSites,
    int? stealRuns,
    String? notice,
    int? verifiedBytes,
    int? verifyTotalBytes,
    int? verifySpeedBps,
    int? verifyEtaSecs,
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
      globalDegraded: globalDegraded ?? this.globalDegraded,
      poolReady: poolReady ?? this.poolReady,
      poolStandby: poolStandby ?? this.poolStandby,
      promotedSites: promotedSites ?? this.promotedSites,
      stealRuns: stealRuns ?? this.stealRuns,
      notice: notice ?? this.notice,
      verifiedBytes: verifiedBytes ?? this.verifiedBytes,
      verifyTotalBytes: verifyTotalBytes ?? this.verifyTotalBytes,
      verifySpeedBps: verifySpeedBps ?? this.verifySpeedBps,
      verifyEtaSecs: verifyEtaSecs ?? this.verifyEtaSecs,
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

  /// 完整文件仍在应用内部目录，只差复制到用户选择的 SAF 文件夹。
  final bool copyPending;

  /// SHA 不匹配时被重命名隔离的问题文件；不得作为正常完成文件打开。
  final String? isolatedPath;

  /// 不含 URL、请求头或本地授权 URI 的轻量运行指标。
  final Map<String, Object?> metrics;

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
    this.copyPending = false,
    this.isolatedPath,
    this.metrics = const {},
  });

  HistoryEntry copyWith({
    String? destPath,
    String? savedUri,
    String? folderUri,
    String? error,
    bool clearError = false,
    bool? copyPending,
    String? isolatedPath,
  }) => HistoryEntry(
    taskId: taskId,
    filename: filename,
    url: url,
    destPath: destPath ?? this.destPath,
    savedUri: savedUri ?? this.savedUri,
    folderUri: folderUri ?? this.folderUri,
    total: total,
    downloaded: downloaded,
    speedBps: speedBps,
    sha256: sha256,
    status: status,
    createdAt: createdAt,
    finishedAt: finishedAt,
    error: clearError ? null : (error ?? this.error),
    copyPending: copyPending ?? this.copyPending,
    isolatedPath: isolatedPath ?? this.isolatedPath,
    metrics: metrics,
  );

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
    'copyPending': copyPending,
    'isolatedPath': isolatedPath,
    'metrics': metrics,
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
    copyPending: json['copyPending'] as bool? ?? false,
    isolatedPath: json['isolatedPath'] as String?,
    metrics: _safeHistoryMetrics(json['metrics']),
  );
}

const Set<String> _historyMetricKeys = {
  'networkBytes',
  'duplicateBytes',
  'writeWaitMs',
  'writeDepth',
  'retryCount',
  'sourceSwitchCount',
  'rangeRequests',
  'hashVerifyMs',
  'storageIssue',
  'sourceIds',
  'prepareMs',
  'firstSourceMs',
  'planReadyMs',
  'firstFileRequestMs',
  'resumedBytes',
  'tailMs',
  'tailReached',
  'adaptiveDecisions',
};

Map<String, Object?> _safeHistoryMetrics(Object? raw) {
  if (raw is! Map) return const {};
  final result = <String, Object?>{};
  for (final key in _historyMetricKeys) {
    final value = raw[key];
    if (value is num || value is bool || value is String || value == null) {
      result[key] = value;
    } else if (value is List && key == 'sourceIds') {
      result[key] = value.whereType<String>().take(16).toList();
    }
  }
  return result;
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

  /// 仅在 Wi‑Fi/以太网等非计费网络自动恢复未完成任务。
  bool autoResumeUnmeteredOnly;

  /// 移动数据下载超过阈值前要求确认；0 表示每次都确认。
  bool confirmMobileDataDownload;
  int mobileDataConfirmThresholdMb;

  /// 同时运行的下载任务数；所有任务共享总连接预算。
  int maxConcurrentTasks;

  /// 连续添加 Release 资产后是否自动跳到传输页。
  bool openTransferAfterAdd;

  /// 关闭窗口时的保护提示；首次高风险关闭仍需用户明确选择。
  bool confirmCloseWithActiveTasks;

  /// 减少装饰动画，尊重系统无障碍设置。
  bool reduceMotion;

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

  /// 直连 api.github.com 失败时，是否允许自动改走公开转发节点。
  ///
  /// 默认 true：有些网络下 api.github.com 完全不可达，而**解析仓库、
  /// 列出 Release 资产**全靠它。关掉这个开关，那些网络里的用户就只能
  /// 拿到仓库快照，看不到任何 Release 文件。
  ///
  /// 之所以给开关：转发意味着把「你查了哪个仓库」这类元数据交给第三方
  /// （**不包括文件内容**，下载字节永远走本地多源路径）。在意这一点的人
  /// 应该有权关掉它，并自行改用 [relayBaseUrl]。
  bool allowGitHubApiProxy;

  /// 可选的 GitHub Token（仅用于直连 api.github.com，提高限流额度并启用
  /// 搜索接口）。留空时匿名访问；Token 不会经第三方代理发送。
  String githubToken;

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
    this.autoResumeUnmeteredOnly = true,
    this.confirmMobileDataDownload = true,
    this.mobileDataConfirmThresholdMb = 100,
    this.maxConcurrentTasks = 2,
    this.openTransferAfterAdd = false,
    this.confirmCloseWithActiveTasks = true,
    this.reduceMotion = false,
    this.skippedVersion,
    this.lastUpdateCheck,
    this.relayBaseUrl,
    this.allowGitHubApiProxy = true,
    this.githubToken = '',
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
    'autoResumeUnmeteredOnly': autoResumeUnmeteredOnly,
    'confirmMobileDataDownload': confirmMobileDataDownload,
    'mobileDataConfirmThresholdMb': mobileDataConfirmThresholdMb,
    'maxConcurrentTasks': maxConcurrentTasks,
    'openTransferAfterAdd': openTransferAfterAdd,
    'confirmCloseWithActiveTasks': confirmCloseWithActiveTasks,
    'reduceMotion': reduceMotion,
    'skippedVersion': skippedVersion,
    'lastUpdateCheck': lastUpdateCheck,
    'relayBaseUrl': relayBaseUrl,
    'allowGitHubApiProxy': allowGitHubApiProxy,
    'githubToken': githubToken,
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
    autoResumeUnmeteredOnly: json['autoResumeUnmeteredOnly'] as bool? ?? true,
    confirmMobileDataDownload:
        json['confirmMobileDataDownload'] as bool? ?? true,
    mobileDataConfirmThresholdMb:
        (json['mobileDataConfirmThresholdMb'] as num?)?.toInt() ?? 100,
    maxConcurrentTasks:
        (json['maxConcurrentTasks'] as num?)?.clamp(1, 3).toInt() ?? 2,
    openTransferAfterAdd: json['openTransferAfterAdd'] as bool? ?? false,
    confirmCloseWithActiveTasks:
        json['confirmCloseWithActiveTasks'] as bool? ?? true,
    reduceMotion: json['reduceMotion'] as bool? ?? false,
    skippedVersion: json['skippedVersion'] as String?,
    lastUpdateCheck: json['lastUpdateCheck'] as String?,
    // 老版本存下来的 JSON 里没有这个键：读成 null 就是「未配置」。
    relayBaseUrl: json['relayBaseUrl'] as String?,
    // 老配置没有这个键，默认开启（否则升级上来的用户会突然失去解析能力）。
    allowGitHubApiProxy: json['allowGitHubApiProxy'] as bool? ?? true,
    githubToken: json['githubToken'] as String? ?? '',
  );
}
