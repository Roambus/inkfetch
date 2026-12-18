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

class _CountingEngine implements TranslationEngine {
  final List<int> batchSizes = [];
  final List<int> batchChars = [];
  int totalChars = 0;

  @override
  String get displayName => '计数引擎';

  @override
  Future<List<String>> translate(
    List<String> texts, {
    String sourceLang = 'auto',
    String targetLang = 'zh',
  }) async {
    batchSizes.add(texts.length);
    final chars = texts.fold<int>(0, (sum, t) => sum + t.length);
    batchChars.add(chars);
    totalChars += chars;
    // 保留输入中的所有占位符（[INKPAX]）并给出译文标记。
    return [for (final text in texts) '译文：$text'];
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
  test('ComfyUI README 离线翻译批大小基准', () async {
    final readmePath = [
      '${Directory.systemTemp.path}${Platform.pathSeparator}comfyui_readme.md',
      r'C:\Users\Just\AppData\Local\Temp\comfyui_readme.md',
    ].firstWhere((p) => File(p).existsSync(), orElse: () => '');
    final markdown = readmePath.isEmpty
        ? List.generate(
            85,
            (i) => '## Section $i\n\nThis is paragraph number $i with enough words to translate.',
          ).join('\n\n')
        : File(readmePath).readAsStringSync();
    final temp = await Directory.systemTemp.createTemp('inkfetch_batch_bench_');
    await _readyModelRoot(temp);
    final engine = _CountingEngine();
    final service = TranslationService(
      store: _MemoryStore(),
      modelManager: OfflineModelManager(supportDirectory: () async => temp),
      offlineEngineFactory: (_) => engine,
    );
    final watch = Stopwatch()..start();
    final result = await service.translateMarkdown(
      markdown: markdown,
      settings: TranslationSettings(provider: TranslationProvider.offline),
    );
    watch.stop();
    expect(result.trim(), isNotEmpty);
    final calls = engine.batchSizes.length;
    final avgChars = calls == 0 ? 0 : engine.totalChars / calls;
    // ignore: avoid_print
    print(
      'BATCH_BENCH sourceChars=${markdown.length} calls=$calls '
      'avgCharsPerCall=${avgChars.toStringAsFixed(1)} totalEngineChars=${engine.totalChars} '
      'maxBatch=${engine.batchSizes.fold<int>(0, (a, b) => a > b ? a : b)} '
      'mockWallMs=${watch.elapsedMilliseconds} batches=${engine.batchSizes}',
    );
    service.dispose();
    await temp.delete(recursive: true);
  });
}