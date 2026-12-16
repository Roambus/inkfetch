import 'dart:convert';

import '../kv_store.dart';

/// 译文本地缓存：按内容哈希和翻译源保存，最多保留 [maxEntries] 条。
class TranslationCache {
  static const _prefix = 'inkfetch.translate.cache.v1.';
  static const _indexKey = 'inkfetch.translate.cache.index.v1';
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
    } catch (_) {}
  }
}
