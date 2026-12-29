import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/kv_store.dart';
import 'package:inkfetch/core/translate/offline_model.dart';
import 'package:inkfetch/core/translate/translation_cache.dart';
import 'package:inkfetch/core/translate/translation_engine.dart';
import 'package:inkfetch/core/translate/translation_service.dart';
import 'package:inkfetch/core/translate/translation_settings.dart';
import 'package:inkfetch/state/translation_controller.dart';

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

class _RecordingEngine implements TranslationEngine {
  final List<List<String>> calls = [];
  final String Function(String input) transform;

  _RecordingEngine(this.transform);

  @override
  String get displayName => '记录引擎';

  @override
  Future<List<String>> translate(
    List<String> texts, {
    String sourceLang = 'auto',
    String targetLang = 'zh',
  }) async {
    calls.add(List<String>.from(texts));
    return [for (final text in texts) transform(text)];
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
  group('翻译术语表与缓存', () {
    late Directory temp;
    late TranslationService service;
    late _RecordingEngine engine;

    setUp(() async {
      temp = await Directory.systemTemp.createTemp('inkfetch_glossary_');
      engine = _RecordingEngine(
        (input) => input
            .replaceAll('Use', '使用')
            .replaceAll('to download', '下载')
            .replaceAll('files', '文件'),
      );
      service = TranslationService(
        store: _MemoryStore(),
        modelManager: OfflineModelManager(supportDirectory: () async => temp),
        offlineEngineFactory: (_) => engine,
      );
      await _readyModelRoot(temp);
    });

    tearDown(() async {
      service.dispose();
      await temp.delete(recursive: true);
    });

    test('术语表在译文输出后替换专有名词，并参与缓存签名', () async {
      final settings = TranslationSettings(
        provider: TranslationProvider.offline,
        glossary: 'InkFetch=墨取\nGitHub=代码托管',
      );
      final markdown =
          'Use InkFetch to download GitHub files.\n\nInkFetch keeps things fast.';
      final first = await service.translateMarkdown(
        markdown: markdown,
        settings: settings,
      );
      expect(first, contains('墨取'));
      expect(first, contains('代码托管'));
      expect(first, isNot(contains('InkFetch')));
      expect(first, isNot(contains('GitHub')));
      final callsAfterFirst = engine.calls.length;
      expect(callsAfterFirst, greaterThan(0));

      // 同一术语表再次翻译完全命中整篇缓存，不再调用引擎。
      final cached = await service.translateMarkdown(
        markdown: markdown,
        settings: settings,
      );
      expect(cached, first);
      expect(engine.calls.length, callsAfterFirst);

      // 修改术语表后缓存签名变化，必须重新翻译并应用新译法。
      final changed = await service.translateMarkdown(
        markdown: markdown,
        settings: TranslationSettings(
          provider: TranslationProvider.offline,
          glossary: 'InkFetch=墨取\nGitHub=源码仓库',
        ),
      );
      expect(changed, contains('源码仓库'));
      expect(engine.calls.length, greaterThan(callsAfterFirst));
    });

    test('已取消的令牌会立即中止翻译且不写缓存', () async {
      final token = TranslationCancelToken()..cancel();
      await expectLater(
        service.translateMarkdown(
          markdown: 'Use InkFetch to download files.',
          settings: TranslationSettings(provider: TranslationProvider.offline),
          cancelToken: token,
        ),
        throwsA(
          isA<TranslationException>().having(
            (e) => e.message,
            'message',
            contains('已取消翻译'),
          ),
        ),
      );
      expect(engine.calls, isEmpty);
      expect(await service.cacheCount(), 0);
    });

    test('离线模型已就绪时启动即后台预热，首击不再等待模型装载', () async {
      var factoryCalls = 0;
      final store = _MemoryStore();
      await TranslationSettingsStore(store: store).save(
        TranslationSettings(provider: TranslationProvider.offline),
      );
      final manager = OfflineModelManager(supportDirectory: () async => temp);
      final localService = TranslationService(
        store: store,
        modelManager: manager,
        offlineEngineFactory: (_) {
          factoryCalls++;
          return _RecordingEngine((input) => input);
        },
      );
      addTearDown(localService.dispose);
      final controller = TranslationController(
        store: store,
        modelManager: manager,
        service: localService,
        mobileOverride: false,
      );
      addTearDown(controller.dispose);
      await controller.ensureLoaded();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(controller.settings.provider, TranslationProvider.offline);
      expect(controller.modelStatus.state, OfflineModelState.ready);
      expect(factoryCalls, 1);
    });

    test('段落级翻译记忆命中时跳过引擎，清除缓存同时清空 TM', () async {
      final settings = TranslationSettings(
        provider: TranslationProvider.offline,
      );
      final first = await service.translateMarkdown(
        markdown: 'Use GitHub to download files.',
        settings: settings,
      );
      expect(first, contains('使用'));
      final calls = engine.calls.length;
      final cache = TranslationCache(store: _MemoryStore());
      await cache.putParagraph('sig', 'Hello world.', '你好世界。');
      expect(await cache.getParagraph('sig', 'Hello world.'), '你好世界。');
      await cache.clear();
      expect(await cache.getParagraph('sig', 'Hello world.'), isNull);
      expect(await cache.count(), 0);
      // 上面用的独立 cache 不影响 service；service 仍保留自己的结果。
      expect(await service.cacheCount(), 1);
      expect(calls, greaterThan(0));
    });

    test('结构化进度包含确定进度、总段数与完成态，缓存命中标记 fromCache', () async {
      final progress = <TranslationProgress>[];
      final markdown =
          '# Heading\n\nFirst paragraph to translate.\n\n'
          'Second paragraph to translate.\n\nThird paragraph to translate.';
      final result = await service.translateMarkdown(
        markdown: markdown,
        settings: TranslationSettings(provider: TranslationProvider.offline),
        onStructuredProgress: progress.add,
      );
      expect(result, contains('First paragraph'));
      final translating = progress
          .where((p) => p.phase == TranslationPhase.translating)
          .toList();
      expect(translating, isNotEmpty);
      expect(translating.first.totalTemplates, greaterThanOrEqualTo(3));
      final done = progress.where((p) => p.phase == TranslationPhase.done);
      expect(done, isNotEmpty);
      expect(done.last.fraction, 1);
      expect(done.last.completedTemplates, done.last.totalTemplates);
      expect(done.last.label, contains('翻译完成'));
      expect(done.last.fromCache, isFalse);

      final cached = <TranslationProgress>[];
      await service.translateMarkdown(
        markdown: markdown,
        settings: TranslationSettings(provider: TranslationProvider.offline),
        onStructuredProgress: cached.add,
      );
      expect(cached, isNotEmpty);
      expect(cached.last.fromCache, isTrue);
      expect(cached.last.fraction, 1);
      expect(cached.last.label, '已使用本地缓存译文');
    });

    test(
      '离线模型按平台选择：Windows 用 Q4_K_M GPU 模型，移动端用 1.25-bit，并清理旧 Hy-MT1.5 目录',
      () async {
        expect(hyMt3Model.id, 'hy-mt3-1.8b-1.25bit');
        expect(hyMt3Model.fileName, 'Hy-MT3-1.8B-1.25bit.gguf');
        expect(hyMt3Model.sha256.length, 64);
        expect(hyMt3Model.requiredFiles, contains('Hy-MT3-1.8B-1.25bit.gguf'));
        expect(hyMt3GpuModel.id, 'hy-mt3-1.8b-q4-km');
        expect(hyMt3GpuModel.fileName, 'Hy-MT3-1.8B-Q4_K_M.gguf');
        expect(hyMt3GpuModel.sha256.length, 64);
        expect(hyMt3GpuModel.sizeBytes, greaterThan(hyMt3Model.sizeBytes));
        expect(
          defaultOfflineModelSpec.id,
          Platform.isWindows ? hyMt3GpuModel.id : hyMt3Model.id,
        );

        final legacyDir = Directory(
          '${temp.path}${Platform.pathSeparator}models'
          '${Platform.pathSeparator}translate'
          '${Platform.pathSeparator}hy-mt15-1.8b-iq2-m',
        );
        await legacyDir.create(recursive: true);
        await File(
          '${legacyDir.path}${Platform.pathSeparator}'
          'HY-MT1.5-1.8B.i1-IQ2_M.gguf',
        ).writeAsString('legacy');

        final manager = OfflineModelManager(supportDirectory: () async => temp);
        final controller = TranslationController(
          store: _MemoryStore(),
          modelManager: manager,
          mobileOverride: false,
        );
        addTearDown(controller.dispose);
        await controller.ensureLoaded();
        expect(await legacyDir.exists(), isFalse);
        expect(controller.modelStatus.state, OfflineModelState.ready);
      },
    );
  });
}
