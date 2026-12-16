import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/format.dart';
import '../core/models.dart';
import '../state/app_controller.dart';
import 'dialogs.dart';
import 'theme.dart';
import 'widgets.dart';

/// 下载记录：传输页最下面的一块，默认只露最近几条。
///
/// 记录是点缀——用户真正回来找的是「上次那个文件在哪」，
/// 所以每行都能直接打开文件或所在文件夹。
class HistorySection extends StatefulWidget {
  final AppController controller;
  const HistorySection({super.key, required this.controller});

  @override
  State<HistorySection> createState() => _HistorySectionState();
}

class _HistorySectionState extends State<HistorySection> {
  static const _collapsedCount = 5;
  bool _showAll = false;

  AppController get c => widget.controller;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final entries = c.history;
    if (entries.isEmpty) {
      return AppCard(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 16),
        child: Row(
          children: [
            Icon(Icons.schedule_rounded, size: 18, color: palette.faint),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                '还没有下载记录。完成的下载会留在这里，可以直接打开文件。',
                style: TextStyle(
                  fontSize: 12,
                  color: palette.muted,
                  height: 1.6,
                ),
              ),
            ),
          ],
        ),
      );
    }

    final visible = _showAll ? entries : entries.take(_collapsedCount).toList();
    return AppCard(
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SectionHeader(
            title: '下载记录',
            subtitle: '完成、取消与失败的下载都会留在这里',
            trailing: TextButton.icon(
              onPressed: () => _confirmClear(context),
              icon: const Icon(Icons.delete_sweep_outlined, size: 16),
              label: const Text('清空'),
            ),
          ),
          const SizedBox(height: 6),
          for (var i = 0; i < visible.length; i++) ...[
            if (i > 0) Divider(height: 1, color: palette.border),
            _HistoryRow(controller: c, entry: visible[i]),
          ],
          if (entries.length > _collapsedCount)
            TextButton.icon(
              onPressed: () => setState(() => _showAll = !_showAll),
              icon: Icon(
                _showAll
                    ? Icons.expand_less_rounded
                    : Icons.expand_more_rounded,
                size: 17,
              ),
              label: Text(_showAll ? '收起' : '展开全部 ${entries.length} 条'),
            ),
        ],
      ),
    );
  }

  Future<void> _confirmClear(BuildContext context) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('清空下载记录？'),
        content: const Text('仅删除记录，不会删除已下载的文件。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('清空'),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      await c.clearHistory();
    }
  }
}

class _HistoryRow extends StatelessWidget {
  final AppController controller;
  final HistoryEntry entry;

  const _HistoryRow({required this.controller, required this.entry});

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final completed = entry.status == 'completed';
    final color = completed
        ? palette.positive
        : (entry.status == 'cancelled' ? palette.warning : palette.danger);
    final statusText = completed
        ? '已完成'
        : (entry.status == 'cancelled' ? '已取消' : '失败');

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Container(
              width: 7,
              height: 7,
              decoration: BoxDecoration(color: color, shape: BoxShape.circle),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  entry.filename,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: palette.ink,
                  ),
                ),
                const SizedBox(height: 5),
                Wrap(
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 8,
                  runSpacing: 4,
                  children: [
                    Text(
                      statusText,
                      style: TextStyle(
                        fontSize: 11,
                        color: color,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    Text(
                      '${humanBytes(entry.total)} · ${humanSpeed(entry.speedBps)}',
                      style: TextStyle(fontSize: 11, color: palette.muted),
                    ),
                    Text(
                      formatTime(entry.createdAt),
                      style: TextStyle(fontSize: 11, color: palette.faint),
                    ),
                  ],
                ),
                if (entry.destPath.isNotEmpty) ...[
                  const SizedBox(height: 4),
                  Text(
                    entry.destPath,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11, color: palette.faint),
                  ),
                ],
                if (entry.error != null) ...[
                  const SizedBox(height: 4),
                  Text(
                    entry.error!,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11, color: palette.danger),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(width: 6),
          if (entry.copyPending)
            TextButton.icon(
              onPressed: controller.copyingToFolder
                  ? null
                  : () => controller.retryHistorySave(entry),
              icon: const Icon(Icons.save_outlined, size: 16),
              label: const Text('重试保存'),
            ),
          if (completed) ...[
            IconButton(
              tooltip: '打开文件',
              onPressed: () => controller.openHistoryFile(entry),
              icon: const Icon(Icons.open_in_new_rounded, size: 17),
            ),
            // 「打开文件夹」只在完成时给：取消或失败的任务没有这个文件，
            // 点了只会定位到一个空目录，看起来像按钮坏了。
            IconButton(
              tooltip: '打开文件夹',
              onPressed: () => controller.openHistoryFolder(entry),
              icon: const Icon(Icons.folder_open_outlined, size: 17),
            ),
          ],
          PopupMenuButton<String>(
            tooltip: '更多操作',
            icon: const Icon(Icons.more_horiz_rounded, size: 18),
            onSelected: (action) async {
              switch (action) {
                case 'copy':
                  await Clipboard.setData(ClipboardData(text: entry.url));
                  controller.notify('已复制原始链接');
                  break;
                case 'delete':
                  final confirmed = await confirmDeleteDownload(
                    context,
                    filename: entry.filename,
                    bytes: entry.downloaded,
                    total: entry.total,
                    completed: completed,
                    path: entry.destPath,
                    historyOnly: true,
                    androidSaf: false,
                    recycleBinAvailable: false,
                  );
                  if (confirmed) {
                    await controller.deleteHistoryEntry(entry);
                    controller.notify('已删除这条记录，文件保持不变');
                  }
                  break;
                case 'delete_files':
                  final confirmed = await confirmDeleteDownload(
                    context,
                    filename: entry.filename,
                    bytes: entry.downloaded,
                    total: entry.total,
                    completed: completed,
                    path: entry.destPath,
                    androidSaf:
                        !controller.supportsRecycleBin && controller.isAndroid,
                    recycleBinAvailable: controller.supportsRecycleBin,
                  );
                  if (confirmed) {
                    final result = await controller.deleteHistoryEntryFile(
                      entry,
                    );
                    if (!result.success && context.mounted) {
                      ScaffoldMessenger.of(
                        context,
                      ).showSnackBar(SnackBar(content: Text(result.message)));
                    }
                  }
                  break;
              }
            },
            itemBuilder: (context) => const [
              PopupMenuItem(
                value: 'copy',
                height: 40,
                child: Text('复制原始链接', style: TextStyle(fontSize: 12.5)),
              ),
              PopupMenuItem(
                value: 'delete_files',
                height: 40,
                child: Text('删除文件与记录', style: TextStyle(fontSize: 12.5)),
              ),
              PopupMenuItem(
                value: 'delete',
                height: 40,
                child: Text('仅删除记录', style: TextStyle(fontSize: 12.5)),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
