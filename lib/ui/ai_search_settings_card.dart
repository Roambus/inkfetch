import 'package:flutter/material.dart';

import '../core/translate/offline_model.dart';
import '../state/ai_search_controller.dart';
import '../state/app_controller.dart';
import 'theme.dart';
import 'widgets.dart';

/// 设置页「AI 搜索」卡片：意图分析模型的下载、删除与说明。
///
/// 未下载模型时仍可按字面关键词搜索（界面会标注未启用语义理解），模型就绪后
/// 自动启用“先理解需求、扩写技术表达、再检索与重排”，因此这里不设开关，只管理模型。
class AiSearchSettingsCard extends StatefulWidget {
  final AppController controller;

  const AiSearchSettingsCard({super.key, required this.controller});

  @override
  State<AiSearchSettingsCard> createState() => _AiSearchSettingsCardState();
}

class _AiSearchSettingsCardState extends State<AiSearchSettingsCard> {
  bool _busy = false;
  String? _deviceLabel;
  late final TextEditingController _tokenController;
  bool _tokenVisible = false;
  bool _savingToken = false;

  AiSearchController get _ai => widget.controller.aiSearch;

  @override
  void initState() {
    super.initState();
    _tokenController = TextEditingController(
      text: widget.controller.settings.githubToken,
    );
    _tokenController.addListener(_onTokenChanged);
    _ai.addListener(_onChanged);
    if (!_ai.loaded) {
      _ai.ensureLoaded();
    }
    _ai.warmUp().then((_) {
      if (mounted) {
        setState(() => _deviceLabel = _ai.engineLabel);
      }
    });
  }

  @override
  void dispose() {
    _tokenController.dispose();
    _ai.removeListener(_onChanged);
    super.dispose();
  }

  Future<void> _saveToken() async {
    if (_savingToken) return;
    setState(() => _savingToken = true);
    try {
      await widget.controller.setGitHubToken(_tokenController.text);
      widget.controller.notify(
        _tokenController.text.trim().isEmpty
            ? '已清除 GitHub Token，恢复匿名访问'
            : 'GitHub Token 已保存（仅随直连 api.github.com 发送）',
      );
    } catch (_) {
      widget.controller.notify('保存 GitHub Token 失败');
    } finally {
      if (mounted) setState(() => _savingToken = false);
    }
  }

  Future<void> _verifyToken() async {
    if (_savingToken || widget.controller.verifyingGitHubToken) return;
    final entered = _tokenController.text.trim();
    if (entered != widget.controller.settings.githubToken) {
      setState(() => _savingToken = true);
      try {
        await widget.controller.setGitHubToken(entered);
      } catch (_) {
        widget.controller.notify('保存 GitHub Token 失败');
        return;
      } finally {
        if (mounted) setState(() => _savingToken = false);
      }
    }
    await widget.controller.verifyGitHubToken();
  }

  void _onTokenChanged() {
    // 输入内容与已保存 Token 不一致时，旧的验证结果已不再对应当前输入。
    final saved = widget.controller.settings.githubToken;
    if (_tokenController.text.trim() == saved) return;
    widget.controller.clearGitHubTokenVerification(cancelInFlight: true);
  }

  void _onChanged() {
    if (!mounted) return;
    setState(() {});
  }

  Future<void> _download() async {
    if (_busy || _ai.isDownloading) return;
    setState(() => _busy = true);
    try {
      await _ai.downloadModel();
    } catch (_) {
      // 状态与错误信息由控制器通过 modelStatus 呈现。
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _delete() async {
    if (_busy || _ai.isDownloading) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('删除 AI 搜索模型？'),
        content: const Text(
          '删除后中文自然语言搜索退回字面关键词匹配（未启用语义理解），仍可正常使用；'
          '需要时可重新下载。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    setState(() => _busy = true);
    try {
      await _ai.deleteModel();
      if (mounted) setState(() => _deviceLabel = null);
    } catch (_) {
      // 删除失败时状态保持不变。
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final status = _ai.modelStatus;
    final downloading =
        _ai.isDownloading ||
        status.state == OfflineModelState.downloading ||
        status.state == OfflineModelState.verifying ||
        status.state == OfflineModelState.extracting;
    final progress = status.progress;
    final stateText = switch (status.state) {
      OfflineModelState.ready =>
        _deviceLabel == null ? '已就绪 · 正在加载推理引擎' : '已就绪 · $_deviceLabel',
      OfflineModelState.downloading => status.message ?? '正在下载模型',
      OfflineModelState.verifying => status.message ?? '正在校验模型',
      OfflineModelState.extracting => status.message ?? '正在解压模型',
      OfflineModelState.failed => status.message ?? '模型状态异常',
      OfflineModelState.paused => status.message ?? '已取消下载，进度已保存，可继续下载',
      OfflineModelState.missing => '尚未下载，下载后启用需求理解与检索词扩写',
    };
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SectionHeader(
            title: 'AI 搜索',
            subtitle: '用中文描述需求，先理解任务、拆解能力并扩写技术词，再检索与重排 GitHub',
          ),
          const SizedBox(height: 14),
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: palette.surfaceAlt,
              borderRadius: BorderRadius.circular(13),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(
                      Icons.travel_explore_rounded,
                      size: 18,
                      color: palette.accent,
                    ),
                    const SizedBox(width: 9),
                    Expanded(
                      child: Text(
                        qwenSearchModel.displayName,
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          color: palette.ink,
                        ),
                      ),
                    ),
                    QuietTag(text: qwenSearchModel.sizeLabel),
                  ],
                ),
                const SizedBox(height: 8),
                Text(
                  stateText,
                  style: TextStyle(
                    fontSize: 11.5,
                    color: status.state == OfflineModelState.failed
                        ? palette.danger
                        : palette.muted,
                    height: 1.5,
                  ),
                ),
                if (downloading && progress != null) ...[
                  const SizedBox(height: 10),
                  LinearProgressIndicator(value: progress.clamp(0.0, 1.0)),
                ],
                const SizedBox(height: 10),
                Row(
                  children: [
                    if (status.state == OfflineModelState.ready) ...[
                      OutlinedButton.icon(
                        key: const ValueKey('ai-search-model-delete'),
                        onPressed: _busy || downloading ? null : _delete,
                        icon: const Icon(
                          Icons.delete_outline_rounded,
                          size: 17,
                        ),
                        label: const Text('删除模型'),
                      ),
                    ] else ...[
                      FilledButton.icon(
                        key: const ValueKey('ai-search-model-download'),
                        onPressed: _busy || downloading ? null : _download,
                        icon: downloading
                            ? const SizedBox(
                                width: 14,
                                height: 14,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(Icons.download_rounded, size: 17),
                        label: Text(
                          downloading
                              ? '正在下载模型…'
                              : status.state == OfflineModelState.paused
                              ? '继续下载模型'
                              : '下载意图分析模型',
                        ),
                      ),
                      if (downloading) ...[
                        const SizedBox(width: 8),
                        OutlinedButton(
                          key: const ValueKey('ai-search-model-cancel'),
                          onPressed: _ai.cancelModelDownload,
                          child: const Text('取消'),
                        ),
                      ],
                    ],
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 9),
          Text(
            '点击搜索后立即用内置关键词规则出结果；模型在后台分析意图，'
            '用更准的中英文关键词补充检索，并按相关度与意图约束重排。'
            '未下载模型时先用字面关键词，再用内置公共翻译扩写英文关键词，'
            '仅意图理解略弱。'
            '模型基于阿里通义 Qwen3.5-0.8B（Apache-2.0），来自 InkFetch 的 '
            'GitHub Release 附件，下载后校验 SHA-256；推理优先使用 GPU，'
            '不可用时自动回退 CPU。',
            style: TextStyle(fontSize: 11, color: palette.faint, height: 1.55),
          ),
          const SizedBox(height: 14),
          Divider(height: 1, color: palette.border),
          const SizedBox(height: 12),
          Row(
            children: [
              Icon(Icons.key_rounded, size: 16, color: palette.muted),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  'GitHub Token（可选，提高 API 额度并启用代码搜索）',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: palette.ink,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: TextField(
                  key: const ValueKey('github-token-field'),
                  controller: _tokenController,
                  obscureText: !_tokenVisible,
                  decoration: InputDecoration(
                    isDense: true,
                    hintText: 'ghp_… / github_pat_…（留空则匿名访问）',
                    suffixIcon: IconButton(
                      tooltip: _tokenVisible ? '隐藏 Token' : '显示 Token',
                      icon: Icon(
                        _tokenVisible
                            ? Icons.visibility_off_rounded
                            : Icons.visibility_rounded,
                        size: 18,
                      ),
                      onPressed: () =>
                          setState(() => _tokenVisible = !_tokenVisible),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              FilledButton.tonal(
                key: const ValueKey('github-token-save'),
                onPressed: _savingToken ? null : _saveToken,
                child: Text(_savingToken ? '保存中…' : '保存 Token'),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              OutlinedButton.icon(
                key: const ValueKey('github-token-test'),
                onPressed:
                    _savingToken || widget.controller.verifyingGitHubToken
                    ? null
                    : _verifyToken,
                icon: widget.controller.verifyingGitHubToken
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.verified_user_outlined, size: 17),
                label: Text(
                  widget.controller.verifyingGitHubToken ? '正在验证…' : '验证 Token',
                ),
              ),
              if (widget.controller.githubTokenVerification != null) ...[
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    widget.controller.githubTokenVerification!,
                    style: TextStyle(
                      fontSize: 11.5,
                      height: 1.45,
                      color:
                          widget.controller.githubTokenVerification!.contains(
                                '无效',
                              ) ||
                              widget.controller.githubTokenVerification!
                                  .contains('失败') ||
                              widget.controller.githubTokenVerification!
                                  .contains('请先')
                          ? palette.danger
                          : palette.accent,
                    ),
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: 6),
          Text(
            'Token 加密保存在本机，只随直连 api.github.com 的请求发送，'
            '不会经过第三方转发节点；匿名访问限制 60 次/小时，配置后为 '
            '5000 次/小时。可在 GitHub → Settings → Developer settings → '
            'Personal access tokens 生成，无需勾选任何权限（公开仓库只读）。',
            style: TextStyle(fontSize: 11, color: palette.faint, height: 1.55),
          ),
        ],
      ),
    );
  }
}
