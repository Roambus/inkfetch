import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/discovery.dart';
import 'package:inkfetch/core/kv_store.dart';
import 'package:inkfetch/core/translate/translation_cache.dart';
import 'package:inkfetch/core/translate/translation_engine.dart';
import 'package:inkfetch/core/translate/translation_service.dart';
import 'package:inkfetch/core/translate/translation_settings.dart';
import 'package:inkfetch/state/translation_controller.dart';
import 'package:inkfetch/ui/document_card.dart';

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

class _ControlledEngine implements TranslationEngine {
  final List<List<String>> calls = [];
  final List<Completer<void>> gates = [];
  int? failCall;
  bool holdAfterFirst = false;

  @override
  String get displayName => 'controlled';

  @override
  Future<List<String>> translate(
    List<String> texts, {
    String sourceLang = 'auto',
    String targetLang = 'zh',
  }) async {
    calls.add(List<String>.from(texts));
    final callNo = calls.length;
    if (holdAfterFirst && callNo >= 2) {
      final gate = Completer<void>();
      gates.add(gate);
      await gate.future;
    }
    if (failCall == callNo) {
      failCall = null;
      throw const TranslationException('模拟网络中断');
    }
    return [
      for (final text in texts) '中文${_markers(text)}${_placeholders(text)}',
    ];
  }

  void release() {
    holdAfterFirst = false;
    for (final gate in List<Completer<void>>.of(gates)) {
      if (!gate.isCompleted) gate.complete();
    }
    gates.clear();
  }

  @override
  Future<void> dispose() async {}
}

String _markers(String text) =>
    RegExp(r'[a-z]+marker\d*')
        .allMatches(text)
        .map((m) => m.group(0)!)
        .join(' ');

String _placeholders(String text) =>
    RegExp(r'\[INKP[A-Z]+X\]')
        .allMatches(text)
        .map((m) => m.group(0)!)
        .join(' ');

const _repo = GitHubRepository(
  owner: 'o',
  name: 'r',
  fullName: 'o/r',
  description: 'demo',
  defaultBranch: 'main',
  htmlUrl: 'https://github.com/o/r',
);

final String _longEnglishDoc = [
  'firstmarker explains the first feature of this project in enough detail to be useful.',
  for (var i = 1; i <= 7; i++)
    'middlemarker$i describes another feature that keeps download transfers '
        'resumable, stable and easy to observe across unstable networks and many mirrors.',
  'lastmarker summarizes the final feature that should appear only after the whole document finishes.',
].join('\n\n');

Future<void> _pumpUntil(
  WidgetTester tester,
  bool Function() condition, {
  int tries = 100,
}) async {
  for (var i = 0; i < tries && !condition(); i++) {
    await tester.pump(const Duration(milliseconds: 20));
  }
  expect(condition(), isTrue, reason: '等待异步翻译状态超时');
}

Future<_ControlledEngine> _pumpCard(
  WidgetTester tester, {
  required TranslationController translation,
  required _ControlledEngine engine,
}) async {
  tester.view.physicalSize = const Size(1000, 1200);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData(useMaterial3: true),
      home: Scaffold(
        body: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: MarkdownDocumentCard(
            title: '项目说明',
            markdown: _longEnglishDoc,
            repo: _repo,
            path: 'README.md',
            translation: translation,
            discriminator: 'readme:o/r',
            emptyText: '暂无说明',
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  return engine;
}

TranslationController _controller(
  _MemoryStore store,
  _ControlledEngine engine,
) {
  final service = TranslationService(
    store: store,
    cache: TranslationCache(store: store),
    apiEngineFactory: (_) => engine,
  );
  return TranslationController(store: store, service: service)
    ..loaded = true
    ..settings = TranslationSettings(
      provider: TranslationProvider.openai,
      openaiBaseUrl: 'https://example.com/v1',
      openaiApiKey: 'key',
      openaiModel: 'model',
    );
}

void main() {
  testWidgets('翻译中途取消保留部分译文，展开不自动重翻，点继续翻译可接着完成', (tester) async {
    final store = _MemoryStore();
    final engine = _ControlledEngine()..holdAfterFirst = true;
    final translation = _controller(store, engine);
    addTearDown(translation.dispose);
    await _pumpCard(tester, translation: translation, engine: engine);

    const translateKey = ValueKey('doc-translate-readme:o/r');
    const expandKey = ValueKey('doc-expand-readme:o/r');
    const cancelKey = ValueKey('doc-translate-cancel-readme:o/r');
    const continueKey = ValueKey('doc-translate-continue-readme:o/r');

    await tester.tap(find.byKey(translateKey));
    await _pumpUntil(
      tester,
      () =>
          engine.calls.length >= 2 &&
          find
              .textContaining('中文firstmarker', findRichText: true)
              .evaluate()
              .isNotEmpty,
    );
    expect(find.textContaining('取消', findRichText: true), findsWidgets);

    // 取消时保留已经返回的流式译文，并给出可继续翻译的入口。
    await tester.tap(find.byKey(cancelKey));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
    expect(find.textContaining('翻译已取消，已保留已译部分'), findsOneWidget);
    expect(find.byKey(continueKey), findsOneWidget);
    expect(
      find.textContaining('中文firstmarker', findRichText: true),
      findsWidgets,
    );

    // 释放被取消的旧请求，让它自行清理，不应再刷新界面或写入错误。
    engine.release();
    await tester.pump(const Duration(milliseconds: 40));
    final callsAfterCancel = engine.calls.length;

    // 展开只显示同一份部分译文，不因为还有未翻完的段落自动重发请求。
    await tester.tap(find.byKey(expandKey));
    await tester.pumpAndSettle();
    expect(engine.calls.length, callsAfterCancel);
    expect(
      find.textContaining('中文firstmarker', findRichText: true),
      findsWidgets,
    );
    expect(find.textContaining('翻译已取消，已保留已译部分'), findsOneWidget);

    // 查看原文后再点按钮应显示「继续翻译」，点击真正重新发起翻译。
    await tester.tap(find.byKey(translateKey));
    await tester.pump();
    expect(find.text('继续翻译'), findsWidgets);
    await tester.tap(find.byKey(translateKey));
    await tester.pumpAndSettle();

    expect(engine.calls.length, greaterThan(callsAfterCancel));
    expect(
      find.textContaining('中文lastmarker', findRichText: true),
      findsWidgets,
    );
    expect(find.textContaining('翻译已取消，已保留已译部分'), findsNothing);
    expect(find.textContaining('模拟网络中断'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('展开态翻译中途失败保留部分译文，重试按钮真正继续并完成整篇', (tester) async {
    final store = _MemoryStore();
    final engine = _ControlledEngine()..failCall = 2;
    final translation = _controller(store, engine);
    addTearDown(translation.dispose);
    await _pumpCard(tester, translation: translation, engine: engine);

    const translateKey = ValueKey('doc-translate-readme:o/r');
    const expandKey = ValueKey('doc-expand-readme:o/r');

    await tester.tap(find.byKey(translateKey));
    await tester.pumpAndSettle();
    expect(engine.calls.length, 2);
    expect(find.textContaining('模拟网络中断'), findsOneWidget);

    // 先展开：旧实现展开态会瞬间退回英文原文；现在应保留已译的第一段。
    await tester.tap(find.byKey(expandKey));
    await tester.pumpAndSettle();
    expect(engine.calls.length, 2);
    expect(
      find.textContaining('中文firstmarker', findRichText: true),
      findsWidgets,
    );
    expect(find.textContaining('模拟网络中断'), findsOneWidget);

    // 点错误条里的「重试」必须真正重新翻译，而不是把翻译开关切回原文。
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(engine.calls.length, greaterThan(2));
    expect(find.textContaining('模拟网络中断'), findsNothing);
    expect(
      find.textContaining('中文lastmarker', findRichText: true),
      findsWidgets,
    );
    expect(find.text('查看原文'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
