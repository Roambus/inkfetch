import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:inkfetch/core/kv_store.dart';
import 'package:inkfetch/core/translate/language_detect.dart';
import 'package:inkfetch/core/translate/markdown_translator.dart';
import 'package:inkfetch/core/translate/offline_model.dart';
import 'package:inkfetch/core/translate/opus_tokenizer.dart';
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

String _fakeTranslatePreservingTokens(String input) {
  return input.replaceAllMapped(RegExp(r'[A-Za-z]+'), (match) {
    final word = match.group(0)!;
    if (RegExp(r'^INKP[A-Z]+X$').hasMatch(word)) return word;
    return '译';
  });
}

class _FakeEngine implements TranslationEngine {
  final List<List<String>> calls = [];
  final List<String> sourceLangs = [];
  String prefix = '';

  @override
  String get displayName => 'fake';

  @override
  Future<List<String>> translate(
    List<String> texts, {
    String sourceLang = 'auto',
    String targetLang = 'zh',
  }) async {
    calls.add(List<String>.from(texts));
    sourceLangs.add(sourceLang);
    return [
      for (final text in texts) '$prefix${_fakeTranslatePreservingTokens(text)}',
    ];
  }

  @override
  Future<void> dispose() async {}
}

class _GatedEngine implements TranslationEngine {
  final Future<void> gate;
  final Completer<void> started;
  final List<List<String>> calls = [];
  bool _gated = true;

  _GatedEngine(this.gate, this.started);

  @override
  String get displayName => 'gated';

  @override
  Future<List<String>> translate(
    List<String> texts, {
    String sourceLang = 'auto',
    String targetLang = 'zh',
  }) async {
    calls.add(List<String>.from(texts));
    if (_gated) {
      _gated = false;
      started.complete();
      await gate;
    }
    return [
      for (final text in texts) _fakeTranslatePreservingTokens(text),
    ];
  }

  @override
  Future<void> dispose() async {}
}

void main() {
  group('语言判断', () {
    test('中文说明即使含英文代码块也不触发翻译', () {
      const text = '''
# 墨取

这是一个用于下载 GitHub 文件的工具。

```bash
flutter build windows --release
curl https://example.com/download
```
''';
      expect(needsChineseTranslation(text), isFalse);
      expect(looksLikeChinese(text), isTrue);
    });

    test('英文说明需要翻译，日文不因含汉字被误判为中文', () {
      expect(
        needsChineseTranslation('# InkFetch\n\nDownload GitHub releases fast.'),
        isTrue,
      );
      expect(
        needsChineseTranslation('これは日本語で書かれたプロジェクトの説明です。'),
        isTrue,
      );
      expect(needsChineseTranslation('12345 !!! https://example.com'), isFalse);
      expect(isLikelyEnglish('Hello world, this is an English README.'), isTrue);
      expect(isLikelyEnglish('これは日本語の説明です。'), isFalse);
    });
  });

  group('Markdown 翻译', () {
    test('跳过代码、URL 与专有名词，只翻译正文和代码注释', () async {
      const source = '''
# Getting Started

Use `flutter run --release` with GitHub and v1.2.3 on pubspec.yaml.

Read the [Flutter guide](https://docs.flutter.dev) now.

```dart
// Start the local server
final url = 'http://localhost'; // Load the config
/* Block comment
 * second line */
print(url); // Print result
```

```python
# Prepare environment
value = 1  # Set value
```
''';
      final seen = <String>[];
      final output = await translateMarkdownDocument(source, (texts) async {
        seen.addAll(texts);
        return texts.map(_fakeTranslatePreservingTokens).toList();
      });

      // 代码、行内代码、URL 原样保留。
      expect(output, contains('`flutter run --release`'));
      expect(output, contains("final url = 'http://localhost';"));
      expect(output, contains('print(url);'));
      expect(output, contains('(https://docs.flutter.dev)'));
      // 专有名词通过占位符恢复。
      expect(output, contains('GitHub'));
      expect(output, contains('v1.2.3'));
      expect(output, contains('pubspec.yaml'));
      expect(output, contains('Flutter'));
      // 正文被翻译。
      expect(output, contains('# 译 译'));
      expect(output, isNot(contains('Getting Started')));
      // 代码注释被翻译，注释符号和代码结构保持。
      expect(output, contains('// 译 译 译 译'));
      expect(output, contains('// 译 译 译'));
      expect(output, contains('/* 译 译'));
      expect(output, contains('* 译 译'));
      expect(output, contains('*/'));
      expect(output, contains('// 译 译'));
      expect(output, contains('# 译 译'));
      expect(output, contains('value = 1  # 译 译'));
      expect(output, isNot(contains('Start the local server')));
      expect(output, isNot(contains('Print result')));
      expect(output, isNot(contains('Prepare environment')));
      // 发往翻译引擎的文本不包含代码本身。
      final joined = seen.join('\n');
      expect(joined, isNot(contains('flutter run')));
      expect(joined, isNot(contains('localhost')));
      expect(joined, isNot(contains('print(url)')));
    });

    test('占位符被引擎破坏时退化为逐段翻译，仍不破坏链接结构', () async {
      const source =
          'Read the [Flutter guide](https://docs.flutter.dev) now and keep `code` intact.';
      final calls = <List<String>>[];
      final output = await translateMarkdownDocument(source, (texts) async {
        calls.add(List<String>.from(texts));
        if (calls.length == 1) {
          return texts.map((_) => 'broken translation').toList();
        }
        return texts.map(_fakeTranslatePreservingTokens).toList();
      });
      expect(calls, hasLength(2));
      expect(
        output,
        contains('[Flutter 译](https://docs.flutter.dev)'),
      );
      expect(output, contains('`code`'));
      expect(output, contains('译'));
      expect(output, isNot(contains('broken translation')));
    });

    test('HTML 注释、表格与图片不破坏结构', () async {
      const source = '''
<!-- Do not translate this comment -->
| Name | Description |
| --- | --- |
| Flutter | Build apps |
![Badge](https://example.com/badge.svg)
''';
      final seen = <String>[];
      final output = await translateMarkdownDocument(source, (texts) async {
        seen.addAll(texts);
        return texts.map(_fakeTranslatePreservingTokens).toList();
      });
      expect(output, contains('<!-- Do not translate this comment -->'));
      expect(seen.join('\n'), isNot(contains('Do not translate')));
      expect(output, contains('| Flutter | 译 译 |'));
      // 图片地址保持原样，alt 文本参与翻译。
      expect(
        output,
        contains('![译](https://example.com/badge.svg)'),
      );
    });

    test('软换行的同一段落合并后再翻译', () async {
      const source = '''
This paragraph is wrapped
across two source lines.

Another paragraph.
''';
      final seen = <String>[];
      final output = await translateMarkdownDocument(source, (texts) async {
        seen.addAll(texts);
        return texts.map(_fakeTranslatePreservingTokens).toList();
      });
      expect(
        seen,
        contains('This paragraph is wrapped across two source lines.'),
      );
      final nonEmpty = output
          .split('\n')
          .where((line) => line.trim().isNotEmpty)
          .toList();
      expect(nonEmpty, hasLength(2));
    });
  });

  group('OPUS 分词器', () {
    test('读取 tokenizer.json，编码带目标语言前缀并可解码', () {
      final json = jsonEncode({
        'model': {
          'type': 'unigram',
          'unk_id': 1,
          'vocab': [
            ['</s>', 0.0],
            ['<unk>', 0.0],
            ['<pad>', 0.0],
            ['>>cmn_Hans<<', 0.0],
            ['▁Hello', -1.0],
            ['▁world', -1.0],
            ['▁', -3.0],
            ['H', -5.0],
            ['e', -5.0],
          ],
        },
        'added_tokens': [
          {'id': 0, 'content': '</s>', 'special': true},
          {'id': 1, 'content': '<unk>', 'special': true},
          {'id': 2, 'content': '<pad>', 'special': true},
        ],
      });
      final tokenizer = OpusTokenizer.fromJsonString(json);
      expect(tokenizer.targetTokenId, 3);
      expect(tokenizer.decoderStartId, 2);
      expect(tokenizer.eosId, 0);
      expect(tokenizer.encode('Hello world'), [3, 4, 5, 0]);
      expect(tokenizer.decode([4, 5, 0]), 'Hello world');
      // 未知字符仍能编码，不会抛异常。
      expect(tokenizer.encode('Hello world xyz'), isNotEmpty);
    });

    test('解码清理中文与标点之间的多余空格并规范标点', () {
      final json = jsonEncode({
        'model': {
          'type': 'unigram',
          'unk_id': 1,
          'vocab': [
            ['</s>', 0.0],
            ['<unk>', 0.0],
            ['<pad>', 0.0],
            ['▁运行', -1.0],
            ['此命令', -1.0],
            ['▁以安装软件包', -1.0],
            ['▁。', -1.0],
            ['▁,', -1.0],
            ['▁你', -1.0],
            ['好', -1.0],
          ],
        },
        'added_tokens': [
          {'id': 0, 'content': '</s>', 'special': true},
          {'id': 1, 'content': '<unk>', 'special': true},
          {'id': 2, 'content': '<pad>', 'special': true},
        ],
      });
      final tokenizer = OpusTokenizer.fromJsonString(json);
      expect(tokenizer.decode([3, 4, 5, 6, 0]), '运行此命令以安装软件包。');
      expect(tokenizer.decode([8, 9, 7, 10, 0]), '你好，');
    });
  });

  group('翻译设置与缓存', () {
    test('设置 JSON 往返、校验与本地存储', () async {
      final store = _MemoryStore();
      final settingsStore = TranslationSettingsStore(store: store);
      final settings = TranslationSettings(
        provider: TranslationProvider.google,
        googleKey: 'secret',
        openaiModel: 'deepseek-chat',
      );
      await settingsStore.save(settings);
      final loaded = await settingsStore.load();
      expect(loaded.provider, TranslationProvider.google);
      expect(loaded.googleKey, 'secret');
      expect(loaded.openaiModel, 'deepseek-chat');
      expect(loaded.validationError(), isNull);

      final missing = TranslationSettings(
        provider: TranslationProvider.baidu,
        baiduAppId: 'id',
      );
      expect(missing.validationError(), contains('密钥'));
      final azure = TranslationSettings(
        provider: TranslationProvider.azure,
        azureKey: 'k',
      );
      expect(azure.validationError(), isNull);
      expect(
        TranslationSettings(provider: TranslationProvider.openai)
            .validationError(),
        isNotNull,
      );
      expect(
        TranslationSettings(provider: TranslationProvider.offline)
            .validationError(),
        isNull,
      );
    });

    test('缓存按 LRU 淘汰旧条目并可清空', () async {
      final store = _MemoryStore();
      final cache = TranslationCache(store: store, maxEntries: 2);
      await cache.put('a', 'A');
      await cache.put('b', 'B');
      expect(await cache.get('a'), 'A');
      await cache.put('c', 'C');
      expect(await cache.get('b'), isNull);
      expect(await cache.get('a'), 'A');
      expect(await cache.get('c'), 'C');
      await cache.clear();
      expect(await cache.get('a'), isNull);
    });
  });

  group('离线模型管理与翻译服务', () {
    late Directory temp;
    late HttpServer server;
    late Uint8List zipBytes;
    late OfflineModelSpec spec;

    setUp(() async {
      temp = await Directory.systemTemp.createTemp('inkfetch_translate_test_');
      final archive = Archive();
      void add(String name, String content) {
        final bytes = utf8.encode(content);
        archive.addFile(ArchiveFile(name, bytes.length, bytes));
      }

      add('tokenizer.json', '{}');
      add('encoder_model_quantized.onnx', 'encoder-placeholder');
      add('decoder_model_quantized.onnx', 'decoder-placeholder');
      zipBytes = Uint8List.fromList(ZipEncoder().encode(archive));
      final digest = sha256.convert(zipBytes).toString();
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        request.response.statusCode = 200;
        request.response.headers.contentLength = zipBytes.length;
        request.response.add(zipBytes);
        await request.response.close();
      });
      spec = OfflineModelSpec(
        id: 'test-model',
        displayName: '测试模型',
        fileName: 'test-model.zip',
        downloadUrl: 'http://127.0.0.1:${server.port}/test-model.zip',
        sha256: digest,
        sizeBytes: zipBytes.length,
        requiredFiles: const [
          'encoder_model_quantized.onnx',
          'decoder_model_quantized.onnx',
          'tokenizer.json',
        ],
      );
    });

    tearDown(() async {
      await server.close(force: true);
      if (await temp.exists()) await temp.delete(recursive: true);
    });

    test('模型包下载、SHA-256 校验、解压与就绪判断', () async {
      final manager = OfflineModelManager(
        spec: spec,
        client: http.Client(),
        supportDirectory: () async => temp,
      );
      expect(await manager.isReady(), isFalse);
      final statuses = <OfflineModelState>[];
      await manager.download(
        onStatus: (status) => statuses.add(status.state),
      );
      expect(await manager.isReady(), isTrue);
      expect(statuses, contains(OfflineModelState.verifying));
      expect(statuses, contains(OfflineModelState.extracting));
      expect(statuses.last, OfflineModelState.ready);
      final dir = await manager.modelDirectoryPath();
      expect(
        await File('$dir${Platform.pathSeparator}tokenizer.json').exists(),
        isTrue,
      );
      await manager.delete();
      expect(await manager.isReady(), isFalse);
    });

    test('支持 Range 的下载源会走探测与分片下载', () async {
      final rangeServer = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      addTearDown(() => rangeServer.close(force: true));
      final requestedRanges = <String>[];
      rangeServer.listen((request) async {
        final rangeHeader = request.headers.value(HttpHeaders.rangeHeader);
        if (rangeHeader != null) requestedRanges.add(rangeHeader);
        var start = 0;
        var end = zipBytes.length - 1;
        final match = RegExp(
          r'^bytes=(\d+)-(\d*)',
        ).firstMatch(rangeHeader ?? '');
        if (match != null) {
          start = int.parse(match.group(1)!);
          final rawEnd = match.group(2) ?? '';
          if (rawEnd.isNotEmpty) {
            end = int.parse(rawEnd).clamp(start, zipBytes.length - 1);
          }
          request.response.statusCode = HttpStatus.partialContent;
          request.response.headers.set(
            HttpHeaders.contentRangeHeader,
            'bytes $start-$end/${zipBytes.length}',
          );
        }
        request.response.headers.contentLength = end - start + 1;
        request.response.add(zipBytes.sublist(start, end + 1));
        await request.response.close();
      });
      final rangeSpec = OfflineModelSpec(
        id: 'range-model',
        displayName: '分片模型',
        fileName: 'range-model.zip',
        downloadUrl: 'http://127.0.0.1:${rangeServer.port}/range-model.zip',
        sha256: spec.sha256,
        sizeBytes: zipBytes.length,
        requiredFiles: spec.requiredFiles,
      );
      final manager = OfflineModelManager(
        spec: rangeSpec,
        client: http.Client(),
        supportDirectory: () async => temp,
      );
      await manager.download();
      expect(await manager.isReady(), isTrue);
      expect(requestedRanges.length, greaterThanOrEqualTo(2));
      expect(
        requestedRanges.any(
          (range) => range == 'bytes=0-${zipBytes.length - 1}',
        ),
        isTrue,
      );
    });

    test('SHA-256 不匹配时删除文件并报错', () async {
      final badSpec = OfflineModelSpec(
        id: 'bad-model',
        displayName: '坏模型',
        fileName: 'bad.zip',
        downloadUrl: spec.downloadUrl,
        sha256: '0' * 64,
        sizeBytes: zipBytes.length,
        requiredFiles: spec.requiredFiles,
      );
      final manager = OfflineModelManager(
        spec: badSpec,
        client: http.Client(),
        supportDirectory: () async => temp,
      );
      await expectLater(
        manager.download(),
        throwsA(
          isA<TranslationException>().having(
            (e) => e.message,
            'message',
            contains('SHA-256'),
          ),
        ),
      );
      expect(await manager.isReady(), isFalse);
    });

    test('离线翻译走缓存，非英文提示切换 API，在线源不会回退', () async {
      final store = _MemoryStore();
      final manager = OfflineModelManager(
        spec: spec,
        client: http.Client(),
        supportDirectory: () async => temp,
      );
      await manager.download();
      final offlineEngine = _FakeEngine();
      var offlineCalls = 0;
      final service = TranslationService(
        store: store,
        modelManager: manager,
        offlineEngineFactory: (_) {
          offlineCalls++;
          return offlineEngine;
        },
      );
      addTearDown(service.dispose);
      final settings = TranslationSettings(provider: TranslationProvider.offline);
      final translated = await service.translateMarkdown(
        markdown: 'Hello world from InkFetch and GitHub.',
        settings: settings,
        discriminator: 'readme:o/r',
      );
      expect(translated, contains('InkFetch'));
      expect(translated, contains('GitHub'));
      expect(translated, isNot(contains('Hello world')));
      expect(offlineCalls, 1);
      expect(offlineEngine.sourceLangs, ['en']);

      // 第二次相同内容直接命中本地缓存，不再加载模型。
      final cached = await service.translateMarkdown(
        markdown: 'Hello world from InkFetch and GitHub.',
        settings: settings,
        discriminator: 'readme:o/r',
      );
      expect(cached, translated);
      expect(offlineCalls, 1);

      // 离线模型只支持英文。
      await expectLater(
        service.translateMarkdown(
          markdown: '这是一个日本語の説明です。',
          settings: settings,
          discriminator: 'readme:o/r2',
        ),
        throwsA(
          isA<TranslationException>().having(
            (e) => e.message,
            'message',
            contains('仅支持英文'),
          ),
        ),
      );

      // 在线配置缺失字段时不回退离线，直接提示。
      await expectLater(
        service.translateMarkdown(
          markdown: 'Another English README text.',
          settings: TranslationSettings(provider: TranslationProvider.google),
          discriminator: 'readme:o/r3',
        ),
        throwsA(
          isA<TranslationException>().having(
            (e) => e.message,
            'message',
            contains('Google API Key'),
          ),
        ),
      );

      // 固定选择在线源时使用 API 引擎并传入 auto 源语言。
      final onlineEngine = _FakeEngine()..prefix = '在线';
      final onlineService = TranslationService(
        store: _MemoryStore(),
        apiEngineFactory: (_) => onlineEngine,
      );
      addTearDown(onlineService.dispose);
      final online = await onlineService.translateMarkdown(
        markdown: 'Translate this release note text.',
        settings: TranslationSettings(
          provider: TranslationProvider.openai,
          openaiBaseUrl: 'https://example.com/v1',
          openaiApiKey: 'key',
        ),
        discriminator: 'release:o/r@v1',
      );
      expect(online, startsWith('在线'));
      expect(onlineEngine.sourceLangs, ['en']);
    });

    test('设置页测试连接会返回译文或明确错误', () async {
      final manager = OfflineModelManager(
        spec: spec,
        client: http.Client(),
        supportDirectory: () async => temp,
      );
      final engine = _FakeEngine()..prefix = '测试：';
      final service = TranslationService(
        store: _MemoryStore(),
        modelManager: manager,
        offlineEngineFactory: (_) => engine,
      );
      addTearDown(service.dispose);
      await expectLater(
        service.testConnection(
          TranslationSettings(provider: TranslationProvider.offline),
        ),
        throwsA(isA<TranslationException>()),
      );
      await manager.download();
      final result = await service.testConnection(
        TranslationSettings(provider: TranslationProvider.offline),
      );
      expect(result, startsWith('测试：'));
    });

    test('首次点击离线翻译自动下载模型，完成后继续翻译', () async {
      final store = _MemoryStore();
      final manager = OfflineModelManager(
        spec: spec,
        client: http.Client(),
        supportDirectory: () async => temp,
      );
      final engine = _FakeEngine()..prefix = '离线：';
      var factoryCalls = 0;
      final service = TranslationService(
        store: store,
        modelManager: manager,
        offlineEngineFactory: (_) {
          factoryCalls++;
          return engine;
        },
      );
      final controller =
          TranslationController(
                store: store,
                modelManager: manager,
                service: service,
              )
              ..loaded = true
              ..settings = TranslationSettings(
                provider: TranslationProvider.offline,
              );
      addTearDown(controller.dispose);
      expect(await manager.isReady(), isFalse);
      final messages = <String>[];
      final result = await controller.translateMarkdown(
        markdown: 'Hello world from InkFetch.',
        discriminator: 'readme:o/auto-download',
        onProgress: messages.add,
      );
      expect(result, startsWith('离线：'));
      expect(await manager.isReady(), isTrue);
      expect(factoryCalls, 1);
      expect(
        messages.any((message) => message.contains('下载') || message.contains('模型')),
        isTrue,
      );
    });

    test('分批翻译先回调已译部分，预取与点击共享同一任务', () async {
      final manager = OfflineModelManager(
        spec: spec,
        client: http.Client(),
        supportDirectory: () async => temp,
      );
      await manager.download();
      final gate = Completer<void>();
      final started = Completer<void>();
      final engine = _GatedEngine(gate.future, started);
      final service = TranslationService(
        store: _MemoryStore(),
        modelManager: manager,
        offlineEngineFactory: (_) => engine,
      );
      addTearDown(service.dispose);
      final settings = TranslationSettings(
        provider: TranslationProvider.offline,
      );
      const doc =
          '# Title One\n\nFirst paragraph here.\n\nSecond paragraph here.\n\n'
          'Third paragraph here.\n\nFourth paragraph here.\n\nFifth paragraph here.\n';
      // 模拟后台预取先启动，用户随后点击同一份说明。
      final prefetch = service.translateMarkdown(
        markdown: doc,
        settings: settings,
        discriminator: 'readme:o/partial',
      );
      await started.future;
      final partials = <String>[];
      final click = service.translateMarkdown(
        markdown: doc,
        settings: settings,
        discriminator: 'readme:o/partial',
        onPartial: partials.add,
      );
      gate.complete();
      final results = await Future.wait([prefetch, click]);
      expect(results[0], results[1]);
      expect(partials, isNotEmpty);
      // 首批译文已回调，尚未翻译的段落暂时保留原文。
      expect(partials.first, contains('Fourth paragraph here.'));
      expect(results.first, isNot(contains('Fourth paragraph here.')));
      expect(results.first, isNot(contains('Title One')));
      // 两路请求共享一次翻译任务：6 个模板按 3 + 3 分批，只调用两批。
      expect(engine.calls.length, 2);
    });
  });
}
