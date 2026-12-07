import 'package:flutter/material.dart';

import '../core/format.dart';
import '../core/models.dart';
import '../core/remote_choices.dart';
import 'theme.dart';
import 'widgets.dart';

/// 选文件面板。
///
/// 出现时机：用户粘的是仓库链接（GitHub 仓库 / Release 页、HF 模型仓库），
/// 一个链接底下有多个可下的东西，得先让他挑一个。用户 / 组织主页也一样，
/// 只是要多选一层（仓库 → 版本 → 资产）。
///
/// 两类候选要区分开：
/// * **本地候选**——解析阶段就确定的（仓库快照）；
/// * **联网候选**——Release 资产、HF 文件树、用户页的仓库列表，解析层不联网，
///   得这里拉。
///
/// 联网那份是异步的，所以面板要有三种状态：正在拉、拉到了、拉失败。
/// 拉失败时**不能**把本地候选一起丢掉：快照本来就能下，还留个重试。
class ChoicePicker extends StatefulWidget {
  final ParsedUrl parsed;

  /// 面板标题，例如「这个仓库可以下载」。
  final String? title;

  /// 联网候选的来源；测试里注入一个立刻返回的假实现。
  final Future<RemoteChoices> Function(ParsedUrl parsed)? loader;

  const ChoicePicker({
    super.key,
    required this.parsed,
    this.title,
    this.loader,
  });

  @override
  State<ChoicePicker> createState() => _ChoicePickerState();
}

class _ChoicePickerState extends State<ChoicePicker> {
  final TextEditingController _query = TextEditingController();
  late List<ParseChoice> _all;
  ParseChoice? _selected;

  /// 正在拉联网候选。
  bool _loading = false;

  /// 联网候选的失败原因；成功后为 null。
  String? _error;

  @override
  void initState() {
    super.initState();
    _all = widget.parsed.choice ?? const <ParseChoice>[];
    _syncSelection();
    if (widget.parsed.remoteChoicesPending) _load();
  }

  @override
  void dispose() {
    _query.dispose();
    super.dispose();
  }

  /// 加载中的一句说明。
  ///
  /// 不能写死「正在读取 Release 文件列表…」：同一个面板现在也用于
  /// 用户 / 组织主页（拉的是仓库列表）和 HF 仓库（拉的是文件树）。
  /// 文案跟着来源走，用户才知道还差哪一步。
  String get _loadingLabel {
    final parsed = widget.parsed;
    if (parsed.kind == UrlKind.githubUser) return '正在读取该账号的仓库列表…';
    if (parsed.site == SiteKind.huggingFace) return '正在读取仓库文件树…';
    return '正在读取 Release 文件列表…';
  }

  /// 只有一个可选项时直接选中，省一次点击。
  ///
  /// 只在「没有更多东西会加载进来」时这么做：仓库链接一开始只有一条
  /// 快照，若立刻选中，用户点了确认就等于悄悄跳过了 Release 文件。
  void _syncSelection() {
    final selectable = _all.where((c) => c.selectable).toList();
    if (selectable.length == 1 && !widget.parsed.remoteChoicesPending) {
      _selected = selectable.first;
      return;
    }
    // 选中项被替换掉（例如重新加载后换了列表）就清空。
    if (_selected != null && !_all.contains(_selected)) _selected = null;
  }

  Future<void> _load() async {
    if (_loading) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    final loader = widget.loader ?? loadRemoteChoices;
    RemoteChoices remote;
    try {
      remote = await loader(widget.parsed);
    } catch (error) {
      remote = RemoteChoices(choices: const [], error: '读取文件列表失败：$error');
    }
    if (!mounted) return;
    setState(() {
      _loading = false;
      _error = remote.error;
      _all = _merge(remote);
      _syncSelection();
    });
  }

  /// 把本地候选与联网候选拼在一起，去掉重复项。
  ///
  /// 按 URL 去重而不是按标题：GitHub 的 Release 可能给同一份文件挂
  /// 两个名字（`x.zip` 与 `x-v1.zip`），那是两个不同资产，都该留。
  ///
  /// 本地那条「从最新 Release 选择文件…」的占位提示在这里被丢掉：
  /// 它只是「还没拉」的标记，清单到了（或者拉失败、上面已经有错误条）
  /// 之后留着只会让人以为还有东西没显示。分组标题行（`isGroupHeader`）
  /// 例外：它不是占位提示，而是清单的一部分，必须留下，否则子项会被
  /// 画成一堆找不到归属的散行。
  List<ParseChoice> _merge(RemoteChoices remote) {
    final merged = <ParseChoice>[];
    final seen = <String>{};
    final local = (widget.parsed.choice ?? const <ParseChoice>[]).where(
      (c) => c.selectable || c.url.isNotEmpty || c.isGroupHeader,
    );
    for (final choice in [...local, ...remote.choices]) {
      final key = choice.url.isNotEmpty ? choice.url : choice.label;
      if (seen.add(key)) merged.add(choice);
    }
    return merged;
  }

  /// 选中项是不是「一个仓库」，而不是「一个可下载文件」。
  ///
  /// 不能只看 [ParseChoice.resourceKind]：用户页的仓库条目是
  /// [UrlKind.archive]（快照就是仓库的默认下载形态），与仓库面板里的
  /// 「默认分支快照」撞在同一个取值上，靠它分不开。
  ///
  /// 可靠判据是**这一轮在选什么**：用户页这一轮列的全是仓库
  /// （见 `remote_choices.dart` 的 `_loadGitHubUser`），因此直接用
  /// [ParsedUrl.chainSelection]——它本来就是「选完还得再选一层」的标志。
  /// 第二轮的 `parsed.kind` 已经是 archive，按钮自然回到「下载这个」。
  bool get _selectedIsRepo =>
      _selected != null && widget.parsed.chainSelection;

  bool _matchesQuery(ParseChoice choice, String q) {
    if (q.isEmpty) return true;
    return choice.label.toLowerCase().contains(q) ||
        choice.subtitle.toLowerCase().contains(q) ||
        (choice.detail ?? '').toLowerCase().contains(q) ||
        // 分组名也是一条可搜的信息：用户页里分组是仓库名，
        // 输「flutter」应该能把那个仓库底下的版本与文件都带出来。
        (choice.group ?? '').toLowerCase().contains(q);
  }

  /// 把过滤后的候选摊平成「标题行 / 普通行」序列。
  ///
  /// 分组靠 [ParseChoice.group] 归拢：同一组的行一定连续出现，
  /// 组标题行（[ParseChoice.isGroupHeader]）排在该组最前面。
  /// 数据本身通常已经是这个顺序（`channelsToChoices` 就是这么产出的），
  /// 这里再归拢一次是为了不依赖产出方的顺序。
  ///
  /// 过滤规则：组里只要有一行命中搜索词，整组（含标题）都留下——
  /// 否则照着「v1.2.3」搜出来的文件会没有归属，用户不知道它属于哪一版。
  /// 反过来整组都没命中时，连标题一起收起来，不留一排空标题。
  List<_PickerRow> get _rows {
    final q = _query.text.trim().toLowerCase();
    final rows = <_PickerRow>[];
    final emittedGroups = <String>{};

    for (final choice in _all) {
      final group = choice.group;
      if (group == null) {
        if (_matchesQuery(choice, q)) rows.add(_PickerRow(choice));
        continue;
      }
      if (!emittedGroups.add(group)) continue;

      final allMembers = _all
          .where((c) => c.group == group && !c.isGroupHeader)
          .toList();
      ParseChoice? header;
      for (final candidate in _all) {
        if (candidate.group == group && candidate.isGroupHeader) {
          header = candidate;
          break;
        }
      }
      // 分组标题本身也算命中源：用户搜「稳定版」或某个版本号时，
      // 那个标题命中了就该把整组带出来，而不是因为子项文件名里没有
      // 这个词就把整组藏掉。
      final headerHit = header != null && _matchesQuery(header, q);
      final shown = headerHit || q.isEmpty
          ? allMembers
          : allMembers.where((c) => _matchesQuery(c, q)).toList();
      // 空组（例如「这一版没有可下载的资产」）只有标题可展示；
      // 有子项但全被搜索过滤掉时，整组一起收起来。
      if (header == null && shown.isEmpty) continue;
      if (allMembers.isNotEmpty && shown.isEmpty) continue;
      if (header != null) rows.add(_PickerRow(header));
      for (final member in shown) {
        rows.add(_PickerRow(member));
      }
    }
    return rows;
  }

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final rows = _rows;
    final selectableCount = _all.where((c) => c.selectable).length;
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
                  if (_error != null) ...[
                    const SizedBox(height: 10),
                    _ErrorNote(
                      message: _error!,
                      onRetry: _loading ? null : _load,
                    ),
                  ],
                  if (showSearch) ...[
                    const SizedBox(height: 14),
                    TextField(
                      controller: _query,
                      onChanged: (_) => setState(() {}),
                      decoration: InputDecoration(
                        isDense: true,
                        hintText: '筛选文件或仓库',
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
            if (_loading)
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 22,
                  vertical: 22,
                ),
                child: Row(
                  children: [
                    SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(
                        strokeWidth: 1.8,
                        color: palette.accent,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(
                        _loadingLabel,
                        style: TextStyle(fontSize: 12, color: palette.muted),
                      ),
                    ),
                  ],
                ),
              ),
            Flexible(
              child: rows.isEmpty
                  ? Padding(
                      padding: const EdgeInsets.all(28),
                      child: Text(
                        _loading
                            ? '正在读取…'
                            : (_all.isEmpty ? '这个链接里没有可直接下载的文件' : '没有匹配的文件'),
                        textAlign: TextAlign.center,
                        style: TextStyle(fontSize: 12.5, color: palette.muted),
                      ),
                    )
                  : ListView.separated(
                      shrinkWrap: true,
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      itemCount: rows.length,
                      separatorBuilder: (_, _) =>
                          Divider(color: palette.border, height: 1),
                      itemBuilder: (context, index) {
                        final row = rows[index];
                        if (row.isHeader) {
                          // 分组标题不是候选：不可点、不参与「选中」。
                          return _GroupHeaderRow(choice: row.choice);
                        }
                        final choice = row.choice;
                        return _ChoiceRow(
                          choice: choice,
                          selected: _selected == choice,
                          // 用户页这一轮选的是「仓库」而不是文件，
                          // 标签跟着说清，别标成「仓库压缩包」。
                          tagText: _selectedIsRepo ? '仓库' : null,
                          // 提示行只是个说明，点它不该「选中」，否则确认
                          // 之后会走到 selectChoice 里抛「只是提示」。
                          onTap: choice.selectable
                              ? () => setState(() => _selected = choice)
                              : null,
                        );
                      },
                    ),
            ),
            Divider(color: palette.border, height: 1),
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 12, 18, 14),
              child: Row(
                children: [
                  if (selectableCount > 1)
                    Text(
                      '共 $selectableCount 项',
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
                    child: Text(
                      _selected == null
                          ? '请选择'
                          : (_selectedIsRepo ? '查看这个' : '下载这个'),
                    ),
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

/// 面板里的一行：分组标题，或普通候选。
class _PickerRow {
  final ParseChoice choice;

  const _PickerRow(this.choice);

  bool get isHeader => choice.isGroupHeader;
}

class _ErrorNote extends StatelessWidget {
  final String message;
  final VoidCallback? onRetry;

  const _ErrorNote({required this.message, this.onRetry});

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
      decoration: BoxDecoration(
        color: palette.danger.withValues(alpha: 0.05),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: palette.danger.withValues(alpha: 0.25)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.error_outline_rounded, size: 15, color: palette.danger),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              message,
              style: TextStyle(
                fontSize: 11.5,
                height: 1.55,
                color: palette.danger,
              ),
            ),
          ),
          if (onRetry != null)
            TextButton(
              onPressed: onRetry,
              style: TextButton.styleFrom(
                minimumSize: const Size(0, 28),
                padding: const EdgeInsets.symmetric(horizontal: 8),
              ),
              child: const Text('重试'),
            ),
        ],
      ),
    );
  }
}

/// 分组标题行：把「稳定版 · v1.2.3」底下的资产与别的分区分开。
///
/// 刻意做得比候选轻：小一号、淡一档、没有选中竖线和右侧类型标签。
/// 它是一条目录名，不是一个可以挑的东西。
class _GroupHeaderRow extends StatelessWidget {
  final ParseChoice choice;

  const _GroupHeaderRow({required this.choice});

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Container(
      color: palette.surfaceAlt.withValues(alpha: 0.55),
      padding: const EdgeInsets.fromLTRB(18, 9, 18, 9),
      child: Row(
        children: [
          Expanded(
            child: Text(
              choice.label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w600,
                letterSpacing: 0.6,
                color: palette.muted,
              ),
            ),
          ),
          if (choice.subtitle.isNotEmpty) ...[
            const SizedBox(width: 10),
            Text(
              choice.subtitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 10.5, color: palette.faint),
            ),
          ],
        ],
      ),
    );
  }
}

class _ChoiceRow extends StatelessWidget {
  final ParseChoice choice;
  final bool selected;
  final VoidCallback? onTap;

  /// 右侧类型标签；为 null 时按 [ParseChoice.resourceKind] 自动取。
  ///
  /// 需要覆盖的场景：用户页里每个条目都是「仓库」，但它的 resourceKind
  /// 是 archive（快照是仓库的默认下载形态），照默认规则会标成
  /// 「仓库压缩包」——那是在说「这是个 zip」，而用户此刻选的是仓库本身。
  final String? tagText;

  const _ChoiceRow({
    required this.choice,
    required this.selected,
    required this.onTap,
    this.tagText,
  });

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final disabled = !choice.selectable;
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
                      color: disabled ? palette.muted : palette.ink,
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
            QuietTag(text: tagText ?? kindLabel(choice.resourceKind)),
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
  Future<RemoteChoices> Function(ParsedUrl parsed)? loader,
}) {
  return showDialog<ParseChoice>(
    context: context,
    builder: (_) => ChoicePicker(parsed: parsed, title: title, loader: loader),
  );
}
