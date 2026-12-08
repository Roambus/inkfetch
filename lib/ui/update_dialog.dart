import 'package:flutter/material.dart';

import '../core/format.dart' show humanBytes, humanSpeed;
import '../core/models.dart';
import '../core/platform.dart';
import '../core/update_check.dart';
import '../state/app_controller.dart';
import 'theme.dart';
import 'widgets.dart';

Future<void> showUpdateDialog(
  BuildContext context,
  AppController controller,
  UpdateCheckResult update,
) async {
  await showDialog<void>(
    context: context,
    barrierDismissible: true,
    builder: (context) => _UpdateDialog(controller: controller, update: update),
  );
}

class _UpdateDialog extends StatelessWidget {
  final AppController controller;
  final UpdateCheckResult update;
  const _UpdateDialog({required this.controller, required this.update});

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final palette = AppPalette.of(context);
        final snapshot = controller.updateSnapshot;
        final downloading = controller.updateDownloading;
        final completed = snapshot?.phase == DownloadPhase.completed;
        final failed =
            snapshot?.phase == DownloadPhase.failed ||
            snapshot?.phase == DownloadPhase.cancelled;
        final asset = controller.availableUpdateAsset;
        final hasVerifiedDigest =
            asset?.digest != null &&
            RegExp(r'^[a-f0-9]{64}$').hasMatch(asset!.digest!);
        return AlertDialog(
          titlePadding: const EdgeInsets.fromLTRB(24, 22, 24, 0),
          contentPadding: const EdgeInsets.fromLTRB(24, 16, 24, 4),
          actionsPadding: const EdgeInsets.fromLTRB(16, 8, 20, 16),
          title: Row(
            children: [
              const BrandMark(size: 38),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('墨取 ${update.latest} 已就绪'),
                    const SizedBox(height: 3),
                    Text(
                      '当前 ${update.current} · 来自 GitHub Releases',
                      style: TextStyle(fontSize: 11.5, color: palette.muted),
                    ),
                  ],
                ),
              ),
            ],
          ),
          content: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 460),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (update.notes.trim().isNotEmpty)
                    Container(
                      constraints: const BoxConstraints(maxHeight: 190),
                      width: double.infinity,
                      padding: const EdgeInsets.all(14),
                      decoration: BoxDecoration(
                        color: palette.surfaceAlt,
                        borderRadius: BorderRadius.circular(14),
                      ),
                      child: SingleChildScrollView(
                        child: SelectableText(
                          update.notes.trim(),
                          style: TextStyle(
                            fontSize: 12,
                            height: 1.65,
                            color: palette.muted,
                          ),
                        ),
                      ),
                    ),
                  if (asset != null) ...[
                    const SizedBox(height: 12),
                    Row(
                      children: [
                        Icon(
                          Icons.inventory_2_outlined,
                          size: 17,
                          color: palette.accent,
                        ),
                        const SizedBox(width: 7),
                        Expanded(
                          child: Text(
                            asset.name,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: dataStyle(size: 11.5, color: palette.ink),
                          ),
                        ),
                        if (asset.size > 0)
                          Text(
                            humanBytes(asset.size),
                            style: dataStyle(size: 11),
                          ),
                      ],
                    ),
                  ] else ...[
                    const SizedBox(height: 12),
                    Text(
                      '这个版本暂时没有匹配当前设备的安装包，可到 GitHub 发布页手动选择。',
                      style: TextStyle(color: palette.warning, height: 1.5),
                    ),
                  ],
                  if (downloading || completed || failed) ...[
                    const SizedBox(height: 16),
                    _UpdateProgress(controller: controller),
                  ],
                  if (controller.updateError != null) ...[
                    const SizedBox(height: 10),
                    Text(
                      controller.updateError!,
                      style: TextStyle(
                        fontSize: 12,
                        color: palette.danger,
                        height: 1.5,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          actions: [
            if (!downloading && !completed)
              TextButton(
                onPressed: () async {
                  await controller.skipUpdateVersion();
                  if (context.mounted) Navigator.pop(context);
                },
                child: const Text('跳过此版本'),
              ),
            TextButton(
              onPressed: downloading
                  ? controller.cancelUpdateDownload
                  : () => Navigator.pop(context),
              child: Text(downloading ? '取消下载' : '稍后'),
            ),
            if (completed)
              FilledButton.icon(
                onPressed: controller.openDownloadedUpdate,
                icon: const Icon(Icons.install_mobile_rounded, size: 18),
                label: Text(NativeBridge.isAndroid ? '打开安装器' : '运行安装包'),
              )
            else if (!downloading && asset != null && hasVerifiedDigest)
              FilledButton.icon(
                onPressed: controller.downloadUpdate,
                icon: failed
                    ? const Icon(Icons.refresh_rounded, size: 18)
                    : const Icon(Icons.download_rounded, size: 18),
                label: Text(failed ? '重试下载' : '应用内更新'),
              )
            else if (!downloading)
              FilledButton(
                onPressed: () => openExternalLink(context, update.releaseUrl),
                child: const Text('打开发布页'),
              ),
          ],
        );
      },
    );
  }
}

class _UpdateProgress extends StatelessWidget {
  final AppController controller;
  const _UpdateProgress({required this.controller});

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final snapshot = controller.updateSnapshot;
    if (snapshot == null) return const SizedBox.shrink();
    final preparing = snapshot.phase == DownloadPhase.preparing;
    final progress = snapshot.progress.clamp(0.0, 1.0);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        ClipRRect(
          borderRadius: BorderRadius.circular(6),
          child: LinearProgressIndicator(
            value: preparing || progress == 0 ? null : progress,
            minHeight: 8,
            backgroundColor: palette.surfaceAlt,
          ),
        ),
        const SizedBox(height: 9),
        Row(
          children: [
            Expanded(
              child: Text(
                preparing
                    ? '正在检查 GitHub 下载源…'
                    : snapshot.phase == DownloadPhase.completed
                    ? '下载完成，等待系统安装确认'
                    : snapshot.phase == DownloadPhase.failed
                    ? '下载未完成'
                    : '${humanBytes(snapshot.downloaded)} / ${humanBytes(snapshot.total)}',
                style: TextStyle(fontSize: 12, color: palette.muted),
              ),
            ),
            if (snapshot.phase == DownloadPhase.downloading)
              Text(
                '${humanSpeed(snapshot.speedBps)} · ${(progress * 100).toStringAsFixed(0)}%',
                style: dataStyle(size: 11, color: palette.accent),
              ),
          ],
        ),
      ],
    );
  }
}
