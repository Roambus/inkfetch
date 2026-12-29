import 'package:flutter/material.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../core/app_info.dart';
import '../core/format.dart';
import '../core/mirrors.dart';
import '../core/models.dart';
import '../core/relay.dart';
import '../state/app_controller.dart';
import 'ai_search_settings_card.dart';
import 'theme.dart';
import 'translation_settings_card.dart';
import 'widgets.dart';

/// 设置页：整页都是点缀，所以按「多久会动一次」排序——
/// 保存位置和外观在最上面，镜像与关于放在最后并折叠。
class SettingsPage extends StatefulWidget {
  final AppController controller;
  const SettingsPage({super.key, required this.controller});

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  static final Future<PackageInfo> _packageInfo = PackageInfo.fromPlatform();

  AppController get c => widget.controller;

  final ScrollController _scroll = ScrollController();
  final TextEditingController _search = TextEditingController();
  final Map<int, GlobalKey> _sectionKeys = {
    for (var i = 0; i < 7; i++) i: GlobalKey(),
  };
  int _activeSection = 0;
  String _query = '';

  /// 分类名与搜索关键词：宽屏左侧导航 / 窄屏顶部 chips / 设置内搜索共用一份。
  static const List<(String, List<String>)> _categories = [
    ('保存位置', ['保存', '文件夹', '目录', '位置', '路径', 'download']),
    ('下载', ['下载', '连接', '线程', '并发', '校验', '哈希', '测速', '流量', '加速', '中转', '服务器', 'relay', 'api']),
    ('翻译', ['翻译', '术语', '离线', '语言', 'api', 'key', 'deepl', 'google', '腾讯', '阿里', '有道']),
    ('AI 搜索', ['ai', '搜索', '模型', 'github', 'token', '意图', '语义']),
    ('外观', ['外观', '主题', '深色', '浅色', '颜色', '跟随系统']),
    ('镜像', ['镜像', '源', 'cdn', '代理', 'domain', 'official']),
    ('关于', ['关于', '版本', '更新', '开源', '许可', 'license']),
  ];

  @override
  void dispose() {
    _scroll.dispose();
    _search.dispose();
    super.dispose();
  }

  bool _matches(int index) {
    final q = _query.trim().toLowerCase();
    if (q.isEmpty) return true;
    final (title, keywords) = _categories[index];
    if (title.toLowerCase().contains(q)) return true;
    return keywords.any((k) => k.toLowerCase().contains(q));
  }

  void _jumpTo(int index) {
    setState(() => _activeSection = index);
    final context = _sectionKeys[index]?.currentContext;
    if (context == null) return;
    Scrollable.ensureVisible(
      context,
      alignment: 0.02,
      duration: Motion.durationOf(this.context, Motion.base),
      curve: Motion.out,
    );
  }

  Widget _sectionBody(int index, BuildContext context) {
    return switch (index) {
      0 => _buildDestination(context),
      1 => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _buildPerformance(context),
          const SizedBox(height: 12),
          _buildRelay(context),
        ],
      ),
      2 => TranslationSettingsCard(controller: c.translation),
      3 => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _buildDiscovery(context),
          const SizedBox(height: 12),
          AiSearchSettingsCard(controller: c),
        ],
      ),
      4 => _buildAppearance(context),
      5 => _buildMirrors(context),
      _ => _buildAbout(context),
    };
  }

  List<Widget> _buildSections(BuildContext context) {
    final children = <Widget>[];
    for (var i = 0; i < _categories.length; i++) {
      if (!_matches(i)) continue;
      if (children.isNotEmpty) children.add(const SizedBox(height: 12));
      children.add(
        KeyedSubtree(
          key: _sectionKeys[i],
          child: _sectionBody(i, context),
        ),
      );
    }
    if (children.isEmpty) {
      children.add(
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 36),
          child: Text(
            '没有匹配「$_query」的设置项',
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 13,
              color: AppPalette.of(context).muted,
            ),
          ),
        ),
      );
    }
    return children;
  }

  Widget _buildSearchField(BuildContext context) {
    final palette = AppPalette.of(context);
    return TextField(
      key: const ValueKey('settings-search'),
      controller: _search,
      onChanged: (value) => setState(() {
        _query = value;
        _activeSection = 0;
      }),
      style: const TextStyle(fontSize: 13),
      decoration: InputDecoration(
        isDense: true,
        hintText: '搜索设置项，例如：翻译、连接数、Token、主题、镜像',
        prefixIcon: Icon(Icons.search_rounded, size: 18, color: palette.muted),
        suffixIcon: _query.isEmpty
            ? null
            : IconButton(
                tooltip: '清空搜索',
                icon: const Icon(Icons.close_rounded, size: 17),
                onPressed: () {
                  _search.clear();
                  setState(() => _query = '');
                },
              ),
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 12,
          vertical: 11,
        ),
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
      ),
    );
  }

  Widget _buildCategoryChips(BuildContext context, {required bool vertical}) {
    final palette = AppPalette.of(context);
    if (vertical) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var i = 0; i < _categories.length; i++)
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Material(
                color: _activeSection == i && _query.isEmpty
                    ? palette.accent.withValues(alpha: 0.12)
                    : Colors.transparent,
                borderRadius: BorderRadius.circular(10),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  key: ValueKey('settings-nav-$i'),
                  onTap: () => _jumpTo(i),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(minHeight: 40),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 9,
                      ),
                      child: Text(
                        _categories[i].$1,
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: _activeSection == i
                              ? FontWeight.w700
                              : FontWeight.w500,
                          color: _activeSection == i
                              ? palette.ink
                              : palette.muted,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      );
    }
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        children: [
          for (var i = 0; i < _categories.length; i++) ...[
            if (i > 0) const SizedBox(width: 8),
            ChoiceChip(
              key: ValueKey('settings-chip-$i'),
              label: Text(_categories[i].$1),
              selected: _activeSection == i && _query.isEmpty,
              onSelected: (_) => _jumpTo(i),
            ),
          ],
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final wide = constraints.maxWidth >= 900;
        final pad = constraints.maxWidth < 600 ? 18.0 : 32.0;
        final content = SingleChildScrollView(
          controller: _scroll,
          padding: EdgeInsets.fromLTRB(wide ? 10 : pad, 14, pad, 36),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: _buildSections(context),
          ),
        );
        return Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: kContentWidth + 220),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: EdgeInsets.fromLTRB(pad, 22, pad, 0),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      PageHead(
                        title: '设置',
                        subtitle: '保存、下载、翻译与搜索选项都在这里，修改后立即生效。',
                        trailing: TextButton.icon(
                          key: const ValueKey('settings-reset-download'),
                          onPressed: () async {
                            final confirmed = await showDialog<bool>(
                              context: context,
                              builder: (context) => AlertDialog(
                                title: const Text('恢复下载默认设置？'),
                                content: const Text(
                                  '连接数、探测精度、完整性校验和 API 备用通道将恢复默认；保存目录、主题、翻译、AI 搜索和中转地址不受影响。',
                                ),
                                actions: [
                                  TextButton(
                                    onPressed: () =>
                                        Navigator.pop(context, false),
                                    child: const Text('取消'),
                                  ),
                                  FilledButton(
                                    onPressed: () =>
                                        Navigator.pop(context, true),
                                    child: const Text('恢复'),
                                  ),
                                ],
                              ),
                            );
                            if (confirmed == true) await c.resetDownloadSettings();
                          },
                          icon: const Icon(Icons.restart_alt_rounded, size: 17),
                          label: const Text('恢复下载默认'),
                        ),
                      ),
                      const SizedBox(height: 14),
                      _buildSearchField(context),
                      if (!wide && _query.isEmpty) ...[
                        const SizedBox(height: 10),
                        _buildCategoryChips(context, vertical: false),
                      ],
                    ],
                  ),
                ),
                const SizedBox(height: 8),
                Expanded(
                  child: wide && _query.isEmpty
                      ? Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Padding(
                              padding: EdgeInsets.fromLTRB(pad, 14, 0, 0),
                              child: SizedBox(
                                width: 168,
                                child: SingleChildScrollView(
                                  child: _buildCategoryChips(
                                    context,
                                    vertical: true,
                                  ),
                                ),
                              ),
                            ),
                            Expanded(child: content),
                          ],
                        )
                      : content,
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildDestination(BuildContext context) {
    final palette = AppPalette.of(context);
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SectionHeader(
            title: '保存位置',
            subtitle: '手机与平板通过系统文件夹选择器授权，无需存储权限',
          ),
          const SizedBox(height: 14),
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: palette.surfaceAlt,
              borderRadius: BorderRadius.circular(13),
            ),
            child: Row(
              children: [
                Icon(Icons.folder_outlined, size: 18, color: palette.accent),
                const SizedBox(width: 11),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        c.destinationLabel,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          color: palette.ink,
                        ),
                      ),
                      if ((c.destinationSubLabel ?? '').isNotEmpty &&
                          c.destinationSubLabel != c.destinationLabel) ...[
                        const SizedBox(height: 3),
                        Text(
                          c.destinationSubLabel ?? '',
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 11, color: palette.muted),
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 9,
            runSpacing: 9,
            children: [
              FilledButton(
                onPressed: c.pickDownloadDirectory,
                child: const Text('选择文件夹'),
              ),
              OutlinedButton(
                onPressed: c.resetDownloadDirectory,
                child: const Text('恢复默认'),
              ),
            ],
          ),
          if (c.isAndroid) ...[
            const SizedBox(height: 12),
            Text(
              '选公共文件夹（如 Download/InkFetch）可避免卸载时丢文件。',
              style: TextStyle(
                fontSize: 11.5,
                color: palette.muted,
                height: 1.55,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildPerformance(BuildContext context) {
    final palette = AppPalette.of(context);
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SectionHeader(title: '下载性能', subtitle: '线程会在多个镜像之间按实测速度加权分配'),
          const SizedBox(height: 16),
          Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Text(
                '最大并发连接',
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: palette.ink,
                ),
              ),
              const Spacer(),
              Text(
                '${c.settings.maxConnections}',
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                  color: palette.ink,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
          Slider(
            value: c.settings.maxConnections.toDouble(),
            min: 4,
            max: 48,
            divisions: 22,
            onChanged: (value) => c.setMaxConnections(value.round()),
          ),
          Text(
            '连接越多越容易跑满带宽，也会消耗更多镜像配额。默认 32 线程，'
            '网络较差时适当降低。',
            style: TextStyle(
              fontSize: 11.5,
              color: palette.muted,
              height: 1.55,
            ),
          ),
          const SizedBox(height: 14),
          Divider(color: palette.border),
          _SwitchRow(
            title: 'SHA-256 完整性校验',
            // 通用直链要单独说明：它没有官方 digest 可对，只能算出来给用户看。
            subtitle:
                '完成后计算哈希；Release 会与 GitHub 官方 digest 比对，'
                '通用直链只能算出哈希供自行核对',
            value: c.settings.verifySha,
            onChanged: c.setVerifySha,
          ),
          Divider(color: palette.border),
          _SwitchRow(
            title: '高精度测速',
            subtitle:
                '每个源读取 1MB 样本，排序更准但更耗流量；'
                '开启后可用分片源不足时才扩展到长尾与实验源',
            value: c.settings.deepProbeAll,
            onChanged: c.setDeepProbe,
          ),
          Divider(color: palette.border),
          _SwitchRow(
            title: '移动数据下载确认',
            subtitle: '超过设定大小或大小未知时先询问，避免后台消耗流量',
            value: c.settings.confirmMobileDataDownload,
            onChanged: (value) =>
                c.updateSettings((s) => s.confirmMobileDataDownload = value),
          ),
          if (c.settings.confirmMobileDataDownload)
            Padding(
              padding: const EdgeInsets.only(top: 4, bottom: 8),
              child: Row(
                children: [
                  Text(
                    '确认阈值',
                    style: TextStyle(fontSize: 12, color: palette.muted),
                  ),
                  Expanded(
                    child: Slider(
                      value: c.settings.mobileDataConfirmThresholdMb
                          .clamp(0, 1024)
                          .toDouble(),
                      min: 0,
                      max: 1024,
                      divisions: 32,
                      label: c.settings.mobileDataConfirmThresholdMb == 0
                          ? '总是询问'
                          : '${c.settings.mobileDataConfirmThresholdMb} MB',
                      onChanged: (value) => c.updateSettings(
                        (s) => s.mobileDataConfirmThresholdMb = value.round(),
                      ),
                    ),
                  ),
                  SizedBox(
                    width: 76,
                    child: Text(
                      c.settings.mobileDataConfirmThresholdMb == 0
                          ? '总是询问'
                          : '${c.settings.mobileDataConfirmThresholdMb} MB',
                      textAlign: TextAlign.end,
                      style: TextStyle(
                        fontSize: 11,
                        color: palette.ink,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          Divider(color: palette.border),
          _SwitchRow(
            title: '仅非计费网络自动恢复',
            subtitle: '进程重启或网络恢复后，移动数据网络下不自动继续未完成任务',
            value: c.settings.autoResumeUnmeteredOnly,
            onChanged: (value) =>
                c.updateSettings((s) => s.autoResumeUnmeteredOnly = value),
          ),
          Divider(color: palette.border),
          _SwitchRow(
            title: '同时运行多个任务',
            subtitle: '允许 1～3 个任务并行；所有任务共享总连接预算，避免镜像限流',
            value: c.settings.maxConcurrentTasks > 1,
            onChanged: (value) =>
                c.updateSettings((s) => s.maxConcurrentTasks = value ? 2 : 1),
          ),
          Divider(color: palette.border),
          _SwitchRow(
            title: '添加后前往传输页',
            subtitle: '默认关闭，连续挑选 Release 资产时保留当前浏览位置',
            value: c.settings.openTransferAfterAdd,
            onChanged: (value) =>
                c.updateSettings((s) => s.openTransferAfterAdd = value),
          ),
          Divider(color: palette.border),
          _SwitchRow(
            title: '关闭窗口时保护下载',
            subtitle: '有下载、校验或保存任务时询问；确认退出仍可立即结束',
            value: c.settings.confirmCloseWithActiveTasks,
            onChanged: (value) =>
                c.updateSettings((s) => s.confirmCloseWithActiveTasks = value),
          ),
          Divider(color: palette.border),
          _SwitchRow(
            title: '减少装饰动画',
            subtitle: '保留进度和状态变化，关闭重复出现的脉冲与位移效果',
            value: c.settings.reduceMotion,
            onChanged: (value) =>
                c.updateSettings((s) => s.reduceMotion = value),
          ),
        ],
      ),
    );
  }

  /// 加速服务器（中转）。
  ///
  /// 这里是一个空输入框——应用不带任何预置服务器，仓库里也没有。不填
  /// 就只是「没有这条加速路径」，下载和 hosts 方案照常工作。
  Widget _buildRelay(BuildContext context) {
    final palette = AppPalette.of(context);
    final saved = c.settings.relayBaseUrl;
    final normalized = normalizeRelayBaseUrl(saved);
    final hasValue = (saved ?? '').isNotEmpty;
    final result = c.relayTestResult;

    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SectionHeader(
            title: '加速服务器',
            subtitle: '可选。填了才会用它测速与分流，不填不影响下载',
            trailing: hasValue
                ? null
                : Text(
                    '未配置',
                    style: TextStyle(fontSize: 11, color: palette.faint),
                  ),
          ),
          const SizedBox(height: 14),
          _RelayUrlField(
            key: const ValueKey('relay-url-field'),
            initialValue: saved ?? '',
            onSubmitted: c.setRelayBaseUrl,
            onTest: c.testRelayConnection,
            testing: c.testingRelay,
          ),
          const SizedBox(height: 10),
          if (!hasValue)
            Text(
              '需要一台自己的服务器：把 PAC 与探针文件放上去，'
              '地址填在这里。留空就是不用中转。',
              style: TextStyle(
                fontSize: 11.5,
                color: palette.muted,
                height: 1.6,
              ),
            )
          else if (normalized == null)
            Text(
              '这个地址还不能用：${relayBaseUrlError(saved) ?? '格式不对'}',
              style: TextStyle(
                fontSize: 11.5,
                color: palette.danger,
                height: 1.6,
              ),
            )
          else
            Row(
              children: [
                Icon(Icons.link_rounded, size: 13, color: palette.faint),
                const SizedBox(width: 7),
                Expanded(
                  child: Text(
                    normalized,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontFamily: kMono,
                      fontFamilyFallback: kMonoFallback,
                      fontSize: 10.5,
                      color: palette.faint,
                    ),
                  ),
                ),
              ],
            ),
          if (result != null) ...[
            const SizedBox(height: 10),
            _RelayTestLine(result: result),
          ],
          const SizedBox(height: 12),
          Divider(color: palette.border, height: 1),
          const SizedBox(height: 10),
          Text(
            '中转只用于 api.github.com 与小文本等「访问类」请求，'
            '不代理 Release 资产和仓库归档的下载——那会占满你的服务器带宽。',
            style: TextStyle(fontSize: 11.5, color: palette.muted, height: 1.6),
          ),
        ],
      ),
    );
  }

  Widget _buildDiscovery(BuildContext context) {
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SectionHeader(
            title: '搜索与仓库信息',
            subtitle: '项目名、用户仓库、README 和 Release 列表的获取方式',
          ),
          _SwitchRow(
            title: 'GitHub API 备用通道',
            subtitle: '直连受限时并发尝试公共元数据转发；只发送公开仓库查询，不发送文件内容。关闭后仅使用直连与本地缓存。',
            value: c.settings.allowGitHubApiProxy,
            onChanged: c.setGitHubApiProxy,
          ),
          Divider(color: AppPalette.of(context).border),
          Padding(
            padding: const EdgeInsets.only(top: 10),
            child: Text(
              '成功获取的仓库信息会缓存 30 分钟至 6 小时。断网时可查看缓存；即使 Release 列表失败，源码 ZIP 和 GitHub 原网页入口仍会保留。',
              style: TextStyle(
                fontSize: 11.5,
                height: 1.6,
                color: AppPalette.of(context).muted,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildAppearance(BuildContext context) {
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SectionHeader(title: '外观', subtitle: '深色 / 浅色 / 跟随系统'),
          const SizedBox(height: 14),
          _ThemeChoice(
            value: c.settings.theme,
            onChanged: (value) => c.setTheme(value),
          ),
        ],
      ),
    );
  }

  Widget _buildMirrors(BuildContext context) {
    final lanes = ['official', 'cdn', 'proxy', 'domain'];
    return AppCard(
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 10),
      child: Collapsible(
        title: '镜像管理',
        subtitle:
            '已启用 ${c.enabledMirrorCount} / ${builtinMirrors.length} 个镜像，'
            '关闭后会跳过该源',
        trailing: TextButton(
          onPressed: c.resetMirrors,
          child: const Text('全部启用'),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (var i = 0; i < lanes.length; i++) ...[
              if (i > 0) Divider(color: AppPalette.of(context).border),
              _MirrorGroup(lane: lanes[i], controller: c),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildAbout(BuildContext context) {
    final palette = AppPalette.of(context);
    final proxyCount = builtinMirrors
        .where((m) => m.kind == MirrorKind.prefix)
        .length;
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const BrandMark(size: 40),
              const SizedBox(width: 13),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    FutureBuilder<PackageInfo>(
                      future: _packageInfo,
                      builder: (context, snapshot) {
                        final info = snapshot.data;
                        final label = info == null
                            ? '墨取'
                            : '墨取 ${info.version}';
                        return Text(
                          label,
                          style: TextStyle(
                            fontSize: 14.5,
                            fontWeight: FontWeight.w600,
                            color: palette.ink,
                          ),
                        );
                      },
                    ),
                    const SizedBox(height: 3),
                    Text(
                      '原生 Flutter · 无 WebView / 无本地网页服务',
                      style: TextStyle(fontSize: 11.5, color: palette.muted),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          _buildUpdateRow(context, palette),
          const SizedBox(height: 4),
          Divider(color: palette.border, height: 20),
          Wrap(
            spacing: 9,
            runSpacing: 9,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              OutlinedButton.icon(
                onPressed: () => openExternalLink(context, AppInfo.issuesUrl),
                icon: const Icon(Icons.help_outline_rounded, size: 17),
                label: const Text('问题反馈'),
              ),
              OutlinedButton.icon(
                onPressed: () => openExternalLink(context, AppInfo.htmlUrl),
                icon: const Icon(Icons.code_rounded, size: 17),
                label: const Text('GitHub 仓库'),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Text(
            AppInfo.htmlUrl,
            style: dataStyle(size: 10.5, color: palette.faint),
          ),
          const SizedBox(height: 16),
          Text(
            '内置 ${builtinMirrors.length} 个下载源：GitHub 官方、codeload、'
            'jsDelivr、GitMirror 以及 $proxyCount 个加速代理。'
            '下载前先测试常用镜像，可用分片源不足时才扩展到长尾源；'
            '每个源读取 128KB（高精度 1MB）Range 样本并校验首段内容一致性，'
            '然后按实测速度分配连接、分片并发下载。',
            style: TextStyle(fontSize: 12, color: palette.muted, height: 1.65),
          ),
          const SizedBox(height: 14),
          const Wrap(
            spacing: 7,
            runSpacing: 7,
            children: [
              QuietTag(text: '多源分片'),
              QuietTag(text: '断点续传'),
              QuietTag(text: 'SHA-256'),
              QuietTag(text: 'Android SAF'),
              QuietTag(text: '桌面原生窗口'),
            ],
          ),
        ],
      ),
    );
  }

  /// 更新检查这一行。
  ///
  /// 显示三件事：现在是否最新、上次什么时候查过、一个可以手动重查的按钮。
  Widget _buildUpdateRow(BuildContext context, AppPalette palette) {
    final result = c.updateResult;
    final checkedAt = c.settings.lastUpdateCheck;
    final skipped = c.settings.skippedVersion;

    String status;
    Color statusColor;
    if (c.checkingUpdate) {
      status = '正在检查…';
      statusColor = palette.muted;
    } else if (result == null) {
      status = checkedAt == null ? '尚未检查' : '未检查到新版本';
      statusColor = palette.muted;
    } else if (result.hasUpdate) {
      status = skipped == result.latest
          ? '有新版本 ${result.latest}，已跳过'
          : '有新版本 ${result.latest}';
      statusColor = palette.accent;
    } else {
      status = '已是最新 ${result.current}';
      statusColor = palette.faint;
    }

    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  StatusDot(color: statusColor, label: status),
                  if (result != null) ...[
                    const SizedBox(width: 8),
                    const QuietTag(text: 'GitHub Releases'),
                  ],
                ],
              ),
              if (checkedAt != null) ...[
                const SizedBox(height: 4),
                Text(
                  '上次检查 ${_formatCheckedAt(checkedAt)}',
                  style: TextStyle(fontSize: 10.5, color: palette.faint),
                ),
              ],
            ],
          ),
        ),
        const SizedBox(width: 10),
        Column(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            OutlinedButton(
              onPressed: c.checkingUpdate
                  ? null
                  : () => c.checkUpdate(manual: true),
              child: Text(c.checkingUpdate ? '检查中…' : '检查更新'),
            ),
            if (skipped != null) ...[
              const SizedBox(height: 2),
              TextButton(
                onPressed: c.clearSkippedVersion,
                style: TextButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                  minimumSize: Size.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                child: const Text('恢复更新提示', style: TextStyle(fontSize: 11)),
              ),
            ],
          ],
        ),
      ],
    );
  }

  static String _formatCheckedAt(String iso) {
    final time = DateTime.tryParse(iso);
    if (time == null) return iso;
    final local = time.toLocal();
    String two(int v) => v.toString().padLeft(2, '0');
    return '${local.year}-${two(local.month)}-${two(local.day)} '
        '${two(local.hour)}:${two(local.minute)}';
  }
}

/// 分段式主题选择，选中项用朱砂描边与文字颜色区分。
class _ThemeChoice extends StatelessWidget {
  final String value;
  final ValueChanged<String> onChanged;

  const _ThemeChoice({required this.value, required this.onChanged});

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    const options = [
      ('system', '跟随系统', Icons.brightness_auto_outlined),
      ('dark', '深色', Icons.dark_mode_outlined),
      ('light', '浅色', Icons.light_mode_outlined),
    ];
    return Row(
      children: [
        for (var i = 0; i < options.length; i++) ...[
          if (i > 0) const SizedBox(width: 8),
          Expanded(
            child: Semantics(
              button: true,
              selected: value == options[i].$1,
              child: InkWell(
                borderRadius: BorderRadius.circular(12),
                onTap: () => onChanged(options[i].$1),
                hoverColor: palette.ink.withValues(alpha: 0.05),
                focusColor: palette.accent.withValues(alpha: 0.14),
                child: AnimatedContainer(
                  duration: Motion.durationOf(context, Motion.quick),
                  constraints: const BoxConstraints(minHeight: 48),
                  decoration: BoxDecoration(
                    color: value == options[i].$1
                        ? palette.accentWash
                        : Colors.transparent,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(
                      color: value == options[i].$1
                          ? palette.accent
                          : palette.border,
                    ),
                  ),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(
                        options[i].$3,
                        size: 16,
                        color: value == options[i].$1
                            ? palette.accent
                            : palette.muted,
                      ),
                      const SizedBox(width: 4),
                      Flexible(
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Text(
                            options[i].$2,
                            maxLines: 1,
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: value == options[i].$1
                                  ? FontWeight.w600
                                  : FontWeight.w500,
                              color: value == options[i].$1
                                  ? palette.ink
                                  : palette.muted,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ],
    );
  }
}

/// 中转服务器地址的输入框。
class _RelayUrlField extends StatefulWidget {
  final String initialValue;
  final ValueChanged<String?> onSubmitted;
  final ValueChanged<String?> onTest;
  final bool testing;

  const _RelayUrlField({
    super.key,
    required this.initialValue,
    required this.onSubmitted,
    required this.onTest,
    required this.testing,
  });

  @override
  State<_RelayUrlField> createState() => _RelayUrlFieldState();
}

class _RelayUrlFieldState extends State<_RelayUrlField> {
  late final TextEditingController _controller = TextEditingController(
    text: widget.initialValue,
  );

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final text = _controller.text;
    final error = relayBaseUrlError(text);
    final empty = text.trim().isEmpty;
    final borderColor = error != null
        ? palette.danger
        : empty
        ? palette.border
        : palette.borderStrong;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: borderColor),
          ),
          child: Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _controller,
                  onChanged: (_) => setState(() {}),
                  onSubmitted: (value) => widget.onSubmitted(value),
                  style: TextStyle(fontSize: 12.5, color: palette.ink),
                  decoration: InputDecoration(
                    isDense: true,
                    border: InputBorder.none,
                    enabledBorder: InputBorder.none,
                    focusedBorder: InputBorder.none,
                    contentPadding: EdgeInsets.zero,
                    hintText: 'https://你的服务器地址',
                    hintStyle: TextStyle(fontSize: 12.5, color: palette.faint),
                  ),
                ),
              ),
              if (!empty) ...[
                const SizedBox(width: 8),
                Tooltip(
                  message: '清空服务器地址',
                  child: Semantics(
                    button: true,
                    label: '清空服务器地址',
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(
                        minWidth: 48,
                        minHeight: 48,
                      ),
                      child: InkWell(
                        borderRadius: BorderRadius.circular(6),
                        onTap: () {
                          _controller.clear();
                          setState(() {});
                          widget.onSubmitted(null);
                        },
                        child: Icon(
                          Icons.close_rounded,
                          size: 16,
                          color: palette.faint,
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 9),
        Wrap(
          spacing: 9,
          runSpacing: 9,
          children: [
            OutlinedButton(
              onPressed: () => widget.onSubmitted(text),
              child: const Text('保存'),
            ),
            OutlinedButton(
              onPressed: widget.testing ? null : () => widget.onTest(text),
              child: Text(widget.testing ? '测试中…' : '测试连接'),
            ),
          ],
        ),
      ],
    );
  }
}

/// 「测试连接」的结果：成功给延迟，失败给原因。
class _RelayTestLine extends StatelessWidget {
  final RelayTestResult result;

  const _RelayTestLine({required this.result});

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final color = result.ok ? palette.positive : palette.danger;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 1),
          child: Icon(
            result.ok
                ? Icons.check_circle_outline_rounded
                : Icons.error_outline_rounded,
            size: 14,
            color: color,
          ),
        ),
        const SizedBox(width: 7),
        Expanded(
          child: Row(
            children: [
              if (result.ok) ...[
                Text(
                  '连接正常 · ',
                  style: TextStyle(fontSize: 11.5, color: palette.muted),
                ),
                // 「118ms」是数字，走等宽；前缀是中文，普通样式。
                Text(
                  '${result.latencyMs}ms',
                  style: dataStyle(
                    size: 11.5,
                    weight: FontWeight.w600,
                    color: color,
                  ),
                ),
              ] else
                Expanded(
                  child: Text(
                    '连不上：${result.error ?? '原因未知'}',
                    style: TextStyle(
                      fontSize: 11.5,
                      color: palette.danger,
                      height: 1.5,
                    ),
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

class _SwitchRow extends StatelessWidget {
  final String title;
  final String subtitle;
  final bool value;
  final ValueChanged<bool> onChanged;

  const _SwitchRow({
    required this.title,
    required this.subtitle,
    required this.value,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Semantics(
      container: true,
      label: title,
      value: value ? '已开启' : '已关闭',
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: ExcludeSemantics(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: palette.ink,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      subtitle,
                      style: TextStyle(
                        fontSize: 11.5,
                        color: palette.muted,
                        height: 1.5,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(width: 12),
            Switch(value: value, onChanged: onChanged),
          ],
        ),
      ),
    );
  }
}

class _MirrorGroup extends StatefulWidget {
  final String lane;
  final AppController controller;

  const _MirrorGroup({required this.lane, required this.controller});

  @override
  State<_MirrorGroup> createState() => _MirrorGroupState();
}

class _MirrorGroupState extends State<_MirrorGroup> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final items = builtinMirrors.where((m) => m.lane == widget.lane).toList();
    final enabled = items
        .where(
          (m) => !widget.controller.settings.disabledMirrors.contains(m.id),
        )
        .length;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Semantics(
          button: true,
          expanded: _open,
          label: '${laneLabel(widget.lane)}，$enabled / ${items.length} 条线路',
          child: InkWell(
            borderRadius: BorderRadius.circular(10),
            onTap: () => setState(() => _open = !_open),
            hoverColor: palette.ink.withValues(alpha: 0.05),
            focusColor: palette.accent.withValues(alpha: 0.14),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 48),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 10),
                child: Row(
                  children: [
                    Text(
                      laneLabel(widget.lane),
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: palette.ink,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      '$enabled / ${items.length}',
                      style: TextStyle(
                        fontSize: 11,
                        color: palette.faint,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                    const Spacer(),
                    AnimatedRotation(
                      turns: _open ? 0.5 : 0,
                      duration: Motion.durationOf(context, Motion.quick),
                      child: Icon(
                        Icons.keyboard_arrow_down_rounded,
                        size: 18,
                        color: palette.muted,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        if (_open)
          for (final mirror in items)
            _MirrorRow(
              mirror: mirror,
              enabled: !widget.controller.settings.disabledMirrors.contains(
                mirror.id,
              ),
              controller: widget.controller,
            ),
        if (_open) const SizedBox(height: 4),
      ],
    );
  }
}

class _MirrorRow extends StatelessWidget {
  final MirrorSpec mirror;
  final bool enabled;
  final AppController controller;

  const _MirrorRow({
    required this.mirror,
    required this.enabled,
    required this.controller,
  });

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final host = mirror.base.isEmpty ? 'github.com' : mirror.base;
    return Padding(
      padding: const EdgeInsets.only(left: 10, top: 2, bottom: 2),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        mirror.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w500,
                          color: enabled ? palette.ink : palette.faint,
                        ),
                      ),
                    ),
                    if (mirror.experimental) ...[
                      const SizedBox(width: 6),
                      const QuietTag(text: '实验'),
                    ],
                  ],
                ),
                const SizedBox(height: 2),
                Text(
                  host,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 10, color: palette.faint),
                ),
              ],
            ),
          ),
          Switch(
            value: enabled,
            onChanged: (value) => controller.toggleMirror(mirror.id, value),
          ),
        ],
      ),
    );
  }
}
