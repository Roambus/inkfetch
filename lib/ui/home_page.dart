import 'package:flutter/foundation.dart' show defaultTargetPlatform, kIsWeb;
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
      releaseTag: tag,
      releaseAssetIdentity: asset.resumeIdentity,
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
      duration: Motion.durationOf(context, Motion.quick),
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
              child: Semantics(
                textField: true,
                label: '搜索项目、用户、仓库或文件链接',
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
            tapTargetSize: MaterialTapTargetSize.padded,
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
                  onReleasesPage: (page, refresh) =>
                      c.discovery.loadMoreReleases(
                        detail.repository,
                        page: page,
                        refresh: refresh,
                      ),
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
  final Future<GitHubReleasePage> Function(int page, bool refresh)
  onReleasesPage;

  const _RepositoryDetail({
    required this.discovery,
    required this.onRefresh,
    required this.onDownloadArchive,
    required this.onDownloadAsset,
    required this.onOpen,
    required this.onReleasesPage,
  });

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final repo = discovery.repository;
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
        _ReleaseBrowser(
          key: ValueKey('releases-${repo.fullName}'),
          discovery: discovery,
          onDownload: onDownloadAsset,
          onOpenReleases: () => onOpen('${repo.htmlUrl}/releases'),
          onReleasesPage: onReleasesPage,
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

class _ReleaseBrowser extends StatefulWidget {
  final RepositoryDiscovery discovery;
  final ValueChanged<GitHubReleaseAsset> onDownload;
  final VoidCallback onOpenReleases;
  final Future<GitHubReleasePage> Function(int page, bool refresh)
  onReleasesPage;

  const _ReleaseBrowser({
    super.key,
    required this.discovery,
    required this.onDownload,
    required this.onOpenReleases,
    required this.onReleasesPage,
  });

  @override
  State<_ReleaseBrowser> createState() => _ReleaseBrowserState();
}

class _ReleaseBrowserState extends State<_ReleaseBrowser> {
  final TextEditingController _versionSearch = TextEditingController();
  final Map<String, ReleaseAssetFilter> _assetFilters = {};
  ReleaseAssetFilter _preferredFilter = const ReleaseAssetFilter();
  bool _preferenceTouched = false;
  final Set<String> _expandedReleases = {};
  late List<GitHubRelease> _history;
  late int _nextPage;
  late bool _hasMore;
  bool _includePrerelease = true;
  bool _showHistory = false;
  bool _loadingMore = false;
  bool _refreshing = false;
  String? _loadError;
  bool _retryIsRefresh = false;
  String? _releaseNotice;
  DateTime? _updatedAt;
  int _releaseSequence = 0;

  @override
  void initState() {
    super.initState();
    _seedFromDiscovery(widget.discovery);
    _restorePreferences();
  }

  @override
  void didUpdateWidget(covariant _ReleaseBrowser oldWidget) {
    super.didUpdateWidget(oldWidget);
    final next = widget.discovery;
    final previous = oldWidget.discovery;
    if (!identical(next, previous) &&
        next.releases != previous.releases &&
        next.releasePage == 1) {
      _seedFromDiscovery(next, preserveHistory: true);
    }
  }

  void _seedFromDiscovery(
    RepositoryDiscovery discovery, {
    bool preserveHistory = false,
  }) {
    if (!preserveHistory || _history.isEmpty) {
      _history = _deduplicateReleases(discovery.releases);
    } else {
      _history = _deduplicateReleases([...discovery.releases, ..._history]);
    }
    final firstPageNext = discovery.releasePage + 1;
    _nextPage = preserveHistory && _nextPage > firstPageNext
        ? _nextPage
        : firstPageNext;
    _hasMore = preserveHistory
        ? (_hasMore || discovery.releaseHasMore)
        : discovery.releaseHasMore;
    _updatedAt = discovery.releasesUpdatedAt ?? _updatedAt;
  }

  Future<void> _restorePreferences() async {
    final saved = await ReleaseAssetPreferences().load();
    if (!mounted || _preferenceTouched) return;
    if (saved.platform == ReleaseAssetPlatform.any &&
        saved.kind == ReleaseAssetKind.any) {
      return;
    }
    setState(() => _preferredFilter = saved);
  }

  ReleaseAssetFilter _filterFor(GitHubRelease release) =>
      _assetFilters[release.tag] ?? _preferredFilter;

  void _changeAssetFilter(GitHubRelease release, ReleaseAssetFilter filter) {
    final previous = _filterFor(release);
    _preferenceTouched = true;
    final preferenceChanged =
        previous.platform != filter.platform || previous.kind != filter.kind;
    setState(() {
      _assetFilters[release.tag] = filter;
      if (preferenceChanged) {
        _preferredFilter = ReleaseAssetFilter(
          platform: filter.platform,
          kind: filter.kind,
        );
        for (final entry in _assetFilters.entries) {
          _assetFilters[entry.key] = entry.value.copyWith(
            platform: filter.platform,
            kind: filter.kind,
          );
        }
      }
    });
    if (preferenceChanged) ReleaseAssetPreferences().save(filter);
  }

  void _toggleExpanded(GitHubRelease release) {
    setState(() {
      if (!_expandedReleases.remove(release.tag)) {
        _expandedReleases.add(release.tag);
      }
    });
  }

  List<GitHubRelease> _deduplicateReleases(Iterable<GitHubRelease> releases) {
    final seen = <String>{};
    return [
      for (final release in releases)
        if (seen.add(release.tag)) release,
    ];
  }

  Future<void> _loadMore({bool refresh = false}) async {
    if (_loadingMore || _refreshing) return;
    final sequence = ++_releaseSequence;
    setState(() {
      if (refresh) {
        _refreshing = true;
      } else {
        _loadingMore = true;
        _showHistory = true;
      }
      _loadError = null;
    });
    try {
      final page = refresh ? 1 : _nextPage;
      final result = await widget.onReleasesPage(page, refresh);
      if (!mounted || sequence != _releaseSequence) return;
      setState(() {
        if (refresh) {
          // 强制刷新只替换第一页内容，已经加载的更早版本仍保留。
          _history = _deduplicateReleases([...result.releases, ..._history]);
          if (_nextPage < 2) _nextPage = 2;
        } else {
          final existingTags = _history.map((r) => r.tag).toSet();
          _history = [
            ..._history,
            for (final release in result.releases)
              if (existingTags.add(release.tag)) release,
          ];
          _nextPage = page + 1;
        }
        _hasMore = refresh && _nextPage > 2
            ? (_hasMore || result.hasMore)
            : result.hasMore;
        _updatedAt = result.updatedAt ?? _updatedAt;
        _releaseNotice = result.warning;
      });
    } catch (error) {
      if (!mounted || sequence != _releaseSequence) return;
      setState(() {
        _loadError = '历史版本加载失败，已保留当前列表。请重试。';
        _retryIsRefresh = refresh;
      });
    } finally {
      if (mounted && sequence == _releaseSequence) {
        setState(() {
          _loadingMore = false;
          _refreshing = false;
        });
      }
    }
  }

  @override
  void dispose() {
    _versionSearch.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    GitHubRelease? stable;
    GitHubRelease? preview;
    for (final release in _history) {
      if (release.prerelease) {
        preview ??= release;
      } else {
        stable ??= release;
      }
    }
    stable ??= widget.discovery.stable;
    preview ??= widget.discovery.preview;
    final query = _versionSearch.text.trim().toLowerCase();
    final searching = query.isNotEmpty || !_includePrerelease;
    final visibleHistory = [
      for (final release in _history)
        if ((_includePrerelease || !release.prerelease) &&
            (query.isEmpty ||
                release.tag.toLowerCase().contains(query) ||
                release.displayName.toLowerCase().contains(query)))
          release,
    ];
    final latest = <({String title, GitHubRelease release, bool preview})>[
      if (stable != null) (title: '最新稳定版', release: stable, preview: false),
      if (preview != null) (title: '最新预览版', release: preview, preview: true),
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildHistoryToolbar(context),
        if (_releaseNotice != null) ...[
          const SizedBox(height: 8),
          _Notice(_releaseNotice!, icon: Icons.cloud_off_rounded),
        ],
        const SizedBox(height: 12),
        if (_history.isEmpty && latest.isEmpty)
          AppCard(
            child: Row(
              children: [
                Icon(
                  Icons.inventory_2_outlined,
                  color: AppPalette.of(context).faint,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    '暂无公开 Release 资产。可以下载源码 ZIP，或在 GitHub 查看其他版本。',
                    style: TextStyle(
                      color: AppPalette.of(context).muted,
                      fontSize: 12.5,
                    ),
                  ),
                ),
              ],
            ),
          )
        else if (searching || _showHistory)
          if (visibleHistory.isEmpty)
            _ReleaseEmptySearch(onClear: _clearVersionSearch)
          else
            for (final release in visibleHistory) ...[
              _ReleaseCard(
                key: ValueKey('release-${release.tag}'),
                title: release.prerelease ? '预发布版本' : '正式版本',
                release: release,
                preview: release.prerelease,
                filter: _filterFor(release),
                expanded: _expandedReleases.contains(release.tag),
                onFilterChanged: (filter) =>
                    _changeAssetFilter(release, filter),
                onToggleExpanded: () => _toggleExpanded(release),
                onDownload: widget.onDownload,
              ),
              const SizedBox(height: 12),
            ]
        else if (latest.isNotEmpty)
          LayoutBuilder(
            builder: (context, constraints) {
              final twoUp = constraints.maxWidth >= 860 && latest.length > 1;
              if (!twoUp) {
                return Column(
                  children: [
                    for (final item in latest) ...[
                      _ReleaseCard(
                        key: ValueKey('release-${item.release.tag}'),
                        title: item.title,
                        release: item.release,
                        preview: item.preview,
                        filter: _filterFor(item.release),
                        expanded: _expandedReleases.contains(item.release.tag),
                        onFilterChanged: (filter) =>
                            _changeAssetFilter(item.release, filter),
                        onToggleExpanded: () => _toggleExpanded(item.release),
                        onDownload: widget.onDownload,
                      ),
                      const SizedBox(height: 12),
                    ],
                  ],
                );
              }
              return Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (var i = 0; i < latest.length; i++) ...[
                    if (i > 0) const SizedBox(width: 14),
                    Expanded(
                      child: _ReleaseCard(
                        key: ValueKey('release-${latest[i].release.tag}'),
                        title: latest[i].title,
                        release: latest[i].release,
                        preview: latest[i].preview,
                        filter: _filterFor(latest[i].release),
                        expanded: _expandedReleases.contains(
                          latest[i].release.tag,
                        ),
                        onFilterChanged: (filter) =>
                            _changeAssetFilter(latest[i].release, filter),
                        onToggleExpanded: () =>
                            _toggleExpanded(latest[i].release),
                        onDownload: widget.onDownload,
                      ),
                    ),
                  ],
                ],
              );
            },
          ),
        if (!searching &&
            (_showHistory || _history.length > latest.length)) ...[
          const SizedBox(height: 4),
          Text(
            _showHistory
                ? '正在浏览已加载的 ${_history.length} 个版本；展开状态和资产筛选会分别保留。'
                : '已加载 ${_history.length} 个版本；可展开历史列表或在上方搜索版本。',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 11, color: AppPalette.of(context).faint),
          ),
        ],
        if (_loadError != null) ...[
          const SizedBox(height: 10),
          _Notice(_loadError!, icon: Icons.cloud_off_rounded),
        ],
        const SizedBox(height: 10),
        Wrap(
          alignment: WrapAlignment.center,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 10,
          runSpacing: 8,
          children: [
            if (_showHistory || _history.length > latest.length)
              TextButton.icon(
                onPressed: () => setState(() => _showHistory = !_showHistory),
                icon: Icon(
                  _showHistory
                      ? Icons.vertical_align_top_rounded
                      : Icons.history_rounded,
                  size: 17,
                ),
                label: Text(_showHistory ? '只看最新版本' : '浏览已加载历史版本'),
              ),
            if (_hasMore)
              OutlinedButton.icon(
                onPressed: _loadingMore || _refreshing
                    ? null
                    : () => _loadMore(),
                icon: _loadingMore
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.history_rounded, size: 18),
                label: Text(_loadingMore ? '正在加载…' : '加载更多历史版本'),
              ),
            if (_loadError != null)
              TextButton.icon(
                onPressed: _loadingMore || _refreshing
                    ? null
                    : () => _loadMore(refresh: _retryIsRefresh),
                icon: const Icon(Icons.refresh_rounded, size: 17),
                label: Text(_retryIsRefresh ? '重试刷新' : '重试加载'),
              ),
            TextButton.icon(
              onPressed: _refreshing || _loadingMore
                  ? null
                  : () => _loadMore(refresh: true),
              icon: _refreshing
                  ? const SizedBox(
                      width: 15,
                      height: 15,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.sync_rounded, size: 17),
              label: Text(_refreshing ? '正在刷新…' : '刷新版本列表'),
            ),
            TextButton(
              onPressed: widget.onOpenReleases,
              child: const Text('在 GitHub 查看全部版本'),
            ),
          ],
        ),
        if (_updatedAt != null)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(
              '列表更新于 ${formatTime(_updatedAt!)}',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 10.5,
                color: AppPalette.of(context).faint,
              ),
            ),
          ),
      ],
    );
  }

  void _clearVersionSearch() {
    _versionSearch.clear();
    setState(() => _includePrerelease = true);
  }

  Widget _buildHistoryToolbar(BuildContext context) {
    final palette = AppPalette.of(context);
    return AppCard(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      radius: 16,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(Icons.history_rounded, size: 18, color: palette.accent),
              const SizedBox(width: 8),
              Text(
                '版本与历史 Release',
                style: Theme.of(context).textTheme.titleMedium,
              ),
              const Spacer(),
              Flexible(
                child: Text(
                  '已载入 ${_history.length} 个',
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 11, color: palette.faint),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: TextField(
                  key: const ValueKey('release-version-search'),
                  controller: _versionSearch,
                  onChanged: (_) => setState(() {}),
                  textInputAction: TextInputAction.search,
                  style: const TextStyle(fontSize: 12.5),
                  decoration: InputDecoration(
                    isDense: true,
                    hintText: '搜索版本号或标题，如 v3.2',
                    prefixIcon: const Icon(Icons.search_rounded, size: 19),
                    suffixIcon: _versionSearch.text.isEmpty
                        ? null
                        : IconButton(
                            tooltip: '清空版本搜索',
                            onPressed: _clearVersionSearch,
                            icon: const Icon(Icons.close_rounded, size: 17),
                          ),
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 11,
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(11),
                      borderSide: BorderSide(color: palette.border),
                    ),
                    focusedBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(11),
                      borderSide: BorderSide(color: palette.accent),
                    ),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              FilterChip(
                selected: _includePrerelease,
                onSelected: (value) =>
                    setState(() => _includePrerelease = value),
                avatar: const Icon(Icons.science_outlined, size: 16),
                label: const Text('包含预发布'),
                tooltip: '关闭后只显示正式版本',
                visualDensity: VisualDensity.standard,
                materialTapTargetSize: MaterialTapTargetSize.padded,
              ),
              Text(
                '搜索或关闭预发布后，在下方已加载版本中显示结果。',
                style: TextStyle(fontSize: 10.5, color: palette.faint),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _ReleaseEmptySearch extends StatelessWidget {
  final VoidCallback onClear;

  const _ReleaseEmptySearch({required this.onClear});

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 18),
      child: Column(
        children: [
          Icon(Icons.search_off_rounded, color: palette.faint),
          const SizedBox(height: 8),
          Text(
            '已加载的版本中没有匹配项。可清空搜索，或加载更多历史版本。',
            textAlign: TextAlign.center,
            style: TextStyle(color: palette.muted, fontSize: 12),
          ),
          TextButton(onPressed: onClear, child: const Text('清空版本筛选')),
        ],
      ),
    );
  }
}

class _ReleaseCard extends StatelessWidget {
  final String title;
  final GitHubRelease release;
  final bool preview;
  final ReleaseAssetFilter filter;
  final bool expanded;
  final ValueChanged<ReleaseAssetFilter> onFilterChanged;
  final VoidCallback onToggleExpanded;
  final ValueChanged<GitHubReleaseAsset> onDownload;

  const _ReleaseCard({
    super.key,
    required this.title,
    required this.release,
    required this.preview,
    required this.filter,
    required this.expanded,
    required this.onFilterChanged,
    required this.onToggleExpanded,
    required this.onDownload,
  });

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final device = ReleaseDeviceProfile(
      platform: _currentAssetPlatform(),
      androidAbi: NativeBridge.androidAbi,
    );
    final allAssets = release.assets
        .where((asset) => asset.name.isNotEmpty && asset.downloadUrl.isNotEmpty)
        .toList();
    final assets = filterAndRankReleaseAssets(
      allAssets,
      filter: filter,
      device: device,
    );
    final hasFilter = filter.isActive;
    final visible = expanded || hasFilter ? assets : assets.take(6).toList();
    final hiddenByFilter = allAssets.length - assets.length;
    return AppCard(
      padding: const EdgeInsets.fromLTRB(18, 16, 18, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                preview ? Icons.science_outlined : Icons.verified_outlined,
                size: 18,
                color: preview ? palette.warning : palette.accent,
              ),
              const SizedBox(width: 8),
              Flexible(
                child: Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              ),
              const SizedBox(width: 8),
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
          const SizedBox(height: 12),
          _AssetFilterBar(
            filter: filter,
            resultCount: assets.length,
            totalCount: allAssets.length,
            onChanged: onFilterChanged,
          ),
          const Divider(height: 22),
          if (allAssets.isEmpty)
            Text('这个版本没有附带文件。', style: TextStyle(color: palette.muted))
          else if (assets.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 10),
              child: Text(
                '没有符合条件的资产；清空筛选即可恢复全部 ${allAssets.length} 个文件。',
                style: TextStyle(color: palette.muted, fontSize: 12),
              ),
            )
          else
            for (final asset in visible)
              _AssetRow(
                asset: asset,
                rating: rateReleaseAsset(asset, device),
                onDownload: () => onDownload(asset),
              ),
          if (hiddenByFilter > 0)
            Padding(
              padding: const EdgeInsets.only(top: 4, left: 8),
              child: Text(
                '另有 $hiddenByFilter 个资产被筛选条件隐藏，不会被删除。',
                style: TextStyle(fontSize: 10.5, color: palette.faint),
              ),
            ),
          if (assets.length > 6 && !hasFilter)
            TextButton.icon(
              onPressed: onToggleExpanded,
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

ReleaseAssetPlatform _currentAssetPlatform() {
  if (kIsWeb) return ReleaseAssetPlatform.other;
  return switch (defaultTargetPlatform) {
    TargetPlatform.android => ReleaseAssetPlatform.android,
    TargetPlatform.windows => ReleaseAssetPlatform.windows,
    TargetPlatform.linux => ReleaseAssetPlatform.linux,
    TargetPlatform.macOS => ReleaseAssetPlatform.macos,
    TargetPlatform.iOS || TargetPlatform.fuchsia => ReleaseAssetPlatform.other,
  };
}

class _AssetFilterBar extends StatefulWidget {
  final ReleaseAssetFilter filter;
  final int resultCount;
  final int totalCount;
  final ValueChanged<ReleaseAssetFilter> onChanged;

  const _AssetFilterBar({
    required this.filter,
    required this.resultCount,
    required this.totalCount,
    required this.onChanged,
  });

  @override
  State<_AssetFilterBar> createState() => _AssetFilterBarState();
}

class _AssetFilterBarState extends State<_AssetFilterBar> {
  late final TextEditingController _nameSearch = TextEditingController(
    text: widget.filter.query,
  );

  @override
  void didUpdateWidget(covariant _AssetFilterBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    // “清空筛选”或偏好同步会从父层改写 query，必须同步到输入框。
    if (_nameSearch.text != widget.filter.query) {
      _nameSearch.value = TextEditingValue(
        text: widget.filter.query,
        selection: TextSelection.collapsed(offset: widget.filter.query.length),
      );
    }
  }

  @override
  void dispose() {
    _nameSearch.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final filter = widget.filter;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TextField(
          key: const ValueKey('release-asset-name-filter'),
          controller: _nameSearch,
          onChanged: (value) => widget.onChanged(filter.copyWith(query: value)),
          style: const TextStyle(fontSize: 12),
          decoration: InputDecoration(
            isDense: true,
            hintText: '按资产名称筛选，如 arm64、setup、sha256',
            prefixIcon: const Icon(Icons.filter_alt_outlined, size: 18),
            suffixIcon: filter.query.isEmpty
                ? null
                : IconButton(
                    tooltip: '清空资产名称',
                    onPressed: () =>
                        widget.onChanged(filter.copyWith(query: '')),
                    icon: const Icon(Icons.close_rounded, size: 16),
                  ),
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 10,
              vertical: 10,
            ),
            enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(10),
              borderSide: BorderSide(color: palette.border),
            ),
            focusedBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(10),
              borderSide: BorderSide(color: palette.accent),
            ),
          ),
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            _FilterDropdown<ReleaseAssetPlatform>(
              value: filter.platform,
              values: ReleaseAssetPlatform.values,
              label: (value) => value.label,
              onChanged: (value) {
                if (value != null) {
                  widget.onChanged(filter.copyWith(platform: value));
                }
              },
            ),
            _FilterDropdown<ReleaseAssetKind>(
              value: filter.kind,
              values: ReleaseAssetKind.values,
              label: (value) => value.label,
              onChanged: (value) {
                if (value != null) {
                  widget.onChanged(filter.copyWith(kind: value));
                }
              },
            ),
            Text(
              '${widget.resultCount} / ${widget.totalCount} 个文件',
              style: TextStyle(fontSize: 10.5, color: palette.faint),
            ),
            if (filter.isActive)
              TextButton(
                onPressed: () => widget.onChanged(const ReleaseAssetFilter()),
                style: TextButton.styleFrom(
                  minimumSize: const Size(48, 36),
                  tapTargetSize: MaterialTapTargetSize.padded,
                ),
                child: const Text('清空筛选', style: TextStyle(fontSize: 11.5)),
              ),
          ],
        ),
      ],
    );
  }
}

class _FilterDropdown<T> extends StatelessWidget {
  final T value;
  final List<T> values;
  final String Function(T value) label;
  final ValueChanged<T?> onChanged;

  const _FilterDropdown({
    required this.value,
    required this.values,
    required this.label,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Semantics(
      button: true,
      label: '筛选条件：${label(value)}',
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 48),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 9),
          decoration: BoxDecoration(
            color: palette.surfaceAlt.withValues(alpha: 0.55),
            borderRadius: BorderRadius.circular(9),
            border: Border.all(color: palette.border),
          ),
          child: DropdownButtonHideUnderline(
            child: DropdownButton<T>(
              value: value,
              isDense: true,
              borderRadius: BorderRadius.circular(12),
              style: TextStyle(fontSize: 11.5, color: palette.ink),
              items: [
                for (final item in values)
                  DropdownMenuItem<T>(value: item, child: Text(label(item))),
              ],
              onChanged: onChanged,
            ),
          ),
        ),
      ),
    );
  }
}

/// 一个资产一行：左边名字与体积，右边一个明确的下载按钮。
class _AssetRow extends StatelessWidget {
  final GitHubReleaseAsset asset;
  final ReleaseAssetRating rating;
  final VoidCallback onDownload;

  const _AssetRow({
    required this.asset,
    required this.rating,
    required this.onDownload,
  });

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final kind = classifyReleaseAssetKind(asset.name);
    final isChecksum = kind == ReleaseAssetKind.checksum;
    final architectureNote = rating.reasons
        .where(
          (reason) =>
              reason == '匹配当前 ABI' || reason == '通用 ABI' || reason == '其他 ABI',
        )
        .join(' · ');
    // 下载中也能点：控制器会把第二个任务排进队列，这是能力，不是冲突。
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Pressable(
        onTap: onDownload,
        semanticLabel: '下载 ${asset.name}',
        borderRadius: BorderRadius.circular(12),
        child: Container(
          decoration: BoxDecoration(
            color: rating.recommended
                ? palette.accentWash.withValues(alpha: 0.55)
                : null,
            borderRadius: BorderRadius.circular(12),
            border: rating.recommended
                ? Border.all(color: palette.accent.withValues(alpha: 0.22))
                : null,
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
            child: Row(
              children: [
                Icon(
                  isChecksum
                      ? Icons.verified_user_outlined
                      : Icons.file_present_rounded,
                  size: 18,
                  color: rating.recommended ? palette.accent : palette.muted,
                ),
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
                      const SizedBox(height: 4),
                      Wrap(
                        spacing: 7,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text(
                            '${humanBytes(asset.size)} · ${formatCompact(asset.downloadCount)} 次下载',
                            style: TextStyle(
                              fontSize: 10.5,
                              color: palette.faint,
                            ),
                          ),
                          if (kind == ReleaseAssetKind.installer ||
                              kind == ReleaseAssetKind.portable ||
                              kind == ReleaseAssetKind.package ||
                              kind == ReleaseAssetKind.executable)
                            QuietTag(
                              text: switch (kind) {
                                ReleaseAssetKind.installer => '安装版',
                                ReleaseAssetKind.portable => '便携/单文件',
                                ReleaseAssetKind.package => '软件包',
                                ReleaseAssetKind.executable => '可执行文件',
                                _ => '',
                              },
                            ),
                          if (architectureNote.isNotEmpty)
                            QuietTag(
                              text: architectureNote,
                              color: architectureNote == '其他 ABI'
                                  ? palette.warning
                                  : null,
                            ),
                          if (asset.sha256 != null)
                            QuietTag(
                              text: '官方 SHA-256',
                              color: palette.positive,
                            )
                          else if (isChecksum)
                            const QuietTag(text: '摘要/辅助文件'),
                          if (rating.recommended)
                            QuietTag(text: '推荐匹配', color: palette.accent),
                        ],
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                ExcludeSemantics(
                  child: Container(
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
                ),
              ],
            ),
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
