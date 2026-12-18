import 'dart:collection';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:http/http.dart' as http;

import '../core/discovery.dart';
import '../core/markdown_links.dart';
import '../core/markdown_normalize.dart';
import '../core/platform.dart';
import '../core/translate/language_detect.dart';
import '../core/translate/translation_engine.dart';
import '../state/translation_controller.dart';
import 'theme.dart';
import 'widgets.dart';

/// 项目说明 / 版本说明共用的 Markdown 卡片。
///
/// 默认折叠预览，折叠时只解析并渲染开头一小段 Markdown，避免长 README
/// 每次进入页面都全量排版；内容不是中文时右上角提供「翻译 / 查看原文」；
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
  bool _expanded = false;
  bool _expandable = false;
  bool _showTranslation = false;
  bool _translating = false;
  String _source = '';
  MarkdownPreviewSlice _previewSlice = const MarkdownPreviewSlice('', false);
  String? _translatedPreview;
  String? _translated;
  String? _error;
  String _progress = '正在翻译…';
  TranslationProgress? _structuredProgress;
  TranslationCancelToken? _cancelToken;
  int _translationSeq = 0;

  bool get _canTranslate =>
      _source.trim().isNotEmpty && needsChineseTranslation(_source);

  @override
  void initState() {
    super.initState();
    _prepareSource();
  }

  @override
  void didUpdateWidget(covariant MarkdownDocumentCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.markdown != widget.markdown ||
        oldWidget.discriminator != widget.discriminator) {
      _expanded = false;
      _showTranslation = false;
      _translating = false;
      _translatedPreview = null;
      _translated = null;
      _error = null;
      _progress = '正在翻译…';
      _structuredProgress = null;
      _cancelToken?.cancel();
      _cancelToken = null;
      _translationSeq++;
      _prepareSource();
    }
  }

  void _prepareSource() {
    _source = normalizeGitHubMarkdown(widget.markdown ?? '');
    _previewSlice = sliceMarkdownPreview(_source);
    _expandable = _previewSlice.truncated;
  }

  String get _visible {
    if (_expanded) {
      return _showTranslation && _translated != null ? _translated! : _source;
    }
    if (_showTranslation) {
      if (_translatedPreview != null) return _translatedPreview!;
      if (_translated != null) {
        return sliceMarkdownPreview(_translated!).data;
      }
    }
    return _previewSlice.data;
  }

  Future<void> _toggleTranslation() async {
    if (_translating) return;
    if (_showTranslation) {
      setState(() => _showTranslation = false);
      return;
    }
    if (_expanded) {
      if (_translated != null) {
        setState(() => _showTranslation = true);
        return;
      }
      await _translateFull();
      return;
    }
    if (_translatedPreview != null) {
      setState(() => _showTranslation = true);
      return;
    }
    if (_translated != null) {
      _translatedPreview = sliceMarkdownPreview(_translated!).data;
      setState(() => _showTranslation = true);
      return;
    }
    await _translatePreview();
  }

  Future<void> _translatePreview() async {
    final preview = _previewSlice.data;
    if (preview.trim().isEmpty) return;
    final token = TranslationCancelToken();
    final seq = ++_translationSeq;
    _cancelToken = token;
    setState(() {
      _translating = true;
      _error = null;
      _progress = '正在翻译…';
      _structuredProgress = null;
    });
    try {
      final result = await widget.translation.translateMarkdown(
        markdown: preview,
        discriminator: widget.discriminator,
        cancelToken: token,
        onProgress: _updateProgress,
        onStructuredProgress: _updateStructuredProgress,
        onPartial: (partial) {
          if (!mounted || token.isCancelled || seq != _translationSeq) return;
          setState(() {
            // 边译边展示：首批译文返回后立即切换为译文视图，其余段落先保留原文。
            _translatedPreview = partial;
            if (!_expandable) _translated = partial;
            _showTranslation = true;
            _error = null;
          });
        },
      );
      if (!mounted || token.isCancelled || seq != _translationSeq) return;
      setState(() {
        _translatedPreview = result;
        if (!_expandable) _translated = result;
        _showTranslation = true;
        _translating = false;
        _error = null;
      });
    } catch (error) {
      if (token.isCancelled || seq != _translationSeq) return;
      _handleTranslationError(error);
    } finally {
      if (identical(_cancelToken, token)) _cancelToken = null;
    }
  }

  Future<void> _translateFull() async {
    if (_source.trim().isEmpty) return;
    final token = TranslationCancelToken();
    final seq = ++_translationSeq;
    _cancelToken = token;
    setState(() {
      _translating = true;
      _error = null;
      _progress = '正在翻译…';
      _structuredProgress = null;
    });
    try {
      final result = await widget.translation.translateMarkdown(
        markdown: _source,
        discriminator: widget.discriminator,
        cancelToken: token,
        onProgress: _updateProgress,
        onStructuredProgress: _updateStructuredProgress,
        onPartial: (partial) {
          if (!mounted || token.isCancelled || seq != _translationSeq) return;
          setState(() {
            // 长文档逐批返回译文时立即刷新页面，不必等整篇翻译完成。
            _translated = partial;
            _translatedPreview = sliceMarkdownPreview(partial).data;
            _showTranslation = true;
            _error = null;
          });
        },
      );
      if (!mounted || token.isCancelled || seq != _translationSeq) return;
      setState(() {
        _translated = result;
        _translatedPreview = sliceMarkdownPreview(result).data;
        _showTranslation = true;
        _translating = false;
        _error = null;
      });
    } catch (error) {
      if (token.isCancelled || seq != _translationSeq) return;
      _handleTranslationError(error);
    } finally {
      if (identical(_cancelToken, token)) _cancelToken = null;
    }
  }

  void _cancelTranslation() {
    _cancelToken?.cancel();
    _cancelToken = null;
    _translationSeq++;
    if (!mounted) return;
    setState(() {
      _translating = false;
      _progress = '正在翻译…';
      _structuredProgress = null;
      _error = null;
    });
  }

  void _updateProgress(String message) {
    if (!mounted || !_translating || message == _progress) return;
    setState(() => _progress = message);
  }

  void _updateStructuredProgress(TranslationProgress progress) {
    if (!mounted || !_translating) return;
    setState(() => _structuredProgress = progress);
  }

  void _handleTranslationError(Object error) {
    if (!mounted) return;
    setState(() {
      _translating = false;
      _translated = null;
      // 全文翻译失败时保留已经译好的预览，不让用户瞬间退回原文。
      final keepPreview = _translatedPreview != null;
      if (!keepPreview) _showTranslation = false;
      _error = error.toString();
    });
  }

  void _toggleExpanded() {
    final next = !_expanded;
    setState(() => _expanded = next);
    // 折叠时只翻译了预览；展开后若仍处于译文模式，再翻译完整内容。
    if (next && _showTranslation && _translated == null && !_translating) {
      _translateFull();
    }
  }

  Widget? _cachedMarkdown;
  String? _cachedMarkdownKey;

  /// 复用同一份 Markdown 的已构建 Widget：控制器因下载进度等无关状态频繁
  /// 通知重建时，Flutter 遇到 identical 的旧 Widget 会直接跳过整棵 Markdown
  /// 子树的重建与布局，长 README 卡顿明显改善。
  Widget _markdownView(BuildContext context, String data) {
    final key =
        '${Theme.of(context).brightness.name}\u0000'
        '${widget.repo.owner}/${widget.repo.name}/'
        '${widget.repo.defaultBranch}\u0000${widget.path}\u0000$data';
    if (key == _cachedMarkdownKey && _cachedMarkdown != null) {
      return _cachedMarkdown!;
    }
    _cachedMarkdownKey = key;
    _cachedMarkdown = RepaintBoundary(child: _buildMarkdown(context, data));
    return _cachedMarkdown!;
  }

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final hasContent = _source.trim().isNotEmpty;
    final collapsed = !_expanded && _expandable;
    Widget markdownView = _markdownView(context, _visible);
    if (collapsed) {
      markdownView = Stack(
        children: [
          SizedBox(
            height: widget.collapsedHeight,
            width: double.infinity,
            child: ClipRect(
              child: OverflowBox(
                alignment: Alignment.topCenter,
                maxHeight: double.infinity,
                child: markdownView,
              ),
            ),
          ),
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            height: 42,
            child: IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      palette.surface.withValues(alpha: 0),
                      palette.surface,
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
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
                  if (_expandable)
                    TextButton(
                      key: ValueKey('doc-expand-${widget.discriminator}'),
                      onPressed: _toggleExpanded,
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
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    ClipRRect(
                      borderRadius: BorderRadius.circular(2),
                      child: LinearProgressIndicator(
                        minHeight: 3,
                        value: _structuredProgress?.fraction,
                      ),
                    ),
                    const SizedBox(height: 7),
                    Row(
                      children: [
                        const SizedBox(
                          width: 13,
                          height: 13,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            _structuredProgress?.label ?? _progress,
                            style: TextStyle(
                              fontSize: 11.5,
                              color: palette.muted,
                            ),
                          ),
                        ),
                        TextButton(
                          key: ValueKey(
                            'doc-translate-cancel-${widget.discriminator}',
                          ),
                          onPressed: _cancelTranslation,
                          style: TextButton.styleFrom(
                            minimumSize: const Size(44, 32),
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                          ),
                          child: const Text(
                            '取消',
                            style: TextStyle(fontSize: 11.5),
                          ),
                        ),
                      ],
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
                        child: const Text(
                          '重试',
                          style: TextStyle(fontSize: 11.5),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            markdownView,
          ],
        ],
      ),
    );
  }

  Widget _buildMarkdown(BuildContext context, String data) {
    final palette = AppPalette.of(context);
    return MarkdownBody(
      data: data,
      // markdown 卡片内容较长，开启 selectable 会为每段生成 SelectableText，
      // 在移动端滑动时开销明显；这里保持普通 Text 渲染。
      selectable: false,
      shrinkWrap: true,
      imageBuilder: (uri, title, alt) {
        final candidates = resolveGitHubMarkdownImageUrls(
          reference: uri.toString(),
          owner: widget.repo.owner,
          repo: widget.repo.name,
          branch: widget.repo.defaultBranch,
          readmePath: widget.path,
        );
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: _ReadmeImage(
            key: ValueKey(uri.toString()),
            urls: candidates,
            alt: alt,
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

/// README 图片：官方 raw 地址失败时按候选顺序自动回退到代理/CDN。
///
/// 直接用 Image.network 时无法控制单次请求超时，raw.githubusercontent.com
/// 在部分网络下会长时间挂起。这里自己按候选地址依次请求，每个地址设置超时，
/// 成功后解码并放入内存缓存，避免切换译文或展开/收起时重复下载。
class _ReadmeImage extends StatefulWidget {
  final List<String> urls;
  final String? alt;

  const _ReadmeImage({super.key, required this.urls, this.alt});

  @override
  State<_ReadmeImage> createState() => _ReadmeImageState();
}

class _ReadmeImageState extends State<_ReadmeImage> {
  static final LinkedHashMap<String, Uint8List> _cache = LinkedHashMap();
  static const int _maxCacheEntries = 80;

  Uint8List? _bytes;
  bool _loading = true;
  int _loadToken = 0;

  String get _cacheKey => widget.urls.isEmpty ? '' : widget.urls.first;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant _ReadmeImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.urls.join('\n') != widget.urls.join('\n')) {
      _load();
    }
  }

  static void _remember(String key, Uint8List bytes) {
    if (key.isEmpty) return;
    _cache.remove(key);
    _cache[key] = bytes;
    while (_cache.length > _maxCacheEntries) {
      _cache.remove(_cache.keys.first);
    }
  }

  Future<void> _load() async {
    final token = ++_loadToken;
    final key = _cacheKey;
    final cached = _cache[key];
    if (cached != null) {
      _cache.remove(key);
      _cache[key] = cached;
      if (mounted) {
        setState(() {
          _bytes = cached;
          _loading = false;
        });
      }
      return;
    }
    if (mounted) {
      setState(() {
        _loading = true;
        _bytes = null;
      });
    }
    for (var i = 0; i < widget.urls.length; i++) {
      if (!mounted || token != _loadToken) return;
      final url = widget.urls[i];
      if (url.startsWith('data:')) {
        try {
          final data = Uri.parse(url).data;
          if (data != null && data.contentAsBytes().isNotEmpty) {
            final bytes = data.contentAsBytes();
            _remember(key, bytes);
            if (mounted && token == _loadToken) {
              setState(() {
                _bytes = bytes;
                _loading = false;
              });
            }
            return;
          }
        } catch (_) {}
        continue;
      }
      final bytes = await _fetch(url, timeout: i == 0 ? 3 : 6);
      if (!mounted || token != _loadToken) return;
      if (bytes != null && bytes.isNotEmpty) {
        _remember(key, bytes);
        setState(() {
          _bytes = bytes;
          _loading = false;
        });
        return;
      }
    }
    if (mounted && token == _loadToken) {
      setState(() => _loading = false);
    }
  }

  static Future<Uint8List?> _fetch(String url, {required int timeout}) async {
    final client = http.Client();
    try {
      final response = await client
          .get(Uri.parse(url), headers: const {'User-Agent': 'InkFetch'})
          .timeout(Duration(seconds: timeout));
      if (response.statusCode == 200 && response.bodyBytes.isNotEmpty) {
        return response.bodyBytes;
      }
      return null;
    } catch (_) {
      return null;
    } finally {
      client.close();
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final bytes = _bytes;
    if (bytes != null) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: Image.memory(
          bytes,
          semanticLabel: widget.alt,
          fit: BoxFit.contain,
          gaplessPlayback: true,
          errorBuilder: (context, error, stackTrace) => _fallback(palette),
        ),
      );
    }
    if (_loading && widget.urls.isNotEmpty) {
      return Container(
        height: 96,
        constraints: const BoxConstraints(minWidth: 160),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: palette.surfaceAlt,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(
              width: 14,
              height: 14,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            const SizedBox(width: 8),
            Text(
              '图片加载中…',
              style: TextStyle(fontSize: 11.5, color: palette.muted),
            ),
          ],
        ),
      );
    }
    return _fallback(palette);
  }

  Widget _fallback(AppPalette palette) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: palette.surfaceAlt,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Icons.image_not_supported_outlined,
            size: 16,
            color: palette.faint,
          ),
          const SizedBox(width: 8),
          Flexible(
            child: Text(
              widget.alt?.isNotEmpty == true ? widget.alt! : '图片暂时无法加载',
              style: TextStyle(color: palette.faint, fontSize: 12),
            ),
          ),
        ],
      ),
    );
  }
}
