import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:inkfetch/core/ai_search/ai_intent_planner.dart';
import 'package:inkfetch/core/kv_store.dart';
import 'package:inkfetch/core/storage.dart';
import 'package:inkfetch/core/translate/api_translators.dart';
import 'package:inkfetch/core/translate/translation_engine.dart';
import 'package:inkfetch/core/translate/translation_settings.dart';
import 'package:inkfetch/state/app_controller.dart';

class _MemoryStore implements KeyValueStore {
  final Map<String, String> values = {};

  @override
  Future<void> clear() async => values.clear();

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<Map<String, String>> readAll({String? prefix}) async => {
    for (final entry in values.entries)
      if (prefix == null || entry.key.startsWith(prefix))
        entry.key: entry.value,
  };

  @override
  Future<void> remove(String key) async => values.remove(key);

  @override
  Future<void> write(String key, String value) async => values[key] = value;
}

http.Response _myMemoryOk(String translated) => http.Response(
  jsonEncode({
    'responseStatus': 200,
    'responseData': {'translatedText': translated},
  }),
  200,
  headers: {'content-type': 'application/json; charset=utf-8'},
);

http.Response _googleOk(String translated) => http.Response(
  jsonEncode([
    [translated, 'zh-CN'],
  ]),
  200,
  headers: {'content-type': 'application/json; charset=utf-8'},
);

void main() {
  test('快速查询首选线路变慢时 900ms 对冲备用线路，不再等满 3.5 秒超时', () async {
    final googleGate = Completer<http.Response>();
    var googleCalls = 0;
    var myMemoryCalls = 0;
    final client = MockClient((request) {
      if (request.url.host == 'clients5.google.com') {
        googleCalls++;
        return googleGate.future;
      }
      if (request.url.host == 'api.mymemory.translated.net') {
        myMemoryCalls++;
        expect(request.url.queryParameters['langpair'], 'zh-CN|en');
        return Future.value(_myMemoryOk('Find an open source video downloader'));
      }
      return Future.value(http.Response('unexpected', 500));
    });
    final translator = PublicWebTranslator(
      TranslationSettings(provider: TranslationProvider.publicWeb),
      client: client,
      timeout: const Duration(milliseconds: 3500),
      maxAttempts: 1,
    );
    final watch = Stopwatch()..start();
    final out = await translator.translate(
      ['帮我找能下载视频的开源工具'],
      sourceLang: 'auto',
      targetLang: 'en',
    );
    watch.stop();
    expect(out, ['Find an open source video downloader']);
    expect(googleCalls, 1);
    expect(myMemoryCalls, 1);
    // 对冲延迟 900ms + 备用线路即时返回；远小于首选 3.5 秒超时。
    expect(watch.elapsedMilliseconds, inInclusiveRange(800, 2500));

    // 迟到的首选失败不应产生未处理异常。
    googleGate.complete(http.Response('busy', 503));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await translator.dispose();
  });

  test('首选线路正常返回时不触发备用线路请求，保持译文质量优先', () async {
    var myMemoryCalls = 0;
    final client = MockClient((request) async {
      if (request.url.host == 'clients5.google.com') {
        await Future<void>.delayed(const Duration(milliseconds: 80));
        return _googleOk('Download videos with an open source tool');
      }
      if (request.url.host == 'api.mymemory.translated.net') {
        myMemoryCalls++;
        return _myMemoryOk('should not be used');
      }
      return http.Response('unexpected', 500);
    });
    final translator = PublicWebTranslator(
      TranslationSettings(provider: TranslationProvider.publicWeb),
      client: client,
      timeout: const Duration(milliseconds: 3500),
      maxAttempts: 1,
    );
    final out = await translator.translate(
      ['帮我找能下载视频的开源工具'],
      sourceLang: 'auto',
      targetLang: 'en',
    );
    expect(out, ['Download videos with an open source tool']);
    // 等过对冲延迟，确认定时器已被取消、没有多余的 MyMemory 请求。
    await Future<void>.delayed(const Duration(milliseconds: 1050));
    expect(myMemoryCalls, 0);
    await translator.dispose();
  });

  test('两条快速线路都失败时抛出可读的翻译异常', () async {
    final client = MockClient((request) async {
      if (request.url.host == 'clients5.google.com') {
        return http.Response('busy', 503);
      }
      if (request.url.host == 'api.mymemory.translated.net') {
        return http.Response('quota exceeded', 429);
      }
      return http.Response('unexpected', 500);
    });
    final translator = PublicWebTranslator(
      TranslationSettings(provider: TranslationProvider.publicWeb),
      client: client,
      timeout: const Duration(milliseconds: 600),
      maxAttempts: 1,
    );
    await expectLater(
      translator.translate(
        ['视频下载工具'],
        sourceLang: 'auto',
        targetLang: 'en',
      ),
      throwsA(isA<TranslationException>()),
    );
    await translator.dispose();
  });

  test('批量段落翻译首选线路卡住时 1.5 秒对冲备用线路，不再等 10 秒超时', () async {
    final googleGate = Completer<http.Response>();
    var myMemoryCalls = 0;
    final client = MockClient((request) {
      if (request.url.host == 'clients5.google.com') {
        return googleGate.future;
      }
      if (request.url.host == 'api.mymemory.translated.net') {
        myMemoryCalls++;
        final q = request.url.queryParameters['q'] ?? '';
        return Future.value(_myMemoryOk('译:$q'));
      }
      return Future.value(http.Response('unexpected', 500));
    });
    final translator = PublicWebTranslator(
      TranslationSettings(provider: TranslationProvider.publicWeb),
      client: client,
      timeout: const Duration(seconds: 10),
    );
    final watch = Stopwatch()..start();
    final out = await translator.translate(
      ['Alpha paragraph.', 'Beta paragraph.', 'Gamma paragraph.'],
      sourceLang: 'en',
      targetLang: 'zh',
    );
    watch.stop();
    expect(out, ['译:Alpha paragraph.', '译:Beta paragraph.', '译:Gamma paragraph.']);
    expect(myMemoryCalls, 3);
    // 1.5 秒对冲 + 备用即时返回；旧逻辑会卡在 10 秒首选超时上。
    expect(watch.elapsedMilliseconds, inInclusiveRange(1400, 3500));
    googleGate.complete(http.Response('busy', 503));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await translator.dispose();
  });

  test('批量降级时备用线路全局并发受限，不会瞬间打出几十个连接', () async {
    final googleGate = Completer<http.Response>();
    var active = 0;
    var maxActive = 0;
    var myMemoryCalls = 0;
    final client = MockClient((request) async {
      if (request.url.host == 'clients5.google.com') {
        return googleGate.future;
      }
      if (request.url.host == 'api.mymemory.translated.net') {
        myMemoryCalls++;
        active++;
        if (active > maxActive) maxActive = active;
        await Future<void>.delayed(const Duration(milliseconds: 60));
        active--;
        final q = request.url.queryParameters['q'] ?? '';
        return _myMemoryOk('译:$q');
      }
      return http.Response('unexpected', 500);
    });
    final translator = PublicWebTranslator(
      TranslationSettings(provider: TranslationProvider.publicWeb),
      client: client,
      timeout: const Duration(seconds: 10),
    );
    final texts = [for (var i = 0; i < 10; i++) 'Paragraph $i.'];
    final out = await translator.translate(
      texts,
      sourceLang: 'en',
      targetLang: 'zh',
    );
    expect(out, [for (final text in texts) '译:$text']);
    expect(myMemoryCalls, 10);
    expect(maxActive, lessThanOrEqualTo(4));
    expect(maxActive, greaterThanOrEqualTo(2));
    googleGate.complete(http.Response('busy', 503));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await translator.dispose();
  });

  test('「找一个…」引导词整段剥离，不再留下「个能…」残句', () {
    final plan = heuristicPlan('找一个能批量压缩图片的开源命令行工具');
    expect(plan.intent, '能批量压缩图片的开源命令行工具');
    expect(plan.intent, isNot(startsWith('个')));
    expect(plan.source, 'heuristic');
    // 其它常见引导词组合也按完整词剥离。
    expect(heuristicPlan('找一下本地笔记软件').intent, '本地笔记软件');
    expect(heuristicPlan('找个下载工具').intent, '下载工具');
  });

  test('删除或修改 Token 后旧的验证结果立即清空', () async {
    final store = _MemoryStore();
    final controller = AppController(store: AppStore(store: store));
    addTearDown(controller.dispose);
    controller.githubTokenVerification = 'Token 有效 · 核心 4990/5000 次/小时';
    controller.verifyingGitHubToken = true;
    controller.clearGitHubTokenVerification(cancelInFlight: true);
    expect(controller.githubTokenVerification, isNull);
    expect(controller.verifyingGitHubToken, isFalse);

    // 没有验证状态时调用是安全的空操作。
    controller.clearGitHubTokenVerification();
    expect(controller.githubTokenVerification, isNull);
  });
}