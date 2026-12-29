import 'dart:convert';

import 'kv_store.dart';
import 'models.dart';
import 'secret_codec.dart';

class AppStore {
  static const _settingsKey = 'inkfetch.settings.v1';
  static const _historyKey = 'inkfetch.history.v1';
  static const _queueKey = 'inkfetch.queue.v1';
  static const _recentReposKey = 'inkfetch.recentRepos.v1';
  static const _githubTokenKey = 'inkfetch.github.token.v1';
  static const int historyLimit = 80;

  final KeyValueStore _kv;

  /// 默认按平台选实现：Windows 数据目录 JSON（旧注册表一次性迁移），
  /// 其余平台 shared_preferences。
  AppStore({KeyValueStore? store}) : _kv = store ?? defaultKeyValueStore();

  Future<(AppSettings, List<HistoryEntry>, List<String>)> load() async {
    var settings = AppSettings();
    var history = <HistoryEntry>[];
    var queue = <String>[];
    try {
      final settingsRaw = await _kv.read(_settingsKey);
      if (settingsRaw != null) {
        try {
          settings = AppSettings.fromJson(
            jsonDecode(settingsRaw) as Map<String, dynamic>,
          );
        } catch (_) {
          await _kv.preserveCorruptValue(_settingsKey);
        }
      }
      // GitHub Token 单独加密保存，不随设置 JSON 明文落盘。
      final tokenRaw = await _kv.read(_githubTokenKey);
      if (tokenRaw != null && tokenRaw.isNotEmpty) {
        var decoded = tokenRaw;
        if (tokenRaw.startsWith(SecretCodec.prefix)) {
          final plain = await SecretCodec.unprotect(
            tokenRaw.substring(SecretCodec.prefix.length),
          );
          decoded = plain ?? '';
        }
        if (decoded.isNotEmpty) settings.githubToken = decoded;
      }
      final historyRaw = await _kv.read(_historyKey);
      if (historyRaw != null) {
        try {
          final list = jsonDecode(historyRaw) as List<dynamic>;
          history = list
              .map((e) => HistoryEntry.fromJson(e as Map<String, dynamic>))
              .toList();
        } catch (_) {
          await _kv.preserveCorruptValue(_historyKey);
        }
      }
      final queueRaw = await _kv.read(_queueKey);
      if (queueRaw != null) {
        try {
          final list = jsonDecode(queueRaw) as List<dynamic>;
          queue = list
              .map((e) => e.toString())
              .where((e) => e.isNotEmpty)
              .toList();
        } catch (_) {
          await _kv.preserveCorruptValue(_queueKey);
        }
      }
    } catch (_) {}
    return (settings, history, queue);
  }

  Future<void> saveSettings(AppSettings settings) async {
    final json = settings.toJson();
    // 设置主 JSON 中不留明文 Token；单独加密存储（平台不支持加密时退化为本机 KV）。
    json.remove('githubToken');
    await _write(_settingsKey, jsonEncode(json));
    final token = settings.githubToken.trim();
    if (token.isEmpty) {
      try {
        await _kv.remove(_githubTokenKey);
      } catch (_) {}
    } else {
      var raw = token;
      try {
        final encrypted = await SecretCodec.protect(token);
        if (encrypted != null) raw = '${SecretCodec.prefix}$encrypted';
      } catch (_) {}
      await _write(_githubTokenKey, raw);
    }
  }

  Future<void> saveHistory(List<HistoryEntry> history) async {
    final trimmed = history.take(historyLimit).toList();
    await _write(
      _historyKey,
      jsonEncode(trimmed.map((e) => e.toJson()).toList()),
    );
  }

  Future<void> saveQueue(List<String> queue) async {
    await _write(_queueKey, jsonEncode(queue));
  }

  Future<List<Map<String, dynamic>>> loadRecentRepos() async {
    try {
      final raw = await _kv.read(_recentReposKey);
      if (raw == null) return const [];
      final list = jsonDecode(raw);
      if (list is! List) {
        throw const FormatException('最近仓库列表不是数组');
      }
      return [
        for (final item in list)
          if (item is Map<String, dynamic>) item,
      ];
    } catch (_) {
      await _kv.preserveCorruptValue(_recentReposKey);
      return const [];
    }
  }

  Future<void> saveRecentRepos(List<Map<String, dynamic>> repos) async {
    await _write(_recentReposKey, jsonEncode(repos.take(12).toList()));
  }

  /// 存储失败（例如原生通道不可用）只丢这一份数据，不影响界面。
  Future<void> _write(String key, String value) async {
    try {
      await _kv.write(key, value);
    } catch (_) {}
  }
}
