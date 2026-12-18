import 'package:flutter/material.dart';

import '../core/translate/offline_model.dart';
import '../core/translate/translation_engine.dart';
import '../core/translate/translation_settings.dart';
import '../state/translation_controller.dart';
import 'theme.dart';
import 'widgets.dart';

/// 设置页「翻译」卡片：固定翻译源、各家 API 配置、离线模型管理与测试。
class TranslationSettingsCard extends StatefulWidget {
  final TranslationController controller;

  const TranslationSettingsCard({super.key, required this.controller});

  @override
  State<TranslationSettingsCard> createState() =>
      _TranslationSettingsCardState();
}

class _TranslationSettingsCardState extends State<TranslationSettingsCard> {
  TranslationSettings _draft = TranslationSettings();
  bool _dirty = false;
  int _resetCounter = 0;
  bool _saving = false;
  bool _testing = false;
  String? _testMessage;
  bool _testOk = false;
  bool _busyModel = false;
  int _cacheCount = 0;
  final Set<String> _visibleSecrets = {};

  TranslationController get _t => widget.controller;

  static int _glossaryLineCount(String glossary) {
    return glossary
        .split(RegExp(r'\r?\n'))
        .where((line) => line.trim().contains('='))
        .length;
  }

  Future<void> _editGlossary(BuildContext context) async {
    final controller = TextEditingController(text: _draft.glossary);
    final result = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('编辑术语表'),
        content: SizedBox(
          width: 420,
          child: TextField(
            controller: controller,
            maxLines: 7,
            minLines: 4,
            style: const TextStyle(fontSize: 13),
            decoration: const InputDecoration(
              labelText: '每行一条：原文=译文',
              hintText: 'InkFetch=墨取\nGitHub=GitHub',
              alignLabelWithHint: true,
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, controller.text),
            child: const Text('保存术语'),
          ),
        ],
      ),
    );
    // 等对话框退场动画结束再释放输入控制器，否则关闭中的 TextField
    // 仍会读取已释放的 controller，导致弹窗卡在关闭途中。
    Future<void>.delayed(
      const Duration(milliseconds: 350),
      controller.dispose,
    );
    if (result == null || !mounted) return;
    setState(() {
      _draft.glossary = result;
      _dirty = true;
    });
  }

  Future<void> _refreshCacheCount() async {
    final count = await _t.cacheCount();
    if (mounted) setState(() => _cacheCount = count);
  }

  @override
  void initState() {
    super.initState();
    _draft = _t.settings.clone();
    _t.addListener(_onChanged);
    _refreshCacheCount();
    if (!_t.loaded) {
      _t.ensureLoaded().then((_) {
        if (mounted && !_dirty) _syncDraftFromController(force: true);
      });
    }
  }

  @override
  void dispose() {
    _t.removeListener(_onChanged);
    super.dispose();
  }

  void _onChanged() {
    if (!mounted) return;
    setState(() {});
  }

  void _syncDraftFromController({bool force = false}) {
    if (!force && _dirty) return;
    setState(() {
      _draft = _t.settings.clone();
      _dirty = false;
      _resetCounter++;
    });
  }

  Future<void> _save({bool test = false}) async {
    if (_saving || _testing) return;
    final next = _draft.clone();
    final validation = next.validationError();
    if (test && validation != null) {
      setState(() {
        _testOk = false;
        _testMessage = validation;
      });
      return;
    }
    setState(() {
      _saving = !test;
      _testing = test;
      _testMessage = null;
    });
    try {
      await _t.saveSettings(next);
      _dirty = false;
      if (!test) {
        if (mounted) {
          setState(() {
            _testOk = true;
            _testMessage = '翻译设置已保存';
          });
        }
        return;
      }
      final translated = await _t.testConnection(next);
      if (mounted) {
        setState(() {
          _testOk = true;
          _testMessage = '配置可用，测试译文：$translated';
        });
      }
    } on TranslationException catch (error) {
      if (mounted) {
        setState(() {
          _testOk = false;
          _testMessage = error.message;
        });
      }
    } catch (error) {
      if (mounted) {
        setState(() {
          _testOk = false;
          _testMessage = '${test ? '测试' : '保存'}失败：$error';
        });
      }
    } finally {
      if (mounted) {
        setState(() {
          _saving = false;
          _testing = false;
        });
      }
    }
  }

  Future<void> _downloadModel() async {
    if (_busyModel || _t.isDownloading) return;
    setState(() => _busyModel = true);
    try {
      await _t.downloadModel();
    } on TranslationException catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(error.message)));
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('离线模型下载失败：$error')));
      }
    } finally {
      if (mounted) setState(() => _busyModel = false);
    }
  }

  Future<void> _deleteModel() async {
    if (_busyModel || _t.isDownloading) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('删除离线模型？'),
        content: Text(
          '将删除已下载的 ${defaultOfflineModelSpec.displayName}，之后可重新下载。',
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
    setState(() => _busyModel = true);
    try {
      await _t.deleteModel();
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('删除模型失败：$error')));
      }
    } finally {
      if (mounted) setState(() => _busyModel = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final provider = _draft.provider;
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SectionHeader(
            title: '翻译',
            subtitle: '说明卡片右上角的「翻译」固定使用这里选择的翻译源',
            trailing: Text(
              provider.shortLabel,
              style: TextStyle(fontSize: 11, color: palette.faint),
            ),
          ),
          const SizedBox(height: 14),
          DropdownButtonFormField<TranslationProvider>(
            key: const ValueKey('translation-provider'),
            initialValue: provider,
            isExpanded: true,
            decoration: InputDecoration(
              labelText: '翻译源',
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 12,
                vertical: 12,
              ),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(11),
              ),
            ),
            items: [
              for (final item in TranslationProvider.values)
                DropdownMenuItem(value: item, child: Text(item.label)),
            ],
            onChanged: (value) {
              if (value == null) return;
              setState(() {
                _draft.provider = value;
                _dirty = true;
                _testMessage = null;
              });
            },
          ),
          const SizedBox(height: 14),
          if (provider == TranslationProvider.offline)
            _buildOfflineSection(context)
          else
            _buildProviderFields(context, provider),
          const SizedBox(height: 16),
          if (_testMessage != null) ...[
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              decoration: BoxDecoration(
                color: (_testOk ? palette.positive : palette.danger).withValues(
                  alpha: 0.08,
                ),
                borderRadius: BorderRadius.circular(11),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    _testOk
                        ? Icons.check_circle_outline_rounded
                        : Icons.error_outline_rounded,
                    size: 16,
                    color: _testOk ? palette.positive : palette.danger,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      _testMessage!,
                      style: TextStyle(
                        fontSize: 12,
                        color: _testOk ? palette.positive : palette.danger,
                        height: 1.5,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 12),
          ],
          Wrap(
            spacing: 9,
            runSpacing: 9,
            children: [
              OutlinedButton(
                key: const ValueKey('translation-save'),
                onPressed: _saving || _testing ? null : () => _save(),
                child: Text(_saving ? '保存中…' : '仅保存翻译设置'),
              ),
              FilledButton(
                key: const ValueKey('translation-save-test'),
                onPressed: _saving || _testing ? null : () => _save(test: true),
                child: Text(_testing ? '测试中…' : '保存并测试'),
              ),
              TextButton(
                key: const ValueKey('translation-cache-clear'),
                onPressed: () async {
                  await _t.clearCache();
                  await _refreshCacheCount();
                  if (!context.mounted) return;
                  ScaffoldMessenger.of(
                    context,
                  ).showSnackBar(const SnackBar(content: Text('翻译缓存已清空')));
                },
                child: Text(
                  _cacheCount > 0 ? '清除翻译缓存（$_cacheCount 篇）' : '清除翻译缓存',
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: Text(
                  _glossaryLineCount(_draft.glossary) == 0
                      ? '术语表：未设置（可用于固定专有名词译法）'
                      : '术语表：已设置 ${_glossaryLineCount(_draft.glossary)} 条',
                  style: TextStyle(fontSize: 12, color: palette.muted),
                ),
              ),
              TextButton(
                key: const ValueKey('translation-glossary-edit'),
                onPressed: () => _editGlossary(context),
                child: const Text('编辑术语表'),
              ),
            ],
          ),
          const SizedBox(height: 2),
          Text(
            'API Key/Secret 保存在本机，并使用系统密钥加密（Windows DPAPI / '
            'Android Keystore）。使用在线翻译时，需要翻译的说明文本片段会发送给'
            '所选服务商；代码块、链接地址和受保护的专有名词不会发送。',
            style: TextStyle(fontSize: 11.5, color: palette.faint, height: 1.55),
          ),
        ],
      ),
    );
  }

  Widget _buildOfflineSection(BuildContext context) {
    final palette = AppPalette.of(context);
    final offlineModel = defaultOfflineModelSpec;
    final isGpuModel = offlineModel.id.contains('q4');
    final status = _t.modelStatus;
    final downloading =
        _t.isDownloading ||
        status.state == OfflineModelState.downloading ||
        status.state == OfflineModelState.verifying ||
        status.state == OfflineModelState.extracting;
    final progress = status.progress;
    final stateText = switch (status.state) {
      OfflineModelState.ready => '已下载并通过 SHA-256 校验，可离线翻译多语言说明',
      OfflineModelState.downloading => status.message ?? '正在下载模型',
      OfflineModelState.verifying => status.message ?? '正在校验模型',
      OfflineModelState.extracting => status.message ?? '正在解压模型',
      OfflineModelState.failed => status.message ?? '离线模型状态异常',
      OfflineModelState.paused => status.message ?? '已取消下载，进度已保存，可继续下载',
      OfflineModelState.missing => '尚未下载，首次使用前需要下载模型包',
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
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
                    Icons.memory_rounded,
                    size: 18,
                    color: palette.accent,
                  ),
                  const SizedBox(width: 9),
                  Expanded(
                    child: Text(
                      offlineModel.displayName,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: palette.ink,
                      ),
                    ),
                  ),
                  QuietTag(text: offlineModel.sizeLabel),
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
                      key: const ValueKey('translation-model-delete'),
                      onPressed: _busyModel || downloading ? null : _deleteModel,
                      icon: const Icon(Icons.delete_outline_rounded, size: 17),
                      label: const Text('删除模型'),
                    ),
                  ] else ...[
                    FilledButton.icon(
                      key: const ValueKey('translation-model-download'),
                      onPressed: _busyModel || downloading
                          ? null
                          : _downloadModel,
                      icon: downloading
                          ? const SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.download_rounded, size: 17),
                      label: Text(
                        downloading
                            ? '正在下载模型…'
                            : status.state == OfflineModelState.paused
                            ? '继续下载模型'
                            : '下载离线模型',
                      ),
                    ),
                    if (downloading) ...[
                      const SizedBox(width: 8),
                      OutlinedButton(
                        key: const ValueKey('translation-model-cancel'),
                        onPressed: _t.cancelModelDownload,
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
          '离线模型来自 ModelScope 的 ${isGpuModel ? 'Tencent-Hunyuan/Hy-MT3-1.8B-GGUF' : 'AngelSlim/Hy-MT3-1.8B-1.25bit-GGUF'}，下载后校验 SHA-256；'
          '${isGpuModel ? '基于腾讯混元 Hy-MT3-1.8B 官方 Q4_K_M 模型（约 1.3 GB），桌面端优先使用 GPU 加速，不可用时回退 CPU' : '基于腾讯混元 Hy-MT3-1.8B 1.25-bit 三值量化模型（约 440 MB），使用 STQ1_0 CPU 内核'}，'
          '支持中文、英语、日语、韩语、法语、德语、西班牙语、俄语、阿拉伯语等 100 余种语言互译。',
          style: TextStyle(fontSize: 11, color: palette.faint, height: 1.55),
        ),
      ],
    );
  }

  Widget _buildProviderFields(BuildContext context, TranslationProvider provider) {
    final fields = <Widget>[];
    void text(
      String key,
      String label,
      String value,
      void Function(String) onChanged, {
      bool secret = false,
      String? hint,
    }) {
      final visible = _visibleSecrets.contains(key);
      fields.add(
        Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: TextFormField(
            key: ValueKey('translation-field-$key-$_resetCounter'),
            initialValue: value,
            obscureText: secret && !visible,
            autocorrect: false,
            enableSuggestions: false,
            style: const TextStyle(fontSize: 12.5),
            decoration: InputDecoration(
              labelText: label,
              hintText: hint,
              isDense: true,
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(11),
              ),
              suffixIcon: secret
                  ? IconButton(
                      tooltip: visible ? '隐藏' : '显示',
                      onPressed: () => setState(() {
                        if (!_visibleSecrets.add(key)) {
                          _visibleSecrets.remove(key);
                        }
                      }),
                      icon: Icon(
                        visible
                            ? Icons.visibility_off_outlined
                            : Icons.visibility_outlined,
                        size: 18,
                      ),
                    )
                  : null,
            ),
            onChanged: (value) {
              _dirty = true;
              onChanged(value);
            },
          ),
        ),
      );
    }

    void toggle(String label, String subtitle, bool value, ValueChanged<bool> onChanged) {
      fields.add(
        Padding(
          padding: const EdgeInsets.only(bottom: 6),
          child: SwitchListTile.adaptive(
            contentPadding: EdgeInsets.zero,
            title: Text(label, style: const TextStyle(fontSize: 12.5)),
            subtitle: Text(subtitle, style: const TextStyle(fontSize: 11)),
            value: value,
            onChanged: (next) {
              _dirty = true;
              onChanged(next);
            },
          ),
        ),
      );
    }

    switch (provider) {
      case TranslationProvider.deepl:
        text(
          'deeplKey',
          'DeepL Auth Key',
          _draft.deeplKey,
          (v) => _draft.deeplKey = v,
          secret: true,
        );
        toggle(
          '使用 DeepL Free 接口',
          '以 :fx 结尾的 Key 会自动使用 Free 接口',
          _draft.deeplFree,
          (v) => setState(() => _draft.deeplFree = v),
        );
      case TranslationProvider.google:
        text(
          'googleKey',
          'Google Cloud Translation API Key',
          _draft.googleKey,
          (v) => _draft.googleKey = v,
          secret: true,
        );
      case TranslationProvider.azure:
        text(
          'azureKey',
          'Subscription Key',
          _draft.azureKey,
          (v) => _draft.azureKey = v,
          secret: true,
        );
        text(
          'azureRegion',
          'Region（可选）',
          _draft.azureRegion,
          (v) => _draft.azureRegion = v,
          hint: '例如 eastasia',
        );
        text(
          'azureEndpoint',
          'Endpoint',
          _draft.azureEndpoint,
          (v) => _draft.azureEndpoint = v,
          hint: 'https://api.cognitive.microsofttranslator.com',
        );
      case TranslationProvider.baidu:
        text(
          'baiduAppId',
          'AppID',
          _draft.baiduAppId,
          (v) => _draft.baiduAppId = v,
        );
        text(
          'baiduSecret',
          '密钥',
          _draft.baiduSecret,
          (v) => _draft.baiduSecret = v,
          secret: true,
        );
      case TranslationProvider.tencent:
        text(
          'tencentSecretId',
          'SecretId',
          _draft.tencentSecretId,
          (v) => _draft.tencentSecretId = v,
          secret: true,
        );
        text(
          'tencentSecretKey',
          'SecretKey',
          _draft.tencentSecretKey,
          (v) => _draft.tencentSecretKey = v,
          secret: true,
        );
        text(
          'tencentRegion',
          'Region',
          _draft.tencentRegion,
          (v) => _draft.tencentRegion = v,
          hint: 'ap-guangzhou',
        );
      case TranslationProvider.aliyun:
        text(
          'aliyunAccessKeyId',
          'AccessKey ID',
          _draft.aliyunAccessKeyId,
          (v) => _draft.aliyunAccessKeyId = v,
          secret: true,
        );
        text(
          'aliyunAccessKeySecret',
          'AccessKey Secret',
          _draft.aliyunAccessKeySecret,
          (v) => _draft.aliyunAccessKeySecret = v,
          secret: true,
        );
        text(
          'aliyunRegion',
          'Region',
          _draft.aliyunRegion,
          (v) => _draft.aliyunRegion = v,
          hint: 'cn-hangzhou',
        );
      case TranslationProvider.youdao:
        text(
          'youdaoAppKey',
          'App Key',
          _draft.youdaoAppKey,
          (v) => _draft.youdaoAppKey = v,
          secret: true,
        );
        text(
          'youdaoAppSecret',
          'App Secret',
          _draft.youdaoAppSecret,
          (v) => _draft.youdaoAppSecret = v,
          secret: true,
        );
      case TranslationProvider.openai:
        text(
          'openaiBaseUrl',
          'Base URL',
          _draft.openaiBaseUrl,
          (v) => _draft.openaiBaseUrl = v,
          hint: 'https://api.openai.com/v1',
        );
        text(
          'openaiApiKey',
          'API Key',
          _draft.openaiApiKey,
          (v) => _draft.openaiApiKey = v,
          secret: true,
        );
        text(
          'openaiModel',
          '模型名称',
          _draft.openaiModel,
          (v) => _draft.openaiModel = v,
          hint: 'gpt-4o-mini / deepseek-chat',
        );
      case TranslationProvider.libretranslate:
        text(
          'libreUrl',
          '服务地址',
          _draft.libreUrl,
          (v) => _draft.libreUrl = v,
          hint: 'https://libretranslate.com',
        );
        text(
          'libreApiKey',
          'API Key（可选）',
          _draft.libreApiKey,
          (v) => _draft.libreApiKey = v,
          secret: true,
        );
      case TranslationProvider.offline:
        break;
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: fields,
    );
  }
}
