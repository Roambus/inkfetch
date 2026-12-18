import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/ai_search/ai_intent_planner.dart';
import 'package:inkfetch/core/discovery.dart';
import 'package:inkfetch/core/github_api.dart';
import 'package:inkfetch/core/kv_store.dart';
import 'package:inkfetch/core/storage.dart';
import 'package:inkfetch/core/translate/offline_model.dart';
import 'package:inkfetch/state/ai_search_controller.dart';
import 'package:inkfetch/state/app_controller.dart';

/// 永远「未下载」的模型管理器，避免测试触发真实路径读取。
class FakeOfflineModelManagerNeverReady extends OfflineModelManager {
  FakeOfflineModelManagerNeverReady()
    : super(spec: qwenSearchModel, category: 'ai-search');

  @override
  Future<bool> isReady() async => false;

  @override
  Future<String> modelDirectoryPath() async => 'unused';
}

class _MemoryStore implements KeyValueStore {
  final Map<String, String> data = {};

  @override
  Future<void> clear() async => data.clear();

  @override
  Future<String?> read(String key) async => data[key];

  @override
  Future<Map<String, String>> readAll({String? prefix}) async => {
    for (final entry in data.entries)
      if (prefix == null || entry.key.startsWith(prefix))
        entry.key: entry.value,
  };

  @override
  Future<void> remove(String key) async => data.remove(key);

  @override
  Future<void> write(String key, String value) async => data[key] = value;
}

void main() {
  group('意图识别入口判断', () {
    test('中文自然语言进入 AI 搜索，链接与搜索语法不走 AI', () {
      for (final input in [
        '找一个能把视频下载下来的工具',
        '安卓手机上可以屏蔽广告的浏览器',
        '能跑本地大模型并且支持显卡加速的推理框架',
      ]) {
        expect(isNaturalLanguageQuery(input), isTrue, reason: input);
      }
      for (final input in [
        'flutter',
        'comfy ui',
        'https://github.com/Comfy-Org/ComfyUI',
        'Comfy-Org/ComfyUI',
        'github.com/ltdr/data-llm',
        'stars:>1000 editor',
        '语言 in:name',
      ]) {
        expect(isNaturalLanguageQuery(input), isFalse, reason: input);
      }
    });
  });

  group('启发式规划', () {
    test('去掉引导词并输出中英关键词', () {
      final plan = heuristicPlan('找一个能把视频下载下来的工具');
      expect(plan.zh, isNot(contains('找一个')));
      expect(plan.en, contains('video'));
      expect(plan.en, contains('downloader'));
      expect(plan.terms.length, 2);
      expect(plan.source, 'heuristic');
      // 关键词会拆开并带上 GitHub 字段限定符，而不是把中文整句直搜。
      expect(
        plan.githubQueries,
        contains('video downloader in:name,description'),
      );
      expect(plan.githubQueries, contains('视频 下载 in:name,description,readme'));
    });

    test('明确指定编程语言时追加 language 限定符', () {
      final plan = heuristicPlan('用 python 写一个视频下载器');
      expect(plan.githubQueries, isNotEmpty);
      expect(
        plan.githubQueries.first,
        allOf(contains('video'), contains('language:Python')),
      );
      expect(plan.githubQueries.first, isNot(contains('python ')));
      final model = parseModelOutput(
        '{"intent":"安卓视频下载","zh":"视频 下载","en":"video downloader kotlin"}',
      )!;
      expect(model.githubQueries.first, contains('language:Kotlin'));
      expect(model.githubQueries.first, isNot(contains('kotlin ')));
    });

    test('未命中词条时仍有可用的英文回退', () {
      final plan = heuristicPlan('不明觉厉的东西啊');
      expect(plan.zh, isNotEmpty);
      expect(plan.en, isNotEmpty);
    });
  });

  group('模型输出解析', () {
    test('解析纯 JSON、代码围栏与噪声', () {
      const raw =
          '好的，以下是结果：\n```json\n{"intent":"下载","zh":"视频下载工具",'
          '"en":"video downloader tool"}\n```';
      final plan = parseModelOutput(raw)!;
      expect(plan.zh, '视频下载工具');
      expect(plan.en, 'video downloader tool');
      expect(plan.source, 'model');
      expect(plan.terms, ['视频下载工具', 'video downloader tool']);
    });

    test('关键词列表形式也能解析', () {
      final plan = parseModelOutput(
        '{"zh":["本地大模型","推理"],'
        '"en":["local llm","inference"]}',
      )!;
      expect(plan.zh, '本地大模型 推理');
      expect(plan.en, 'local llm inference');
    });

    test('空输出或坏 JSON 返回 null', () {
      expect(parseModelOutput(''), isNull);
      expect(parseModelOutput('抱歉我不会'), isNull);
      expect(parseModelOutput('{"zh":"","en":""}'), isNull);
      expect(parseModelOutput('{"zh": 123, "en": []}'), isNull);
    });
  });

  group('中英合并搜索', () {
    late _MemoryStore store;
    late Map<String, Object?> routesByQuery;
    late GitHubDiscovery discovery;

    setUp(() {
      store = _MemoryStore();
      routesByQuery = {};
      discovery = GitHubDiscovery(
        cache: DiscoveryCache(store: store),
        apiGet: (url, options) async {
          final uri = Uri.parse(url);
          final term = uri.queryParameters['q'] ?? '';
          final items = routesByQuery[term];
          if (items == null) {
            return GitHubApiResponse(
              statusCode: 200,
              body: jsonEncode({'items': []}),
            );
          }
          return GitHubApiResponse(
            statusCode: 200,
            body: jsonEncode({'items': items}),
          );
        },
      );
    });

    Map<String, dynamic> item(String fullName, int stars) => {
      'full_name': fullName,
      'stargazers_count': stars,
    };

    test('并集去重并按 star 排序，携带 AI 计划', () async {
      routesByQuery['笔记'] = [item('a/zh-low', 10), item('b/overlap', 50)];
      routesByQuery['notes app'] = [
        item('b/overlap', 50),
        item('c/en-high', 200),
      ];
      final result = await discovery.searchRepositoriesMerged(
        ['笔记', 'notes app'],
        '好用的开源笔记软件',
        aiIntent: '笔记软件',
        aiSource: 'model',
      );
      expect(result.repositories.map((r) => r.fullName).toList(), [
        'c/en-high',
        'b/overlap',
        'a/zh-low',
      ]);
      expect(result.aiIntent, '笔记软件');
      expect(result.aiSource, 'model');
      expect(result.aiQueries, ['笔记', 'notes app']);
      expect(result.kind, DiscoveryKind.repositories);
    });

    test('结构化查询零命中时回退宽松关键词，并按匹配度重排', () async {
      // 两个结构化查询都没有结果，回退到宽松关键词。
      routesByQuery['video downloader'] = [
        {
          'full_name': 'someone/video-toolkit',
          'description': 'video downloader command line kit',
          'stargazers_count': 50,
        },
        {
          'full_name': 'famous/unrelated',
          'description': 'a huge repository with unrelated content',
          'stargazers_count': 9000,
        },
      ];
      routesByQuery['视频 下载'] = [
        {
          'full_name': 'someone/chinese-downloader',
          'description': '视频下载工具',
          'stargazers_count': 80,
        },
      ];
      final result = await discovery.searchRepositoriesMerged(
        [
          'video downloader in:name,description',
          '视频 下载 in:name,description,readme',
        ],
        '好用的视频下载工具',
        fallbackQueries: ['video downloader', '视频 下载'],
        displayQueries: ['视频 下载', 'video downloader'],
        relevanceTerms: ['视频 下载', 'video downloader'],
        aiIntent: '视频下载工具',
        aiSource: 'model',
      );
      expect(result.repositories.map((r) => r.fullName).toList(), [
        'someone/chinese-downloader',
        'someone/video-toolkit',
        'famous/unrelated',
      ]);
      expect(result.aiQueries, ['视频 下载', 'video downloader']);
    });

    test('单个关键词失败不影响其它关键词', () async {
      routesByQuery['好词'] = [item('a/good', 99)];
      final result = await discovery.searchRepositoriesMerged([
        '好词',
        '坏词',
      ], '查询');
      expect(result.repositories.map((r) => r.fullName), ['a/good']);
    });

    test('全部关键词失败时抛出明确错误', () async {
      final failing = GitHubDiscovery(
        cache: DiscoveryCache(store: store),
        apiGet: (url, options) async =>
            const GitHubApiResponse(networkError: 'offline'),
      );
      await expectLater(
        failing.searchRepositoriesMerged(['a', 'b'], '查询'),
        throwsA(isA<DiscoveryException>()),
      );
    });
  });

  group('AI 搜索控制器与搜索流程', () {
    test('模型未下载时 analyze 回退启发式规划', () async {
      final controller = AiSearchController(
        modelManager: FakeOfflineModelManagerNeverReady(),
      );
      addTearDown(controller.dispose);
      final plan = await controller.analyze('帮我找一个屏幕录制软件');
      expect(plan.source, 'heuristic');
      expect(plan.zh, isNotEmpty);
      expect(plan.en, isNotEmpty);
    });

    test('searchAi 先出启发式结果，模型计划再合并优化', () async {
      final modelPlan = const AiSearchPlan(
        intent: '开源笔记软件',
        zh: '笔记',
        en: 'notes app',
        source: 'model',
      );
      final ai = _FakeAiSearch(modelPlan);
      final store = _MemoryStore();
      Map<String, Object?> routesByQuery = {};
      final controller = AppController(
        store: AppStore(store: store),
        aiSearch: ai,
      );
      addTearDown(controller.dispose);
      controller.discoveryOverride = GitHubDiscovery(
        cache: DiscoveryCache(store: store),
        apiGet: (url, options) async {
          final term = Uri.parse(url).queryParameters['q'] ?? '';
          final items = routesByQuery[term];
          if (items == null) {
            return GitHubApiResponse(
              statusCode: 200,
              body: jsonEncode({'items': []}),
            );
          }
          return GitHubApiResponse(
            statusCode: 200,
            body: jsonEncode({'items': items}),
          );
        },
      );

      final fallback = heuristicPlan('找一个开源的笔记软件');
      routesByQuery = {
        for (final term in fallback.terms)
          term: [
            {'full_name': 'rule/rule-low', 'stargazers_count': 10},
            {'full_name': 'shared/both', 'stargazers_count': 60},
          ],
        '笔记': [
          {'full_name': 'shared/both', 'stargazers_count': 60},
          {'full_name': 'model/high', 'stargazers_count': 500},
        ],
        'notes app': [
          {'full_name': 'model/other', 'stargazers_count': 300},
        ],
      };

      await controller.search('找一个开源的笔记软件');

      final result = controller.discoveryResult;
      expect(result, isNotNull);
      expect(result!.kind, DiscoveryKind.repositories);
      expect(result.aiSource, 'model');
      expect(result.aiIntent, '开源笔记软件');
      expect(result.aiQueries, ['笔记', 'notes app']);
      // 合并去重 + star 排序。
      expect(result.repositories.map((r) => r.fullName).toList(), [
        'model/high',
        'model/other',
        'shared/both',
        'rule/rule-low',
      ]);
      expect(controller.searching, isFalse);
      expect(controller.aiSearching, isFalse);
    });

    test('模型计划与启发式查询一致时只补意图不再请求', () async {
      final fallback = heuristicPlan('找一个视频下载工具');
      final modelPlan = AiSearchPlan(
        intent: '视频下载工具',
        zh: fallback.zh,
        en: fallback.en,
        source: 'model',
      );
      final ai = _FakeAiSearch(modelPlan);
      final store = _MemoryStore();
      var searchRequests = 0;
      final controller = AppController(
        store: AppStore(store: store),
        aiSearch: ai,
      );
      addTearDown(controller.dispose);
      controller.discoveryOverride = GitHubDiscovery(
        cache: DiscoveryCache(store: store),
        apiGet: (url, options) async {
          searchRequests++;
          return GitHubApiResponse(
            statusCode: 200,
            body: jsonEncode({
              'items': [
                {'full_name': 'a/one', 'stargazers_count': 1},
              ],
            }),
          );
        },
      );
      await controller.search('找一个视频下载工具');
      final result = controller.discoveryResult!;
      expect(result.aiSource, 'model');
      expect(result.aiIntent, '视频下载工具');
      expect(result.repositories.map((r) => r.fullName), ['a/one']);
      // 每个查询词一次请求：2 次（zh + en），没有第三轮。
      expect(searchRequests, fallback.terms.length);
    });
  });
}

class _FakeAiSearch extends AiSearchController {
  final AiSearchPlan plan;

  _FakeAiSearch(this.plan)
    : super(modelManager: FakeOfflineModelManagerNeverReady());

  @override
  Future<AiSearchPlan> analyze(String query) async => plan;
}
