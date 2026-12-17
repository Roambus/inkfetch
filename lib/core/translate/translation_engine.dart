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

/// 翻译取消令牌：用于卡片上的「取消」按钮尽早停止后续批次。
class TranslationCancelToken {
  bool _cancelled = false;
  bool get isCancelled => _cancelled;
  void cancel() => _cancelled = true;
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
