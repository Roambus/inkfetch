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

class TranslationException implements Exception {
  final String message;

  const TranslationException(this.message);

  @override
  String toString() => message;
}
