/// 「先选再下」的联网部分：按站点把候选列表拉全。
///
/// 分层约定：
/// * `site_parser.dart` 只做纯字符串解析，**不联网**；
/// * 各站点的网络模块（`github_release.dart`、`huggingface.dart`）
///   只管自己那一套 API；
/// * 这个文件是唯一的「把两边拼起来」的地方——UI 与 CLI 都调它，
///   避免每个入口各写一遍 if (github) … else if (hf) …。
///
/// 没有这一步时，仓库链接在面板上只有一条「从最新 Release 选择文件…」
/// 的提示行，用户永远看不到 Release 里到底有什么文件。
library;

import 'dart:io';

import 'github_release.dart';
import 'github_user.dart';
import 'huggingface.dart';
import 'models.dart';

/// 拉取候选时的参数。
class RemoteChoiceOptions {
  /// 单次请求超时。
  final Duration timeout;

  /// HF 文件树最多列多少个文件。
  final int limit;

  /// HF 仓库是否只列模型权重。
  ///
  /// 默认 false：这是个下载器，用户可能就是来拿 `config.json` 或
  /// `tokenizer.json` 的。只列权重等于「文件明明在仓库里，工具说没有」。
  /// 排序已经把权重放在前面（见 `sortHfFiles`），所以全列也不难找。
  final bool modelsOnly;

  /// GitHub API 起点，测试里可以指向本地假服务器。
  final String gitHubApiOrigin;

  /// 显式指定的单个 HF 站点起点（测试注入 / 自建反代）。
  ///
  /// **一旦给出就只用它**，不会回退到公网镜像：显式指定必须精确，
  /// 否则「假服务器失败」会被真实镜像成功掩盖，测试也就测不到想测的东西。
  final String? hfOrigin;

  /// HF 站点的「优先 + 回退链」。
  ///
  /// 为 null 时使用内置的 [kHfOrigins]（官方 → hf-mirror.net → aifasthub.com
  /// → hf-mirror.com）。给值时按顺序尝试，[hfOrigin] 优先于本字段。
  ///
  /// 为什么要链而不是单值：本机到 huggingface.co 直接超时，而反代的
  /// `/api/.../tree/...` 返回完全一致的 JSON。只认一个 origin 就等于
  /// 「官方不通 → 文件树永远拉不到 → 选不了文件」。
  final List<String>? hfOrigins;

  /// 复用的连接（测试注入用）；为 null 时各自新建并关闭。
  final HttpClient? client;

  /// 直连 api.github.com 失败时是否允许改走公开转发节点。
  ///
  /// 对应设置页的开关（[AppSettings.allowGitHubApiProxy]）：有些网络里
  /// api.github.com 完全不可达，不开这个开关就列不出任何 Release。
  final bool allowGitHubApiProxy;

  /// 用户页模式下是否连归档 / fork / 空仓库一起列。
  ///
  /// 默认 false：实测一个含 30 个仓库的组织里 13 个已归档、5 个是 fork，
  /// 全列既占屏幕也占 API 额度（每个都要查一次 Release）。
  final bool allUserRepos;

  const RemoteChoiceOptions({
    this.timeout = const Duration(seconds: 12),
    this.limit = 200,
    this.modelsOnly = false,
    this.gitHubApiOrigin = kGitHubApiOrigin,
    this.hfOrigin,
    this.hfOrigins,
    this.client,
    this.allowGitHubApiProxy = true,
    this.allUserRepos = false,
  });

  /// 本次请求实际要尝试的 HF origin 序列（保序、去重、去尾斜杠）。
  List<String> get resolvedHfOrigins =>
      resolveHfOrigins(origin: hfOrigin, origins: hfOrigins);
}

/// 某个链接的完整候选列表，外加一句「为什么是这些」。
class RemoteChoices {
  /// 可选项（含用于说明的提示行）。
  final List<ParseChoice> choices;

  /// 联网部分的失败原因；成功为 null。
  ///
  /// 失败**不**清空 [choices]：本地就能确定的仓库快照仍然可用，
  /// 面板上应该「能下的照下，不能下的说清楚为什么」。
  final String? error;

  const RemoteChoices({required this.choices, this.error});

  bool get ok => error == null;

  /// 有没有至少一个真正能下载的候选。
  bool get hasSelectable => choices.any((c) => c.selectable);
}

/// 拉取该链接的联网候选。
///
/// 只处理「解析层已经给出意图」的链接：GitHub 仓库 / Release 页面、
/// HF 仓库。其它链接（直链、raw、具体资产）解析阶段就定好了，
/// 直接返回空结果，不浪费一次网络请求。
Future<RemoteChoices> loadRemoteChoices(
  ParsedUrl parsed, {
  RemoteChoiceOptions options = const RemoteChoiceOptions(),
}) async {
  try {
    if (parsed.site == SiteKind.huggingFace) {
      return await _loadHuggingFace(parsed, options);
    }
    // 用户 / 组织主页：先列出它的仓库。这一层**只发一次请求**，
    // 不顺手去查每个仓库的 Release —— 30 个仓库就是 30 次请求，
    // 未认证额度（60/小时）当场打光。仓库的版本等用户点开再查。
    if (parsed.kind == UrlKind.githubUser) {
      return await _loadGitHubUser(parsed, options);
    }
    if (parsed.kind == UrlKind.archive &&
        parsed.owner != null &&
        parsed.repo != null) {
      return await _loadGitHub(parsed, options);
    }
    return const RemoteChoices(choices: []);
  } catch (error) {
    return RemoteChoices(choices: const [], error: '读取文件列表失败：$error');
  }
}

/// 列出用户/组织的仓库，每条仓库一个可下载候选。
///
/// 选中的是一条「仓库」而不是文件：`selectChoice` 会把它重新解析成一个
/// 带 choice 的仓库结果，UI 再弹第二轮让用户挑版本/资产。这条链靠
/// `ParsedUrl.chainSelection` 驱动，缺了它会静默下 HEAD.zip。
Future<RemoteChoices> _loadGitHubUser(
  ParsedUrl parsed,
  RemoteChoiceOptions options,
) async {
  final owner = parsed.owner;
  if (owner == null || owner.isEmpty) {
    return const RemoteChoices(choices: [], error: '缺少用户名');
  }
  final result = await fetchUserRepos(
    owner: owner,
    apiOrigin: options.gitHubApiOrigin,
    timeout: options.timeout,
    allowProxyFallback: options.allowGitHubApiProxy,
    client: options.client,
  );
  if (!result.ok) {
    return RemoteChoices(choices: const [], error: result.error);
  }

  final wanted = options.allUserRepos ? result.repos : result.candidates;
  if (wanted.isEmpty) {
    return RemoteChoices(
      choices: [
        ParseChoice(
          resourceKind: UrlKind.archive,
          label: '$owner 没有可下载的仓库',
          subtitle: result.skipped > 0
              ? '${result.skipped} 个仓库已归档或是 fork，已隐藏'
              : '这个账号下没有公开仓库',
          url: '',
          isNotice: true,
        ),
      ],
    );
  }

  final choices = <ParseChoice>[
    for (final repo in wanted)
      ParseChoice(
        resourceKind: UrlKind.archive,
        label: repo.name,
        subtitle: [
          if (repo.archived) '已归档',
          if (repo.fork) 'fork',
          repo.defaultBranch.isEmpty ? null : '默认分支 ${repo.defaultBranch}',
        ].nonNulls.join(' · '),
        // 指向仓库主页：选中后由 selectChoice 重新解析成完整的仓库结果
        // （带快照与 Release 两个选项），而不是直接给一个快照地址。
        url: 'https://github.com/${repo.fullName}',
        detail: repo.fullName,
        group: owner,
      ),
  ];

  // 过滤掉的仓库要明说：用户看到「这个账号有 30 个仓库，这里只列 16 个」
  // 却不知道为什么，会以为是漏了。
  if (result.skipped > 0 && !options.allUserRepos) {
    choices.add(
      ParseChoice(
        resourceKind: UrlKind.archive,
        label: '已隐藏 ${result.skipped} 个仓库',
        subtitle: '归档、fork 或空仓库不会再有新版本',
        url: '',
        isNotice: true,
        group: owner,
      ),
    );
  }
  return RemoteChoices(choices: choices);
}

Future<RemoteChoices> _loadGitHub(
  ParsedUrl parsed,
  RemoteChoiceOptions options,
) async {
  final owner = parsed.owner!;
  final repo = parsed.repo!;
  // 指定了 tag（用户点的是某一版的页面）就走「只列这一版」，保持原有
  // 语义；没指定才扫两个通道（稳定版 + 预览版）。
  if (parsed.releaseTag != null && parsed.releaseTag!.isNotEmpty) {
    final result = await fetchGitHubRelease(
      owner: owner,
      repo: repo,
      tag: parsed.releaseTag,
      apiOrigin: options.gitHubApiOrigin,
      timeout: options.timeout,
      client: options.client,
    );
    return RemoteChoices(
      choices: result.toChoices(),
      error: result.ok ? null : result.error,
    );
  }
  final channels = await fetchReleaseChannels(
    owner: owner,
    repo: repo,
    apiOrigin: options.gitHubApiOrigin,
    timeout: options.timeout,
    allowProxyFallback: options.allowGitHubApiProxy,
    client: options.client,
  );
  return RemoteChoices(
    choices: channelsToChoices(channels, repo: repo),
    error: channels.error,
  );
}

Future<RemoteChoices> _loadHuggingFace(
  ParsedUrl parsed,
  RemoteChoiceOptions options,
) async {
  final owner = parsed.owner;
  final repo = parsed.repo;
  if (owner == null || repo == null) {
    return const RemoteChoices(choices: [], error: '缺少仓库信息');
  }
  final type = parsed.hfRepoType ?? HfRepoType.model;
  final revision = parsed.gitRef ?? kHfDefaultRevision;
  // 回退链在这里统一展开：fetchHfTree 内部逐个尝试，404 立即收口。
  final origins = options.resolvedHfOrigins;
  final tree = await fetchHfTree(
    owner: owner,
    repo: repo,
    revision: revision,
    type: type,
    origins: origins,
    timeout: options.timeout,
    client: options.client,
  );
  if (!tree.ok) {
    return RemoteChoices(choices: const [], error: tree.error);
  }
  // 候选 URL 的 host 由 buildHfFileChoices 归一成官方 host：多源表是从
  // normalized 的 host 派生的，留镜像 host 会让多源退化成单源。
  final choices = buildHfFileChoices(
    tree: tree,
    owner: owner,
    repo: repo,
    revision: revision,
    type: type,
    origin: tree.origin ?? kHfOrigin,
    limit: options.limit,
    modelsOnly: options.modelsOnly,
  );
  if (choices.isEmpty) {
    return const RemoteChoices(choices: [], error: '该仓库没有可下载的文件');
  }
  return RemoteChoices(choices: choices);
}

/// 把解析结果与联网候选合成一份可直接给面板的 [ParsedUrl]。
///
/// 说明文字也在这里一起拼好，UI 不需要知道「哪些是本地候选、
/// 哪些是刚拉回来的」。
ParsedUrl withRemoteChoices(ParsedUrl parsed, RemoteChoices remote) {
  final all = <ParseChoice>[...parsed.choice ?? const <ParseChoice>[]];
  // 本地那条「从最新 Release 选择文件…」的占位提示已经被真清单
  // 取代了，留着会让人以为还有东西没列出来。
  all.removeWhere((c) => !c.selectable && c.url.isEmpty);
  all.addAll(remote.choices);

  final reason = remote.error == null
      ? parsed.choiceReason
      : [
          if ((parsed.choiceReason ?? '').isNotEmpty) parsed.choiceReason!,
          remote.error,
        ].join('\n');

  return parsed.copyWith(
    choice: all.isEmpty ? null : all,
    choiceReason: reason,
  );
}
