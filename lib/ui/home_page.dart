import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';

import '../core/app_info.dart';
import '../core/discovery.dart';
import '../core/format.dart';
import '../core/github_release.dart';
import '../core/markdown_links.dart';
import '../core/models.dart';
import '../core/platform.dart';
import '../core/site_parser.dart';
import '../state/app_controller.dart';
import 'choice_picker.dart';
import 'theme.dart';
import 'widgets.dart';

/// 搜索发现页。旧版 ChoiceChain 保留为兼容入口，供 HF 文件树和特殊链接使用。
enum ChoiceChainStatus { notNeeded, resolved, cancelled, overflow }

class ChoiceChainResult {
  final ChoiceChainStatus status;
  final ParsedUrl? resolved;
  final int rounds;

  const ChoiceChainResult({
    required this.status,
    this.resolved,
    required this.rounds,
  });

  bool get done => status == ChoiceChainStatus.resolved;
}

class ChoiceChain {
  final int maxRounds;

  const ChoiceChain({this.maxRounds = 4});

  Future<ChoiceChainResult> run({
    required ParsedUrl initial,
    required Future<ParseChoice?> Function(ParsedUrl parsed) pick,
    required ParsedUrl Function(ParsedUrl parsed, ParseChoice choice) select,
  }) async {
    var parsed = initial;
    var rounds = 0;
    while (true) {
      if (!parsed.needsUserChoice && !parsed.remoteChoicesPending) {
        return ChoiceChainResult(
          status: rounds == 0
              ? ChoiceChainStatus.notNeeded
              : ChoiceChainStatus.resolved,
          resolved: rounds == 0 ? null : parsed,
          rounds: rounds,
        );
      }
      if (rounds >= maxRounds) {
        return ChoiceChainResult(
          status: ChoiceChainStatus.overflow,
          rounds: rounds,
        );
      }
      final picked = await pick(parsed);
      if (picked == null) {
        return ChoiceChainResult(
          status: ChoiceChainStatus.cancelled,
          rounds: rounds,
        );
      }
      rounds++;
      final resolved = select(parsed, picked);
      if (resolved.chainSelection || resolved.remoteChoicesPending) {
        parsed = resolved;
        continue;
      }
      return ChoiceChainResult(
        status: ChoiceChainStatus.resolved,
        resolved: resolved,
        rounds: rounds,
      );
    }
  }
}

/// 搜索页：整件事只有一个入口——上面那条搜索框。
///
/// 结果只有三种形态：仓库详情（README + Release 资产）、仓库列表、单个文件。
/// 三种都直接给出下载动作，不让用户再去找「下一步在哪」。
class HomePage extends StatefulWidget {
  final AppController controller;

  /// 搜索框焦点。由外壳传入，Ctrl+K 这类全局快捷键才能聚焦到这里；
  /// 不传就自建一个。
  final FocusNode? searchFocus;

  const HomePage({super.key, required this.controller, this.searchFocus});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final TextEditingController _text = TextEditingController();
  late final FocusNode _focus = widget.searchFocus ?? FocusNode();
  final ScrollController _scroll = ScrollController();

  /// 当前内容形态。形态一变就回到顶部：打开仓库、看搜索结果、
  /// 回到空门面，都应该从第一行读起，而不是停在上一屏的偏移上。
  String _mode = '';

  AppController get c => widget.controller;

  static const _examples = [
    ('搜索应用', AppInfo.exampleProject, Icons.search_rounded),
    ('作者仓库', AppInfo.exampleUser, Icons.person_outline_rounded),
    ('本应用', AppInfo.exampleRepository, Icons.folder_open_rounded),
    ('源码 ZIP', AppInfo.exampleDirectLink, Icons.link_rounded),
  ];

  @override
  void initState() {
    super.initState();
    _text.text = c.urlInput;
    c.addListener(_syncInput);
    _focus.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    c.removeListener(_syncInput);
    _text.dispose();
    if (widget.searchFocus == null) _focus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _syncInput() {
    if (!mounted || _focus.hasFocus) return;
    if (_text.text == c.urlInput) return;
    _text.value = TextEditingValue(
      text: c.urlInput,
      selection: TextSelection.collapsed(offset: c.urlInput.length),
    );
  }

  /// 形态切换时回到顶部。
  void _syncMode() {
    final mode = c.repositoryDetail != null
        ? 'detail'
        : c.searching || c.openingRepository
        ? 'loading'
        : c.discoveryResult != null
        ? 'result'
        : 'empty';
    if (mode == _mode) return;
    _mode = mode;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients) return;
      if (_scroll.offset == 0) return;
      _scroll.jumpTo(0);
    });
  }

  void _fill(String value, {bool submit = false}) {
    _text.text = value;
    _text.selection = TextSelection.collapsed(offset: value.length);
    c.setUrl(value);
    if (submit) _search(value);
  }

  Future<void> _pasteAndSearch() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final value = data?.text?.trim();
    if (value == null || value.isEmpty) return;
    _fill(value, submit: true);
  }

  Future<void> _search(String value) async {
    _focus.unfocus();
    await c.search(value);
  }

  Future<void> _downloadAsset(
    GitHubRepository repository,
    GitHubReleaseAsset asset,
  ) async {
    final tagUri = Uri.parse(asset.downloadUrl);
    final segments = tagUri.pathSegments;
    final downloadIndex = segments.indexOf('download');
    final tag = downloadIndex >= 0 && downloadIndex + 1 < segments.length
        ? Uri.decodeComponent(segments[downloadIndex + 1])
        : '';
    final parsed = ParsedUrl(
      original: asset.downloadUrl,
      normalized: asset.downloadUrl,
      kind: UrlKind.release,
      owner: repository.owner,
      repo: repository.name,
      gitRef: tag,
      path: asset.name,
      filename: asset.name,
      expectedSha256: asset.sha256,
    );
    await c.downloadParsed(parsed);
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: c,
      builder: (context, _) {
        _syncMode();
        return LayoutBuilder(
          builder: (context, constraints) {
            final pad = constraints.maxWidth < 600 ? 18.0 : 32.0;
            return CustomScrollView(
              controller: _scroll,
              slivers: [
                SliverToBoxAdapter(
                  child: Padding(
                    padding: EdgeInsets.fromLTRB(pad, 22, pad, 14),
                    child: Center(
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(
                          maxWidth: kContentWidth,
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            _buildHeader(pad),
                            const SizedBox(height: 16),
                            _buildSearchBox(),
                            const SizedBox(height: 10),
                            _buildDestination(),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
                ..._buildContentSlivers(pad),
                const SliverToBoxAdapter(child: SizedBox(height: 32)),
              ],
            );
          },
        );
      },
    );
  }

  Widget _buildHeader(double pad) {
    final palette = AppPalette.of(context);
    final narrow = MediaQuery.sizeOf(context).width < 600;
    final inDetail = c.repositoryDetail != null;
    final inResult = c.discoveryResult != null;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                inDetail
                    ? '仓库详情'
                    : inResult
                    ? '搜索结果'
                    : '发现好项目，直接拿到文件',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: displayStyle(size: narrow ? 23 : 29, color: palette.ink),
              ),
              const SizedBox(height: 6),
              Text(
                inDetail
                    ? 'README、源码和 Release 资产集中呈现，点一下就下。'
                    : '项目搜索、仓库浏览、Release 资产与直链下载，一个入口完成。',
                style: TextStyle(
                  fontSize: 13,
                  color: palette.muted,
                  height: 1.5,
                ),
              ),
            ],
          ),
        ),
        if (inDetail || inResult)
          TextButton.icon(
            onPressed: c.clearSearch,
            icon: const Icon(Icons.arrow_back_rounded, size: 17),
            label: const Text('返回搜索'),
          ),
      ],
    );
  }

  /// 搜索框：整页最重的一块。聚焦时描边换成朱砂并带一圈淡光。
  Widget _buildSearchBox() {
    final palette = AppPalette.of(context);
    final focused = _focus.hasFocus;
    return AnimatedContainer(
      duration: Motion.quick,
      curve: Motion.out,
      decoration: BoxDecoration(
        color: palette.surface,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(
          color: focused ? palette.accent : palette.borderStrong,
          width: focused ? 1.5 : 1,
        ),
        boxShadow: [
          BoxShadow(
            color: palette.accent.withValues(alpha: focused ? 0.14 : 0),
            blurRadius: 22,
            offset: const Offset(0, 8),
          ),
        ],
      ),
      padding: const EdgeInsets.fromLTRB(16, 4, 8, 4),
      child: Row(
        children: [
          Icon(
            Icons.search_rounded,
            color: focused ? palette.accent : palette.faint,
            size: 22,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: CallbackShortcuts(
              // Esc：正在输入时把焦点交回页面，键盘收起、光晕退去。
              bindings: {
                const SingleActivator(LogicalKeyboardKey.escape): () =>
                    _focus.unfocus(),
              },
              child: TextField(
                controller: _text,
                focusNode: _focus,
                onChanged: c.setUrl,
                onSubmitted: _search,
                textInputAction: TextInputAction.search,
                style: const TextStyle(fontSize: 15),
                decoration: const InputDecoration(
                  hintText: '搜索项目、用户、仓库，或粘贴文件链接',
                  border: InputBorder.none,
                  enabledBorder: InputBorder.none,
                  focusedBorder: InputBorder.none,
                  filled: false,
                  contentPadding: EdgeInsets.symmetric(vertical: 15),
                ),
              ),
            ),
          ),
          if (_text.text.isNotEmpty)
            IconButton(
              tooltip: '清空输入',
              onPressed: () {
                _text.clear();
                c.setUrl('');
              },
              icon: const Icon(Icons.close_rounded, size: 18),
            ),
          IconButton(
            tooltip: '粘贴并搜索',
            onPressed: c.searching ? null : _pasteAndSearch,
            icon: const Icon(Icons.content_paste_rounded, size: 19),
          ),
          const SizedBox(width: 4),
          FilledButton(
            onPressed: c.searching ? null : () => _search(_text.text),
            style: FilledButton.styleFrom(
              minimumSize: const Size(86, 44),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
              ),
            ),
            child: c.searching
                ? const SizedBox(
                    width: 17,
                    height: 17,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Text('搜索'),
          ),
        ],
      ),
    );
  }

  Widget _buildDestination() {
    final palette = AppPalette.of(context);
    return Row(
      children: [
        Icon(Icons.folder_outlined, size: 14, color: palette.faint),
        const SizedBox(width: 6),
        Expanded(
          child: Text(
            '保存到 ${c.destinationLabel}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 11.5, color: palette.faint),
          ),
        ),
        TextButton(
          onPressed: c.pickDownloadDirectory,
          style: TextButton.styleFrom(
            minimumSize: const Size(48, 30),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
          child: const Text('更改目录', style: TextStyle(fontSize: 11.5)),
        ),
      ],
    );
  }

  Future<void> _openLink(String url) => openExternalLink(context, url);

  List<Widget> _buildContentSlivers(double pad) {
    if (c.searching && c.discoveryResult == null) {
      return [_padSliver(pad, const _SearchSkeleton())];
    }
    if (c.discoveryError != null && c.discoveryResult == null) {
      return [
        _padSliver(
          pad,
          _ErrorState(
            message: c.discoveryError!,
            onRetry: () =>
                _search(c.searchQuery.isEmpty ? _text.text : c.searchQuery),
            onOpenGitHub: c.searchQuery.startsWith('http')
                ? () => _openLink(c.searchQuery)
                : null,
          ),
        ),
      ];
    }

    final detail = c.repositoryDetail;
    if (detail != null) {
      return [
        SliverToBoxAdapter(
          child: Padding(
            padding: EdgeInsets.symmetric(horizontal: pad),
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: kContentWidth),
                child: _RepositoryDetail(
                  discovery: detail,
                  onRefresh: () =>
                      c.openRepository(detail.repository, refresh: true),
                  onDownloadArchive: () => c.downloadArchive(detail.repository),
                  onDownloadAsset: (asset) =>
                      _downloadAsset(detail.repository, asset),
                  onOpen: _openLink,
                ),
              ),
            ),
          ),
        ),
      ];
    }

    if (c.openingRepository) {
      return [_padSliver(pad, const _DetailSkeleton())];
    }

    final result = c.discoveryResult;
    if (result == null) {
      return [
        SliverToBoxAdapter(
          child: Padding(
            padding: EdgeInsets.symmetric(horizontal: pad),
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: kContentWidth),
                child: _buildEmpty(),
              ),
            ),
          ),
        ),
      ];
    }

    if (result.kind == DiscoveryKind.file && result.file != null) {
      return [
        SliverToBoxAdapter(
          child: Padding(
            padding: EdgeInsets.symmetric(horizontal: pad),
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: kContentWidth),
                child: Appear(
                  child: _DirectFileCard(
                    parsed: result.file!,
                    onDownload: () => c.downloadParsed(result.file!),
                    onMoreChoices: () async {
                      final parsed = parseSiteUrl(result.file!.original);
                      final picked = await pickChoice(context, parsed);
                      if (picked != null) {
                        await c.downloadParsed(selectChoice(parsed, picked));
                      }
                    },
                  ),
                ),
              ),
            ),
          ),
        ),
      ];
    }

    final repos = result.repositories;
    return [
      if (result.warning != null)
        SliverToBoxAdapter(
          child: Padding(
            padding: EdgeInsets.fromLTRB(pad, 0, pad, 10),
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: kContentWidth),
                child: _Notice(result.warning!, icon: Icons.cloud_off_rounded),
              ),
            ),
          ),
        ),
      SliverToBoxAdapter(
        child: Padding(
          padding: EdgeInsets.fromLTRB(pad, 2, pad, 12),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: kContentWidth),
              child: Text(
                result.kind == DiscoveryKind.userRepositories
                    ? '${result.owner} 的公开仓库 · ${repos.length} 个，按 star 排序'
                    : '找到 ${repos.length} 个相关项目 · 按 star 排序',
                style: TextStyle(
                  fontSize: 12,
                  color: AppPalette.of(context).muted,
                ),
              ),
            ),
          ),
        ),
      ),
      if (repos.isEmpty)
        _padSliver(
          pad,
          const _EmptyState(
            icon: Icons.search_off_rounded,
            title: '没有找到公开仓库',
            text: '试试更短的项目名，或检查用户名、组织名是否正确。',
          ),
        )
      else
        SliverPadding(
          padding: EdgeInsets.symmetric(horizontal: pad),
          sliver: SliverList.separated(
            itemCount: repos.length,
            separatorBuilder: (_, _) => const SizedBox(height: 10),
            itemBuilder: (context, index) {
              final repo = repos[index];
              return Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: kContentWidth),
                  child: Appear(
                    index: index,
                    child: _RepoCard(
                      repo: repo,
                      rank: result.kind == DiscoveryKind.repositories
                          ? index + 1
                          : null,
                      onTap: () => c.openRepository(repo),
                      onDownload: () => c.downloadArchive(repo),
                    ),
                  ),
                ),
              );
            },
          ),
        ),
      if (result.hasMore)
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.only(top: 16),
            child: Center(
              child: OutlinedButton.icon(
                onPressed: c.loadingMoreRepositories
                    ? null
                    : c.loadMoreRepositories,
                icon: c.loadingMoreRepositories
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.expand_more_rounded),
                label: Text(c.loadingMoreRepositories ? '正在加载…' : '加载更多项目'),
              ),
            ),
          ),
        ),
    ];
  }

  Widget _padSliver(double pad, Widget child) {
    return SliverToBoxAdapter(
      child: Padding(
        padding: EdgeInsets.symmetric(horizontal: pad),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: kContentWidth),
            child: child,
          ),
        ),
      ),
    );
  }

  /// 没有任何查询时的门面：四个示例 + 最近打开 + 一句能力说明。
  Widget _buildEmpty() {
    final palette = AppPalette.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 6),
        Text('想找什么文件？', style: displayStyle(size: 19, color: palette.ink)),
        const SizedBox(height: 6),
        Text(
          '不用先找链接。输入项目名即可按 star 搜索；打开仓库后，README、源码包和最新 Release 会集中呈现。',
          style: TextStyle(color: palette.muted, height: 1.7, fontSize: 13),
        ),
        const SizedBox(height: 16),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final example in _examples)
              _QuickChip(
                icon: example.$3,
                label: '${example.$1}  ${example.$2}',
                onTap: () => _fill(example.$2, submit: true),
              ),
          ],
        ),
        if (c.recentRepositories.isNotEmpty) ...[
          const SizedBox(height: 26),
          Row(
            children: [
              Icon(Icons.history_rounded, size: 16, color: palette.accent),
              const SizedBox(width: 7),
              Text('最近打开', style: Theme.of(context).textTheme.titleMedium),
              const Spacer(),
              Text(
                '断网时也可进入查看缓存',
                style: TextStyle(fontSize: 10.5, color: palette.faint),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final repo in c.recentRepositories.take(8))
                _QuickChip(
                  icon: Icons.folder_outlined,
                  label: repo.fullName,
                  onTap: () => c.openRepository(repo),
                ),
            ],
          ),
        ],
        const SizedBox(height: 26),
        Row(
          children: [
            Icon(Icons.bolt_rounded, size: 16, color: palette.accent),
            const SizedBox(width: 7),
            Text('下载体验', style: Theme.of(context).textTheme.titleMedium),
          ],
        ),
        const SizedBox(height: 10),
        const Wrap(
          spacing: 10,
          runSpacing: 10,
          children: [
            _FeatureChip(icon: Icons.downloading_rounded, text: '分片并发与慢源动态调度'),
            _FeatureChip(icon: Icons.history_rounded, text: '暂停后可继续，失败可重试'),
            _FeatureChip(
              icon: Icons.cloud_off_rounded,
              text: '元数据缓存与备用 API 通道',
            ),
            _FeatureChip(icon: Icons.extension_rounded, text: '兼容 HF 模型和通用直链'),
          ],
        ),
      ],
    );
  }
}

/// 示例与最近仓库的入口：整块可点，按下有下沉反馈。
class _QuickChip extends StatelessWidget {
  final IconData icon;
  final String label;
  final VoidCallback onTap;

  const _QuickChip({
    required this.icon,
    required this.label,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Pressable(
      onTap: onTap,
      borderRadius: BorderRadius.circular(12),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
        decoration: BoxDecoration(
          color: palette.surface,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: palette.border),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 15, color: palette.accent),
            const SizedBox(width: 8),
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 12.5, color: palette.ink),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 搜索中的骨架：三条占位卡片，比转圈更接近「正在出结果」。
class _SearchSkeleton extends StatelessWidget {
  const _SearchSkeleton();

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: 8),
        for (var i = 0; i < 3; i++) ...[
          AppCard(
            padding: const EdgeInsets.all(18),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: const [
                SkeletonBox(height: 15, width: 220),
                SizedBox(height: 12),
                SkeletonBox(height: 11),
                SizedBox(height: 7),
                SkeletonBox(height: 11, width: 180),
              ],
            ),
          ),
          const SizedBox(height: 10),
        ],
      ],
    );
  }
}

class _DetailSkeleton extends StatelessWidget {
  const _DetailSkeleton();

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: 8),
        AppCard(
          padding: const EdgeInsets.all(22),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: const [
              SkeletonBox(height: 20, width: 260),
              SizedBox(height: 14),
              SkeletonBox(height: 12),
              SizedBox(height: 8),
              SkeletonBox(height: 12, width: 200),
              SizedBox(height: 20),
              SkeletonBox(height: 40, width: 150, radius: 12),
            ],
          ),
        ),
        const SizedBox(height: 12),
        AppCard(
          padding: const EdgeInsets.all(22),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: const [
              SkeletonBox(height: 14, width: 160),
              SizedBox(height: 16),
              SkeletonBox(height: 12),
              SizedBox(height: 8),
              SkeletonBox(height: 12),
              SizedBox(height: 8),
              SkeletonBox(height: 12, width: 240),
            ],
          ),
        ),
      ],
    );
  }
}

class _RepositoryDetail extends StatelessWidget {
  final RepositoryDiscovery discovery;
  final VoidCallback onRefresh;
  final VoidCallback onDownloadArchive;
  final ValueChanged<GitHubReleaseAsset> onDownloadAsset;
  final ValueChanged<String> onOpen;

  const _RepositoryDetail({
    required this.discovery,
    required this.onRefresh,
    required this.onDownloadArchive,
    required this.onDownloadAsset,
    required this.onOpen,
  });

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final repo = discovery.repository;
    final releases = <({String title, GitHubRelease release, bool preview})>[
      if (discovery.stable != null)
        (title: '最新稳定版', release: discovery.stable!, preview: false),
      if (discovery.preview != null)
        (title: '最新预览版', release: discovery.preview!, preview: true),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Appear(
          child: AppCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(
                      width: 44,
                      height: 44,
                      decoration: BoxDecoration(
                        color: palette.accentWash,
                        borderRadius: BorderRadius.circular(13),
                      ),
                      alignment: Alignment.center,
                      child: Text(
                        repo.owner.isNotEmpty
                            ? repo.owner[0].toUpperCase()
                            : 'G',
                        style: TextStyle(
                          fontSize: 19,
                          fontWeight: FontWeight.w700,
                          color: palette.accent,
                        ),
                      ),
                    ),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          SelectableText(
                            repo.fullName,
                            style: Theme.of(context).textTheme.titleLarge,
                          ),
                          const SizedBox(height: 5),
                          Text(
                            repo.description.isEmpty
                                ? '这个仓库暂时没有简介。'
                                : repo.description,
                            style: TextStyle(
                              color: repo.description.isEmpty
                                  ? palette.faint
                                  : palette.muted,
                              height: 1.55,
                            ),
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      tooltip: '刷新仓库信息',
                      onPressed: onRefresh,
                      icon: const Icon(Icons.refresh_rounded),
                    ),
                  ],
                ),
                const SizedBox(height: 16),
                Wrap(
                  spacing: 14,
                  runSpacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    _Meta(
                      icon: Icons.star_rounded,
                      text: formatCompact(repo.stars),
                    ),
                    _Meta(
                      icon: Icons.fork_right_rounded,
                      text: formatCompact(repo.forks),
                    ),
                    if (repo.language != null)
                      _Meta(
                        icon: Icons.circle_rounded,
                        text: repo.language!,
                        smallDot: true,
                      ),
                    _Meta(
                      icon: Icons.account_tree_outlined,
                      text: repo.defaultBranch,
                    ),
                    if (repo.archived) const QuietTag(text: '已归档'),
                    if (discovery.fromCache) const QuietTag(text: '含缓存内容'),
                  ],
                ),
                const SizedBox(height: 18),
                Wrap(
                  spacing: 10,
                  runSpacing: 10,
                  children: [
                    FilledButton.icon(
                      onPressed: onDownloadArchive,
                      icon: const Icon(Icons.archive_outlined, size: 18),
                      label: const Text('下载源码 ZIP'),
                    ),
                    OutlinedButton.icon(
                      onPressed: () => onOpen(repo.htmlUrl),
                      icon: const Icon(Icons.open_in_new_rounded, size: 17),
                      label: const Text('在 GitHub 打开'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
        if (discovery.warning != null) ...[
          const SizedBox(height: 10),
          _Notice(discovery.warning!, icon: Icons.info_outline_rounded),
        ],
        const SizedBox(height: 16),
        if (releases.isNotEmpty)
          LayoutBuilder(
            builder: (context, constraints) {
              final twoUp = constraints.maxWidth >= 860 && releases.length > 1;
              if (!twoUp) {
                return Column(
                  children: [
                    for (final item in releases) ...[
                      _ReleaseCard(
                        title: item.title,
                        release: item.release,
                        preview: item.preview,
                        onDownload: onDownloadAsset,
                      ),
                      const SizedBox(height: 12),
                    ],
                  ],
                );
              }
              return Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (var i = 0; i < releases.length; i++) ...[
                    if (i > 0) const SizedBox(width: 14),
                    Expanded(
                      child: _ReleaseCard(
                        title: releases[i].title,
                        release: releases[i].release,
                        preview: releases[i].preview,
                        onDownload: onDownloadAsset,
                      ),
                    ),
                  ],
                ],
              );
            },
          )
        else
          AppCard(
            child: Row(
              children: [
                Icon(Icons.inventory_2_outlined, color: palette.faint),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    '暂无公开 Release 资产。可以下载源码 ZIP，或在 GitHub 查看其他版本。',
                    style: TextStyle(color: palette.muted, fontSize: 12.5),
                  ),
                ),
              ],
            ),
          ),
        const SizedBox(height: 16),
        _ReadmeCard(
          content: discovery.readme,
          path: discovery.readmePath,
          repo: repo,
          onOpen: () => onOpen(
            '${repo.htmlUrl}/blob/${repo.defaultBranch}/${discovery.readmePath ?? 'README.md'}',
          ),
        ),
      ],
    );
  }
}

class _ReleaseCard extends StatefulWidget {
  final String title;
  final GitHubRelease release;
  final bool preview;
  final ValueChanged<GitHubReleaseAsset> onDownload;

  const _ReleaseCard({
    required this.title,
    required this.release,
    required this.preview,
    required this.onDownload,
  });

  @override
  State<_ReleaseCard> createState() => _ReleaseCardState();
}

class _ReleaseCardState extends State<_ReleaseCard> {
  bool expanded = false;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final release = widget.release;
    final assets = [...release.assets]
      ..sort((a, b) => b.downloadCount.compareTo(a.downloadCount));
    return AppCard(
      padding: const EdgeInsets.fromLTRB(18, 16, 18, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                widget.preview
                    ? Icons.science_outlined
                    : Icons.verified_outlined,
                size: 18,
                color: widget.preview ? palette.warning : palette.accent,
              ),
              const SizedBox(width: 8),
              Text(
                widget.title,
                style: Theme.of(context).textTheme.titleMedium,
              ),
              const Spacer(),
              Flexible(child: QuietTag(text: release.tag)),
            ],
          ),
          if (release.publishedAt != null) ...[
            const SizedBox(height: 5),
            Text(
              formatTime(release.publishedAt!),
              style: TextStyle(fontSize: 11, color: palette.faint),
            ),
          ],
          const Divider(height: 22),
          if (assets.isEmpty)
            Text('这个版本没有附带文件。', style: TextStyle(color: palette.muted))
          else
            for (final asset in expanded ? assets : assets.take(6))
              _AssetRow(
                asset: asset,
                onDownload: () => widget.onDownload(asset),
              ),
          if (assets.length > 6)
            TextButton.icon(
              onPressed: () => setState(() => expanded = !expanded),
              icon: Icon(
                expanded
                    ? Icons.expand_less_rounded
                    : Icons.expand_more_rounded,
                size: 17,
              ),
              label: Text(expanded ? '收起文件列表' : '展开全部 ${assets.length} 个文件'),
            ),
        ],
      ),
    );
  }
}

/// 一个资产一行：左边名字与体积，右边一个明确的下载按钮。
class _AssetRow extends StatelessWidget {
  final GitHubReleaseAsset asset;
  final VoidCallback onDownload;

  const _AssetRow({required this.asset, required this.onDownload});

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    // 下载中也能点：控制器会把第二个任务排进队列，这是能力，不是冲突。
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Pressable(
        onTap: onDownload,
        borderRadius: BorderRadius.circular(12),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
          child: Row(
            children: [
              Icon(Icons.file_present_rounded, size: 18, color: palette.muted),
              const SizedBox(width: 9),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      asset.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '${humanBytes(asset.size)} · ${formatCompact(asset.downloadCount)} 次下载',
                      style: TextStyle(fontSize: 10.5, color: palette.faint),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Container(
                width: 32,
                height: 32,
                decoration: BoxDecoration(
                  color: palette.accentWash,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Icon(
                  Icons.download_rounded,
                  size: 17,
                  color: palette.accent,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ReadmeCard extends StatelessWidget {
  final String? content;
  final String? path;
  final GitHubRepository repo;
  final VoidCallback onOpen;

  const _ReadmeCard({
    required this.content,
    required this.path,
    required this.repo,
    required this.onOpen,
  });

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 3),
                child: Icon(
                  Icons.article_outlined,
                  size: 19,
                  color: palette.accent,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '项目说明',
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    if (path != null) ...[
                      const SizedBox(height: 6),
                      QuietTag(text: path!),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 6),
              TextButton(onPressed: onOpen, child: const Text('查看原文')),
            ],
          ),
          const SizedBox(height: 14),
          if (content == null || content!.trim().isEmpty)
            Text(
              '暂时没有读取到 README。你仍可下载源码，或在 GitHub 查看完整说明。',
              style: TextStyle(color: palette.muted, height: 1.7),
            )
          else
            MarkdownBody(
              data: content!,
              selectable: true,
              shrinkWrap: true,
              imageBuilder: (uri, title, alt) {
                final resolved = resolveGitHubMarkdownUrl(
                  reference: uri.toString(),
                  owner: repo.owner,
                  repo: repo.name,
                  branch: repo.defaultBranch,
                  readmePath: path,
                  image: true,
                );
                return Padding(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(12),
                    child: Image.network(
                      resolved,
                      semanticLabel: alt,
                      errorBuilder: (context, error, stackTrace) => Container(
                        padding: const EdgeInsets.all(12),
                        color: palette.surfaceAlt,
                        child: Text(
                          alt?.isNotEmpty == true ? alt! : '图片暂时无法加载',
                          style: TextStyle(color: palette.faint, fontSize: 12),
                        ),
                      ),
                    ),
                  ),
                );
              },
              onTapLink: (text, href, title) async {
                if (href == null || href.isEmpty) return;
                final resolved = resolveGitHubMarkdownUrl(
                  reference: href,
                  owner: repo.owner,
                  repo: repo.name,
                  branch: repo.defaultBranch,
                  readmePath: path,
                );
                if (!isSafeExternalHttpUrl(resolved)) return;
                final opened = await NativeBridge.openUrl(resolved);
                if (!opened && context.mounted) {
                  await showCopyLinkDialog(context, resolved);
                }
              },
              styleSheet: MarkdownStyleSheet(
                p: TextStyle(fontSize: 13.5, height: 1.75, color: palette.ink),
                h1: displayStyle(size: 24, color: palette.ink),
                h2: displayStyle(size: 20, color: palette.ink),
                h3: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                  color: palette.ink,
                ),
                h4: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w700,
                  color: palette.ink,
                ),
                a: TextStyle(
                  color: palette.accent,
                  decoration: TextDecoration.underline,
                ),
                listBullet: TextStyle(color: palette.accent, fontSize: 13),
                code: dataStyle(
                  size: 11.5,
                  color: palette.ink,
                ).copyWith(backgroundColor: palette.surfaceAlt),
                codeblockDecoration: BoxDecoration(
                  color: palette.background,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: palette.border),
                ),
                codeblockPadding: const EdgeInsets.all(14),
                blockquoteDecoration: BoxDecoration(
                  color: palette.accentWash,
                  border: Border(
                    left: BorderSide(color: palette.accent, width: 3),
                  ),
                ),
                blockquotePadding: const EdgeInsets.fromLTRB(14, 10, 12, 10),
                tableBorder: TableBorder.all(color: palette.border),
                tableCellsPadding: const EdgeInsets.all(8),
                horizontalRuleDecoration: BoxDecoration(
                  border: Border(top: BorderSide(color: palette.border)),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _RepoCard extends StatefulWidget {
  final GitHubRepository repo;
  final int? rank;
  final VoidCallback onTap;
  final VoidCallback onDownload;

  const _RepoCard({
    required this.repo,
    this.rank,
    required this.onTap,
    required this.onDownload,
  });

  @override
  State<_RepoCard> createState() => _RepoCardState();
}

class _RepoCardState extends State<_RepoCard> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final repo = widget.repo;
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      cursor: SystemMouseCursors.click,
      child: Pressable(
        onTap: widget.onTap,
        borderRadius: BorderRadius.circular(20),
        child: AppCard(
          padding: const EdgeInsets.fromLTRB(18, 16, 12, 16),
          borderColor: _hovered ? palette.borderStrong : null,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (widget.rank != null) ...[
                SizedBox(
                  width: 28,
                  child: Text(
                    '${widget.rank}'.padLeft(2, '0'),
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                      color: widget.rank! <= 3 ? palette.accent : palette.faint,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
              ],
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            repo.fullName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.titleMedium
                                ?.copyWith(color: palette.accent),
                          ),
                        ),
                        if (repo.archived) const QuietTag(text: '归档'),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Text(
                      repo.description.isEmpty
                          ? '暂无项目简介，点击查看 README 与下载文件。'
                          : repo.description,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        height: 1.55,
                        color: palette.muted,
                      ),
                    ),
                    const SizedBox(height: 10),
                    Wrap(
                      spacing: 14,
                      runSpacing: 6,
                      children: [
                        _Meta(
                          icon: Icons.star_rounded,
                          text: formatCompact(repo.stars),
                        ),
                        if (repo.language != null)
                          _Meta(
                            icon: Icons.circle,
                            text: repo.language!,
                            smallDot: true,
                          ),
                        if (repo.updatedAt != null)
                          _Meta(
                            icon: Icons.update_rounded,
                            text: formatRelativeDate(repo.updatedAt!),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              IconButton(
                tooltip: '下载源码 ZIP',
                onPressed: widget.onDownload,
                icon: const Icon(Icons.download_for_offline_outlined),
              ),
              Icon(Icons.chevron_right_rounded, color: palette.faint),
            ],
          ),
        ),
      ),
    );
  }
}

class _DirectFileCard extends StatelessWidget {
  final ParsedUrl parsed;
  final VoidCallback onDownload;
  final VoidCallback onMoreChoices;

  const _DirectFileCard({
    required this.parsed,
    required this.onDownload,
    required this.onMoreChoices,
  });

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: palette.accentWash,
                  borderRadius: BorderRadius.circular(13),
                ),
                child: Icon(
                  Icons.insert_drive_file_outlined,
                  color: palette.accent,
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SelectableText(
                      parsed.filename,
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    const SizedBox(height: 5),
                    Text(
                      parsed.normalized,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11, color: palette.faint),
                    ),
                  ],
                ),
              ),
            ],
          ),
          if (parsed.note != null) ...[
            const SizedBox(height: 12),
            Text(
              parsed.note!,
              style: TextStyle(color: palette.muted, fontSize: 12),
            ),
          ],
          const SizedBox(height: 20),
          Wrap(
            spacing: 10,
            runSpacing: 8,
            children: [
              FilledButton.icon(
                onPressed: onDownload,
                icon: const Icon(Icons.download_rounded),
                label: const Text('直接下载'),
              ),
              if (parsed.needsUserChoice || parsed.remoteChoicesPending)
                OutlinedButton.icon(
                  onPressed: onMoreChoices,
                  icon: const Icon(Icons.list_rounded),
                  label: const Text('选择仓库文件'),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

class _Meta extends StatelessWidget {
  final IconData icon;
  final String text;
  final bool smallDot;

  const _Meta({required this.icon, required this.text, this.smallDot = false});

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(
          icon,
          size: smallDot ? 8 : 14,
          color: smallDot ? palette.accent : palette.faint,
        ),
        const SizedBox(width: 5),
        Text(text, style: TextStyle(fontSize: 11.5, color: palette.muted)),
      ],
    );
  }
}

class _Notice extends StatelessWidget {
  final String message;
  final IconData icon;

  const _Notice(this.message, {this.icon = Icons.info_outline_rounded});

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 10),
      decoration: BoxDecoration(
        color: palette.warning.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: palette.warning.withValues(alpha: 0.2)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 16, color: palette.warning),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              message,
              style: TextStyle(
                fontSize: 11.5,
                height: 1.5,
                color: palette.muted,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ErrorState extends StatelessWidget {
  final String message;
  final VoidCallback onRetry;
  final VoidCallback? onOpenGitHub;

  const _ErrorState({
    required this.message,
    required this.onRetry,
    this.onOpenGitHub,
  });

  @override
  Widget build(BuildContext context) {
    return _EmptyState(
      icon: Icons.cloud_off_rounded,
      title: '暂时没有连接上',
      text: '$message\n可以检查网络后重试；已缓存的仓库仍可从历史搜索重新打开。',
      action: Wrap(
        spacing: 10,
        runSpacing: 8,
        alignment: WrapAlignment.center,
        children: [
          FilledButton.icon(
            onPressed: onRetry,
            icon: const Icon(Icons.refresh_rounded),
            label: const Text('重试'),
          ),
          if (onOpenGitHub != null)
            OutlinedButton(onPressed: onOpenGitHub, child: const Text('打开原网页')),
          TextButton(
            onPressed: () => showDialog<void>(
              context: context,
              builder: (context) => AlertDialog(
                title: const Text('可以这样继续'),
                content: const Text(
                  '• 直接粘贴 Release 资产或文件直链，无需加载仓库信息\n'
                  '• 仓库链接仍可尝试下载源码 ZIP\n'
                  '• 在设置中开启 GitHub API 代理备用通道\n'
                  '• 已成功打开过的仓库会保留元数据缓存',
                ),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(context),
                    child: const Text('知道了'),
                  ),
                ],
              ),
            ),
            child: const Text('查看备用方法'),
          ),
        ],
      ),
    );
  }
}

class _EmptyState extends StatelessWidget {
  final IconData icon;
  final String title;
  final String text;
  final Widget? action;

  const _EmptyState({
    required this.icon,
    required this.title,
    required this.text,
    this.action,
  });

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 48, horizontal: 20),
      child: Column(
        children: [
          Container(
            width: 46,
            height: 46,
            decoration: BoxDecoration(
              color: palette.surfaceAlt,
              borderRadius: BorderRadius.circular(14),
            ),
            child: Icon(icon, size: 21, color: palette.muted),
          ),
          const SizedBox(height: 16),
          Text(title, style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 8),
          Text(
            text,
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 12.5, height: 1.7, color: palette.muted),
          ),
          if (action != null) ...[const SizedBox(height: 18), action!],
        ],
      ),
    );
  }
}

class _FeatureChip extends StatelessWidget {
  final IconData icon;
  final String text;

  const _FeatureChip({required this.icon, required this.text});

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
      decoration: BoxDecoration(
        color: palette.surface,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: palette.border),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 14, color: palette.muted),
          const SizedBox(width: 7),
          Text(text, style: TextStyle(fontSize: 11.5, color: palette.muted)),
        ],
      ),
    );
  }
}

String formatCompact(int value) {
  if (value >= 1000000) return '${(value / 1000000).toStringAsFixed(1)}M';
  if (value >= 1000) return '${(value / 1000).toStringAsFixed(1)}k';
  return '$value';
}

String formatRelativeDate(DateTime date) {
  final days = DateTime.now().difference(date).inDays;
  if (days <= 0) return '今天更新';
  if (days < 30) return '$days 天前更新';
  if (days < 365) return '${(days / 30).floor()} 个月前更新';
  return '${(days / 365).floor()} 年前更新';
}
