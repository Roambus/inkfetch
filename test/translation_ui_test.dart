import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/discovery.dart';
import 'package:inkfetch/core/github_release.dart';
import 'package:inkfetch/core/kv_store.dart';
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
    for (final e in values.entries)
      if (prefix == null || e.key.startsWith(prefix)) e.key: e.value,
  };
}

class _FakeEngine implements TranslationEngine {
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

class _ThrowingEngine implements TranslationEngine {
  @override
  String get displayName => 'offline';

  @override
  Future<List<String>> translate(
    List<String> texts, {
    String sourceLang = 'auto',
    String targetLang = 'zh',
  }) async {
    throw const TranslationException('离线英译中模型尚未下载，请到设置中下载模型');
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
- Avoid translating code blocks, URLs and proper nouns in project descriptions.
- Translate comments inside code blocks without changing executable code.
- Support offline English to Chinese translation with an on-demand model pack.
- Support DeepL, Google, Azure, Baidu, Tencent, Aliyun, Youdao and LibreTranslate.
- Keep API keys stored locally and never fall back to another translation source.
- Show clear error messages when a translation request fails or times out.
- Keep the preview collapsed by default for both README and release notes.
''';

TranslationController _controller(
  _MemoryStore store, {
  required TranslationEngine Function() engine,
  TranslationProvider provider = TranslationProvider.openai,
}) {
  final service = TranslationService(
    store: store,
    cache: TranslationCache(store: store),
    apiEngineFactory: (_) => engine(),
  );
  final controller = TranslationController(store: store, service: service)
    ..loaded = true
    ..settings = TranslationSettings(
      provider: provider,
      openaiBaseUrl: 'https://example.com/v1',
      openaiApiKey: 'key',
      openaiModel: 'model',
    );
  return controller;
}

void main() {
  testWidgets('英文 README 与版本说明显示翻译，切换版本后内容同步且保留原文能力', (tester) async {
    tester.view.physicalSize = const Size(1000, 1100);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final store = _MemoryStore();
    final engine = _FakeEngine();
    final translation = _controller(store, engine: () => engine);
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

    final readmeTranslate = find.byKey(
      const ValueKey('doc-translate-readme:o/r'),
    );
    final releaseTranslate = find.byKey(
      const ValueKey('doc-translate-release:o/r@v1.0.0'),
    );
    // 两个卡片都默认折叠并显示翻译按钮；旧的项目说明 GitHub 跳转按钮已移除。
    await tester.scrollUntilVisible(
      releaseTranslate,
      240,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    expect(readmeTranslate, findsOneWidget);
    expect(releaseTranslate, findsOneWidget);
    expect(find.byKey(const ValueKey('doc-expand-readme:o/r')), findsOneWidget);
    expect(
      find.byKey(const ValueKey('doc-expand-release:o/r@v1.0.0')),
      findsOneWidget,
    );
    // 未翻译时不存在 GitHub「查看原文」跳转按钮。
    expect(find.text('在 GitHub 查看原文'), findsNothing);
    expect(find.textContaining('Hello', findRichText: true), findsNothing);
    expect(find.textContaining('What\'s Changed', findRichText: true), findsOneWidget);

    // 翻译 README。
    await tester.ensureVisible(readmeTranslate);
    await tester.tap(readmeTranslate);
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('doc-translate-readme:o/r')),
        matching: find.text('查看原文'),
      ),
      findsOneWidget,
    );
    expect(find.textContaining('InkFetch Guide', findRichText: true), findsNothing);
    expect(find.textContaining('译', findRichText: true), findsWidgets);
    expect(engine.calls, isNotEmpty);

    // 查看原文 → 再切回译文使用缓存，不重复调用引擎。
    final callsAfterFirst = engine.calls.length;
    await tester.tap(readmeTranslate);
    await tester.pumpAndSettle();
    expect(find.textContaining('InkFetch Guide', findRichText: true), findsOneWidget);
    expect(
      find.descendant(of: readmeTranslate, matching: find.text('翻译')),
      findsOneWidget,
    );
    await tester.tap(readmeTranslate);
    await tester.pumpAndSettle();
    expect(engine.calls.length, callsAfterFirst);

    // 翻译版本说明。
    await tester.ensureVisible(releaseTranslate);
    await tester.tap(releaseTranslate);
    await tester.pumpAndSettle();
    expect(
      find.textContaining('What\'s Changed', findRichText: true),
      findsNothing,
    );
    expect(
      find.descendant(of: releaseTranslate, matching: find.text('查看原文')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('中文说明不显示翻译按钮', (tester) async {
    tester.view.physicalSize = const Size(900, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final store = _MemoryStore();
    final translation = _controller(store, engine: _FakeEngine.new);
    final app = AppController(translation: translation)
      ..initialized = true
      ..repositoryDetail = const RepositoryDiscovery(
        repository: _repo,
        readme: '# 中文项目\n\n这是一段中文项目说明，不需要翻译。',
        readmePath: 'README.md',
      );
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
    expect(
      find.byKey(const ValueKey('doc-translate-readme:o/r')),
      findsNothing,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('翻译失败保留原文并显示重试', (tester) async {
    tester.view.physicalSize = const Size(900, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final store = _MemoryStore();
    final failing = _controller(store, engine: _ThrowingEngine.new);
    final app = AppController(translation: failing)
      ..initialized = true
      ..repositoryDetail = const RepositoryDiscovery(
        repository: _repo,
        readme: '# English Readme\n\nThis English text should be translated.',
        readmePath: 'README.md',
      );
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
    final translate = find.byKey(
      const ValueKey('doc-translate-readme:o/r'),
    );
    expect(translate, findsOneWidget);
    await tester.ensureVisible(translate);
    await tester.tap(translate);
    await tester.pumpAndSettle();
    expect(
      find.textContaining('离线英译中模型尚未下载'),
      findsOneWidget,
    );
    expect(find.text('重试'), findsOneWidget);
    // 原文仍在，且按钮没有变成「查看原文」。
    expect(
      find.textContaining('English Readme', findRichText: true),
      findsOneWidget,
    );
    expect(
      find.descendant(of: translate, matching: find.text('翻译')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: translate, matching: find.text('查看原文')),
      findsNothing,
    );
    expect(tester.takeException(), isNull);
  });
}
