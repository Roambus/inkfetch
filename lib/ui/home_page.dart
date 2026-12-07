import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/format.dart';
import '../core/models.dart';
import '../state/app_controller.dart';
import 'theme.dart';
import '../core/site_parser.dart';
import 'choice_picker.dart';
import 'widgets.dart';

class HomePage extends StatefulWidget {
  final AppController controller;
  const HomePage({super.key, required this.controller});

  @override
  State<HomePage> createState() => _HomePageState();
}

/// 选择链的结局。
enum ChoiceChainStatus {
  /// 这个链接本来就不需要选，直接往下走。
  notNeeded,

  /// 用户一路选到了最终目标。
  resolved,

  /// 用户取消。
  cancelled,

  /// 轮数超过上限仍未落定（异常链路）。
  overflow,
}

/// 一次选择链的结果。
class ChoiceChainResult {
  final ChoiceChainStatus status;

  /// 最终落定的结果；只有 [ChoiceChainStatus.resolved] 时非 null。
  final ParsedUrl? resolved;

  /// 实际弹过几轮面板。
  final int rounds;

  const ChoiceChainResult({
    required this.status,
    this.resolved,
    required this.rounds,
  });

  bool get done => status == ChoiceChainStatus.resolved;
}

/// 「选完可能还没到底」的循环逻辑。
///
/// 从 `HomePage` 里抽出来是为了能直接测：真正的 UI 版本依赖
/// BuildContext、弹窗与 AppController，三者都很难在单测里驱动，
/// 而这段循环恰恰是「用户页选完仓库后静默下 HEAD.zip」这个 bug 的
/// 唯一修复点，必须能被断言。
///
/// 用户页链接一次选择不够：
///
/// ```text
/// 用户页 → 选仓库 → 选版本/资产 → 下载
/// ```
///
/// 只弹一轮的话，用户选出的是「仓库这一层的 ParsedUrl」，直接落盘就是
/// HEAD.zip。判据是 [ParsedUrl.chainSelection]（选出来的东西仍是仓库）
/// 与 [ParsedUrl.remoteChoicesPending]（下一层清单还得联网拉）。
class ChoiceChain {
  /// 最多弹几轮。
  ///
  /// 正常只需要两轮。设上限不是怕正常流程，而是怕解析层某条链路自我
  /// 返回（例如 selectChoice 又产出一个仍带 choice 的相同结果），
  /// 那会无限弹窗，用户只能杀进程。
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
      // 本地候选/联网清单都不需要：直接进探测与下载。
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
      // 选完还没到底（用户页 → 仓库）：接着弹下一轮。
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

class _HomePageState extends State<HomePage> {
  final TextEditingController _text = TextEditingController();
  final FocusNode _focus = FocusNode();

  AppController get c => widget.controller;

  @override
  void initState() {
    super.initState();
    _text.text = c.urlInput;
    c.addListener(_syncInput);
  }

  @override
  void dispose() {
    c.removeListener(_syncInput);
    _text.dispose();
    _focus.dispose();
    super.dispose();
  }

  /// 从队列或未完成任务恢复时，输入框需要跟随控制器。
  void _syncInput() {
    if (_focus.hasFocus) return;
    if (_text.text == c.urlInput) return;
    _text.value = TextEditingValue(
      text: c.urlInput,
      selection: TextSelection.collapsed(offset: c.urlInput.length),
    );
  }

  void _fill(String url) {
    _text.text = url;
    _text.selection = TextSelection.fromPosition(
      TextPosition(offset: url.length),
    );
    c.setUrl(url);
  }

  Future<void> _paste() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text?.trim();
    if (text == null || text.isEmpty) return;
    _fill(text);
    // 粘贴完立刻解析并开始测试。
    //
    // 以前只把链接塞进输入框，界面毫无变化——用户看到的就是「粘了没反应」，
    // 得自己再点一次按钮才动。既然粘贴这个动作本身就表达了「我要处理这个
    // 链接」，就没有理由让用户多点一下。
    //
    // 有多个候选时先弹面板让用户挑（_resolveChoiceIfNeeded 内部处理），
    // 用户取消就停在这里，不擅自开始探测。
    if (!await _resolveChoiceIfNeeded()) return;
    if (!mounted) return;
    await c.probe();
  }

  Future<void> _test() async {
    _focus.unfocus();
    if (!await _resolveChoiceIfNeeded()) return;
    await c.probe();
  }

  Future<void> _retest() async {
    _focus.unfocus();
    await c.probe(force: true);
  }

  Future<void> _download() async {
    _focus.unfocus();
    if (!await _resolveChoiceIfNeeded()) return;
    await c.startDownload();
  }

  /// 最多连续弹几轮选择面板。见 [ChoiceChain.maxRounds]。
  static const int _maxChoiceRounds = 4;

  /// 链接底下有多个可下的东西时，先让用户挑。
  ///
  /// 放在 UI 层而不是 controller 里：弹窗是界面行为，控制器不该依赖
  /// BuildContext。返回 false 表示用户取消了（或链路异常），调用方应该停下。
  ///
  /// 识别失败不算错——用户的链接可能本来就是单文件，交给后面正常的
  /// 探测流程去报错，那里给出的提示更具体。
  ///
  /// 循环逻辑本身在 [ChoiceChain] 里（可单测）；这里只负责把它接到
  /// 弹窗、错误提示与 `setResolvedUrl` 上。
  Future<bool> _resolveChoiceIfNeeded() async {
    final input = c.urlInput;
    if (input.trim().isEmpty) return true;

    ParsedUrl parsed;
    try {
      parsed = parseSiteUrl(input);
    } on UrlParseException {
      return true; // 让 probe 自己报错
    }

    // 循环里任何一步弹窗之后页面被销毁，就整体当作取消。
    var detached = false;
    ChoiceChainResult result;
    try {
      result = await ChoiceChain(maxRounds: _maxChoiceRounds).run(
        initial: parsed,
        pick: (target) async {
          if (!mounted) {
            detached = true;
            return null;
          }
          final picked = await pickChoice(context, target);
          if (!mounted) detached = true;
          return picked;
        },
        select: selectChoice,
      );
    } catch (error) {
      // selectChoice 对「不可选项 / 缺仓库信息」会抛 UrlParseException。
      // 这类问题要讲给用户听，而不是让它冒到上层变成一次无声失败。
      if (!mounted) return false;
      c.notifyError('$error');
      return false;
    }

    if (detached) return false;

    switch (result.status) {
      case ChoiceChainStatus.notNeeded:
      case ChoiceChainStatus.resolved:
        final resolved = result.resolved;
        if (resolved != null) c.setResolvedUrl(resolved);
        return true;
      case ChoiceChainStatus.cancelled:
        return false;
      case ChoiceChainStatus.overflow:
        // 不要静默继续下载——那正是「下错东西」最坏的表现形式，
        // 宁可让用户看到一句明确的话。
        c.notifyError('选择层数过多，已停止。请直接粘贴具体仓库或 Release 链接。');
        return false;
    }
  }

  void _showAllMirrors() {
    final report = c.report;
    if (report == null) return;
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (context) {
        return ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(context).height * 0.78,
          ),
          child: ListView(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 28),
            children: [
              SectionHeader(
                title: '全部镜像结果',
                subtitle:
                    '测试 ${report.testedCount} 个源 · 可用 ${report.usableCount} 个 · '
                    '支持分片 ${report.rangeCount} 个',
              ),
              const SizedBox(height: 10),
              for (var i = 0; i < report.sources.length; i++) ...[
                if (i > 0) Divider(height: 1),
                SourceProbeRow(probe: report.sources[i], index: i),
              ],
            ],
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final report = c.report;
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(22, 26, 22, 40),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 880),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              PageHead(
                title: '下载',
                subtitle: '多镜像并发拉取，慢源自动降权，断了可以接着下。',
                trailing: _MirrorCount(count: c.enabledMirrorCount),
              ),
              const SizedBox(height: 26),
              _buildComposer(context),
              if (c.probing) ...[
                const SizedBox(height: 12),
                _buildProbing(context),
              ],
              if (c.probeError != null) ...[
                const SizedBox(height: 12),
                _buildError(context),
              ],
              if (report != null) ...[
                const SizedBox(height: 12),
                _buildReport(context, report),
              ],
              const SizedBox(height: 30),
              // 示例始终显示：探测结果出来之后，用户往往还想换个链接再试，
              // 这时候把示例收起来反而逼他去翻历史记录。
              _buildExamples(context),
            ],
          ),
        ),
      ),
    );
  }

  /// 输入区不是一张「填表卡片」，而是一整条可写字的案面：
  /// 上面是链接输入，下面一分为二——保存位置在左，动作在右。
  Widget _buildComposer(BuildContext context) {
    final palette = AppPalette.of(context);
    final busy = c.busy;
    final percent = c.snapshot != null && c.downloading
        ? c.snapshot!.progress
        : null;
    return AppCard(
      padding: EdgeInsets.zero,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // 链接输入：一整行，没有输入框边框，靠下划线分界。
          Container(
            padding: const EdgeInsets.fromLTRB(18, 6, 8, 6),
            decoration: BoxDecoration(
              border: Border(bottom: BorderSide(color: palette.border)),
            ),
            child: Row(
              children: [
                Icon(Icons.link_rounded, size: 18, color: palette.faint),
                const SizedBox(width: 12),
                Expanded(
                  child: TextField(
                    controller: _text,
                    focusNode: _focus,
                    onChanged: c.setUrl,
                    onSubmitted: (_) => _download(),
                    textInputAction: TextInputAction.go,
                    maxLines: 1,
                    style: TextStyle(fontSize: 13.5, color: palette.ink),
                    decoration: InputDecoration(
                      isDense: true,
                      // 现在支持的不止 GitHub 文件：仓库链接、Release 页、
                      // Hugging Face、套了镜像前缀的链接，以及**任意站点的
                      // http(s) 直链**都能直接粘。
                      //
                      // 最后那类一定要写进来：它是最容易被用户忽略的能力——
                      // 不写就会有人以为「这工具只能下 GitHub」，转而去装别的
                      // 下载器。代价是这行变长，但漏掉一个入口可能等于该功能
                      // 对用户不存在。
                      hintText: '粘贴链接：GitHub / Hugging Face，或任意 http(s) 直链',
                      prefixIcon: null,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                IconButton(
                  tooltip: '粘贴剪贴板',
                  onPressed: busy ? null : _paste,
                  icon: const Icon(Icons.content_paste_rounded, size: 16),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(18, 14, 18, 16),
            child: LayoutBuilder(
              builder: (context, constraints) {
                // 窄屏：动作独占一行；宽屏：保存位置在左、动作在右。
                final compact = constraints.maxWidth < 520;
                final actions = Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    OutlinedButton(
                      onPressed: busy ? null : _test,
                      child: const Text('测试镜像'),
                    ),
                    const SizedBox(width: 8),
                    FilledButton(
                      onPressed: busy ? null : _download,
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          if (busy && percent != null) ...[
                            SizedBox(
                              width: 13,
                              height: 13,
                              child: CircularProgressIndicator(
                                value: percent > 0 ? percent : null,
                                strokeWidth: 2,
                                color: palette.onPrimaryFill,
                              ),
                            ),
                            const SizedBox(width: 8),
                            Text('${(percent * 100).toStringAsFixed(0)}%'),
                          ] else
                            Text(busy ? '处理中' : '开始下载'),
                        ],
                      ),
                    ),
                  ],
                );
                final destination = Row(
                  children: [
                    Icon(Icons.folder_outlined, size: 15, color: palette.faint),
                    const SizedBox(width: 9),
                    Flexible(
                      child: Text(
                        c.destinationLabel,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 11.5, color: palette.muted),
                      ),
                    ),
                    const SizedBox(width: 2),
                    TextButton(
                      onPressed: busy ? null : c.pickDownloadDirectory,
                      style: TextButton.styleFrom(
                        minimumSize: const Size(0, 28),
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                      ),
                      child: const Text('更改'),
                    ),
                  ],
                );
                if (compact) {
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      destination,
                      const SizedBox(height: 12),
                      Row(children: [Expanded(child: actions)]),
                    ],
                  );
                }
                return Row(
                  children: [
                    Expanded(child: destination),
                    const SizedBox(width: 12),
                    actions,
                  ],
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildProbing(BuildContext context) {
    final palette = AppPalette.of(context);
    return AppCard(
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 15),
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
              c.probeMessage.isEmpty ? '正在测试镜像…' : c.probeMessage,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 12, color: palette.muted),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildError(BuildContext context) {
    final palette = AppPalette.of(context);
    return AppCard(
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 15),
      color: palette.danger.withValues(alpha: 0.05),
      child: Row(
        children: [
          Icon(Icons.error_outline_rounded, size: 16, color: palette.danger),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              c.probeError!,
              style: TextStyle(
                fontSize: 12,
                color: palette.danger,
                height: 1.55,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildReport(BuildContext context, ProbeReport report) {
    final palette = AppPalette.of(context);
    final plan = report.plan;
    final top = report.sources.take(4).toList();
    return AppCard(
      padding: const EdgeInsets.fromLTRB(20, 20, 20, 12),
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
                      report.parsed.filename,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.titleLarge,
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        QuietTag(text: kindLabel(report.parsed.kind)),
                        if (report.expectedSha256 != null)
                          const QuietTag(text: '官方 SHA'),
                        Text(
                          '已测试 ${report.testedCount} 个源 · ${report.probedMs}ms',
                          style: TextStyle(
                            fontSize: 10.5,
                            color: palette.faint,
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              TextButton(
                onPressed: c.busy ? null : _retest,
                child: const Text('重新测试'),
              ),
            ],
          ),
          const SizedBox(height: 20),
          ReadingStrip(
            items: [
              Reading(label: '可用源', value: '${report.usableCount}'),
              Reading(label: '分片源', value: '${report.rangeCount}'),
              Reading(label: '并发连接', value: '${plan.totalConnections}'),
              Reading(
                label: '文件大小',
                value: report.totalSize == null
                    ? '未知'
                    : humanBytes(report.totalSize!),
              ),
            ],
          ),
          const SizedBox(height: 16),
          Text(
            plan.reason,
            style: TextStyle(
              fontSize: 11.5,
              color: palette.muted,
              height: 1.65,
            ),
          ),
          const SizedBox(height: 14),
          Divider(height: 1),
          for (var i = 0; i < top.length; i++) ...[
            if (i > 0) Divider(height: 1),
            SourceProbeRow(probe: top[i], index: i),
          ],
          if (report.sources.length > top.length)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                onPressed: _showAllMirrors,
                child: Text('查看全部 ${report.sources.length} 个镜像结果'),
              ),
            ),
        ],
      ),
    );
  }

  /// 示例链接做成可点的整行，每行说明它是什么类型的链接——
  /// 比三条下划线 URL 有用得多。
  ///
  /// 选这几条的标准是「点了真的能下」，而且覆盖现在支持的全部入口：
  /// 单文件、仓库快照、Release 资产、Hugging Face 模型。
  /// 最后一条尤其重要：很多用户不知道这个工具也能下 HF。
  Widget _buildExamples(BuildContext context) {
    final palette = AppPalette.of(context);
    final examples = [
      ('仓库', 'inkfetch · 选文件或快照', 'https://github.com/Roambus/inkfetch'),
      (
        '仓库快照',
        'photocraft · main.zip',
        'https://github.com/Roambus/photocraft/archive/refs/heads/main.zip',
      ),
      (
        'Release 资产',
        'scrcpy-LiteUI · Kuaitou-v2.1.0.exe',
        'https://github.com/Roambus/scrcpy-LiteUI/releases/download/v2.1.0/Kuaitou-v2.1.0.exe',
      ),
      (
        'HF 模型',
        'gpt2 · config.json',
        'https://hf-mirror.com/openai-community/gpt2/resolve/main/config.json',
      ),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '试试这些',
          style: displayStyle(
            size: 15,
            weight: FontWeight.w600,
            color: palette.muted,
            letterSpacing: 1.2,
          ),
        ),
        const SizedBox(height: 6),
        for (final example in examples)
          _ExampleRow(
            kind: example.$1,
            label: example.$2,
            onTap: () => _fill(example.$3),
          ),
        const SizedBox(height: 22),
        Divider(height: 1),
        const SizedBox(height: 18),
        // 空着的下半屏不该只是死白：把「这个工具在做什么」写清楚，
        // 顺手也是这一页的收尾。
        _HowItWorks(),
      ],
    );
  }
}

/// 首页收尾的一行说明。
///
/// 旧版这里是「解析 / 分片 / 落地」三段解释性文字，读起来像产品文档，
/// 而且讲的东西界面上本来就看得见。现在压成一行，只留用户真正需要
/// 知道的一件事：下完会校验。
class _HowItWorks extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Row(
      children: [
        Icon(Icons.info_outline_rounded, size: 14, color: palette.faint),
        const SizedBox(width: 7),
        Expanded(
          child: Text(
            '下载完成后会算 SHA-256，与官方校验值比对。',
            style: TextStyle(fontSize: 11.5, color: palette.faint, height: 1.6),
          ),
        ),
      ],
    );
  }
}

class _ExampleRow extends StatelessWidget {
  final String kind;
  final String label;
  final VoidCallback onTap;

  const _ExampleRow({
    required this.kind,
    required this.label,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(6),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 9),
        child: Row(
          children: [
            SizedBox(
              width: 74,
              child: Text(
                kind,
                style: TextStyle(fontSize: 11, color: palette.faint),
              ),
            ),
            Expanded(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontFamily: kMono,
                  fontFamilyFallback: kMonoFallback,
                  fontSize: 11.5,
                  color: palette.muted,
                ),
              ),
            ),
            const SizedBox(width: 10),
            Icon(Icons.north_east_rounded, size: 13, color: palette.faint),
          ],
        ),
      ),
    );
  }
}

/// 右上角的源数量：小数字 + 说明，不用彩色胶囊。
class _MirrorCount extends StatelessWidget {
  final int count;
  const _MirrorCount({required this.count});

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        Text(
          '$count',
          style: dataStyle(
            size: 19,
            weight: FontWeight.w600,
            color: palette.ink,
          ),
        ),
        const SizedBox(height: 1),
        Text('个镜像源', style: TextStyle(fontSize: 10, color: palette.faint)),
      ],
    );
  }
}
