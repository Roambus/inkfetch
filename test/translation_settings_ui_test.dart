import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/kv_store.dart';
import 'package:inkfetch/core/translate/translation_cache.dart';
import 'package:inkfetch/core/translate/translation_engine.dart';
import 'package:inkfetch/core/translate/translation_service.dart';
import 'package:inkfetch/core/translate/translation_settings.dart';
import 'package:inkfetch/state/translation_controller.dart';
import 'package:inkfetch/ui/translation_settings_card.dart';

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
  @override
  String get displayName => 'fake';

  @override
  Future<List<String>> translate(
    List<String> texts, {
    String sourceLang = 'auto',
    String targetLang = 'zh',
  }) async => [for (final _ in texts) '你好，世界！'];

  @override
  Future<void> dispose() async {}
}

void main() {
  testWidgets('设置页选择翻译源、填写密钥、保存并测试，密钥写入本地存储', (tester) async {
    tester.view.physicalSize = const Size(900, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final store = _MemoryStore();
    final service = TranslationService(
      store: store,
      cache: TranslationCache(store: store),
      apiEngineFactory: (_) => _FakeEngine(),
    );
    final controller = TranslationController(
      store: store,
      service: service,
      mobileOverride: false,
    )
      ..loaded = true
      ..settings = TranslationSettings();
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(useMaterial3: true),
        home: Scaffold(
          body: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: TranslationSettingsCard(controller: controller),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('翻译'), findsOneWidget);
    // 默认是免密钥的内置公共翻译，不再展示离线模型下载；桌面端切到离线
    // 翻译时才显示模型下载入口。
    expect(find.text('内置公共翻译（免密钥）'), findsWidgets);
    expect(find.text('下载离线模型'), findsNothing);
    expect(find.byKey(const ValueKey('translation-save-test')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('translation-provider')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('离线翻译（Hy-MT3-1.8B）').last);
    await tester.pumpAndSettle();
    expect(find.text('下载离线模型'), findsOneWidget);

    // 切到 OpenAI 兼容接口。
    await tester.tap(find.byKey(const ValueKey('translation-provider')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('OpenAI 兼容接口').last);
    await tester.pumpAndSettle();
    final keyField = find.byKey(
      const ValueKey('translation-field-openaiApiKey-0'),
    );
    expect(keyField, findsOneWidget);

    await tester.enterText(keyField, 'sk-test');
    await tester.tap(find.byKey(const ValueKey('translation-save-test')));
    await tester.pumpAndSettle();

    expect(find.textContaining('配置可用，测试译文：你好，世界！'), findsOneWidget);
    expect(controller.settings.provider, TranslationProvider.openai);
    expect(controller.settings.openaiApiKey, 'sk-test');
    final saved = await TranslationSettingsStore(store: store).load();
    expect(saved.provider, TranslationProvider.openai);
    expect(saved.openaiApiKey, 'sk-test');
  });

  testWidgets('术语表对话框保存后关闭并按条数更新，保存设置后写入存储', (tester) async {
    tester.view.physicalSize = const Size(900, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final store = _MemoryStore();
    final service = TranslationService(
      store: store,
      cache: TranslationCache(store: store),
      apiEngineFactory: (_) => _FakeEngine(),
    );
    final controller = TranslationController(
      store: store,
      service: service,
      mobileOverride: false,
    )
      ..loaded = true
      ..settings = TranslationSettings();
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(useMaterial3: true),
        home: Scaffold(
          body: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: TranslationSettingsCard(controller: controller),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('术语表：未设置'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('translation-glossary-edit')));
    await tester.pumpAndSettle();
    expect(find.text('保存术语'), findsOneWidget);
    await tester.enterText(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(TextField),
      ),
      'InkFetch=墨取\nGitHub=GitHub',
    );
    await tester.tap(find.text('保存术语'));
    await tester.pumpAndSettle();

    expect(find.text('保存术语'), findsNothing);
    expect(find.text('术语表：已设置 2 条'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('translation-save')));
    await tester.pumpAndSettle();
    final saved = await TranslationSettingsStore(store: store).load();
    expect(saved.glossary, 'InkFetch=墨取\nGitHub=GitHub');
  });

  testWidgets('翻译 API 字段缺失时测试按钮给出校验提示且不保存', (tester) async {
    tester.view.physicalSize = const Size(900, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final store = _MemoryStore();
    final service = TranslationService(
      store: store,
      cache: TranslationCache(store: store),
      apiEngineFactory: (_) => _FakeEngine(),
    );
    final controller = TranslationController(
      store: store,
      service: service,
      mobileOverride: false,
    )
      ..loaded = true
      ..settings = TranslationSettings();
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(useMaterial3: true),
        home: Scaffold(
          body: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: TranslationSettingsCard(controller: controller),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('translation-provider')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('DeepL').last);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('translation-save-test')));
    await tester.pumpAndSettle();
    expect(find.text('请填写 DeepL Auth Key'), findsWidgets);
    expect(controller.settings.provider, TranslationProvider.publicWeb);
    expect(await store.read(TranslationSettingsStore.storageKey), isNull);
  });
}
