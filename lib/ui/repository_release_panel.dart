import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../core/discovery.dart';
import '../core/format.dart';
import '../core/github_release.dart';
import '../core/platform.dart';
import '../state/translation_controller.dart';
import 'document_card.dart';
import 'theme.dart';
import 'widgets.dart';

/// 仓库详情页的「版本与文件」+「版本说明」区域。
///
/// 只渲染当前选中的版本；版本选择器负责切换版本和加载更多历史版本，
/// 版本说明卡片与选择器始终使用同一个 [GitHubRelease]。
class RepositoryReleasePanel extends StatefulWidget {
  final RepositoryDiscovery discovery;
  final ValueChanged<GitHubReleaseAsset> onDownload;
  final VoidCallback onOpenReleases;
  final Future<GitHubReleasePage> Function(int page, bool refresh)
  onReleasesPage;
  final TranslationController translation;

  const RepositoryReleasePanel({
    super.key,
    required this.discovery,
    required this.onDownload,
    required this.onOpenReleases,
    required this.onReleasesPage,
    required this.translation,
  });

  @override
  State<RepositoryReleasePanel> createState() => _RepositoryReleasePanelState();
}

class _RepositoryReleasePanelState extends State<RepositoryReleasePanel> {
  late List<GitHubRelease> _history;
  String? _selectedTag;
  bool _showAllAssets = false;
  late int _nextPage;
  late bool _hasMore;
  bool _loadingMore = false;
  bool _refreshing = false;
  String? _loadError;
  String? _releaseNotice;
  DateTime? _updatedAt;
  int _releaseSequence = 0;

  @override
  void initState() {
    super.initState();
    _seedFromDiscovery(widget.discovery);
    _ensureSelection();
  }

  @override
  void didUpdateWidget(covariant RepositoryReleasePanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    final next = widget.discovery;
    final previous = oldWidget.discovery;
    if (!identical(next, previous) &&
        next.releases != previous.releases &&
        next.releasePage == 1) {
      _seedFromDiscovery(next, preserveHistory: true);
      _ensureSelection();
    }
  }

  void _seedFromDiscovery(
    RepositoryDiscovery discovery, {
    bool preserveHistory = false,
  }) {
    final initial = <GitHubRelease>[
      ...discovery.releases,
      if (discovery.releases.isEmpty) ...[
        if (discovery.stable != null) discovery.stable!,
        if (discovery.preview != null &&
            discovery.preview!.tag != discovery.stable?.tag)
          discovery.preview!,
      ],
    ];
    if (!preserveHistory || _history.isEmpty) {
      _history = _deduplicateReleases(initial);
    } else {
      _history = _deduplicateReleases([...initial, ..._history]);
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

  void _ensureSelection() {
    if (_history.isEmpty) {
      _selectedTag = null;
      return;
    }
    final current = _selectedTag;
    if (current == null || !_history.any((r) => r.tag == current)) {
      // API 默认按发布时间倒序返回；没有选中项时选最新版本（含预发布）。
      _selectedTag = _history.first.tag;
    }
  }

  List<GitHubRelease> _deduplicateReleases(Iterable<GitHubRelease> releases) {
    final seen = <String>{};
    return [
      for (final release in releases)
        if (release.tag.isNotEmpty && seen.add(release.tag)) release,
    ];
  }

  GitHubRelease? get _selected {
    if (_history.isEmpty) return null;
    final tag = _selectedTag;
    if (tag == null) return _history.first;
    for (final release in _history) {
      if (release.tag == tag) return release;
    }
    return _history.first;
  }

  Future<void> _loadMore({bool refresh = false}) async {
    if (_loadingMore || _refreshing) return;
    final sequence = ++_releaseSequence;
    setState(() {
      if (refresh) {
        _refreshing = true;
      } else {
        _loadingMore = true;
      }
      _loadError = null;
    });
    try {
      final page = refresh ? 1 : _nextPage;
      final result = await widget.onReleasesPage(page, refresh);
      if (!mounted || sequence != _releaseSequence) return;
      setState(() {
        if (refresh) {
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
        _ensureSelection();
      });
    } catch (error) {
      if (!mounted || sequence != _releaseSequence) return;
      setState(() {
        _loadError = '版本列表加载失败，已保留当前列表，请重试。';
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

  Future<void> _showVersionPicker() async {
    final selected = await showDialog<String>(
      context: context,
      builder: (dialogContext) {
        return Dialog(
          backgroundColor: Colors.transparent,
          insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 40),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 460, maxHeight: 560),
            child: StatefulBuilder(
              builder: (context, setDialogState) {
                final palette = AppPalette.of(context);
                final theme = Theme.of(context);
                return AppCard(
                  padding: const EdgeInsets.fromLTRB(16, 14, 16, 10),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          Icon(
                            Icons.history_rounded,
                            size: 18,
                            color: palette.accent,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              '选择版本',
                              style: theme.textTheme.titleMedium,
                            ),
                          ),
                          IconButton(
                            tooltip: '关闭',
                            onPressed: () => Navigator.of(dialogContext).pop(),
                            icon: const Icon(Icons.close_rounded, size: 19),
                          ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      Flexible(
                        child: ListView.builder(
                          shrinkWrap: true,
                          itemCount: _history.length,
                          itemBuilder: (context, index) {
                            final release = _history[index];
                            final isSelected = release.tag == _selectedTag;
                            final meta = [
                              if (release.displayName != release.tag)
                                release.displayName,
                              if (release.publishedAt != null)
                                formatTime(release.publishedAt!),
                            ].join(' · ');
                            return ListTile(
                              key: ValueKey('version-option-${release.tag}'),
                              dense: true,
                              selected: isSelected,
                              contentPadding: const EdgeInsets.symmetric(
                                horizontal: 6,
                              ),
                              title: Wrap(
                                spacing: 8,
                                runSpacing: 4,
                                crossAxisAlignment: WrapCrossAlignment.center,
                                children: [
                                  Text(
                                    release.tag,
                                    style: TextStyle(
                                      fontWeight: FontWeight.w700,
                                      color: palette.ink,
                                    ),
                                  ),
                                  QuietTag(
                                    text: release.prerelease ? '预发布' : '正式版',
                                    color: release.prerelease
                                        ? palette.warning
                                        : null,
                                  ),
                                ],
                              ),
                              subtitle: meta.isEmpty
                                  ? null
                                  : Padding(
                                      padding: const EdgeInsets.only(top: 3),
                                      child: Text(
                                        meta,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 11.5,
                                          color: palette.muted,
                                        ),
                                      ),
                                    ),
                              trailing: isSelected
                                  ? Icon(
                                      Icons.check_rounded,
                                      size: 19,
                                      color: palette.accent,
                                    )
                                  : null,
                              onTap: () =>
                                  Navigator.of(dialogContext).pop(release.tag),
                            );
                          },
                        ),
                      ),
                      if (_loadError != null) ...[
                        const SizedBox(height: 6),
                        Text(
                          _loadError!,
                          style: TextStyle(fontSize: 11.5, color: palette.danger),
                        ),
                      ],
                      if (_hasMore || _loadingMore)
                        Padding(
                          padding: const EdgeInsets.only(top: 6),
                          child: OutlinedButton.icon(
                            key: const ValueKey('release-load-more'),
                            onPressed: _loadingMore
                                ? null
                                : () async {
                                    await _loadMore();
                                    if (mounted) {
                                      setDialogState(() {});
                                    }
                                  },
                            icon: _loadingMore
                                ? const SizedBox(
                                    width: 14,
                                    height: 14,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                    ),
                                  )
                                : const Icon(Icons.expand_more_rounded, size: 18),
                            label: Text(
                              _loadingMore ? '正在加载更多版本…' : '加载更多版本',
                            ),
                          ),
                        ),
                    ],
                  ),
                );
              },
            ),
          ),
        );
      },
    );
    if (!mounted || selected == null) return;
    setState(() {
      _selectedTag = selected;
      _showAllAssets = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final repo = widget.discovery.repository;
    if (_history.isEmpty) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_releaseNotice != null) ...[
            _PanelNotice(
              message: _releaseNotice!,
              icon: Icons.cloud_off_rounded,
            ),
            const SizedBox(height: 8),
          ],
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
          const SizedBox(height: 12),
          Wrap(
            alignment: WrapAlignment.center,
            spacing: 8,
            children: [
              TextButton.icon(
                onPressed: _refreshing ? null : () => _loadMore(refresh: true),
                icon: _refreshing
                    ? const SizedBox(
                        width: 14,
                        height: 14,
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
        ],
      );
    }

    final release = _selected ?? _history.first;
    final device = ReleaseDeviceProfile(
      platform: _currentAssetPlatform(),
      androidAbi: NativeBridge.androidAbi,
    );
    final allAssets = release.assets
        .where((asset) => asset.name.isNotEmpty && asset.downloadUrl.isNotEmpty)
        .toList();
    final ranked = filterAndRankReleaseAssets(
      allAssets,
      filter: const ReleaseAssetFilter(),
      device: device,
    );
    final visible = _showAllAssets ? ranked : ranked.take(6).toList();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_releaseNotice != null) ...[
          _PanelNotice(
            message: _releaseNotice!,
            icon: Icons.cloud_off_rounded,
          ),
          const SizedBox(height: 8),
        ],
        AppCard(
          padding: const EdgeInsets.fromLTRB(18, 16, 18, 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Icon(
                      release.prerelease
                          ? Icons.science_outlined
                          : Icons.verified_outlined,
                      size: 18,
                      color: release.prerelease
                          ? palette.warning
                          : palette.accent,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Wrap(
                          spacing: 8,
                          runSpacing: 4,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            Text(
                              '版本与文件',
                              style: Theme.of(context).textTheme.titleMedium,
                            ),
                            QuietTag(
                              text: release.prerelease ? '预发布' : '正式版',
                              color: release.prerelease
                                  ? palette.warning
                                  : null,
                            ),
                          ],
                        ),
                        if (release.displayName != release.tag) ...[
                          const SizedBox(height: 4),
                          Text(
                            release.displayName,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12.5,
                              color: palette.muted,
                            ),
                          ),
                        ],
                        if (release.publishedAt != null) ...[
                          const SizedBox(height: 4),
                          Text(
                            formatTime(release.publishedAt!),
                            style: TextStyle(fontSize: 11, color: palette.faint),
                          ),
                        ],
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  OutlinedButton.icon(
                    key: const ValueKey('release-version-selector'),
                    onPressed: _showVersionPicker,
                    icon: const Icon(Icons.expand_more_rounded, size: 18),
                    label: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 180),
                      child: Text(
                        release.tag,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ),
                ],
              ),
              const Divider(height: 24),
              if (allAssets.isEmpty)
                Text(
                  '这个版本没有附带文件。',
                  style: TextStyle(color: palette.muted),
                )
              else
                for (final asset in visible)
                  _AssetRow(
                    asset: asset,
                    rating: rateReleaseAsset(asset, device),
                    onDownload: () => widget.onDownload(asset),
                  ),
              if (ranked.length > 6)
                TextButton.icon(
                  onPressed: () =>
                      setState(() => _showAllAssets = !_showAllAssets),
                  icon: Icon(
                    _showAllAssets
                        ? Icons.expand_less_rounded
                        : Icons.expand_more_rounded,
                    size: 17,
                  ),
                  label: Text(
                    _showAllAssets ? '收起文件列表' : '展开全部 ${ranked.length} 个文件',
                  ),
                ),
              const SizedBox(height: 2),
              Wrap(
                alignment: WrapAlignment.end,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 6,
                runSpacing: 4,
                children: [
                  TextButton.icon(
                    onPressed: _refreshing || _loadingMore
                        ? null
                        : () => _loadMore(refresh: true),
                    icon: _refreshing
                        ? const SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.sync_rounded, size: 16),
                    label: Text(
                      _refreshing ? '正在刷新…' : '刷新版本列表',
                      style: const TextStyle(fontSize: 11.5),
                    ),
                  ),
                  TextButton(
                    onPressed: widget.onOpenReleases,
                    child: const Text(
                      '在 GitHub 查看全部版本',
                      style: TextStyle(fontSize: 11.5),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        if (_loadError != null) ...[
          const SizedBox(height: 8),
          _PanelNotice(message: _loadError!, icon: Icons.cloud_off_rounded),
        ],
        if (_updatedAt != null) ...[
          const SizedBox(height: 6),
          Text(
            '已加载 ${_history.length} 个版本 · 列表更新于 ${formatTime(_updatedAt!)}',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 10.5, color: palette.faint),
          ),
        ],
        const SizedBox(height: 16),
        MarkdownDocumentCard(
          key: ValueKey('release-notes-${repo.fullName}-${release.tag}'),
          title: '版本说明',
          markdown: release.body,
          repo: repo,
          path: null,
          tag: release.tag,
          translation: widget.translation,
          discriminator: 'release:${repo.fullName}@${release.tag}',
          emptyText: '这个版本没有填写发布说明。',
        ),
      ],
    );
  }
}

class _PanelNotice extends StatelessWidget {
  final String message;
  final IconData icon;

  const _PanelNotice({required this.message, required this.icon});

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
      decoration: BoxDecoration(
        color: palette.surfaceAlt,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: palette.border),
      ),
      child: Row(
        children: [
          Icon(icon, size: 16, color: palette.muted),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              message,
              style: TextStyle(fontSize: 11.5, color: palette.muted),
            ),
          ),
        ],
      ),
    );
  }
}

String _formatCompact(int value) {
  if (value >= 1000000) return '${(value / 1000000).toStringAsFixed(1)}M';
  if (value >= 1000) return '${(value / 1000).toStringAsFixed(1)}k';
  return '$value';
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
                            '${humanBytes(asset.size)} · ${_formatCompact(asset.downloadCount)} 次下载',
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
