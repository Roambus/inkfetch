/// 说明文本的语言判断：只回答「是否需要翻译成简体中文」。
///
/// 判断前会去掉代码块、行内代码、链接地址和 HTML 标签，避免 README 里
/// 大量英文代码把中文项目误判成外文；日文只要出现足够假名就会被识别为
/// 非中文，而不是因为含汉字被误判成中文。
library;

bool needsChineseTranslation(String text) {
  final stats = _analyze(text);
  if (stats.letters < 4) return false;
  if (stats.hasSignificantKana || stats.hasSignificantHangul) return true;
  if (stats.han == 0) return true;
  return stats.han / stats.letters < 0.45;
}

bool looksLikeChinese(String text) => !needsChineseTranslation(text);

/// 离线 OPUS-MT 模型只覆盖英文；判断文本是否以拉丁字母为主且不像日/韩文。
bool isLikelyEnglish(String text) {
  final stats = _analyze(text);
  if (stats.letters == 0) return false;
  if (stats.hasSignificantKana || stats.hasSignificantHangul) return false;
  if (stats.han > 0 && stats.han / stats.letters >= 0.1) return false;
  return stats.otherLetters / stats.letters >= 0.8;
}

class _LanguageStats {
  int han = 0;
  int kana = 0;
  int hangul = 0;
  int otherLetters = 0;

  int get letters => han + kana + hangul + otherLetters;
  bool get hasSignificantKana =>
      kana >= 3 && kana >= (han + kana) * 0.08;
  bool get hasSignificantHangul =>
      hangul >= 3 && hangul >= (han + hangul) * 0.1;
}

_LanguageStats _analyze(String raw) {
  final cleaned = _stripNonProse(raw);
  final stats = _LanguageStats();
  for (final rune in cleaned.runes) {
    if (_isHan(rune)) {
      stats.han++;
    } else if (_isKana(rune)) {
      stats.kana++;
    } else if (_isHangul(rune)) {
      stats.hangul++;
    } else if (_isOtherLetter(rune)) {
      stats.otherLetters++;
    }
  }
  return stats;
}

String _stripNonProse(String input) {
  var text = input;
  // 围栏代码块整块忽略（包括代码块里的注释，注释不应影响说明语言判断）。
  text = text.replaceAll(
    RegExp(r'(```|~~~)[\s\S]*?\1', multiLine: true),
    ' ',
  );
  // HTML 注释、标签。
  text = text.replaceAll(RegExp(r'<!--[\s\S]*?-->'), ' ');
  text = text.replaceAll(RegExp(r'<[^>]{1,300}>'), ' ');
  // 图片与链接：只保留链接文字，去掉地址。
  text = text.replaceAllMapped(
    RegExp(r'!\[([^\]]*)\]\([^)]*\)'),
    (m) => m.group(1) ?? '',
  );
  text = text.replaceAllMapped(
    RegExp(r'\[([^\]]+)\]\([^)]*\)'),
    (m) => m.group(1) ?? '',
  );
  // 裸链接、邮箱。
  text = text.replaceAll(RegExp(r'https?://\S+'), ' ');
  text = text.replaceAll(RegExp(r'www\.\S+'), ' ');
  text = text.replaceAll(RegExp(r'\S+@\S+\.\S+'), ' ');
  // 行内代码。
  text = text.replaceAll(RegExp(r'`+[^`]*`+'), ' ');
  // Markdown 标记和数字/符号本身不参与字母统计，但保留其他字母。
  text = text.replaceAll(RegExp(r'^\s{0,3}(#{1,6}|>|[-*+]|\d+\.)\s+', multiLine: true), '');
  return text;
}

bool _isHan(int r) =>
    (r >= 0x3400 && r <= 0x4DBF) ||
    (r >= 0x4E00 && r <= 0x9FFF) ||
    (r >= 0xF900 && r <= 0xFAFF) ||
    (r >= 0x20000 && r <= 0x2FA1F);

bool _isKana(int r) =>
    (r >= 0x3040 && r <= 0x309F) ||
    (r >= 0x30A0 && r <= 0x30FF) ||
    (r >= 0x31F0 && r <= 0x31FF) ||
    (r >= 0xFF66 && r <= 0xFF9D);

bool _isHangul(int r) =>
    (r >= 0xAC00 && r <= 0xD7AF) ||
    (r >= 0x1100 && r <= 0x11FF) ||
    (r >= 0x3130 && r <= 0x318F);

bool _isOtherLetter(int r) =>
    (r >= 0x41 && r <= 0x5A) ||
    (r >= 0x61 && r <= 0x7A) ||
    (r >= 0x00C0 && r <= 0x02AF) ||
    (r >= 0x0370 && r <= 0x052F) ||
    (r >= 0x0530 && r <= 0x1FFF && !_isHan(r) && !_isKana(r) && !_isHangul(r));
