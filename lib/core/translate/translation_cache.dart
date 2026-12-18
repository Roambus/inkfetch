import 'dart:collection';
import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../kv_store.dart';

/// 译文本地缓存：按内容哈希和翻译源保存，最多保留 [maxEntries] 条。
///
/// 除整篇 Markdown 缓存外，还提供段落级翻译记忆（TM）：同一段落在不同
/// 文档/版本中重复出现时直接复用旧译文，只翻译真正变化的段落。
///
/// 热数据同时留在进程内存里：点击翻译时同一篇说明/同一批段落可以立即命中，
/// 不必每次走平台存储通道；索引只在顺序真正变化时才落盘。
class TranslationCache {
  static const _prefix = 'inkfetch.translate.cache.v1.';
  static const _indexKey = 'inkfetch.translate.cache.index.v1';
  static const _tmPrefix = 'inkfetch.translate.tm.v1.';

  /// 单篇译文超过该字符数不进入整篇缓存，避免超长 README 占满存储。
  static const int maxEntryChars = 1500000;

  /// 进程内保留的段落译文条数；足够覆盖常见 README 的重复段落。
  static const int maxParagraphMemoryEntries = 2000;

  final KeyValueStore _store;
  final int maxEntries;

  List<String>? _docIndex;
  final LinkedHashMap<String, String> _docMemory = LinkedHashMap();
  final LinkedHashMap<String, String> _paragraphMemory = LinkedHashMap();

  TranslationCache({KeyValueStore? store, this.maxEntries = 30})
    : _store = store ?? defaultKeyValueStore();

  Future<String?> get(String key) async {
    final cached = _docMemory.remove(key);
    if (cached != null) {
      _docMemory[key] = cached;
      await _touch(key);
      return cached;
    }
    try {
      final raw = await _store.read('$_prefix$key');
      if (raw == null || raw.isEmpty) return null;
      final json = jsonDecode(raw);
      if (json is Map<String, dynamic>) {
        final text = json['text'];
        if (text is String) {
          _rememberDoc(key, text);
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
      _rememberDoc(key, text);
      await _store.write(
        '$_prefix$key',
        jsonEncode({'text': text, 'savedAt': DateTime.now().toIso8601String()}),
      );
      await _touch(key);
    } catch (_) {
      // 缓存失败不影响翻译结果。
    }
  }

  void _rememberDoc(String key, String text) {
    _docMemory.remove(key);
    _docMemory[key] = text;
    while (_docMemory.length > 8) {
      _docMemory.remove(_docMemory.keys.first);
    }
  }

  Future<List<String>> _loadIndex() async {
    final existing = _docIndex;
    if (existing != null) return existing;
    var index = <String>[];
    try {
      final raw = await _store.read(_indexKey);
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is List) {
          index = decoded.whereType<String>().toList();
        }
      }
    } catch (_) {}
    _docIndex = index;
    return index;
  }

  Future<void> _touch(String key) async {
    try {
      final index = await _loadIndex();
      if (index.isNotEmpty && index.first == key) return;
      index.remove(key);
      index.insert(0, key);
      while (index.length > maxEntries) {
        final removed = index.removeLast();
        _docMemory.remove(removed);
        await _store.remove('$_prefix$removed');
      }
      await _store.write(_indexKey, jsonEncode(index));
    } catch (_) {}
  }

  /// 当前整篇缓存条数（用于设置页展示与清理提示）。
  Future<int> count() async {
    try {
      final index = await _loadIndex();
      return index.length;
    } catch (_) {}
    return 0;
  }

  /// 段落级翻译记忆命中。
  Future<String?> getParagraph(String signature, String text) async {
    final key = sha256.convert(utf8.encode('$signature\n$text')).toString();
    final cached = _paragraphMemory.remove(key);
    if (cached != null) {
      _paragraphMemory[key] = cached;
      return cached;
    }
    try {
      final raw = await _store.read('$_tmPrefix$key');
      if (raw == null || raw.isEmpty) return null;
      final decoded = jsonDecode(raw);
      if (decoded is Map && decoded['t'] is String) {
        _rememberParagraph(key, decoded['t'] as String);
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
      _rememberParagraph(key, translation);
      await _store.write(
        '$_tmPrefix$key',
        jsonEncode({
          't': translation,
          'savedAt': DateTime.now().toIso8601String(),
        }),
      );
    } catch (_) {}
  }

  void _rememberParagraph(String key, String translation) {
    _paragraphMemory.remove(key);
    _paragraphMemory[key] = translation;
    while (_paragraphMemory.length > maxParagraphMemoryEntries) {
      _paragraphMemory.remove(_paragraphMemory.keys.first);
    }
  }

  Future<void> clear() async {
    try {
      final index = await _loadIndex();
      for (final key in index) {
        await _store.remove('$_prefix$key');
      }
      await _store.remove(_indexKey);
      index.clear();
      _docMemory.clear();
      _paragraphMemory.clear();
      // 一并清掉段落翻译记忆。
      final all = await _store.readAll(prefix: _tmPrefix);
      for (final key in all.keys) {
        await _store.remove(key);
      }
    } catch (_) {}
  }
}
