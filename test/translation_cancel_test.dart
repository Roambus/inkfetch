import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/kv_store.dart';
import 'package:inkfetch/core/translate/offline_model.dart';
import 'package:inkfetch/core/translate/translation_engine.dart';
import 'package:inkfetch/core/translate/translation_service.dart';
import 'package:inkfetch/core/translate/translation_settings.dart';

class _MemoryStore implements KeyValueStore {
  final Map<String, String> values = {};
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async => values[key] = value;
  @override
  Future<void> remove(String key) async => values.remove(key);
  @override
  Future<void> clear() async => values.clear();
  @override
  Future<Map<String, String>> readAll({String? prefix}) async => {
    for (final e in values.entries)
      if (prefix == null || e.key.startsWith(prefix)) e.key: e.value,
  };
}

class _ControlledEngine implements TranslationEngine {
  final List<Completer<void>> gates = [];
  final List<Completer<void>> started = [];
  int calls = 0;

  @override
  String get displayName => '可控引擎';

  @override
  Future<List<String>> translate(
    List<String> texts, {
    String sourceLang = 'auto',
    String targetLang = 'zh',
  }) async {
    calls++;
    final gate = Completer<void>();
    final start = Completer<void>();
    gates.add(gate);
    started.add(start);
    start.complete();
    await gate.future;
    return [for (final t in texts) '译：$t'];
  }

  @override
  Future<void> dispose() async {}
}

Future<Directory> _readyModelRoot(Directory temp) async {
  final spec = defaultOfflineModelSpec;
  final dir = Directory(
    '${temp.path}${Platform.pathSeparator}models'
    '${Platform.pathSeparator}translate'
    '${Platform.pathSeparator}${spec.id}',
  );
  await dir.create(recursive: true);
  for (final name in spec.requiredFiles) {
    await File('${dir.path}${Platform.pathSeparator}$name').writeAsString('x');
  }
  await File('${dir.path}${Platform.pathSeparator}.ready').writeAsString('{}');
  return temp;
}

void main() {
  test('取消令牌通知监听者，已取消任务从 inFlight 移除后新请求立即启动', () async {
    final temp = await Directory.systemTemp.createTemp('inkfetch_cancel_');
    await _readyModelRoot(temp);
    final engine = _ControlledEngine();
    final service = TranslationService(
      store: _MemoryStore(),
      modelManager: OfflineModelManager(supportDirectory: () async => temp),
      offlineEngineFactory: (_) => engine,
    );
    final token1 = TranslationCancelToken();
    var notified = 0;
    token1.addListener(() => notified++);
    final first = service.translateMarkdown(
      markdown: 'Hello world. This is a translation test.',
      settings: TranslationSettings(provider: TranslationProvider.offline),
      cancelToken: token1,
    );
    for (var i = 0; i < 100 && engine.started.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    await engine.started.first.future;
    expect(engine.calls, 1);

    token1.cancel();
    expect(notified, 1);
    final token2 = TranslationCancelToken();
    final second = service.translateMarkdown(
      markdown: 'Hello world. This is a translation test.',
      settings: TranslationSettings(provider: TranslationProvider.offline),
      cancelToken: token2,
    );
    // 不等待第一个旧任务，新请求应直接调用引擎（旧任务已不在 inFlight 表里）。
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(engine.calls, 2);
    engine.gates[1].complete();
    expect(await second, contains('译：'));
    engine.gates[0].complete();
    await expectLater(first, throwsA(isA<TranslationException>()));
    token1.cancel();
    expect(notified, 1);
    service.dispose();
    await temp.delete(recursive: true);
  });
}
