import 'package:flutter/material.dart';

import '../core/format.dart';
import '../core/models.dart';
import 'theme.dart';
import 'widgets.dart';

/// 选文件面板。
///
/// 出现时机：用户粘的是仓库链接（GitHub 仓库 / Release 页、HF 模型仓库），
/// 一个链接底下有多个可下的东西，得先让他挑一个。
///
/// 设计上刻意不做成「文件管理器」：只在同一个面板里列候选，
/// 顶部一句说明「这个链接下面有什么」，底部一个确认按钮。
/// 少数情况下候选很多（HF 仓库可能上百个文件），才出现搜索框。
class ChoicePicker extends StatefulWidget {
  final ParsedUrl parsed;

  /// 面板标题，例如「这个仓库可以下载」。
  final String? title;

  const ChoicePicker({super.key, required this.parsed, this.title});

  @override
  State<ChoicePicker> createState() => _ChoicePickerState();
}

class _ChoicePickerState extends State<ChoicePicker> {
  final TextEditingController _query = TextEditingController();
  late List<ParseChoice> _all;
  ParseChoice? _selected;

  @override
  void initState() {
    super.initState();
    _all = widget.parsed.downloadableChoices;
    // 只有一个可选项时直接选中，省一次点击。
    if (_all.length == 1) _selected = _all.first;
  }

  @override
  void dispose() {
    _query.dispose();
    super.dispose();
  }

  List<ParseChoice> get _filtered {
    final q = _query.text.trim().toLowerCase();
    if (q.isEmpty) return _all;
    return _all
        .where(
          (c) =>
              c.label.toLowerCase().contains(q) ||
              c.subtitle.toLowerCase().contains(q) ||
              (c.detail ?? '').toLowerCase().contains(q),
        )
        .toList();
  }

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final filtered = _filtered;
    // 候选超过 8 个才给搜索框：少了反而是干扰。
    final showSearch = _all.length > 8;

    return Dialog(
      backgroundColor: palette.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: palette.border),
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 560, maxHeight: 620),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(22, 20, 22, 0),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    widget.title ?? '选择要下载的内容',
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w700,
                      color: palette.ink,
                    ),
                  ),
                  if ((widget.parsed.choiceReason ?? '').isNotEmpty) ...[
                    const SizedBox(height: 5),
                    Text(
                      widget.parsed.choiceReason!,
                      style: TextStyle(
                        fontSize: 12,
                        height: 1.6,
                        color: palette.muted,
                      ),
                    ),
                  ],
                  if ((widget.parsed.note ?? '').isNotEmpty) ...[
                    const SizedBox(height: 8),
                    CautionNote(text: widget.parsed.note!),
                  ],
                  if (showSearch) ...[
                    const SizedBox(height: 14),
                    TextField(
                      controller: _query,
                      onChanged: (_) => setState(() {}),
                      decoration: InputDecoration(
                        isDense: true,
                        hintText: '筛选文件名',
                        prefixIcon: Icon(
                          Icons.search_rounded,
                          size: 17,
                          color: palette.faint,
                        ),
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 11,
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 12),
            Divider(color: palette.border, height: 1),
            Flexible(
              child: filtered.isEmpty
                  ? Padding(
                      padding: const EdgeInsets.all(28),
                      child: Text(
                        _all.isEmpty ? '这个链接里没有可直接下载的文件' : '没有匹配的文件',
                        textAlign: TextAlign.center,
                        style: TextStyle(fontSize: 12.5, color: palette.muted),
                      ),
                    )
                  : ListView.separated(
                      shrinkWrap: true,
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      itemCount: filtered.length,
                      separatorBuilder: (_, _) =>
                          Divider(color: palette.border, height: 1),
                      itemBuilder: (context, index) {
                        final choice = filtered[index];
                        return _ChoiceRow(
                          choice: choice,
                          selected: _selected == choice,
                          onTap: () => setState(() => _selected = choice),
                        );
                      },
                    ),
            ),
            Divider(color: palette.border, height: 1),
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 12, 18, 14),
              child: Row(
                children: [
                  if (_all.length > 1)
                    Text(
                      '共 ${_all.length} 项',
                      style: TextStyle(fontSize: 11.5, color: palette.faint),
                    ),
                  const Spacer(),
                  TextButton(
                    onPressed: () => Navigator.of(context).pop(),
                    child: const Text('取消'),
                  ),
                  const SizedBox(width: 6),
                  FilledButton(
                    onPressed: _selected == null
                        ? null
                        : () => Navigator.of(context).pop(_selected),
                    child: Text(_selected == null ? '请选择' : '下载这个'),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ChoiceRow extends StatelessWidget {
  final ParseChoice choice;
  final bool selected;
  final VoidCallback onTap;

  const _ChoiceRow({
    required this.choice,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return InkWell(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
        color: selected ? palette.accent.withValues(alpha: 0.06) : null,
        child: Row(
          children: [
            // 选中标记用一条短竖线，与界面上其它「当前位置」的表达一致，
            // 不用单选圆点——那是表单控件，这里是一份清单。
            Container(
              width: 2.5,
              height: 26,
              margin: const EdgeInsets.only(right: 12),
              decoration: BoxDecoration(
                color: selected ? palette.accent : Colors.transparent,
                borderRadius: BorderRadius.circular(1.5),
              ),
            ),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    choice.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: palette.ink,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    choice.subtitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11, color: palette.muted),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 10),
            QuietTag(text: kindLabel(choice.resourceKind)),
          ],
        ),
      ),
    );
  }
}

/// 弹出选择面板，返回用户选中的候选；取消返回 null。
Future<ParseChoice?> pickChoice(
  BuildContext context,
  ParsedUrl parsed, {
  String? title,
}) {
  return showDialog<ParseChoice>(
    context: context,
    builder: (_) => ChoicePicker(parsed: parsed, title: title),
  );
}
