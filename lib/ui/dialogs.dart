import 'package:flutter/material.dart';

import '../core/storage_guard.dart';
import 'theme.dart';
import 'widgets.dart';

/// 危险删除的统一确认框。
///
/// 返回 true 表示用户明确接受“文件与断点一起删除”。调用方只有在确认后
/// 才能调用 discardCurrentTask/deleteIncomplete，不能把取消当成删除。
Future<bool> confirmDeleteDownload(
  BuildContext context, {
  required String filename,
  required int bytes,
  required int total,
  required bool completed,
  String? path,
  bool historyOnly = false,
  bool androidSaf = false,
  bool recycleBinAvailable = false,
}) async {
  final progress = total > 0 ? (bytes / total).clamp(0.0, 1.0) : 0.0;
  final result = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (dialogContext) {
      final palette = AppPalette.of(dialogContext);
      return AlertDialog(
        backgroundColor: palette.surface,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(18),
          side: BorderSide(color: palette.border),
        ),
        title: Text(
          historyOnly
              ? '删除这条下载记录？'
              : completed
              ? '删除已完成的文件？'
              : '删除未完成的下载？',
        ),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 440),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                filename,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontWeight: FontWeight.w600,
                  color: palette.ink,
                ),
              ),
              if ((path ?? '').isNotEmpty) ...[
                const SizedBox(height: 8),
                Text(
                  path!,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 11, color: palette.faint),
                ),
              ],
              const SizedBox(height: 14),
              Container(
                padding: const EdgeInsets.all(13),
                decoration: BoxDecoration(
                  color: palette.danger.withValues(alpha: 0.07),
                  borderRadius: BorderRadius.circular(11),
                  border: Border.all(
                    color: palette.danger.withValues(alpha: 0.18),
                  ),
                ),
                child: Text(
                  historyOnly
                      ? '只删除历史记录，不会删除磁盘上的文件，也不会清理未完成断点。'
                      : androidSaf
                      ? '将请求删除 Android 所选文件夹中的实际文件；这是永久删除，'
                            '系统不提供回收站。${completed ? '' : '\n未完成分片、进度和续传记录也会一起清理。'}'
                      : recycleBinAvailable
                      ? (completed
                            ? '文件将移入系统回收站；历史关联会清理。'
                            : '已下载 ${(progress * 100).toStringAsFixed(1)}%'
                                  '（${formatStorageBytes(bytes)}）。\n'
                                  '文件将移入回收站，断点与任务记录会清理。')
                      : completed
                      ? '文件将从当前保存位置永久删除；当前未接入可验证的 Windows 回收站，'
                            '因此不会显示“已回收”或提供撤销。'
                      : '已下载 ${(progress * 100).toStringAsFixed(1)}%'
                            '（${formatStorageBytes(bytes)} / ${formatStorageBytes(total)}）。\n'
                            '文件将永久删除，断点与任务记录也会一起清理，之后需要重新下载。',
                  style: TextStyle(
                    height: 1.6,
                    fontSize: 12.5,
                    color: palette.ink,
                  ),
                ),
              ),
              const SizedBox(height: 10),
              Text(
                historyOnly
                    ? '如需同时删除文件，请取消后使用“删除文件与记录”。'
                    : '取消不会删除任何文件。只想收起任务时，可在任务结束后选择“移出列表”。',
                style: TextStyle(fontSize: 11.5, color: palette.muted),
              ),
            ],
          ),
        ),
        actionsPadding: const EdgeInsets.fromLTRB(18, 0, 18, 16),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: palette.danger,
              foregroundColor: Colors.white,
            ),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(historyOnly ? '删除记录' : '确认永久删除'),
          ),
        ],
      );
    },
  );
  return result ?? false;
}

/// 计费网络门禁。返回 true 仅表示允许本次任务继续；控制器会记住该任务
/// 的选择，后续进度回调或切换页面不会重复询问。
Future<bool> confirmMeteredDownload(
  BuildContext context, {
  required String filename,
  int? totalBytes,
}) async {
  final result = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (dialogContext) => AlertDialog(
      title: const Text('使用移动数据继续下载？'),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 430),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(filename, style: const TextStyle(fontWeight: FontWeight.w600)),
            const SizedBox(height: 12),
            Text(
              '当前网络可能按流量计费'
              '${totalBytes == null || totalBytes <= 0 ? '，且尚无法确认文件大小' : '，文件约 ${formatStorageBytes(totalBytes)}'}。\n'
              '允许后仅本次任务不再重复询问；自动恢复仍遵守“仅非计费网络”设置。',
              style: const TextStyle(height: 1.6),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(false),
          child: const Text('暂不下载'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(dialogContext).pop(true),
          child: const Text('允许本次下载'),
        ),
      ],
    ),
  );
  return result ?? false;
}

/// 统一的可执行错误卡片；技术详情默认折叠，避免把一整段异常直接砸给用户。
class ErrorRecoveryNotice extends StatelessWidget {
  final String message;
  final List<String> metadata;
  final String? details;
  final String? actionLabel;
  final VoidCallback? onAction;
  final List<Widget>? actions;
  final bool severe;

  const ErrorRecoveryNotice({
    super.key,
    required this.message,
    this.metadata = const [],
    this.details,
    this.actionLabel,
    this.onAction,
    this.actions,
    this.severe = true,
  });

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final color = severe ? palette.danger : palette.warning;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(13, 12, 13, 10),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.07),
        borderRadius: BorderRadius.circular(11),
        border: Border.all(color: color.withValues(alpha: 0.18)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(Icons.error_outline_rounded, size: 17, color: color),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  message,
                  style: TextStyle(
                    fontSize: 12,
                    height: 1.55,
                    color: palette.ink,
                  ),
                ),
              ),
            ],
          ),
          for (final line in metadata) ...[
            const SizedBox(height: 5),
            Text(
              line,
              style: TextStyle(
                fontSize: 11.5,
                height: 1.5,
                color: palette.muted,
              ),
            ),
          ],
          if (actions != null && actions!.isNotEmpty) ...[
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerRight,
              child: Wrap(
                alignment: WrapAlignment.end,
                spacing: 4,
                runSpacing: 4,
                children: actions!,
              ),
            ),
          ] else if (actionLabel != null && onAction != null) ...[
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerRight,
              child: TextButton.icon(
                onPressed: onAction,
                icon: const Icon(Icons.refresh_rounded, size: 15),
                label: Text(actionLabel!),
              ),
            ),
          ],
          if (details != null && details!.trim().isNotEmpty)
            Collapsible(
              title: '技术详情',
              child: SelectableText(
                details!,
                style: dataStyle(size: 10.5, color: palette.muted),
              ),
            ),
        ],
      ),
    );
  }
}
