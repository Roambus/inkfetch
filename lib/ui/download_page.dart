import 'package:flutter/material.dart';

import '../core/format.dart';
import '../core/models.dart';
import '../state/app_controller.dart';
import 'history_page.dart';
import 'theme.dart';
import 'widgets.dart';

/// 传输页：所有「正在发生」和「发生过」的下载都在这里。
///
/// 顺序按用户此刻最关心的排：当前任务 → 队列 → 未完成 → 记录。
/// 记录放在最后并默认折叠，因为它只是点缀。
class TransfersPage extends StatelessWidget {
  final AppController controller;
  const TransfersPage({super.key, required this.controller});

  AppController get c => controller;

  @override
  Widget build(BuildContext context) {
    final snapshot = c.snapshot;
    return LayoutBuilder(
      builder: (context, constraints) {
        final pad = constraints.maxWidth < 600 ? 18.0 : 32.0;
        return SingleChildScrollView(
          padding: EdgeInsets.fromLTRB(pad, 22, pad, 36),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: kContentWidth),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  PageHead(
                    title: '传输',
                    subtitle: snapshot == null
                        ? '当前没有下载。回到搜索粘贴一个链接即可开始。'
                        : '进度、来源分配与分片状态。',
                    trailing: snapshot == null
                        ? null
                        : StatusChip(phase: snapshot.phase),
                  ),
                  const SizedBox(height: 20),
                  if (snapshot == null)
                    _buildEmpty(context)
                  else ...[
                    _buildProgress(context, snapshot),
                    if (c.copyingToFolder) ...[
                      const SizedBox(height: 12),
                      _buildCopy(context),
                    ],
                    if (snapshot.error != null) ...[
                      const SizedBox(height: 12),
                      _buildNotice(
                        context,
                        snapshot.error!,
                        severe: snapshot.phase == DownloadPhase.failed,
                      ),
                    ],
                    const SizedBox(height: 12),
                    _buildSites(context, snapshot),
                  ],
                  if (c.queuedUrls.isNotEmpty) ...[
                    const SizedBox(height: 12),
                    _buildQueue(context),
                  ],
                  if (c.incompleteTasks.isNotEmpty) ...[
                    const SizedBox(height: 12),
                    _buildIncomplete(context),
                  ],
                  const SizedBox(height: 12),
                  HistorySection(controller: c),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildEmpty(BuildContext context) {
    return AppCard(
      padding: EdgeInsets.zero,
      child: EmptyState(
        icon: Icons.south_rounded,
        title: '还没有正在进行的下载',
        description: '在搜索页粘贴一个 GitHub 链接开始。断掉的下载会留在这里，随时可以接着下。',
        action: OutlinedButton(
          onPressed: () {
            c.setTab(0);
            c.setDownloadSection(0);
          },
          child: const Text('去搜索'),
        ),
      ),
    );
  }

  /// 进度区：数字是主角，分片带是这台机器真正的样子。
  Widget _buildProgress(BuildContext context, DownloadSnapshot snapshot) {
    final palette = AppPalette.of(context);
    final percent = snapshot.phase == DownloadPhase.completed
        ? 1.0
        : snapshot.progress;
    final verifying = snapshot.phase == DownloadPhase.verifying;
    final preparing = snapshot.phase == DownloadPhase.preparing;
    final running = c.downloading || c.preparing;
    final done = snapshot.phase == DownloadPhase.completed;
    final failed = snapshot.phase == DownloadPhase.failed;
    final activeSpeed =
        snapshot.phase == DownloadPhase.downloading ||
        snapshot.phase == DownloadPhase.paused;

    return AppCard(
      padding: const EdgeInsets.fromLTRB(22, 20, 22, 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      snapshot.filename,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.titleLarge,
                    ),
                    const SizedBox(height: 6),
                    Text(
                      snapshot.destPath.isEmpty
                          ? c.preparationMessage
                          : snapshot.destPath,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 10.5,
                        color: palette.faint,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ],
                ),
              ),
              if (done)
                TweenAnimationBuilder<double>(
                  tween: Tween(begin: 0.6, end: 1),
                  duration: Motion.slow,
                  curve: Motion.emphasized,
                  builder: (context, value, child) =>
                      Transform.scale(scale: value, child: child),
                  child: Container(
                    width: 34,
                    height: 34,
                    decoration: BoxDecoration(
                      color: palette.positive.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(11),
                    ),
                    child: Icon(
                      Icons.check_rounded,
                      size: 19,
                      color: palette.positive,
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 22),
          LayoutBuilder(
            builder: (context, constraints) {
              final compact = constraints.maxWidth < 430;
              final percentBlock = preparing
                  ? Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        SizedBox(
                          width: 22,
                          height: 22,
                          child: CircularProgressIndicator(
                            strokeWidth: 2.4,
                            color: palette.accent,
                          ),
                        ),
                        const SizedBox(width: 12),
                        Text(
                          '正在准备',
                          style: TextStyle(
                            fontSize: compact ? 24 : 29,
                            fontWeight: FontWeight.w700,
                            letterSpacing: -0.6,
                            color: palette.ink,
                          ),
                        ),
                      ],
                    )
                  : Row(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        TweenAnimationBuilder<double>(
                          tween: Tween(begin: 0, end: percent),
                          duration: Motion.base,
                          curve: Motion.out,
                          builder: (context, value, _) => Text(
                            (value * 100).toStringAsFixed(1),
                            style: TextStyle(
                              fontSize: compact ? 44 : 54,
                              fontWeight: FontWeight.w700,
                              letterSpacing: -1.8,
                              height: 0.95,
                              color: failed ? palette.danger : palette.ink,
                              fontFeatures: const [
                                FontFeature.tabularFigures(),
                              ],
                            ),
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.only(bottom: 6, left: 4),
                          child: Text(
                            '%',
                            style: TextStyle(
                              fontSize: 17,
                              fontWeight: FontWeight.w400,
                              color: palette.faint,
                            ),
                          ),
                        ),
                      ],
                    );
              final speedBlock = activeSpeed
                  ? Column(
                      crossAxisAlignment: compact
                          ? CrossAxisAlignment.start
                          : CrossAxisAlignment.end,
                      children: [
                        Text(
                          humanSpeed(snapshot.speedBps),
                          style: dataStyle(
                            size: 21,
                            weight: FontWeight.w600,
                            color: palette.ink,
                          ),
                        ),
                        const SizedBox(height: 3),
                        Text(
                          snapshot.phase == DownloadPhase.paused
                              ? '已暂停'
                              : '实时速度',
                          style: TextStyle(
                            fontSize: 10.5,
                            color: palette.faint,
                          ),
                        ),
                      ],
                    )
                  : done
                  ? Text(
                      humanBytes(snapshot.total),
                      style: dataStyle(
                        size: 21,
                        weight: FontWeight.w600,
                        color: palette.positive,
                      ),
                    )
                  : const SizedBox.shrink();
              if (compact) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    percentBlock,
                    if (activeSpeed || done) ...[
                      const SizedBox(height: 10),
                      speedBlock,
                    ],
                  ],
                );
              }
              return Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [percentBlock, const Spacer(), speedBlock],
              );
            },
          ),
          const SizedBox(height: 18),
          if (preparing) ...[
            const SizedBox(height: 22),
            Meter(value: null, height: 10),
            const SizedBox(height: 14),
            Text(
              c.probing && c.probeMessage.isNotEmpty
                  ? c.probeMessage
                  : '正在解析链接、检查文件大小和可用下载通道。通常只需几秒。',
              style: TextStyle(fontSize: 12, color: palette.muted, height: 1.6),
            ),
            const SizedBox(height: 18),
          ] else if (!verifying) ...[
            ShardBand(chunkMap: snapshot.chunkMap, height: 46),
            if (snapshot.sites.isNotEmpty) ...[
              const SizedBox(height: 14),
              Wrap(
                spacing: 14,
                runSpacing: 7,
                children: [
                  for (var i = 0; i < snapshot.sites.length; i++)
                    LegendDot(
                      color: palette.site(i),
                      label: snapshot.sites[i].name,
                    ),
                  LegendDot(color: palette.danger, label: '重试中'),
                  LegendDot(color: palette.surfaceAlt, label: '待下载'),
                ],
              ),
              if (snapshot.poolReady > 0 || snapshot.poolStandby > 0) ...[
                const SizedBox(height: 11),
                _poolStrip(context, snapshot),
              ],
              if (snapshot.globalDegraded) ...[
                const SizedBox(height: 8),
                _degradedNotice(context),
              ],
            ],
          ] else
            Meter(value: null, height: 46),
          const SizedBox(height: 11),
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            spacing: 12,
            runSpacing: 4,
            children: [
              Text(
                '${humanBytes(snapshot.downloaded)} / '
                '${snapshot.total > 0 ? humanBytes(snapshot.total) : '未知大小'}',
                style: TextStyle(
                  fontSize: 11,
                  color: palette.muted,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
              Text(
                preparing
                    ? '准备阶段不会写入文件'
                    : verifying
                    ? '正在校验 SHA-256…'
                    : '${snapshot.chunkMap.length} 分片 · ${snapshot.sites.length} 个源',
                style: TextStyle(
                  fontSize: 11,
                  color: verifying ? palette.accent : palette.faint,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
          const SizedBox(height: 20),
          Divider(height: 1, color: palette.border),
          const SizedBox(height: 18),
          ReadingStrip(
            items: [
              Reading(
                label: '已下载',
                value: humanBytes(snapshot.downloaded),
                valueSize: 16,
              ),
              Reading(
                label: '剩余时间',
                value: snapshot.phase == DownloadPhase.downloading
                    ? humanDuration(snapshot.etaSecs)
                    : '—',
                valueSize: 16,
              ),
              Reading(
                label: '耗时',
                value: humanDuration(snapshot.elapsedMs ~/ 1000),
                valueSize: 16,
              ),
              Reading(
                label: '平均速度',
                value: snapshot.elapsedMs > 0
                    ? humanSpeed(
                        (snapshot.downloaded / (snapshot.elapsedMs / 1000.0))
                            .round(),
                      )
                    : '—',
                valueSize: 16,
              ),
            ],
          ),
          const SizedBox(height: 20),
          _actions(context, snapshot, running, done, failed),
        ],
      ),
    );
  }

  Widget _actions(
    BuildContext context,
    DownloadSnapshot snapshot,
    bool running,
    bool done,
    bool failed,
  ) {
    final palette = AppPalette.of(context);
    return Wrap(
      spacing: 9,
      runSpacing: 9,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        if (snapshot.phase == DownloadPhase.preparing)
          OutlinedButton.icon(
            onPressed: c.cancelDownload,
            icon: const Icon(Icons.close_rounded, size: 16),
            label: const Text('取消准备'),
          ),
        if (running && snapshot.phase == DownloadPhase.downloading)
          OutlinedButton.icon(
            onPressed: c.pauseDownload,
            icon: const Icon(Icons.pause_rounded, size: 15),
            label: const Text('暂停'),
          ),
        if (running && snapshot.phase == DownloadPhase.paused) ...[
          FilledButton.icon(
            onPressed: c.resumeDownload,
            icon: const Icon(Icons.play_arrow_rounded, size: 15),
            label: const Text('继续'),
          ),
          // 暂停的任务也要能删：暂停只是把传输停住，任务还占着位置。
          // 不给这个入口的话，用户只能先取消、再删，多绕一步。
          TextButton(
            onPressed: c.deleteCurrentPartial,
            child: Text('删除未完成文件', style: TextStyle(color: palette.muted)),
          ),
        ],
        if (running && snapshot.phase != DownloadPhase.preparing)
          OutlinedButton.icon(
            onPressed: c.cancelDownload,
            icon: const Icon(Icons.close_rounded, size: 15),
            label: const Text('取消'),
          ),
        if (!running && done) ...[
          FilledButton.icon(
            onPressed: c.openCurrentFile,
            icon: const Icon(Icons.north_east_rounded, size: 15),
            label: const Text('打开文件'),
          ),
          OutlinedButton.icon(
            onPressed: c.openCurrentFolder,
            icon: const Icon(Icons.folder_outlined, size: 15),
            label: const Text('打开文件夹'),
          ),
          TextButton(onPressed: c.clearTask, child: const Text('新的下载')),
        ],
        if (!running && failed) ...[
          FilledButton(onPressed: c.startDownload, child: const Text('重新下载')),
          OutlinedButton(onPressed: c.clearTask, child: const Text('新的下载')),
          TextButton(
            onPressed: c.deleteCurrentPartial,
            child: Text('删除未完成文件', style: TextStyle(color: palette.muted)),
          ),
        ],
        if (!running && snapshot.phase == DownloadPhase.cancelled) ...[
          FilledButton(onPressed: c.startDownload, child: const Text('继续下载')),
          OutlinedButton(onPressed: c.clearTask, child: const Text('新的下载')),
          TextButton(
            onPressed: c.deleteCurrentPartial,
            child: Text('删除未完成文件', style: TextStyle(color: palette.muted)),
          ),
        ],
      ],
    );
  }

  Widget _buildCopy(BuildContext context) {
    final palette = AppPalette.of(context);
    return AppCard(
      padding: const EdgeInsets.fromLTRB(20, 18, 20, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SectionHeader(
            title: '正在复制到所选文件夹',
            subtitle: '复制完成后会删除应用目录中的临时文件',
          ),
          const SizedBox(height: 14),
          Meter(value: c.copyProgress),
          const SizedBox(height: 10),
          Row(
            children: [
              Text(
                '${(c.copyProgress * 100).toStringAsFixed(1)}%',
                style: dataStyle(
                  size: 11,
                  weight: FontWeight.w400,
                  color: palette.muted,
                  letterSpacing: 0,
                ),
              ),
              const Spacer(),
              TextButton(
                onPressed: c.cancelFolderCopy,
                child: const Text('取消复制'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildNotice(
    BuildContext context,
    String message, {
    bool severe = false,
  }) {
    final palette = AppPalette.of(context);
    final color = severe ? palette.danger : palette.warning;
    return AppCard(
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
      color: color.withValues(alpha: 0.05),
      child: Row(
        children: [
          Icon(Icons.info_outline_rounded, size: 15, color: color),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              message,
              style: TextStyle(
                fontSize: 12,
                color: palette.muted,
                height: 1.55,
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 来源分配：默认收起。想知道「谁在供给这个文件」的人点开看。
  Widget _buildSites(BuildContext context, DownloadSnapshot snapshot) {
    final palette = AppPalette.of(context);
    final promoted =
        snapshot.sites.where((s) => s.promoted).length;
    return AppCard(
      padding: const EdgeInsets.fromLTRB(20, 14, 20, 12),
      child: Collapsible(
        title: '来源分配',
        subtitle: snapshot.sites.isEmpty
            ? '暂无来源信息'
            : '${snapshot.sites.length} 个源，按实测速度加权分配线程'
                  '${promoted > 0 ? ' · $promoted 个来自候选池' : ''}',
        trailing: snapshot.sites.isEmpty
            ? null
            : QuietTag(text: '${snapshot.sites.length} 源'),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (var i = 0; i < snapshot.sites.length; i++) ...[
              if (i > 0) Divider(height: 1, color: palette.border),
              SiteLaneRow(site: snapshot.sites[i], index: i),
            ],
            const SizedBox(height: 8),
            _poolNote(context, snapshot),
          ],
        ),
      ),
    );
  }

  /// 候选池状态条：让「还有多少人能顶上」一眼可见。
  ///
  /// 这条信息以前根本不存在——用户只能看到当前在跑的几个源，某个源一挂
  /// 就只能干等重试。现在把待命 / 储备 / 已启用三档摆在明面上，下载过程
  /// 才是可解释的。
  Widget _poolStrip(BuildContext context, DownloadSnapshot snapshot) {
    final palette = AppPalette.of(context);
    return Row(
      children: [
        Icon(Icons.layers_outlined, size: 13, color: palette.faint),
        const SizedBox(width: 7),
        Expanded(
          child: Text(
            '候选池 ${snapshot.poolReady} 个待命 · ${snapshot.poolStandby} 个储备'
            '${snapshot.promotedSites > 0 ? ' · 已启用 ${snapshot.promotedSites} 个替补' : ''}',
            style: TextStyle(fontSize: 11, color: palette.faint, height: 1.5),
          ),
        ),
      ],
    );
  }

  /// 整体网络变慢的提示。
  ///
  /// 这个信号以前算了但没人消费——用户只看到「变慢了」却不知道为什么，
  /// 也不知道程序在做什么。现在它既驱动候选池换源，也在这里把原因讲清楚。
  Widget _degradedNotice(BuildContext context) {
    final palette = AppPalette.of(context);
    return Row(
      children: [
        Icon(Icons.trending_down_rounded, size: 13, color: palette.warning),
        const SizedBox(width: 7),
        Expanded(
          child: Text(
            '整体网络变慢，已启用备用源顶替',
            style: TextStyle(
              fontSize: 11,
              color: palette.warning,
              height: 1.5,
            ),
          ),
        ),
      ],
    );
  }

  /// 展开后的候选池说明。
  Widget _poolNote(BuildContext context, DownloadSnapshot snapshot) {
    final palette = AppPalette.of(context);
    final ready = snapshot.poolReady;
    final standby = snapshot.poolStandby;
    final promoted = snapshot.promotedSites;
    if (ready == 0 && standby == 0 && promoted == 0) {
      return Text(
        '失效源会自动降权或停用。',
        style: TextStyle(fontSize: 11, color: palette.faint, height: 1.6),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '候选池：$ready 个待命 · $standby 个储备'
          '${promoted > 0 ? ' · 已启用 $promoted 个' : ''}',
          style: TextStyle(fontSize: 11, color: palette.muted, height: 1.6),
        ),
        const SizedBox(height: 3),
        Text(
          '待命源已经测过并校验过内容，随时可以顶上；储备源会在后台测速备用。',
          style: TextStyle(fontSize: 11, color: palette.faint, height: 1.6),
        ),
      ],
    );
  }

  Widget _buildQueue(BuildContext context) {
    final palette = AppPalette.of(context);
    return AppCard(
      padding: const EdgeInsets.fromLTRB(20, 18, 20, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SectionHeader(
            title: '下载队列',
            subtitle: '当前任务结束后依次下载，共 ${c.queuedUrls.length} 个',
            trailing: TextButton(
              onPressed: c.clearQueue,
              child: const Text('清空'),
            ),
          ),
          const SizedBox(height: 8),
          for (var i = 0; i < c.queuedUrls.length; i++) ...[
            if (i > 0) Divider(height: 1, color: palette.border),
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Row(
                children: [
                  SizedBox(
                    width: 20,
                    child: Text(
                      '${i + 1}',
                      style: dataStyle(
                        size: 10.5,
                        weight: FontWeight.w400,
                        color: palette.faint,
                        letterSpacing: 0,
                      ),
                    ),
                  ),
                  Expanded(
                    child: Text(
                      c.queuedUrls[i],
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontFamily: kMono,
                        fontFamilyFallback: kMonoFallback,
                        fontSize: 11,
                        color: palette.muted,
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: '移出队列',
                    onPressed: () => c.cancelQueued(i),
                    icon: const Icon(Icons.close_rounded, size: 14),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildIncomplete(BuildContext context) {
    final palette = AppPalette.of(context);
    return AppCard(
      padding: const EdgeInsets.fromLTRB(20, 18, 20, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SectionHeader(title: '未完成的下载', subtitle: '已完成的分片不会重复下载'),
          const SizedBox(height: 12),
          for (final task in c.incompleteTasks) ...[
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          task.filename,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ),
                      Text(
                        '${(task.progress * 100).toStringAsFixed(0)}%',
                        style: dataStyle(
                          size: 11.5,
                          color: palette.muted,
                          letterSpacing: 0,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Meter(value: task.progress, height: 3),
                  const SizedBox(height: 5),
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          '${humanBytes(task.downloaded)} / ${humanBytes(task.total)} · '
                          '${task.completedChunks}/${task.chunkCount} 分片',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 10.5,
                            color: palette.faint,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ),
                      TextButton(
                        onPressed: () => c.resumeIncomplete(task),
                        child: const Text('继续'),
                      ),
                      TextButton(
                        onPressed: () => c.deleteIncomplete(task),
                        child: const Text('删除'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            if (task != c.incompleteTasks.last)
              Divider(height: 1, color: palette.border),
          ],
        ],
      ),
    );
  }
}
