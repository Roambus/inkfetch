import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../kv_store.dart';

/// 译文本地缓存：按内容哈希和翻译源保存，最多保留 [maxEntries] 条。
///
/// 除整篇 Markdown 缓存外，还提供段落级翻译记忆（TM）：同一段落在不同
/// 文档/版本中重复出现时直接复用旧译文，只翻译真正变化的段落。
class TranslationCache {
  static const _prefix = 'inkfetch.translate.cache.v1.';
  static const _indexKey = 'inkfetch.translate.cache.index.v1';
  static const _tmPrefix = 'inkfetch.translate.tm.v1.';
  /// 单篇译文超过该字符数不进入整篇缓存，避免超长 README 占满存储。
  static const int maxEntryChars = 1500000;
  final KeyValueStore _store;
  final int maxEntries;

  TranslationCache({KeyValueStore? store, this.maxEntries = 30})
    : _store = store ?? defaultKeyValueStore();

  Future<String?> get(String key) async {
    try {
      final raw = await _store.read('$_prefix$key');
      if (raw == null || raw.isEmpty) return null;
      final json = jsonDecode(raw);
      if (json is Map<String, dynamic>) {
        final text = json['text'];
        if (text is String) {
          await _touch(key);
          return text;
        }
      }
    } catch (_) {}
    return null;
  }

  Future<void> put(String key, String text) async {
    try {
      if (text.length > maxEntryChars) return;
      await _store.write(
        '$_prefix$key',
        jsonEncode({
          'text': text,
          'savedAt': DateTime.now().toIso8601String(),
        }),
      );
      await _touch(key);
    } catch (_) {
      // 缓存失败不影响翻译结果。
    }
  }

  Future<void> _touch(String key) async {
    try {
      final raw = await _store.read(_indexKey);
      var index = <String>[];
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is List) {
          index = decoded.whereType<String>().toList();
        }
      }
      index.remove(key);
      index.insert(0, key);
      while (index.length > maxEntries) {
        final removed = index.removeLast();
        await _store.remove('$_prefix$removed');
      }
      await _store.write(_indexKey, jsonEncode(index));
    } catch (_) {}
  }

  /// 当前整篇缓存条数（用于设置页展示与清理提示）。
  Future<int> count() async {
    try {
      final raw = await _store.read(_indexKey);
      if (raw == null || raw.isEmpty) return 0;
      final decoded = jsonDecode(raw);
      if (decoded is List) return decoded.whereType<String>().length;
    } catch (_) {}
    return 0;
  }

  /// 段落级翻译记忆命中。
  Future<String?> getParagraph(String signature, String text) async {
    try {
      final key = sha256.convert(utf8.encode('$signature\n$text')).toString();
      final raw = await _store.read('$_tmPrefix$key');
      if (raw == null || raw.isEmpty) return null;
      final decoded = jsonDecode(raw);
      if (decoded is Map && decoded['t'] is String) {
        return decoded['t'] as String;
      }
    } catch (_) {}
    return null;
  }

  Future<void> putParagraph(
    String signature,
    String text,
    String translation,
  ) async {
    try {
      if (translation.length > 20000) return;
      final key = sha256.convert(utf8.encode('$signature\n$text')).toString();
      await _store.write(
        '$_tmPrefix$key',
        jsonEncode({'t': translation, 'savedAt': DateTime.now().toIso8601String()}),
      );
    } catch (_) {}
  }

  Future<void> clear() async {
    try {
      final raw = await _store.read(_indexKey);
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is List) {
          for (final key in decoded.whereType<String>()) {
            await _store.remove('$_prefix$key');
          }
        }
      }
      await _store.remove(_indexKey);
      // 一并清掉段落翻译记忆。
      final all = await _store.readAll(prefix: _tmPrefix);
      for (final key in all.keys) {
        await _store.remove(key);
      }
    } catch (_) {}
  }
}
