import 'dart:async';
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

  /// 段落翻译记忆磁盘上限；超出后淘汰最久未使用的条目。
  static const int maxParagraphDiskEntries = 4000;

  final KeyValueStore _store;
  final int maxEntries;

  List<String>? _docIndex;
  final LinkedHashMap<String, String> _docMemory = LinkedHashMap();
  final LinkedHashMap<String, String> _paragraphMemory = LinkedHashMap();
  bool _paragraphsLoaded = false;
  Future<void>? _loadingParagraphs;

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

  String _paragraphKey(String signature, String text) {
    final hash = sha256.convert(utf8.encode('$signature\n$text')).toString();
    return '$_tmPrefix$hash';
  }

  /// 首次访问段落记忆时一次性读入所有 TM 条目，之后全部命中走内存，
  /// 不再每段文本都发起一次平台存储读。
  Future<void> _ensureParagraphsLoaded() async {
    if (_paragraphsLoaded) return;
    final loading = _loadingParagraphs ??= _loadParagraphs();
    await loading;
  }

  Future<void> _loadParagraphs() async {
    try {
      final all = await _store.readAll(prefix: _tmPrefix);
      for (final entry in all.entries) {
        try {
          final decoded = jsonDecode(entry.value);
          if (decoded is Map && decoded['t'] is String) {
            _paragraphMemory[entry.key] = decoded['t'] as String;
          }
        } catch (_) {}
      }
      _trimParagraphMemory();
    } catch (_) {
    } finally {
      _paragraphsLoaded = true;
    }
  }

  void _trimParagraphMemory() {
    while (_paragraphMemory.length > maxParagraphDiskEntries) {
      final oldest = _paragraphMemory.keys.first;
      _paragraphMemory.remove(oldest);
      unawaited(_removeQuietly(oldest));
    }
  }

  Future<void> _removeQuietly(String key) async {
    try {
      await _store.remove(key);
    } catch (_) {}
  }

  /// 段落级翻译记忆命中。
  Future<String?> getParagraph(String signature, String text) async {
    await _ensureParagraphsLoaded();
    final key = _paragraphKey(signature, text);
    final cached = _paragraphMemory.remove(key);
    if (cached == null) return null;
    _paragraphMemory[key] = cached;
    return cached;
  }

  /// 批量读取段落译文：顺序与 [texts] 一致，未命中为 null。
  Future<List<String?>> getParagraphs(
    String signature,
    List<String> texts,
  ) async {
    if (texts.isEmpty) return const [];
    await _ensureParagraphsLoaded();
    final result = List<String?>.filled(texts.length, null);
    for (var i = 0; i < texts.length; i++) {
      final key = _paragraphKey(signature, texts[i]);
      final cached = _paragraphMemory.remove(key);
      if (cached != null) {
        _paragraphMemory[key] = cached;
        result[i] = cached;
      }
    }
    return result;
  }

  Future<void> putParagraph(
    String signature,
    String text,
    String translation,
  ) => putParagraphs(signature, {text: translation});

  /// 批量写入段落译文；同一 chunk 的译文集中落盘，避免重复写与逐条 IO。
  Future<void> putParagraphs(
    String signature,
    Map<String, String> entries,
  ) async {
    if (entries.isEmpty) return;
    await _ensureParagraphsLoaded();
    for (final entry in entries.entries) {
      final translation = entry.value;
      if (translation.length > 20000 || entry.key.isEmpty) continue;
      final key = _paragraphKey(signature, entry.key);
      final isNew = !_paragraphMemory.containsKey(key);
      _paragraphMemory.remove(key);
      _paragraphMemory[key] = translation;
      if (isNew && _paragraphMemory.length > maxParagraphDiskEntries) {
        _trimParagraphMemory();
      }
      try {
        await _store.write(
          key,
          jsonEncode({
            't': translation,
            'savedAt': DateTime.now().toIso8601String(),
          }),
        );
      } catch (_) {}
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
      _paragraphsLoaded = false;
      _loadingParagraphs = null;
      // 一并清掉段落翻译记忆。
      final all = await _store.readAll(prefix: _tmPrefix);
      for (final key in all.keys) {
        await _store.remove(key);
      }
    } catch (_) {}
  }
}
