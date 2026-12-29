/// 翻译引擎的统一接口。离线模型和在线 API 都实现它。
abstract class TranslationEngine {
  String get displayName;

  /// 把 [texts] 逐项翻译成中文，返回顺序、数量必须与输入一致。
  Future<List<String>> translate(
    List<String> texts, {
    String sourceLang = 'auto',
    String targetLang = 'zh',
  });

  Future<void> dispose() async {}
}

/// 支持外部中止在途请求的引擎（在线 API 用）。取消翻译时由流水线调用。
abstract class AbortableTranslationEngine {
  void abort();
}

/// 翻译取消令牌：用于卡片上的「取消」按钮尽早停止后续批次与在途推理。
class TranslationCancelToken {
  bool _cancelled = false;
  final Set<void Function()> _listeners = {};
  bool get isCancelled => _cancelled;

  void addListener(void Function() listener) {
    if (_cancelled) {
      listener();
      return;
    }
    _listeners.add(listener);
  }

  void removeListener(void Function() listener) {
    _listeners.remove(listener);
  }

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    for (final listener in List.of(_listeners)) {
      try {
        listener();
      } catch (_) {}
    }
    _listeners.clear();
  }

  void throwIfCancelled() {
    if (_cancelled) throw const TranslationException('已取消翻译');
  }
}

class TranslationException implements Exception {
  final String message;

  const TranslationException(this.message);

  @override
  String toString() => message;
}

enum TranslationPhase {
  idle,
  preparing,
  loadingModel,
  translating,
  retrying,
  done,
  cancelled,
  error,
}

/// 结构化翻译进度：由翻译流水线统一产出，界面不再解析本地化进度字符串。
class TranslationProgress {
  final TranslationPhase phase;
  final int completedTemplates;
  final int totalTemplates;
  final int completedChars;
  final int totalChars;
  final Duration elapsed;
  final int? etaSeconds;
  final int retryCount;
  final bool fromCache;
  final double tokensPerSecond;

  const TranslationProgress({
    required this.phase,
    this.completedTemplates = 0,
    this.totalTemplates = 0,
    this.completedChars = 0,
    this.totalChars = 0,
    this.elapsed = Duration.zero,
    this.etaSeconds,
    this.retryCount = 0,
    this.fromCache = false,
    this.tokensPerSecond = 0,
  });

  /// 不确定阶段返回 null，界面显示滚动进度条；确定阶段返回 0..1。
  double? get fraction {
    if (phase == TranslationPhase.done) return 1;
    if (totalTemplates <= 0) return null;
    final value = completedTemplates / totalTemplates;
    if (value.isNaN) return null;
    return value.clamp(0.0, 1.0);
  }

  String get label {
    switch (phase) {
      case TranslationPhase.idle:
        return '等待翻译';
      case TranslationPhase.preparing:
        return '正在准备翻译…';
      case TranslationPhase.loadingModel:
        return '正在加载离线翻译模型…';
      case TranslationPhase.cancelled:
        return '已取消翻译';
      case TranslationPhase.error:
        return '翻译失败';
      case TranslationPhase.retrying:
        return '格式重试中${retryCount > 0 ? '（第 $retryCount 次）' : ''}…';
      case TranslationPhase.done:
        if (fromCache) return '已使用本地缓存译文';
        if (totalTemplates > 0) {
          return '翻译完成（$completedTemplates/$totalTemplates 段）';
        }
        return '翻译完成';
      case TranslationPhase.translating:
        if (totalTemplates <= 0) return '正在生成第一批…';
        final buffer = StringBuffer(
          '已翻译 $completedTemplates/$totalTemplates 段',
        );
        if (retryCount > 0) buffer.write(' · 重试 $retryCount 次');
        final eta = etaSeconds;
        if (eta != null && eta > 0) {
          buffer.write(
            ' · 约剩 ${eta < 60 ? '$eta 秒' : '${(eta / 60).ceil()} 分钟'}',
          );
        } else if (completedTemplates == 0) {
          buffer.write(' · 正在生成第一批');
        }
        return buffer.toString();
    }
  }
}
