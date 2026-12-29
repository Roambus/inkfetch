import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:inkfetch/core/ai_search/ai_intent_planner.dart';
import 'package:inkfetch/core/discovery.dart';
import 'package:inkfetch/core/github_api.dart';
import 'package:inkfetch/core/kv_store.dart';
import 'package:inkfetch/core/storage.dart';
import 'package:inkfetch/core/translate/api_translators.dart';
import 'package:inkfetch/core/translate/offline_model.dart';
import 'package:inkfetch/core/translate/translation_service.dart';
import 'package:inkfetch/core/translate/translation_settings.dart';
import 'package:inkfetch/state/ai_search_controller.dart';
import 'package:inkfetch/state/app_controller.dart';
import 'package:inkfetch/state/translation_controller.dart';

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

class _NeverReadyModelManager extends OfflineModelManager {
  _NeverReadyModelManager() : super(spec: qwenSearchModel, category: 'ai-search');

  @override
  Future<bool> isReady() async => false;

  @override
  Future<String> modelDirectoryPath() async => 'unused';
}

class _HeuristicAiSearch extends AiSearchController {
  _HeuristicAiSearch() : super(modelManager: _NeverReadyModelManager());

  @override
  Future<AiSearchPlan> analyze(String query) async => heuristicPlan(query);
}

class _GatedTranslationService extends TranslationService {
  _GatedTranslationService({super.store});

  final Completer<void> gate = Completer<void>();

  @override
  Future<String> translatePlainText({
    required String text,
    required TranslationSettings settings,
    String sourceLang = 'auto',
    String targetLang = 'en',
    Duration timeout = const Duration(seconds: 10),
    int maxAttempts = 3,
  }) async {
    await gate.future;
    return 'qr code generator desktop tool';
  }
}

void main() {
  test('最终翻译扩写计划确定后，迟到的关键词初版不会覆盖界面来源与结果', () async {
    const query = '推荐一个能把长链接转成二维码的桌面工具';
    final initialPlan = heuristicPlan(query);
    final translatedPlan = heuristicPlanWithTranslation(
      query,
      'qr code generator desktop tool',
    );
    expect(
      translatedPlan.githubQueries,
      isNot(equals(initialPlan.githubQueries)),
      reason: '测试需要两版查询不同，才能分别控制初版与最终检索返回时机',
    );

    final store = _MemoryStore();
    final service = _GatedTranslationService(store: store);
    final translation = TranslationController(
      store: store,
      service: service,
      mobileOverride: false,
    )..loaded = true;
    translation.settings = TranslationSettings(
      provider: TranslationProvider.publicWeb,
    );
    final controller = AppController(
      store: AppStore(store: store),
      translation: translation,
      aiSearch: _HeuristicAiSearch(),
    );
    addTearDown(controller.dispose);

    final provisionalGate = Completer<void>();
    final finalGate = Completer<void>();
    controller.discoveryOverride = GitHubDiscovery(
      cache: DiscoveryCache(store: store),
      apiGet: (url, options) async {
        final term = Uri.parse(url).queryParameters['q'] ?? '';
        if (initialPlan.githubQueries.contains(term)) {
          await provisionalGate.future;
          return GitHubApiResponse(
            statusCode: 200,
            body: jsonEncode({
              'items': [
                {'full_name': 'initial/result', 'stargazers_count': 999},
              ],
            }),
          );
        }
        await finalGate.future;
        return GitHubApiResponse(
          statusCode: 200,
          body: jsonEncode({
            'items': [
              {'full_name': 'final/result', 'stargazers_count': 10},
            ],
          }),
        );
      },
    );

    final pending = controller.search(query);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(controller.discoveryResult, isNull);
    service.gate.complete();
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(controller.searchPhaseMessage, contains('翻译扩写'));
    expect(controller.searching, isTrue);

    // 初版关键词结果在最终检索还没回来时到达：不得覆盖翻译扩写状态。
    provisionalGate.complete();
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(controller.discoveryResult, isNull);
    expect(controller.searchPhaseMessage, contains('翻译扩写'));
    expect(controller.searchPhaseMessage, isNot(contains('初步结果')));

    finalGate.complete();
    await pending;
    final result = controller.discoveryResult!;
    expect(result.aiSource, 'translation');
    expect(
      result.repositories.map((r) => r.fullName),
      contains('final/result'),
    );
    expect(controller.searching, isFalse);
    expect(controller.aiSearching, isFalse);
  });

  test('短文本扩写复用公共翻译引擎，后续查询沿用冷却、额度耗尽标记与搜狗会话', () async {
    var googleCalls = 0;
    var myMemoryCalls = 0;
    var sogouPageCalls = 0;
    var sogouPostCalls = 0;
    final client = MockClient((request) async {
      if (request.url.host == 'clients5.google.com') {
        googleCalls++;
        return http.Response('busy', 503);
      }
      if (request.url.host == 'api.mymemory.translated.net') {
        myMemoryCalls++;
        return http.Response('quota exceeded', 429);
      }
      if (request.url.host == 'fanyi.sogou.com' &&
          request.method == 'GET' &&
          request.url.path == '/') {
        sogouPageCalls++;
        return http.Response(
          '<html>"secretCode":109984457,"uuid":"uuid-query"</html>',
          200,
          headers: {
            'content-type': 'text/html; charset=utf-8',
            'set-cookie': 'SUV=query-cookie; Path=/',
          },
        );
      }
      if (request.url.host == 'fanyi.sogou.com' &&
          request.method == 'POST' &&
          request.url.path == '/api/transpc/text/result') {
        sogouPostCalls++;
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        final text = body['text']?.toString() ?? '';
        final translated = text == '视频下载工具'
            ? 'video downloader tool'
            : 'image compressor tool';
        return http.Response(
          jsonEncode({
            'status': 0,
            'data': {
              'translate': {'errorCode': '0', 'dit': translated},
            },
          }),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }
      return http.Response('unexpected', 500);
    });
    final service = TranslationService(
      store: _MemoryStore(),
      apiClient: client,
    );
    addTearDown(service.dispose);
    final settings = TranslationSettings(provider: TranslationProvider.publicWeb);

    final first = await service.translatePlainText(
      text: '视频下载工具',
      settings: settings,
      sourceLang: 'auto',
      targetLang: 'en',
      timeout: const Duration(seconds: 2),
      maxAttempts: 1,
    );
    expect(first, 'video downloader tool');
    expect(googleCalls, 1);
    expect(myMemoryCalls, 1);
    expect(sogouPageCalls, 1);
    expect(sogouPostCalls, 1);

    final watch = Stopwatch()..start();
    final second = await service.translatePlainText(
      text: '图片压缩工具',
      settings: settings,
      sourceLang: 'auto',
      targetLang: 'en',
      timeout: const Duration(seconds: 2),
      maxAttempts: 1,
    );
    watch.stop();
    expect(second, 'image compressor tool');
    // 第二次扩写复用同一引擎：不再请求已失败的 Google/MyMemory，也不再
    // 重新抓取搜狗页面会话，只发一次翻译 POST。
    expect(googleCalls, 1);
    expect(myMemoryCalls, 1);
    expect(sogouPageCalls, 1);
    expect(sogouPostCalls, 2);
    expect(watch.elapsedMilliseconds, lessThan(500));
  });

  test('扩写首选线路卡住时，快速对冲到点记录冷却，后续查询直接走备用', () async {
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
        return Future.value(
          http.Response(
            jsonEncode({
              'responseStatus': 200,
              'responseData': {'translatedText': 'video downloader tool'},
            }),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          ),
        );
      }
      return Future.value(http.Response('unexpected', 500));
    });
    final translator = PublicWebTranslator(
      TranslationSettings(provider: TranslationProvider.publicWeb),
      client: client,
      timeout: const Duration(milliseconds: 3500),
      maxAttempts: 1,
    );
    addTearDown(translator.dispose);

    final firstWatch = Stopwatch()..start();
    final first = await translator.translate(
      ['视频下载工具'],
      sourceLang: 'auto',
      targetLang: 'en',
    );
    firstWatch.stop();
    expect(first, ['video downloader tool']);
    expect(googleCalls, 1);
    expect(myMemoryCalls, 1);
    expect(firstWatch.elapsedMilliseconds, greaterThanOrEqualTo(800));

    final secondWatch = Stopwatch()..start();
    final second = await translator.translate(
      ['图片压缩工具'],
      sourceLang: 'auto',
      targetLang: 'en',
    );
    secondWatch.stop();
    expect(second, ['video downloader tool']);
    // 第二次直接跳过卡住的首选线路，不再重复等待 900ms 对冲。
    expect(googleCalls, 1);
    expect(myMemoryCalls, 2);
    expect(secondWatch.elapsedMilliseconds, lessThan(500));

    googleGate.complete(http.Response('busy', 503));
    await Future<void>.delayed(const Duration(milliseconds: 20));
  });

  test('匿名限流且无缓存时，合并搜索保留明确的搜索额度提示而不是笼统不可用', () async {
    final discovery = GitHubDiscovery(
      cache: DiscoveryCache(store: _MemoryStore()),
      apiGet: (url, options) async => const GitHubApiResponse(
        statusCode: 403,
        body: '{"message":"API rate limit exceeded"}',
        rateLimitRemaining: 0,
      ),
    );
    await expectLater(
      discovery.searchRepositoriesMerged(['video downloader'], 'video downloader'),
      throwsA(
        isA<DiscoveryException>().having(
          (e) => e.message,
          'message',
          allOf(
            contains('GitHub 搜索额度受限'),
            contains('匿名 10 次/分钟'),
            contains('30 次/分钟'),
            contains('GitHub Token'),
            isNot(contains('搜索暂时不可用')),
          ),
        ),
      ),
    );

    final authDiscovery = GitHubDiscovery(
      cache: DiscoveryCache(store: _MemoryStore()),
      apiGet: (url, options) async => const GitHubApiResponse(
        statusCode: 403,
        body: '{"message":"API rate limit exceeded"}',
        rateLimitRemaining: 0,
        authenticated: true,
      ),
    );
    await expectLater(
      authDiscovery.searchRepositoriesMerged(['video downloader'], 'video downloader'),
      throwsA(
        isA<DiscoveryException>().having(
          (e) => e.message,
          'message',
          allOf(
            contains('GitHub 搜索额度受限'),
            contains('当前 Token'),
            contains('30 次/分钟'),
            isNot(contains('匿名')),
          ),
        ),
      ),
    );
  });

  test('匿名限流回退陈旧缓存时，提示准确的搜索额度与缓存来源', () async {
    final store = _MemoryStore();
    final warm = GitHubDiscovery(
      cache: DiscoveryCache(store: store),
      apiGet: (url, options) async => const GitHubApiResponse(
        statusCode: 200,
        body: '{"items":[{"full_name":"a/cached","stargazers_count":10}]}',
      ),
    );
    final first = await warm.search('cached');
    expect(first.warning, isNull);
    for (final key in store.values.keys.toList()) {
      final envelope = jsonDecode(store.values[key]!) as Map<String, dynamic>;
      envelope['at'] = DateTime.now()
          .subtract(const Duration(days: 2))
          .toIso8601String();
      store.values[key] = jsonEncode(envelope);
    }

    final limited = GitHubDiscovery(
      cache: DiscoveryCache(store: store),
      apiGet: (url, options) async => const GitHubApiResponse(
        statusCode: 403,
        body: '{"message":"API rate limit exceeded"}',
        rateLimitRemaining: 0,
      ),
    );
    final result = await limited.search('cached');
    expect(result.fromCache, isTrue);
    expect(result.stale, isTrue);
    expect(result.warning, contains('匿名 10 次/分钟'));
    expect(result.warning, contains('30 次/分钟'));
    expect(result.warning, contains('部分查询使用了缓存'));
    expect(result.warning, isNot(contains('网络暂时不可用')));
  });
}
