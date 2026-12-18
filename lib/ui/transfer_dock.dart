import 'package:flutter/material.dart';

import '../core/models.dart';
import '../state/app_controller.dart';
import 'theme.dart';
import 'widgets.dart';

/// 传输坞：任何页面底部的一条进行中任务。
///
/// 点下载之后用户可能还停在搜索页，这条坞保证「点了有反应」，
/// 并且随时能回到进度。
///
/// 从 `app_shell.dart` 里独立出来：它是唯一一个「跟导航无关、只关心
/// 当前任务」的组件，单独成文件后既好复用（Android 的悬浮提示将来
/// 也能用它），也不用整壳跟着重绘。
class TransferDock extends StatelessWidget {
  final AppController controller;
  final VoidCallback onOpen;

  const TransferDock({
    super.key,
    required this.controller,
    required this.onOpen,
  });

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([controller, controller.downloadProgress]),
      builder: (context, _) => _buildDock(context),
    );
  }

  Widget _buildDock(BuildContext context) {
    final snapshot = controller.snapshot;
    if (snapshot == null) return const SizedBox.shrink();
    final active =
        controller.preparing ||
        controller.downloading ||
        snapshot.phase == DownloadPhase.completed ||
        snapshot.phase == DownloadPhase.failed ||
        snapshot.phase == DownloadPhase.cancelled ||
        snapshot.phase == DownloadPhase.paused;
    if (!active) return const SizedBox.shrink();

    final palette = AppPalette.of(context);
    final preparing = snapshot.phase == DownloadPhase.preparing;
    final percent = snapshot.phase == DownloadPhase.completed
        ? 1.0
        : snapshot.progress;
    final live =
        snapshot.phase == DownloadPhase.downloading ||
        snapshot.phase == DownloadPhase.verifying;

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
      child: Appear(
        dy: 20,
        child: Material(
          color: palette.surface,
          borderRadius: BorderRadius.circular(16),
          child: InkWell(
            onTap: onOpen,
            borderRadius: BorderRadius.circular(16),
            child: Container(
              padding: const EdgeInsets.fromLTRB(14, 11, 12, 12),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(16),
                border: Border.all(color: palette.borderStrong),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      StatusChip(phase: snapshot.phase),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          snapshot.filename,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                            color: palette.ink,
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      if (live)
                        Text(
                          transferSpeedText(snapshot),
                          style: dataStyle(
                            size: 11.5,
                            color: palette.muted,
                            letterSpacing: 0,
                          ),
                        ),
                      const SizedBox(width: 8),
                      SizedBox(
                        width: 46,
                        child: Text(
                          preparing
                              ? '准备'
                              : '${(percent * 100).toStringAsFixed(0)}%',
                          textAlign: TextAlign.right,
                          style: preparing
                              ? TextStyle(fontSize: 12, color: palette.muted)
                              : dataStyle(
                                  size: 12,
                                  color: palette.ink,
                                  letterSpacing: 0,
                                ),
                        ),
                      ),
                      Icon(
                        Icons.chevron_right_rounded,
                        size: 18,
                        color: palette.faint,
                      ),
                    ],
                  ),
                  const SizedBox(height: 9),
                  if (preparing)
                    const Meter(value: null, height: 4)
                  else if (snapshot.chunkMap.isEmpty)
                    Meter(value: percent, height: 4, animate: true)
                  else
                    ShardBand(chunkMap: snapshot.chunkMap, height: 6),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
