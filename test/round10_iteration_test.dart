import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/discovery.dart';
import 'package:inkfetch/core/github_release.dart';
import 'package:inkfetch/core/kv_store.dart';
import 'package:inkfetch/core/translate/markdown_translator.dart';
import 'package:inkfetch/core/translate/translation_cache.dart';
import 'package:inkfetch/core/translate/translation_engine.dart';
import 'package:inkfetch/core/translate/translation_service.dart';
import 'package:inkfetch/core/translate/translation_settings.dart';
import 'package:inkfetch/state/app_controller.dart';
import 'package:inkfetch/state/translation_controller.dart';
import 'package:inkfetch/ui/home_page.dart';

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
    for (final entry in values.entries)
      if (prefix == null || entry.key.startsWith(prefix))
        entry.key: entry.value,
  };
}

class _CountingEngine implements TranslationEngine {
  final List<List<String>> calls = [];

  @override
  String get displayName => 'fake';

  @override
  Future<List<String>> translate(
    List<String> texts, {
    String sourceLang = 'auto',
    String targetLang = 'zh',
  }) async {
    calls.add(List<String>.from(texts));
    return [
      for (final text in texts)
        text.replaceAllMapped(RegExp(r'[A-Za-z]+'), (match) {
          final word = match.group(0)!;
          if (RegExp(r'^INKP[A-Z]+X$').hasMatch(word)) return word;
          return '译';
        }),
    ];
  }

  @override
  Future<void> dispose() async {}
}

const _repo = GitHubRepository(
  owner: 'o',
  name: 'r',
  fullName: 'o/r',
  description: 'demo',
  defaultBranch: 'main',
  htmlUrl: 'https://github.com/o/r',
);

const _englishReadme = '''
# InkFetch Guide

This is an English README with enough text to need a preview.

- Download releases from GitHub
- Keep `flutter build windows` unchanged

```dart
// Show the main window
runApp(const InkFetchApp());
```

InkFetch keeps downloaded files resumable and verifies every completed transfer.

It supports multiple download sources, automatic retry, and clear progress states.

The project description card should stay collapsed until the reader expands it.

A long paragraph like this one makes sure the collapsed preview is shorter than
the full Markdown document, so the expand and collapse controls are available.

The translation button should only appear when the document is not Chinese.

Code blocks, inline code, URLs and proper nouns must remain unchanged after
translation, while comments inside code blocks may be translated safely.
''';

const _englishReleaseBody = '''
## What's Changed

- Improve download source probing and retry behavior for unstable networks.
- Keep the old release notes available after switching versions.
''';

void main() {
  testWidgets('折叠状态点击翻译直接流式翻译整篇，展开不重复请求也不退回原文', (tester) async {
    tester.view.physicalSize = const Size(1000, 1100);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final store = _MemoryStore();
    final engine = _CountingEngine();
    final service = TranslationService(
      store: store,
      cache: TranslationCache(store: store),
      apiEngineFactory: (_) => engine,
    );
    final translation = TranslationController(store: store, service: service)
      ..loaded = true
      ..settings = TranslationSettings(
        provider: TranslationProvider.openai,
        openaiBaseUrl: 'https://example.com/v1',
        openaiApiKey: 'key',
        openaiModel: 'model',
      );
    final release = GitHubRelease(
      tag: 'v1.0.0',
      name: 'v1.0.0',
      prerelease: false,
      body: _englishReleaseBody,
      assets: const [],
    );
    final discovery = RepositoryDiscovery(
      repository: _repo,
      readme: _englishReadme,
      readmePath: 'README.md',
      stable: release,
      releases: [release],
    );
    final app = AppController(translation: translation)
      ..initialized = true
      ..repositoryDetail = discovery;
    addTearDown(app.dispose);

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(useMaterial3: true),
        home: Scaffold(body: HomePage(controller: app)),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();

    final translate = find.byKey(const ValueKey('doc-translate-readme:o/r'));
    final expand = find.byKey(const ValueKey('doc-expand-readme:o/r'));
    await tester.ensureVisible(translate);
    await tester.tap(translate);
    await tester.pumpAndSettle();

    // 点击折叠卡片的「翻译」时，请求已经覆盖整篇 README，而不是只翻译开头
    // 620 字预览后再在展开时重新发起第二轮。
    final joined = engine.calls.expand((call) => call).join('\n');
    expect(joined, contains('Code blocks, inline code, URLs and proper nouns'));
    expect(joined, contains('translation, while comments inside code blocks'));

    final callsAfterTranslate = engine.calls.length;
    await tester.tap(translate);
    await tester.pumpAndSettle();
    expect(
      find.textContaining('InkFetch Guide', findRichText: true),
      findsOneWidget,
    );
    await tester.tap(translate);
    await tester.pumpAndSettle();

    // 展开直接复用同一份译文，不再启动第二轮翻译，也不退回英文原文。
    expect(expand, findsOneWidget);
    await tester.ensureVisible(expand);
    await tester.tap(expand);
    await tester.pumpAndSettle();
    expect(engine.calls.length, callsAfterTranslate);
    expect(find.textContaining('译', findRichText: true), findsWidgets);
    expect(
      find.textContaining('InkFetch Guide', findRichText: true),
      findsNothing,
    );
    expect(tester.takeException(), isNull);
  });

  test('首批仅完成 1 段时不显示按首批延迟外推的夸张剩余时间', () async {
    final paragraphs = [
      for (var i = 1; i <= 12; i++)
        'Paragraph $i explains a distinct feature of the project in detail.\n',
    ];
    final seen = <TranslationProgress>[];
    var calls = 0;
    await translateMarkdownDocument(
      paragraphs.join('\n'),
      (texts) async {
        calls++;
        // 模拟真实首批建连/引擎延迟：只翻 1 段却耗时 400ms，后续批次很快。
        await Future<void>.delayed(
          Duration(milliseconds: calls == 1 ? 400 : 20),
        );
        return [for (final text in texts) '译文：$text'];
      },
      onStructuredProgress: seen.add,
      firstBatchItems: 1,
      batchItems: 4,
    );
    final firstCompleted = seen.firstWhere(
      (progress) =>
          progress.phase == TranslationPhase.translating &&
          progress.completedTemplates == 1,
    );
    expect(firstCompleted.etaSeconds, isNull);
    expect(firstCompleted.label, isNot(contains('约剩')));
    for (final progress in seen) {
      if (progress.etaSeconds != null) {
        expect(progress.completedTemplates, greaterThanOrEqualTo(3));
        expect(
          progress.completedChars * 4,
          greaterThanOrEqualTo(progress.totalChars),
        );
      }
    }
  });
}
