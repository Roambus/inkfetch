import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/download_error.dart';
import '../core/format.dart';
import '../core/models.dart';
import '../core/platform.dart';
import '../state/app_controller.dart';
import 'history_page.dart';
import 'theme.dart';
import 'widgets.dart';
import 'dialogs.dart';

/// 任务芯片：状态点 + 文件名 + 进度条，切任务时一眼能看出哪个在跑/暂停/完成。
class _TaskChip extends StatelessWidget {
  final DownloadTaskSession task;
  final bool selected;
  final VoidCallback onSelected;

  const _TaskChip({
    super.key,
    required this.task,
    required this.selected,
    required this.onSelected,
  });

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final paletteColors = palette;
    final snapshot = task.snapshot;
    final phase = snapshot?.phase;
    final double progress;
    if (phase == DownloadPhase.completed) {
      progress = 1;
    } else if (phase == DownloadPhase.verifying &&
        (snapshot?.verifyTotalBytes ?? 0) > 0) {
      progress = ((snapshot!.verifiedBytes ?? 0) / snapshot.verifyTotalBytes!)
          .clamp(0.0, 1.0);
    } else {
      progress = (snapshot?.progress ?? 0).clamp(0.0, 1.0);
    }
    final Color color;
    final IconData icon;
    final String statusText;
    if (task.queued) {
      color = paletteColors.muted;
      icon = Icons.schedule_rounded;
      statusText = '排队中';
    } else {
      switch (phase) {
        case DownloadPhase.completed:
          color = paletteColors.positive;
          icon = Icons.check_circle_outline_rounded;
          statusText = '已完成';
        case DownloadPhase.failed:
          color = paletteColors.danger;
          icon = Icons.error_outline_rounded;
          statusText = '失败';
        case DownloadPhase.paused:
          color = paletteColors.warning;
          icon = Icons.pause_circle_outline_rounded;
          statusText = '已暂停';
        case DownloadPhase.verifying:
          color = paletteColors.info;
          icon = Icons.verified_outlined;
          statusText = '校验 ${(progress * 100).round()}%';
        case DownloadPhase.preparing:
          color = paletteColors.info;
          icon = Icons.manage_search_rounded;
          statusText = '准备中';
        case DownloadPhase.cancelled:
          color = paletteColors.muted;
          icon = Icons.cancel_outlined;
          statusText = '已取消';
        case DownloadPhase.downloading:
        case null:
          color = paletteColors.accent;
          icon = Icons.downloading_rounded;
          statusText = '${(progress * 100).clamp(0, 100).toStringAsFixed(0)}%';
      }
    }
    return ChoiceChip(
      selected: selected,
      onSelected: (_) => onSelected(),
      avatar: Icon(icon, size: 15, color: color),
      label: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 210),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              snapshot?.filename ?? task.inputUrl,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            const SizedBox(height: 3),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox(
                  width: 74,
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(2),
                    child: LinearProgressIndicator(
                      value: task.queued ? 0 : progress,
                      minHeight: 3,
                      backgroundColor: paletteColors.surfaceAlt,
                      valueColor: AlwaysStoppedAnimation<Color>(color),
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                Text(
                  statusText,
                  style: TextStyle(
                    fontSize: 11,
                    color: paletteColors.muted,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// 准备阶段的三步指示：解析链接 → 探测可用源 → 开始写入。
class _PrepareStep extends StatelessWidget {
  final String label;
  final bool active;
  final bool done;

  const _PrepareStep({
    required this.label,
    required this.active,
    required this.done,
  });

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final color = done
        ? palette.positive
        : active
        ? palette.accent
        : palette.faint;
    return Expanded(
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 8,
            height: 8,
            decoration: BoxDecoration(color: color, shape: BoxShape.circle),
          ),
          const SizedBox(width: 6),
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11.5,
                color: active || done ? palette.ink : palette.faint,
                fontWeight: active ? FontWeight.w600 : FontWeight.w400,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 传输页：所有「正在发生」和「发生过」的下载都在这里。
///
/// 顺序按用户此刻最关心的排：当前任务 → 队列 → 未完成 → 记录。
/// 记录放在最后并默认折叠，因为它只是点缀。
class TransfersPage extends StatefulWidget {
  final AppController controller;
  const TransfersPage({super.key, required this.controller});

  @override
  State<TransfersPage> createState() => _TransfersPageState();
}

class _TransfersPageState extends State<TransfersPage> {
  final ScrollController _taskChips = ScrollController();
  final Map<String, GlobalKey> _chipKeys = {};
  String? _lastSelectedId;
  int _lastTaskCount = 0;

  AppController get c => widget.controller;

  GlobalKey _chipKeyFor(String taskId) =>
      _chipKeys.putIfAbsent(taskId, () => GlobalKey());

  @override
  void dispose() {
    _taskChips.dispose();
    super.dispose();
  }

  void _scheduleSelectedChipScroll() {
    final selectedId = c.selectedTaskId;
    final count = c.tasks.length;
    if (selectedId == _lastSelectedId && count == _lastTaskCount) return;
    _lastSelectedId = selectedId;
    _lastTaskCount = count;
    // 清理已删除任务的定位 key，避免长时间使用后无限增长。
    final aliveIds = c.tasks.map((task) => task.taskId).toSet();
    _chipKeys.removeWhere((id, _) => !aliveIds.contains(id));
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_taskChips.hasClients) return;
      final key = _chipKeys[selectedId];
      final chipContext = key?.currentContext;
      if (chipContext == null) return;
      // 按 chip 的实际布局宽度居中滚入视口，不再用固定 128px 估算位置。
      Scrollable.ensureVisible(
        chipContext,
        alignment: 0.5,
        duration: Motion.durationOf(context, Motion.base),
        curve: Motion.out,
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    // 只有控制器低频结构通知（任务增删、阶段变化、设置变更）重建整页；
    // 300ms 一次的进度心跳由下方各叶子 ValueListenableBuilder 局部消费。
    return ListenableBuilder(
      listenable: c,
      builder: (context, _) => _buildTransfersPage(context),
    );
  }

  Widget _buildProgressArea(BuildContext context) {
    return ValueListenableBuilder<DownloadSnapshot?>(
      valueListenable: c.downloadProgress,
      builder: (context, snapshot, _) {
        final current = snapshot ?? c.snapshot;
        if (current == null) return _buildEmpty(context);
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _buildProgress(context, current),
            if (c.copyingToFolder) ...[
              const SizedBox(height: 12),
              _buildCopy(context),
            ],
            if (current.notice != null) ...[
              const SizedBox(height: 12),
              _buildNotice(context, current.notice!),
            ],
            if (current.error != null) ...[
              const SizedBox(height: 12),
              _buildTaskError(context, current),
            ],
            const SizedBox(height: 12),
            _buildSites(context, current),
          ],
        );
      },
    );
  }

  Widget _buildTransfersPage(BuildContext context) {
    _scheduleSelectedChipScroll();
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
                  ValueListenableBuilder<DownloadSnapshot?>(
                    valueListenable: c.downloadProgress,
                    builder: (context, snapshot, _) {
                      final headSnapshot = snapshot ?? c.snapshot;
                      return PageHead(
                        title: '传输',
                        subtitle: headSnapshot == null
                            ? '当前没有下载。回到搜索粘贴一个链接即可开始。'
                            : '进度、来源分配与分片状态。',
                        trailing: headSnapshot == null
                            ? null
                            : StatusChip(phase: headSnapshot.phase),
                      );
                    },
                  ),
                  const SizedBox(height: 20),
                  if (c.tasks.isNotEmpty) ...[
                    ValueListenableBuilder<DownloadSnapshot?>(
                      valueListenable: c.downloadProgress,
                      builder: (context, _, _) => _buildTaskSwitcher(context),
                    ),
                    const SizedBox(height: 12),
                  ],
                  if (c.pendingNetworkConfirmation != null) ...[
                    _buildNetworkGate(context),
                    const SizedBox(height: 12),
                  ],
                  _buildProgressArea(context),
                  if (c.queuedUrls.isNotEmpty) ...[
                    const SizedBox(height: 12),
                    _buildQueue(context),
                  ],
                  if (c.recoveryTasks.isNotEmpty) ...[
                    const SizedBox(height: 12),
                    _buildRecoveryTasks(context),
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

  Widget _buildTaskSwitcher(BuildContext context) {
    final palette = AppPalette.of(context);
    return AppCard(
      padding: const EdgeInsets.fromLTRB(16, 10, 12, 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  '任务 ${c.tasks.length} · 同时最多 '
                  '${c.settings.maxConcurrentTasks.clamp(1, 3)} 个 · '
                  '连接预算 ${c.connectionBudget}',
                  style: TextStyle(fontSize: 11.5, color: palette.muted),
                ),
              ),
              TextButton.icon(
                onPressed: c.activeTasks.isEmpty
                    ? null
                    : (c.allPaused ? c.resumeAllTasks : c.pauseAllTasks),
                icon: Icon(
                  c.allPaused ? Icons.play_arrow_rounded : Icons.pause_rounded,
                  size: 15,
                ),
                label: Text(c.allPaused ? '全部继续' : '全部暂停'),
              ),
            ],
          ),
          const SizedBox(height: 4),
          SingleChildScrollView(
            controller: _taskChips,
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                for (final task in c.tasks) ...[
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: _TaskChip(
                      key: _chipKeyFor(task.taskId),
                      task: task,
                      selected: task.taskId == c.selectedTaskId,
                      onSelected: () {
                        HapticFeedback.selectionClick();
                        c.selectTask(task.taskId);
                      },
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildNetworkGate(BuildContext context) {
    final task = c.pendingNetworkConfirmationTask!;
    return _buildNotice(
      context,
      task.networkMessage ?? '当前为计费网络，需要确认后才能开始。',
      severe: false,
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
                        Text(
                          (percent * 100).toStringAsFixed(1),
                          style: TextStyle(
                            fontSize: compact ? 44 : 54,
                            fontWeight: FontWeight.w700,
                            letterSpacing: -1.8,
                            height: 0.95,
                            color: failed ? palette.danger : palette.ink,
                            fontFeatures: const [FontFeature.tabularFigures()],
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
                          transferSpeedText(snapshot),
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
                              : snapshot.phase == DownloadPhase.verifying
                              ? '校验读取速度'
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
            const SizedBox(height: 12),
            Row(
              children: [
                _PrepareStep(
                  label: '解析链接',
                  active: !c.probing,
                  done: c.probing,
                ),
                _PrepareStep(
                  label: '探测可用源',
                  active: c.probing,
                  done:
                      !c.probing &&
                      c.snapshot?.phase != DownloadPhase.preparing,
                ),
                _PrepareStep(label: '开始写入', active: !c.probing, done: false),
              ],
            ),
            const SizedBox(height: 10),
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
                  if (!done) ...[
                    LegendDot(color: palette.danger, label: '重试中'),
                    LegendDot(color: palette.surfaceAlt, label: '待下载'),
                  ],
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
          ] else ...[
            Meter(
              value:
                  snapshot.verifyTotalBytes != null &&
                      snapshot.verifyTotalBytes! > 0 &&
                      snapshot.verifiedBytes != null
                  ? (snapshot.verifiedBytes! / snapshot.verifyTotalBytes!)
                        .clamp(0.0, 1.0)
                  : null,
              height: 46,
            ),
            if (snapshot.verifyTotalBytes != null &&
                snapshot.verifiedBytes != null) ...[
              const SizedBox(height: 9),
              Align(
                alignment: Alignment.centerRight,
                child: Text(
                  '${humanBytes(snapshot.verifiedBytes!)} / '
                  '${humanBytes(snapshot.verifyTotalBytes!)}',
                  style: dataStyle(size: 10.5, color: palette.faint),
                ),
              ),
            ],
          ],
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
                    ? snapshot.verifiedBytes != null &&
                              snapshot.verifyTotalBytes != null &&
                              snapshot.verifyTotalBytes! > 0
                          ? '正在校验 SHA-256 · '
                                '${((snapshot.verifiedBytes! / snapshot.verifyTotalBytes!) * 100).clamp(0, 100).toStringAsFixed(0)}%'
                          : '正在校验 SHA-256…'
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
                label: snapshot.phase == DownloadPhase.verifying
                    ? '校验剩余'
                    : '剩余时间',
                value: snapshot.phase == DownloadPhase.downloading
                    ? humanDuration(snapshot.etaSecs)
                    : snapshot.phase == DownloadPhase.verifying
                    ? humanDuration(snapshot.verifyEtaSecs)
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

  Widget _buildTaskError(BuildContext context, DownloadSnapshot snapshot) {
    final task = c.selectedTask;
    final phase = snapshot.phase;
    final classified = classifyDownloadError(
      snapshot.error!,
      stage:
          task?.lastErrorStage ??
          switch (phase) {
            DownloadPhase.preparing => 'probe',
            DownloadPhase.verifying => 'hash',
            DownloadPhase.downloading || DownloadPhase.paused => 'network',
            _ => null,
          },
      shaMismatch: task?.result?.shaMismatch ?? false,
    ).withMetrics(task?.result?.metrics ?? _historyEntryForTask(task)?.metrics);
    final actions = classified.actions
        .where((action) => _errorActionAvailable(action, task))
        .toList();
    final isolated =
        task?.result?.isolatedPath ?? _historyEntryForTask(task)?.isolatedPath;
    if (isolated != null) {
      actions.add(DownloadErrorAction.openFolder);
    }
    return ErrorRecoveryNotice(
      message: '${classified.title}\n${classified.description}',
      metadata: [
        '发生阶段：${classified.stage.label}',
        '影响：${classified.userImpact}',
      ],
      details: classified.diagnosticText,
      severe: phase == DownloadPhase.failed,
      actions: [
        for (final action in actions)
          TextButton(
            onPressed: () => _runErrorAction(
              action,
              task,
              classified,
              isolatedPath: isolated,
            ),
            child: Text(
              isolated != null && action == DownloadErrorAction.openFolder
                  ? '显示隔离文件'
                  : action.label,
            ),
          ),
      ],
    );
  }

  HistoryEntry? _historyEntryForTask(DownloadTaskSession? task) {
    if (task == null) return null;
    for (final entry in c.history.reversed) {
      if (entry.taskId == task.taskId) return entry;
    }
    return null;
  }

  bool _errorActionAvailable(
    DownloadErrorAction action,
    DownloadTaskSession? task,
  ) {
    switch (action) {
      case DownloadErrorAction.retry:
      case DownloadErrorAction.switchSource:
      case DownloadErrorAction.checkNetwork:
        return task != null && !task.isRunning && !task.probing;
      case DownloadErrorAction.chooseDirectory:
      case DownloadErrorAction.reauthorize:
        return true;
      case DownloadErrorAction.retrySave:
        final entry = _historyEntryForTask(task);
        return entry?.copyPending == true;
      case DownloadErrorAction.openFile:
        final entry = _historyEntryForTask(task);
        return entry != null &&
            (entry.savedUri?.isNotEmpty == true || entry.destPath.isNotEmpty);
      case DownloadErrorAction.openFolder:
        return _historyEntryForTask(task) != null ||
            task?.destPath.isNotEmpty == true;
      case DownloadErrorAction.browser:
        final url = task?.parsed?.normalized ?? task?.inputUrl ?? '';
        final uri = Uri.tryParse(url);
        return uri != null &&
            (uri.scheme == 'https' || uri.scheme == 'http') &&
            uri.host.isNotEmpty;
      case DownloadErrorAction.copyDiagnostics:
        return true;
      case DownloadErrorAction.dismiss:
        return false;
    }
  }

  Future<void> _runErrorAction(
    DownloadErrorAction action,
    DownloadTaskSession? task,
    DownloadError classified, {
    String? isolatedPath,
  }) async {
    final entry = _historyEntryForTask(task);
    switch (action) {
      case DownloadErrorAction.retry:
        if (task != null) await c.retryTask(task.taskId);
      case DownloadErrorAction.switchSource:
        if (task != null) {
          await c.probe(
            force: true,
            silent: true,
            includeIpFallback: true,
            taskId: task.taskId,
          );
          await c.retryTask(task.taskId);
        }
      case DownloadErrorAction.checkNetwork:
        if (task != null) await c.resumeTask(task.taskId);
      case DownloadErrorAction.chooseDirectory:
      case DownloadErrorAction.reauthorize:
        if (entry?.copyPending == true) {
          await c.retryHistorySave(entry!, chooseDirectory: true);
        } else {
          await c.pickDownloadDirectory();
        }
      case DownloadErrorAction.retrySave:
        if (entry != null) await c.retryHistorySave(entry);
      case DownloadErrorAction.openFile:
        if (isolatedPath != null) {
          await c.openIsolatedFile(isolatedPath);
        } else if (entry != null) {
          await c.openHistoryFile(entry);
        } else {
          await c.openCurrentFile();
        }
      case DownloadErrorAction.openFolder:
        if (isolatedPath != null) {
          await c.revealIsolatedFile(isolatedPath);
        } else if (entry != null) {
          await c.openHistoryFolder(entry);
        } else {
          await c.openCurrentFolder();
        }
      case DownloadErrorAction.browser:
        final url = task?.parsed?.normalized ?? task?.inputUrl;
        if (url != null && !await NativeBridge.openUrl(url)) {
          c.notify('无法打开浏览器，可复制链接后手动打开');
        }
      case DownloadErrorAction.copyDiagnostics:
        await Clipboard.setData(ClipboardData(text: classified.diagnosticText));
        c.notify('已复制脱敏诊断信息');
      case DownloadErrorAction.dismiss:
        break;
    }
  }

  Widget _actions(
    BuildContext context,
    DownloadSnapshot snapshot,
    bool running,
    bool done,
    bool failed,
  ) {
    final palette = AppPalette.of(context);
    final task = c.selectedTask;
    if (task == null) return const SizedBox.shrink();
    return Wrap(
      spacing: 9,
      runSpacing: 9,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        if (task.awaitingNetworkConfirmation) ...[
          FilledButton.icon(
            onPressed: () => c.confirmMeteredDownload(task.taskId),
            icon: const Icon(Icons.network_cell_rounded, size: 16),
            label: const Text('允许本次下载'),
          ),
          OutlinedButton(
            onPressed: () => c.cancelPendingStart(task.taskId),
            child: const Text('取消开始'),
          ),
        ],
        if (task.waitingForNetwork)
          OutlinedButton.icon(
            onPressed: () => c.resumeTask(task.taskId),
            icon: const Icon(Icons.refresh_rounded, size: 15),
            label: const Text('重新检查网络'),
          ),
        if (snapshot.phase == DownloadPhase.preparing)
          OutlinedButton.icon(
            onPressed: () => _confirmCancel(context, snapshot, preparing: true),
            icon: const Icon(Icons.close_rounded, size: 16),
            label: const Text('取消准备'),
          ),
        if (running && snapshot.phase == DownloadPhase.downloading)
          FilledButton.icon(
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
            onPressed: () => _confirmDeletePartial(context, snapshot),
            child: Text('删除未完成文件', style: TextStyle(color: palette.muted)),
          ),
        ],
        if (running && snapshot.phase == DownloadPhase.verifying)
          OutlinedButton.icon(
            onPressed: c.cancelVerification,
            icon: const Icon(Icons.stop_circle_outlined, size: 15),
            label: const Text('跳过校验并保留文件'),
          ),
        if (running && snapshot.phase != DownloadPhase.preparing)
          OutlinedButton.icon(
            key: const ValueKey('download-cancel-danger'),
            onPressed: () => _confirmCancel(context, snapshot),
            icon: const Icon(Icons.close_rounded, size: 15),
            label: const Text('取消下载'),
            style: OutlinedButton.styleFrom(
              foregroundColor: palette.danger,
              side: BorderSide(color: palette.danger.withValues(alpha: 0.45)),
            ),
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
          FilledButton(
            onPressed: task.probing ? null : () => c.retryTask(task.taskId),
            child: Text(task.probing ? '正在换源探测…' : '重新下载'),
          ),
          OutlinedButton(onPressed: c.clearTask, child: const Text('新的下载')),
          TextButton(
            onPressed: () => _confirmDeletePartial(context, snapshot),
            child: Text('删除未完成文件', style: TextStyle(color: palette.muted)),
          ),
        ],
        if (!running && snapshot.phase == DownloadPhase.cancelled) ...[
          FilledButton(
            onPressed: () => c.resumeTask(task.taskId),
            child: const Text('继续下载'),
          ),
          OutlinedButton(onPressed: c.clearTask, child: const Text('新的下载')),
          TextButton(
            onPressed: () => _confirmDeletePartial(context, snapshot),
            child: Text('删除未完成文件', style: TextStyle(color: palette.muted)),
          ),
        ],
      ],
    );
  }

  Future<void> _confirmCancel(
    BuildContext context,
    DownloadSnapshot snapshot, {
    bool preparing = false,
  }) async {
    if (preparing) {
      c.cancelDownload();
      return;
    }
    final percent =
        '${(snapshot.progress * 100).clamp(0, 100).toStringAsFixed(0)}%';
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('取消当前下载？'),
        content: Text(
          '已下载 $percent（${humanBytes(snapshot.downloaded)}）。'
          '取消后未完成的临时分片会保留，之后仍可在传输页继续；确定要中止当前传输吗？',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('继续下载'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: AppPalette.of(context).danger,
              foregroundColor: Colors.white,
            ),
            onPressed: () => Navigator.pop(context, true),
            child: const Text('取消下载'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    HapticFeedback.mediumImpact();
    c.cancelDownload();
  }

  Future<void> _confirmDeletePartial(
    BuildContext context,
    DownloadSnapshot snapshot,
  ) => confirmDeletePartialTask(context, c, snapshot);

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
    final promoted = snapshot.sites.where((s) => s.promoted).length;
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
            style: TextStyle(fontSize: 11, color: palette.warning, height: 1.5),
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
              onPressed: () async {
                final confirmed = await showDialog<bool>(
                  context: context,
                  builder: (context) => AlertDialog(
                    title: const Text('清空下载队列？'),
                    content: Text(
                      '将移除队列中的 ${c.queueTasks.length} 个待下载链接，正在下载的任务不受影响。',
                    ),
                    actions: [
                      TextButton(
                        onPressed: () => Navigator.pop(context, false),
                        child: const Text('保留'),
                      ),
                      FilledButton(
                        style: FilledButton.styleFrom(
                          backgroundColor: AppPalette.of(context).danger,
                          foregroundColor: Colors.white,
                        ),
                        onPressed: () => Navigator.pop(context, true),
                        child: const Text('清空队列'),
                      ),
                    ],
                  ),
                );
                if (confirmed == true) {
                  HapticFeedback.mediumImpact();
                  c.clearQueue();
                }
              },
              style: TextButton.styleFrom(foregroundColor: palette.danger),
              child: const Text('清空'),
            ),
          ),
          const SizedBox(height: 8),
          ReorderableListView.builder(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            buildDefaultDragHandles: true,
            itemCount: c.queueTasks.length,
            onReorderItem: (oldIndex, newIndex) {
              HapticFeedback.selectionClick();
              c.reorderQueued(oldIndex, newIndex);
            },
            itemBuilder: (context, i) {
              final task = c.queueTasks[i];
              return Column(
                key: ValueKey('queued-${task.taskId}'),
                mainAxisSize: MainAxisSize.min,
                children: [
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
                            task.snapshot?.filename ?? task.inputUrl,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              color: palette.muted,
                            ),
                          ),
                        ),
                        IconButton(
                          tooltip: '上移',
                          onPressed: i == 0
                              ? null
                              : () => c.moveTaskUp(task.taskId),
                          icon: const Icon(
                            Icons.arrow_upward_rounded,
                            size: 14,
                          ),
                        ),
                        IconButton(
                          tooltip: '下移',
                          onPressed: i == c.queueTasks.length - 1
                              ? null
                              : () => c.moveTaskDown(task.taskId),
                          icon: const Icon(
                            Icons.arrow_downward_rounded,
                            size: 14,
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
              );
            },
          ),
        ],
      ),
    );
  }

  Widget _buildRecoveryTasks(BuildContext context) {
    final palette = AppPalette.of(context);
    return AppCard(
      padding: const EdgeInsets.fromLTRB(20, 18, 20, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SectionHeader(
            title: '未完成任务恢复中心',
            subtitle: '手动继续，不会重复建任务；失败、暂停和上次中断均保留原 taskId',
          ),
          const SizedBox(height: 8),
          for (final task in c.recoveryTasks) ...[
            Divider(height: 1, color: palette.border),
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          task.snapshot?.filename ?? task.inputUrl,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      TextButton(
                        onPressed: () => c.selectTask(task.taskId),
                        child: const Text('查看'),
                      ),
                      FilledButton.tonal(
                        onPressed: () => c.resumeTask(task.taskId),
                        child: const Text('手动继续'),
                      ),
                      TextButton(
                        onPressed: () =>
                            _confirmDeleteTaskSession(context, task),
                        child: const Text('删除'),
                      ),
                    ],
                  ),
                  if (c.recoveryReasonFor(task) case final reason?) ...[
                    const SizedBox(height: 5),
                    Text(
                      reason,
                      style: TextStyle(fontSize: 11, color: palette.warning),
                    ),
                  ],
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Future<void> _confirmDeleteTaskSession(
    BuildContext context,
    DownloadTaskSession task,
  ) async {
    final snap = task.snapshot;
    final confirmed = await confirmDeleteDownload(
      context,
      filename: snap?.filename ?? task.inputUrl,
      bytes: snap?.downloaded ?? 0,
      total: snap?.total ?? 0,
      completed: snap?.phase == DownloadPhase.completed,
      path: task.destPath,
      androidSaf: !c.supportsRecycleBin && c.isAndroid,
      recycleBinAvailable: c.supportsRecycleBin,
    );
    if (!confirmed) return;
    final result = await c.deleteTaskFiles(task.taskId);
    if (context.mounted && !result.success) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(result.message)));
    }
  }

  Future<void> _confirmDeleteIncomplete(
    BuildContext context,
    IncompleteTask task,
  ) async {
    final confirmed = await confirmDeleteDownload(
      context,
      filename: task.filename,
      bytes: task.downloaded,
      total: task.total,
      completed: false,
      path: task.destPath,
      androidSaf: !c.supportsRecycleBin && c.isAndroid,
      recycleBinAvailable: c.supportsRecycleBin,
    );
    if (!confirmed) return;
    final result = await c.deleteIncomplete(task);
    if (context.mounted && !result.success) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(result.message)));
    }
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
                        onPressed: () =>
                            _confirmDeleteIncomplete(context, task),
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

/// 任务卡和外壳快捷键共用的未完成删除确认流程。
Future<void> confirmDeletePartialTask(
  BuildContext context,
  AppController c,
  DownloadSnapshot snapshot,
) async {
  final confirmed = await confirmDeleteDownload(
    context,
    filename: snapshot.filename,
    bytes: snapshot.downloaded,
    total: snapshot.total,
    completed: false,
    path: snapshot.destPath,
    androidSaf: !c.supportsRecycleBin && c.isAndroid,
    recycleBinAvailable: c.supportsRecycleBin,
  );
  if (!confirmed) return;
  final task = c.selectedTask;
  if (task == null) return;
  final result = await c.deleteTaskFiles(task.taskId);
  if (context.mounted && !result.success) {
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(result.message)));
  }
}
