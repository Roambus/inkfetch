import 'package:flutter/material.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';

import '../core/discovery.dart';
import '../core/markdown_links.dart';
import '../core/platform.dart';
import '../core/translate/language_detect.dart';
import '../state/translation_controller.dart';
import 'theme.dart';
import 'widgets.dart';

/// 项目说明 / 版本说明共用的 Markdown 卡片。
///
/// 默认折叠预览；内容不是中文时右上角提供「翻译 / 查看原文」；
/// 右上角同时提供「展开 / 收起」。翻译结果与展开状态互不影响。
class MarkdownDocumentCard extends StatefulWidget {
  final String title;
  final String? markdown;
  final GitHubRepository repo;

  /// README 相对路径；版本说明传 null（相对仓库根目录解析）。
  final String? path;
  final String? tag;
  final String emptyText;
  final TranslationController translation;

  /// 缓存与测试用的唯一标识，如 `readme:owner/repo`、`release:owner/repo@v1`。
  final String discriminator;
  final double collapsedHeight;

  const MarkdownDocumentCard({
    super.key,
    required this.title,
    required this.markdown,
    required this.repo,
    required this.path,
    required this.translation,
    required this.discriminator,
    required this.emptyText,
    this.tag,
    this.collapsedHeight = 220,
  });

  @override
  State<MarkdownDocumentCard> createState() => _MarkdownDocumentCardState();
}

class _MarkdownDocumentCardState extends State<MarkdownDocumentCard> {
  final GlobalKey _contentKey = GlobalKey();
  bool _expanded = false;
  bool _overflowing = false;
  bool _showTranslation = false;
  bool _translating = false;
  String? _translated;
  String? _error;
  String _progress = '正在翻译…';
  bool _measureScheduled = false;

  String get _raw => widget.markdown ?? '';

  String get _visible => _showTranslation && _translated != null
      ? _translated!
      : _raw;

  bool get _canTranslate =>
      _raw.trim().isNotEmpty && needsChineseTranslation(_raw);

  @override
  void initState() {
    super.initState();
    widget.translation.addListener(_onTranslationChanged);
    _scheduleMeasure();
    _prefetchIfNeeded();
  }

  @override
  void dispose() {
    widget.translation.removeListener(_onTranslationChanged);
    super.dispose();
  }

  void _onTranslationChanged() {
    if (!mounted) return;
    if (widget.translation.modelStatus.isReady) {
      _prefetchIfNeeded();
    }
  }

  void _prefetchIfNeeded() {
    if (!_canTranslate) return;
    widget.translation.prefetchMarkdown(
      markdown: _raw,
      discriminator: widget.discriminator,
    );
  }

  @override
  void didUpdateWidget(covariant MarkdownDocumentCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.translation != widget.translation) {
      oldWidget.translation.removeListener(_onTranslationChanged);
      widget.translation.addListener(_onTranslationChanged);
    }
    if (oldWidget.markdown != widget.markdown ||
        oldWidget.discriminator != widget.discriminator) {
      _expanded = false;
      _overflowing = false;
      _showTranslation = false;
      _translating = false;
      _translated = null;
      _error = null;
      _scheduleMeasure();
      _prefetchIfNeeded();
    }
  }

  void _scheduleMeasure() {
    if (_measureScheduled) return;
    _measureScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _measureScheduled = false;
      if (!mounted) return;
      final box = _contentKey.currentContext?.findRenderObject();
      if (box is! RenderBox || !box.hasSize) return;
      final overflowing = box.size.height > widget.collapsedHeight + 2;
      if (overflowing != _overflowing) {
        setState(() => _overflowing = overflowing);
      }
    });
  }

  Future<void> _toggleTranslation() async {
    if (_translating) return;
    if (_showTranslation) {
      setState(() => _showTranslation = false);
      _scheduleMeasure();
      return;
    }
    if (_translated != null) {
      setState(() => _showTranslation = true);
      _scheduleMeasure();
      return;
    }
    setState(() {
      _translating = true;
      _error = null;
      _progress = '正在准备翻译';
    });
    try {
      final result = await widget.translation.translateMarkdown(
        markdown: _raw,
        discriminator: widget.discriminator,
        onProgress: (message) {
          if (!mounted || !_translating) return;
          setState(() => _progress = message);
        },
        onPartial: (translated) {
          if (!mounted || !_translating) return;
          // 已译出的尾部先展示，未译部分暂留原文；后续批次继续覆盖。
          setState(() {
            _translated = translated;
            _showTranslation = true;
          });
          _scheduleMeasure();
        },
      );
      if (!mounted) return;
      setState(() {
        _translated = result;
        _showTranslation = true;
        _translating = false;
        _error = null;
      });
      _scheduleMeasure();
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _translating = false;
        _translated = null;
        _showTranslation = false;
        _error = error.toString();
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final hasContent = _raw.trim().isNotEmpty;
    final collapsed = !_expanded && _overflowing;
    Widget content = SingleChildScrollView(
      physics: const NeverScrollableScrollPhysics(),
      child: KeyedSubtree(
        key: _contentKey,
        child: _buildMarkdown(context, _visible),
      ),
    );
    if (collapsed) {
      content = ShaderMask(
        shaderCallback: (bounds) => const LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Colors.white, Colors.white, Colors.transparent],
          stops: [0, 0.82, 1],
        ).createShader(bounds),
        blendMode: BlendMode.dstIn,
        child: content,
      );
    }

    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 3),
                child: Icon(
                  Icons.article_outlined,
                  size: 19,
                  color: palette.accent,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      widget.title,
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    if (widget.tag != null || widget.path != null) ...[
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: [
                          if (widget.tag != null) QuietTag(text: widget.tag!),
                          if (widget.path != null) QuietTag(text: widget.path!),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 4),
              Wrap(
                spacing: 2,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  if (_canTranslate)
                    TextButton(
                      key: ValueKey('doc-translate-${widget.discriminator}'),
                      onPressed: _translating ? null : _toggleTranslation,
                      style: TextButton.styleFrom(
                        minimumSize: const Size(48, 36),
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        tapTargetSize: MaterialTapTargetSize.padded,
                      ),
                      child: Text(
                        _translating
                            ? '翻译中…'
                            : (_showTranslation ? '查看原文' : '翻译'),
                      ),
                    ),
                  if (_overflowing)
                    TextButton(
                      key: ValueKey('doc-expand-${widget.discriminator}'),
                      onPressed: () {
                        setState(() => _expanded = !_expanded);
                        _scheduleMeasure();
                      },
                      style: TextButton.styleFrom(
                        minimumSize: const Size(48, 36),
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        tapTargetSize: MaterialTapTargetSize.padded,
                      ),
                      child: Text(_expanded ? '收起' : '展开'),
                    ),
                ],
              ),
            ],
          ),
          const SizedBox(height: 14),
          if (!hasContent)
            Text(
              widget.emptyText,
              style: TextStyle(color: palette.muted, height: 1.7),
            )
          else ...[
            if (_translating)
              Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: Row(
                  children: [
                    const SizedBox(
                      width: 13,
                      height: 13,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        _progress,
                        style: TextStyle(fontSize: 11.5, color: palette.muted),
                      ),
                    ),
                  ],
                ),
              ),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: Container(
                  padding: const EdgeInsets.fromLTRB(10, 8, 6, 8),
                  decoration: BoxDecoration(
                    color: palette.danger.withValues(alpha: 0.08),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(
                        Icons.error_outline_rounded,
                        size: 16,
                        color: palette.danger,
                      ),
                      const SizedBox(width: 7),
                      Expanded(
                        child: Text(
                          _error!,
                          style: TextStyle(
                            fontSize: 11.5,
                            color: palette.danger,
                            height: 1.45,
                          ),
                        ),
                      ),
                      TextButton(
                        onPressed: _toggleTranslation,
                        style: TextButton.styleFrom(
                          minimumSize: const Size(48, 32),
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                        ),
                        child: const Text('重试', style: TextStyle(fontSize: 11.5)),
                      ),
                    ],
                  ),
                ),
              ),
            ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: _expanded ? double.infinity : widget.collapsedHeight,
              ),
              child: ClipRect(child: content),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildMarkdown(BuildContext context, String data) {
    final palette = AppPalette.of(context);
    return MarkdownBody(
      data: data,
      selectable: true,
      shrinkWrap: true,
      imageBuilder: (uri, title, alt) {
        final resolved = resolveGitHubMarkdownUrl(
          reference: uri.toString(),
          owner: widget.repo.owner,
          repo: widget.repo.name,
          branch: widget.repo.defaultBranch,
          readmePath: widget.path,
          image: true,
        );
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(12),
            child: Image.network(
              resolved,
              semanticLabel: alt,
              errorBuilder: (context, error, stackTrace) => Container(
                padding: const EdgeInsets.all(12),
                color: palette.surfaceAlt,
                child: Text(
                  alt?.isNotEmpty == true ? alt! : '图片暂时无法加载',
                  style: TextStyle(color: palette.faint, fontSize: 12),
                ),
              ),
            ),
          ),
        );
      },
      onTapLink: (text, href, title) async {
        if (href == null || href.isEmpty) return;
        final resolved = resolveGitHubMarkdownUrl(
          reference: href,
          owner: widget.repo.owner,
          repo: widget.repo.name,
          branch: widget.repo.defaultBranch,
          readmePath: widget.path,
        );
        if (!isSafeExternalHttpUrl(resolved)) return;
        final opened = await NativeBridge.openUrl(resolved);
        if (!opened && context.mounted) {
          await showCopyLinkDialog(context, resolved);
        }
      },
      styleSheet: MarkdownStyleSheet(
        p: TextStyle(fontSize: 13.5, height: 1.75, color: palette.ink),
        h1: displayStyle(size: 24, color: palette.ink),
        h2: displayStyle(size: 20, color: palette.ink),
        h3: TextStyle(
          fontSize: 16,
          fontWeight: FontWeight.w700,
          color: palette.ink,
        ),
        h4: TextStyle(
          fontSize: 14,
          fontWeight: FontWeight.w700,
          color: palette.ink,
        ),
        a: TextStyle(
          color: palette.accent,
          decoration: TextDecoration.underline,
        ),
        listBullet: TextStyle(color: palette.accent, fontSize: 13),
        code: dataStyle(
          size: 11.5,
          color: palette.ink,
        ).copyWith(backgroundColor: palette.surfaceAlt),
        codeblockDecoration: BoxDecoration(
          color: palette.background,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: palette.border),
        ),
        codeblockPadding: const EdgeInsets.all(14),
        blockquoteDecoration: BoxDecoration(
          color: palette.accentWash,
          border: Border(left: BorderSide(color: palette.accent, width: 3)),
        ),
        blockquotePadding: const EdgeInsets.fromLTRB(14, 10, 12, 10),
        tableBorder: TableBorder.all(color: palette.border),
        tableCellsPadding: const EdgeInsets.all(8),
        horizontalRuleDecoration: BoxDecoration(
          border: Border(top: BorderSide(color: palette.border)),
        ),
      ),
    );
  }
}
