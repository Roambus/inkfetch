import 'dart:io';

import 'package:flutter/material.dart';

import '../core/github_accel.dart';
import '../core/relay.dart';
import '../core/speed_bench.dart';
import '../state/accel_controller.dart';
import 'theme.dart';
import 'widgets.dart';

/// GitHub 加速页。
///
/// 这一页只回答三件事，顺序也是按用户关心的顺序：
///   1. 现在有没有在加速（一个大开关）；
///   2. 开了到底快了多少（直连 vs 加速的两根条）；
///   3. 具体用了哪个 IP、写了哪些条目（收在折叠里，想看再点开）。
class GithubAccelPage extends StatefulWidget {
  final AccelController accel;

  const GithubAccelPage({super.key, required this.accel});

  @override
  State<GithubAccelPage> createState() => _GithubAccelPageState();
}

class _GithubAccelPageState extends State<GithubAccelPage> {
  @override
  void initState() {
    super.initState();
    widget.accel.refresh();
  }

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return AnimatedBuilder(
      animation: widget.accel,
      builder: (context, _) {
        final accel = widget.accel;
        return LayoutBuilder(
          builder: (context, constraints) {
            final narrow = constraints.maxWidth < 560;
            final pad = narrow ? 18.0 : 32.0;
            return SingleChildScrollView(
              padding: EdgeInsets.fromLTRB(pad, 22, pad, 36),
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: kContentWidth),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      PageHead(
                        title: 'GitHub 加速',
                        // Windows 上写 hosts 需要管理员权限，会弹一次 UAC。
                        // 提前说出来，用户点按钮时看到系统弹窗才不会以为出问题了。
                        subtitle: Platform.isAndroid
                            ? '用 DNS 分流接管 GitHub 域名解析，只影响这些域名。'
                            : '把实测可用的 IP 写进系统 hosts。启用时系统会弹一次管理员授权。',
                        trailing: QuietTag(
                          text: accel.enabled ? '加速中' : '未开启',
                          color: accel.enabled ? palette.accent : palette.muted,
                        ),
                      ),
                      const SizedBox(height: 20),
                      if (!accel.supported)
                        _unsupportedCard(palette)
                      else ...[
                        _heroCard(context, palette, accel, narrow),
                        if (accel.comparison != null) ...[
                          const SizedBox(height: 12),
                          _speedCard(context, palette, accel, narrow),
                        ],
                        if (accel.bestIp != null) ...[
                          const SizedBox(height: 12),
                          _ipRankCard(context, palette, accel, narrow),
                        ],
                        if (accel.relay != null) ...[
                          const SizedBox(height: 12),
                          _relayCard(context, palette, accel, narrow),
                        ] else if (!accel.relayConfigured) ...[
                          const SizedBox(height: 12),
                          _relayUnconfiguredCard(palette),
                        ],
                        if (accel.candidates.isNotEmpty ||
                            accel.activeEntries.isNotEmpty) ...[
                          const SizedBox(height: 12),
                          _entriesCard(context, palette, accel),
                        ],
                      ],
                    ],
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }

  Widget _unsupportedCard(AppPalette palette) {
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('当前平台不支持', style: Theme.of(context).textTheme.titleLarge),
          const SizedBox(height: 8),
          Text(
            'GitHub 加速目前只在 Windows（写 hosts）与 Android（DNS 分流 VPN）上提供。',
            style: TextStyle(fontSize: 13, color: palette.muted, height: 1.7),
          ),
        ],
      ),
    );
  }

  /// 主卡片：左边一枚会随状态变色的印记，右边状态 + 动作。
  Widget _heroCard(
    BuildContext context,
    AppPalette palette,
    AccelController accel,
    bool narrow,
  ) {
    final androidDns = Platform.isAndroid;
    return AppCard(
      padding: EdgeInsets.all(narrow ? 18 : 24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _AccelSeal(enabled: accel.enabled, busy: accel.busy),
              const SizedBox(width: 16),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      accel.enabled ? '加速已开启' : '加速未开启',
                      style: Theme.of(context).textTheme.titleLarge,
                    ),
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        QuietTag(text: accel.method),
                        if (androidDns) const QuietTag(text: '仅 DNS'),
                        if (accel.resolvedSourceName != null && !accel.enabled)
                          QuietTag(text: '来源 ${accel.resolvedSourceName}'),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 18),
          if (androidDns) ...[
            CautionNote(
              title: '只接管 DNS，不转发网页或下载流量',
              text: accel.enabled
                  ? '当前仅将虚拟 DNS 地址路由到本地加速服务；GitHub 域名使用优选 IP，其他域名并发转发到当前网络 DNS。'
                        '连续转发失败会自动停止，也可以随时一键关闭恢复系统 DNS。'
                  : '开启后只需允许一次 VPN 授权。VPN 只处理 DNS 数据包，'
                        '不代理浏览器连接，也不读取网页内容；其他应用的普通网络流量保持原路径。',
            ),
            const SizedBox(height: 14),
          ],
          if (accel.busy) ...[
            _progressBlock(palette, accel),
            const SizedBox(height: 14),
          ],
          if (accel.message.isNotEmpty && !accel.busy) ...[
            _messageBlock(palette, accel.message, accel.enabled),
            const SizedBox(height: 14),
          ],
          // 方式选择直接放在操作区里：点开启之前就该能看见并切换。
          if (accel.hasBothOptions && !accel.busy) ...[
            _approachInline(palette, accel, narrow),
            const SizedBox(height: 14),
          ],
          Wrap(
            spacing: 10,
            runSpacing: 10,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (!accel.enabled)
                FilledButton.icon(
                  onPressed: accel.busy ? null : accel.enableAccel,
                  icon: const Icon(Icons.bolt_rounded, size: 17),
                  label: Text(_enableLabel(accel)),
                ),
              if (accel.enabled)
                OutlinedButton.icon(
                  onPressed: accel.busy ? null : accel.disableAccel,
                  icon: const Icon(Icons.close_rounded, size: 16),
                  label: const Text('关闭加速'),
                ),
              OutlinedButton.icon(
                onPressed: accel.busy ? null : accel.resolve,
                icon: const Icon(Icons.speed_rounded, size: 16),
                label: Text(accel.comparison == null ? '测速' : '重新测速'),
              ),
              _sourcePicker(context, palette, accel),
            ],
          ),
        ],
      ),
    );
  }

  /// 主按钮文案。测速结果只用来提示「哪条更快」，不决定按钮能不能点。
  String _enableLabel(AccelController accel) {
    if (accel.comparison == null && accel.bestIp == null) return '测速并开启';
    return accel.enabled ? '已开启' : '启用加速';
  }

  Widget _progressBlock(AppPalette palette, AccelController accel) {
    final total = accel.progressTotal;
    final done = accel.progressDone;
    final determinate = total != null && total > 0 && done != null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        ClipRRect(
          borderRadius: BorderRadius.circular(2),
          child: LinearProgressIndicator(
            value: determinate ? (done / total).clamp(0.0, 1.0) : null,
            minHeight: 3,
            backgroundColor: palette.surfaceAlt,
            color: palette.accent,
          ),
        ),
        const SizedBox(height: 8),
        Text(
          determinate
              ? '${accel.progress}（$done/$total）'
              : (accel.progress.isEmpty
                    ? accel.busyLabel ?? ''
                    : accel.progress),
          style: TextStyle(fontSize: 12, color: palette.muted),
        ),
      ],
    );
  }

  Widget _messageBlock(AppPalette palette, String message, bool active) {
    final color = active ? palette.accent : palette.muted;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 11),
      decoration: BoxDecoration(
        color: palette.surfaceAlt,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.info_outline_rounded, size: 15, color: color),
          const SizedBox(width: 9),
          Expanded(
            child: Text(
              message,
              style: TextStyle(fontSize: 12, height: 1.6, color: palette.muted),
            ),
          ),
        ],
      ),
    );
  }

  Widget _sourcePicker(
    BuildContext context,
    AppPalette palette,
    AccelController accel,
  ) {
    return PopupMenuButton<String?>(
      enabled: !accel.busy,
      tooltip: '选择加速源',
      onSelected: (value) {
        accel.setPreferredSource(value);
        accel.clearResult();
      },
      itemBuilder: (context) => [
        const PopupMenuItem<String?>(
          value: null,
          child: Text('自动（优先 GitHub-IP-hosts）'),
        ),
        for (final source in kHostsSources)
          PopupMenuItem<String?>(value: source.id, child: Text(source.name)),
      ],
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: palette.border),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              '来源：${accel.preferredSourceLabel}',
              style: TextStyle(fontSize: 12, color: palette.muted),
            ),
            const SizedBox(width: 4),
            Icon(
              Icons.keyboard_arrow_down_rounded,
              size: 16,
              color: palette.faint,
            ),
          ],
        ),
      ),
    );
  }

  /// 加速方式选择：紧贴按钮的一行分段选择器，每条路带上实测耗时。
  Widget _approachInline(
    AppPalette palette,
    AccelController accel,
    bool narrow,
  ) {
    final hostMs = accel.ipOptionMs;
    final relayMs = accel.relayOptionMs;
    final relayFaster = relayMs != null && (hostMs == null || relayMs < hostMs);

    Widget tile({
      required String title,
      required int? ms,
      required bool selected,
      required bool recommended,
      required VoidCallback onTap,
    }) {
      final border = selected ? palette.accent : palette.border;
      return Expanded(
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(12),
          child: AnimatedContainer(
            duration: Motion.quick,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
            decoration: BoxDecoration(
              color: selected ? palette.accentWash : Colors.transparent,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: border, width: selected ? 1.5 : 1),
            ),
            child: Row(
              children: [
                Container(
                  width: 13,
                  height: 13,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    border: Border.all(
                      color: selected ? palette.accent : palette.borderStrong,
                      width: selected ? 4 : 1.4,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      color: selected ? palette.ink : palette.muted,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                // 「118ms」纯数字用等宽；「未测」是中文，普通样式。
                if (ms != null)
                  Text(
                    '${ms}ms',
                    style: dataStyle(
                      size: 11.5,
                      weight: FontWeight.w600,
                      color: selected ? palette.accent : palette.faint,
                    ),
                  )
                else
                  Text(
                    '未测',
                    style: TextStyle(fontSize: 11, color: palette.faint),
                  ),
                if (recommended) ...[
                  const SizedBox(width: 6),
                  Text(
                    '更快',
                    style: TextStyle(fontSize: 10, color: palette.accent),
                  ),
                ],
              ],
            ),
          ),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('加速方式', style: TextStyle(fontSize: 11.5, color: palette.faint)),
        const SizedBox(height: 7),
        Row(
          children: [
            tile(
              title: narrow ? 'hosts' : 'hosts（改系统）',
              ms: hostMs,
              selected:
                  accel.approach == AccelApproach.hosts ||
                  (accel.approach == AccelApproach.auto && !relayFaster),
              recommended: !relayFaster,
              onTap: () => accel.setApproach(AccelApproach.hosts),
            ),
            const SizedBox(width: 9),
            tile(
              title: narrow ? '中转' : '中转（应用外）',
              ms: relayMs,
              selected:
                  accel.approach == AccelApproach.relay ||
                  (accel.approach == AccelApproach.auto && relayFaster),
              recommended: relayFaster,
              onTap: () => accel.setApproach(AccelApproach.relay),
            ),
          ],
        ),
      ],
    );
  }

  /// 没填加速服务器时，中转这块只说明「未配置」，不摆一堆空数字。
  Widget _relayUnconfiguredCard(AppPalette palette) {
    return AppCard(
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(
                '中转线路',
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: palette.ink,
                ),
              ),
              const SizedBox(width: 8),
              QuietTag(text: '未配置服务器'),
            ],
          ),
          const SizedBox(height: 10),
          Text(
            '中转是可选的第二条路：用自己的服务器替 GitHub 的访问类请求提速。'
            '不填也能正常下载，hosts 方案不受影响。要启用就到设置里填写服务器地址。',
            style: TextStyle(fontSize: 11.5, color: palette.muted, height: 1.6),
          ),
        ],
      ),
    );
  }

  /// 中转线路的评估结果。
  Widget _relayCard(
    BuildContext context,
    AppPalette palette,
    AccelController accel,
    bool narrow,
  ) {
    final relay = accel.relay!;
    final worth = relay.worthUsing;

    return AppCard(
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 16),
      child: Collapsible(
        title: '中转线路',
        subtitle: relay.summary,
        trailing: QuietTag(
          text: worth ? '值得用' : '没有优势',
          color: worth ? palette.accent : palette.muted,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (narrow)
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _relayRow(palette, '经中转', relay.toRelay, worth),
                  const SizedBox(height: 8),
                  _relayRow(palette, '直连', relay.toGithubDirect, false),
                ],
              )
            else
              Row(
                children: [
                  Expanded(
                    child: _relayRow(palette, '经中转', relay.toRelay, worth),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: _relayRow(
                      palette,
                      '直连 GitHub',
                      relay.toGithubDirect,
                      false,
                    ),
                  ),
                ],
              ),
            const SizedBox(height: 12),
            Text(
              relay.worthUsing
                  ? '只中转 API 与小文本等「访问类」请求，不代理 Release 资产与仓库归档的下载，'
                        '避免占用你服务器的带宽。'
                  : '中转没有优势或不可达，不会使用它。',
              style: TextStyle(
                fontSize: 11.5,
                color: palette.faint,
                height: 1.6,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _relayRow(
    AppPalette palette,
    String label,
    RoundTrip trip,
    bool highlight,
  ) {
    final ok = trip.ok;
    final color = !ok
        ? palette.danger
        : highlight
        ? palette.accent
        : palette.muted;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 11),
      decoration: BoxDecoration(
        color: palette.surfaceAlt,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: TextStyle(fontSize: 11, color: palette.faint)),
          const SizedBox(height: 5),
          // 「不可达」是中文，等宽字体没有中文字形会变方块；
          // 只有「123ms」这种纯数字才走等宽。
          ok
              ? Text(
                  '${trip.totalMs}ms',
                  style: dataStyle(
                    size: 16,
                    weight: FontWeight.w600,
                    color: color,
                  ),
                )
              : Text(
                  '不可达',
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: color,
                  ),
                ),
        ],
      ),
    );
  }

  /// 多源择优结果：每个候选 IP 的出处与实测耗时，最佳的那条高亮。
  Widget _ipRankCard(
    BuildContext context,
    AppPalette palette,
    AccelController accel,
    bool narrow,
  ) {
    final result = accel.bestIp!;
    final top = result.best;
    final base = result.baseline;
    final worth = result.worthApplying;
    final accent = worth ? palette.accent : palette.warning;
    final improvement = result.improvementPercent;

    final ranked = [...result.ranked];
    final failed = result.all.where((c) => !c.ok).toList();
    final slowest = ranked.isEmpty ? 0 : ranked.last.totalMs;

    return AppCard(
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 14),
      child: Collapsible(
        initiallyOpen: true,
        title: '最佳 IP 选择',
        subtitle: top == null
            ? '没有可用的候选 IP'
            : worth
            ? '选用 ${top.ip}（${top.origin}），比直连快 '
                  '${improvement?.toStringAsFixed(0) ?? '—'}%'
            : '${top.ip}（${top.origin}）最快，与直连相近',
        trailing: QuietTag(text: '${result.all.length} 个候选', color: accent),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (base != null)
              _ipRow(
                palette,
                label: '直连（不改设置）',
                ip: '系统 DNS',
                ms: base.ok ? base.totalMs : null,
                slowestMs: slowest,
                highlight: false,
                muted: true,
              ),
            for (final c in ranked)
              _ipRow(
                palette,
                label: c.origin,
                ip: c.ip,
                ms: c.totalMs,
                slowestMs: slowest,
                highlight: c == top && worth,
              ),
            if (failed.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(
                '另有 ${failed.length} 个候选连接失败，已排除',
                style: TextStyle(fontSize: 11, color: palette.faint),
              ),
            ],
            const SizedBox(height: 10),
            Text(
              '候选来自第三方列表、系统 DNS、阿里/腾讯/DNSPod DoH，以及 GitHub 官方 IP 段。'
              '全部实测后择优，不是照抄某个列表。',
              style: TextStyle(
                fontSize: 11.5,
                color: palette.faint,
                height: 1.6,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _ipRow(
    AppPalette palette, {
    required String label,
    required String ip,
    required int? ms,
    required int slowestMs,
    required bool highlight,
    bool muted = false,
  }) {
    final color = highlight
        ? palette.accent
        : muted
        ? palette.faint
        : palette.muted;
    final ratio = (ms == null || slowestMs <= 0)
        ? 1.0
        : (ms / slowestMs).clamp(0.0, 1.0);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        children: [
          SizedBox(
            width: 88,
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11.5,
                color: color,
                fontWeight: highlight ? FontWeight.w600 : FontWeight.w400,
              ),
            ),
          ),
          const SizedBox(width: 8),
          SizedBox(
            width: 108,
            child: Text(
              ip,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: dataStyle(size: 11.5, color: color, letterSpacing: 0),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Align(
              alignment: Alignment.centerLeft,
              child: TweenAnimationBuilder<double>(
                tween: Tween(begin: 0, end: ratio.clamp(0.02, 1.0)),
                duration: Motion.slow,
                curve: Motion.emphasized,
                builder: (context, value, _) => FractionallySizedBox(
                  widthFactor: value,
                  child: Container(
                    height: 4,
                    decoration: BoxDecoration(
                      color: highlight ? palette.accent : palette.borderStrong,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(width: 10),
          SizedBox(
            width: 62,
            child: Text(
              ms == null ? '失败' : '${ms}ms',
              textAlign: TextAlign.right,
              // 「失败」是中文，等宽字体没有中文字形会渲染成方块；
              // 只有「123ms」这种纯数字才走等宽。
              style: ms == null
                  ? TextStyle(fontSize: 11.5, color: palette.danger)
                  : dataStyle(
                      size: 11.5,
                      weight: highlight ? FontWeight.w600 : FontWeight.w400,
                      color: color,
                      letterSpacing: 0,
                    ),
            ),
          ),
        ],
      ),
    );
  }

  /// 直连 vs 加速的速度对比：整个功能的说服力都在这块。
  Widget _speedCard(
    BuildContext context,
    AppPalette palette,
    AccelController accel,
    bool narrow,
  ) {
    final cmp = accel.comparison!;
    final worth = cmp.worthEnabling;
    final accent = worth ? palette.accent : palette.warning;

    return AppCard(
      padding: const EdgeInsets.fromLTRB(20, 18, 20, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SectionHeader(
            title: '速度对比',
            subtitle: cmp.verdict,
            trailing: QuietTag(text: cmp.host, color: accent),
          ),
          const SizedBox(height: 16),
          if (narrow)
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _speedRow(palette, '直连', cmp.direct, null, false),
                const SizedBox(height: 10),
                _speedRow(palette, '加速', cmp.accelerated, cmp, true),
              ],
            )
          else
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: _speedRow(palette, '直连', cmp.direct, null, false),
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: _speedRow(palette, '加速后', cmp.accelerated, cmp, true),
                ),
              ],
            ),
          if (cmp.improvementPercent != null) ...[
            const SizedBox(height: 14),
            _improvementBar(palette, cmp, accent),
          ],
          const SizedBox(height: 12),
          Text(
            cmp.host == kSpeedTestHost
                ? '测速样本：${cmp.host} 上一个约 8KB 的文件'
                : '测速样本：${cmp.host} 上的一个请求',
            style: TextStyle(fontSize: 11.5, color: palette.faint, height: 1.6),
          ),
        ],
      ),
    );
  }

  Widget _speedRow(
    AppPalette palette,
    String label,
    SpeedSample sample,
    SpeedComparison? cmp,
    bool highlight,
  ) {
    final ok = sample.ok;
    final color = !ok
        ? palette.danger
        : highlight
        ? palette.accent
        : palette.muted;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      decoration: BoxDecoration(
        color: highlight ? palette.accentWash : palette.surfaceAlt,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: TextStyle(fontSize: 11.5, color: palette.faint)),
          const SizedBox(height: 6),
          Text(
            sample.speedText,
            style: dataStyle(size: 17, weight: FontWeight.w600, color: color),
          ),
          const SizedBox(height: 4),
          Text(
            ok
                ? '总计 ${sample.totalMs}ms · 握手 ${sample.handshakeMs}ms'
                : (sample.error ?? '失败'),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 10.5, color: palette.faint, height: 1.4),
          ),
        ],
      ),
    );
  }

  /// 提升幅度条：直观看出「快了多少」。
  Widget _improvementBar(
    AppPalette palette,
    SpeedComparison cmp,
    Color accent,
  ) {
    final value = cmp.improvementPercent!;
    final ratio = (value / 100).clamp(-1.0, 1.0);
    final positive = value >= 0;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Text('提升', style: TextStyle(fontSize: 11.5, color: palette.faint)),
            const SizedBox(width: 8),
            Text(
              '${positive ? '+' : ''}${value.toStringAsFixed(0)}%',
              style: dataStyle(
                size: 15,
                weight: FontWeight.w600,
                color: positive ? accent : palette.danger,
              ),
            ),
          ],
        ),
        const SizedBox(height: 7),
        LayoutBuilder(
          builder: (context, constraints) {
            final width = constraints.maxWidth;
            final barWidth = (width * 0.5 * ratio.abs()).clamp(
              2.0,
              width * 0.5,
            );
            return SizedBox(
              height: 5,
              child: Stack(
                children: [
                  Container(
                    decoration: BoxDecoration(
                      color: palette.surfaceAlt,
                      borderRadius: BorderRadius.circular(3),
                    ),
                  ),
                  AnimatedPositioned(
                    duration: Motion.slow,
                    curve: Motion.emphasized,
                    left: positive ? width * 0.5 : width * 0.5 - barWidth,
                    width: barWidth,
                    top: 0,
                    bottom: 0,
                    child: Container(
                      decoration: BoxDecoration(
                        color: positive ? accent : palette.danger,
                        borderRadius: BorderRadius.circular(3),
                      ),
                    ),
                  ),
                  // 中线 = 和直连一样快
                  Positioned(
                    left: width * 0.5 - 0.5,
                    width: 1,
                    top: 0,
                    bottom: 0,
                    child: Container(color: palette.borderStrong),
                  ),
                ],
              ),
            );
          },
        ),
      ],
    );
  }

  /// 将要写入 / 当前生效的条目：默认收起。
  Widget _entriesCard(
    BuildContext context,
    AppPalette palette,
    AccelController accel,
  ) {
    final active = accel.activeEntries;
    final candidates = accel.candidates;
    return AppCard(
      padding: const EdgeInsets.fromLTRB(20, 14, 20, 12),
      child: Collapsible(
        title: active.isNotEmpty ? '当前生效的条目' : '将要写入的条目',
        subtitle: active.isNotEmpty
            ? '${active.length} 个域名正在走加速'
            : '${candidates.length} 条，都做过 TLS 握手验证',
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (active.isNotEmpty)
              for (final entry in active)
                _entryRow(palette, entry.host, entry.ip, true)
            else
              for (final entry in candidates.take(24))
                _entryRow(palette, entry.host, entry.ip, false),
            if (active.isEmpty && candidates.length > 24)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  '另有 ${candidates.length - 24} 条未显示',
                  style: TextStyle(fontSize: 11.5, color: palette.faint),
                ),
              ),
            const SizedBox(height: 8),
            Text(
              '这些 IP 都做过 TLS 握手验证，确认可用才会写进去。'
              '${Platform.isAndroid ? '安卓端不会逐个列出，由 VPN 统一接管。' : ''}',
              style: TextStyle(
                fontSize: 11.5,
                color: palette.faint,
                height: 1.6,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _entryRow(AppPalette palette, String host, String ip, bool active) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        children: [
          Container(
            width: 6,
            height: 6,
            decoration: BoxDecoration(
              color: active ? palette.accent : palette.borderStrong,
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: 9),
          SizedBox(
            width: 150,
            child: Text(
              host,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 12, color: palette.ink),
            ),
          ),
          const SizedBox(width: 12),
          Text(
            ip,
            style: dataStyle(size: 12, color: palette.muted, letterSpacing: 0),
          ),
        ],
      ),
    );
  }
}

/// 加速印记：一枚圆印，开启时填朱砂并亮起闪电。
class _AccelSeal extends StatelessWidget {
  final bool enabled;
  final bool busy;

  const _AccelSeal({required this.enabled, required this.busy});

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: enabled ? 1 : 0),
      duration: Motion.slow,
      curve: Motion.emphasized,
      builder: (context, value, _) {
        final fill = Color.lerp(palette.surfaceAlt, palette.accent, value)!;
        return Container(
          width: 56,
          height: 56,
          decoration: BoxDecoration(
            color: fill,
            borderRadius: BorderRadius.circular(18),
          ),
          child: busy
              ? Center(
                  child: SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(
                      strokeWidth: 2.2,
                      color: enabled ? palette.surface : palette.accent,
                    ),
                  ),
                )
              : Icon(
                  Icons.bolt_rounded,
                  size: 26,
                  color: Color.lerp(palette.muted, palette.surface, value),
                ),
        );
      },
    );
  }
}
