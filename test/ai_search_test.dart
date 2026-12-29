import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/ai_search/ai_intent_planner.dart';
import 'package:inkfetch/core/discovery.dart';
import 'package:inkfetch/core/github_api.dart';
import 'package:inkfetch/core/kv_store.dart';
import 'package:inkfetch/core/storage.dart';
import 'package:inkfetch/core/translate/offline_model.dart';
import 'package:inkfetch/core/translate/translation_settings.dart';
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

    test('结构化输出解析能力组、约束与互补查询', () {
      const raw = '''
      {
        "need": "在本地部署一个能生成图片和视频的工作流模型界面",
        "must_have": ["本地部署", "图片生成", "视频生成"],
        "nice_to_have": ["节点工作流", "开源"],
        "concepts": [
          {"facet": "图像生成", "zh": ["生图", "文生图"],
           "en": ["image generation", "text-to-image", "stable diffusion"], "aliases": []},
          {"facet": "视频生成", "zh": ["生视频", "文生视频"],
           "en": ["video generation", "text-to-video"], "aliases": []},
          {"facet": "工作流", "zh": ["工作流"], "en": ["node-based workflow", "workflow"]}
        ],
        "queries": [
          {"q": "image generation video generation", "scope": "name_description"},
          {"q": "node workflow diffusion", "scope": "readme"}
        ]
      }
      ''';
      final plan = parseModelOutput(raw)!;
      expect(plan.source, 'model');
      expect(plan.need, contains('本地部署'));
      expect(plan.mustHave, contains('本地部署'));
      expect(plan.niceToHave, contains('开源'));
      expect(plan.facets.length, 3);
      expect(plan.facets.first.en, contains('image generation'));
      expect(plan.facets.first.zh, contains('生图'));
      expect(plan.queries.length, 2);
      expect(plan.terms, isNotEmpty);
      expect(plan.displayQueries, ['图像生成', '视频生成', '工作流']);

      final queries = plan.githubQueries;
      // 4~6 条互补查询：每条单一目标、带 in: 作用域，且不全用 AND 压扁。
      expect(queries.length, inInclusiveRange(2, 6));
      expect(
        queries,
        contains('image generation video generation in:name,description'),
      );
      expect(
        queries,
        contains('node workflow diffusion in:name,description,readme'),
      );
      expect(queries.any((q) => q.contains('"image generation"')), isTrue);
      expect(queries.any((q) => q.contains('video generation')), isTrue);
      expect(queries.any((q) => q.contains('workflow')), isTrue);
      // 本地/离线/开源这类约束不进入每条查询做硬过滤。
      expect(queries.every((q) => !q.contains('本地')), isTrue);
      // 模型没给别名时不凭空添加项目名（无静态项目索引）。
      expect(
        queries.every((q) => !q.toLowerCase().contains('comfyui')),
        isTrue,
      );
    });

    test('模型动态给出别名时才生成项目查询，且别名查询排在前面', () {
      final plan = parseModelOutput(
        '{"need":"本地生图生视频","concepts":[{"facet":"图像生成",'
        '"zh":["生图"],"en":["image generation"],"aliases":["ComfyUI"]}],'
        '"queries":[],"must_have":["本地"]}',
      )!;
      final queries = plan.githubQueries;
      expect(queries.first, 'ComfyUI in:name,description');
      expect(queries.length, lessThanOrEqualTo(6));
    });

    test('空输出或坏 JSON 返回 null', () {
      expect(parseModelOutput(''), isNull);
      expect(parseModelOutput('抱歉我不会'), isNull);
      expect(parseModelOutput('{"zh":"","en":""}'), isNull);
      expect(parseModelOutput('{"zh": 123, "en": []}'), isNull);
    });
  });

  group('按需求 facet 重排', () {
    test('未命中别名的 ComfyUI 仍因能力覆盖度进入前 3', () {
      const plan = AiSearchPlan(
        intent: '本地部署生图生视频模型',
        zh: '生图 生视频 工作流',
        en: 'image generation video generation workflow',
        source: 'model',
        need: '本地部署能生图和生视频的模型界面',
        mustHave: ['本地部署', '开源'],
        facets: [
          AiFacet(
            facet: '图像生成',
            zh: ['生图', '文生图'],
            en: ['image generation', 'text-to-image', 'stable diffusion'],
          ),
          AiFacet(
            facet: '视频生成',
            zh: ['生视频', '文生视频'],
            en: ['video generation', 'text-to-video'],
          ),
          AiFacet(
            facet: '工作流',
            zh: ['工作流'],
            en: ['node-based workflow', 'workflow', 'graph interface'],
          ),
        ],
      );
      GitHubRepository repo(
        String fullName,
        String description,
        int stars, {
        List<String> topics = const [],
        String readme = '',
      }) => GitHubRepository(
        owner: fullName.split('/').first,
        name: fullName.split('/').last,
        fullName: fullName,
        description: description,
        topics: topics,
        defaultBranch: 'main',
        htmlUrl: 'https://github.com/$fullName',
        stars: stars,
      );
      final repos = [
        repo(
          'famous/stable-diffusion-webui',
          'Stable Diffusion web UI for image generation',
          150000,
          topics: ['stable-diffusion', 'image-generation'],
          readme: 'Stable Diffusion web UI text-to-image',
        ),
        repo(
          'famous/text2video',
          'Video generation toolkit with text-to-video models',
          20000,
          topics: ['video-generation'],
          readme: 'video generation text-to-video',
        ),
        repo(
          'comfyanonymous/ComfyUI',
          'The most powerful and modular diffusion model GUI, api and backend with a graph/nodes interface.',
          90000,
          topics: ['stable-diffusion', 'image-generation', 'video-generation'],
          readme:
              'Node-based workflow interface for image generation, text-to-image, '
              'video generation and text-to-video. Runs locally and offline.',
        ),
        repo(
          'someone/unrelated',
          'A huge unrelated chat app',
          120000,
          topics: ['chat'],
          readme: 'chat app',
        ),
      ];
      final ranked = rankRepositoriesByPlan(
        repos,
        plan,
        readmeTextByRepo: {
          for (final r in repos) r.fullName: r.description,
          'comfyanonymous/ComfyUI':
              'Node-based workflow interface for image generation, text-to-image, '
              'video generation and text-to-video. Runs locally and offline.',
        },
      );
      final top3 = ranked.take(3).map((r) => r.fullName).toList();
      expect(top3, contains('comfyanonymous/ComfyUI'));
      expect(top3.first, 'comfyanonymous/ComfyUI');
      final comfyIndex = ranked.indexWhere(
        (r) => r.fullName == 'comfyanonymous/ComfyUI',
      );
      expect(comfyIndex, lessThan(3));
    });

    test('约束只加分不硬过滤，同分按 star 与归档状态排序', () {
      const plan = AiSearchPlan(
        intent: '本地笔记',
        zh: '笔记',
        en: 'notes',
        source: 'model',
        mustHave: ['本地'],
        facets: [
          AiFacet(facet: '笔记', zh: ['笔记'], en: ['notes', 'markdown']),
        ],
      );
      GitHubRepository repo(String full, int stars, {bool archived = false}) =>
          GitHubRepository(
            owner: full.split('/').first,
            name: full.split('/').last,
            fullName: full,
            description: 'notes app',
            defaultBranch: 'main',
            htmlUrl: 'https://github.com/$full',
            stars: stars,
            archived: archived,
          );
      final ranked = rankRepositoriesByPlan([
        repo('a/archived', 99999, archived: true),
        repo('b/small', 10),
        repo('c/big', 5000),
      ], plan);
      expect(ranked.map((r) => r.fullName).toList(), [
        'c/big',
        'b/small',
        'a/archived',
      ]);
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

    test('单条精确查询零命中只放宽该条，其它查询结果保留', () async {
      routesByQuery['rare keyword'] = [item('a/loose-hit', 30)];
      routesByQuery['common in:name,description,readme'] = [
        item('b/common', 100),
      ];
      final result = await discovery.searchRepositoriesMerged([
        '"rare keyword" in:name,description,readme',
        'common in:name,description,readme',
      ], '查询');
      expect(result.repositories.map((r) => r.fullName).toList(), [
        'b/common',
        'a/loose-hit',
      ]);
    });

    test('AI 合并查询使用 best match 且每查询取 40 条候选', () async {
      final urls = <String>[];
      final capturing = GitHubDiscovery(
        cache: DiscoveryCache(store: _MemoryStore()),
        apiGet: (url, options) async {
          urls.add(url);
          return const GitHubApiResponse(statusCode: 200, body: '{"items":[]}');
        },
      );
      final result = await capturing.searchRepositoriesMerged([
        'image generation in:name,description,readme',
      ], '本地生图');
      expect(result.repositories, isEmpty);
      expect(urls, isNotEmpty);
      final searchUrl = Uri.parse(urls.first);
      expect(searchUrl.queryParameters['per_page'], '40');
      expect(searchUrl.queryParameters.containsKey('sort'), isFalse);
      expect(
        searchUrl.queryParameters['q'],
        contains('in:name,description,readme'),
      );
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

    test('searchAi 先展示初步结果，再在模型理解完成后用语义查询重搜替换', () async {
      const modelPlan = AiSearchPlan(
        intent: '开源本地笔记软件',
        need: '找一个开源、本地优先的笔记软件',
        zh: '笔记 同步',
        en: 'notes app sync',
        source: 'model',
        mustHave: ['开源', '本地'],
        facets: [
          AiFacet(
            facet: '笔记',
            zh: ['笔记', '记事'],
            en: ['notes app', 'note taking'],
            aliases: ['Obsidian'],
          ),
          AiFacet(facet: '同步', zh: ['同步'], en: ['sync', 'self-hosted']),
        ],
      );
      final ai = _GatedAiSearch();
      final store = _MemoryStore();
      final requested = <String>[];
      final controller = AppController(
        store: AppStore(store: store),
        aiSearch: ai,
      );
      addTearDown(controller.dispose);
      controller.discoveryOverride = GitHubDiscovery(
        cache: DiscoveryCache(store: store),
        apiGet: (url, options) async {
          final term = Uri.parse(url).queryParameters['q'] ?? '';
          if (term.isNotEmpty) requested.add(term);
          final items = switch (term) {
            'Obsidian in:name,description' => [
              {
                'full_name': 'obsidianmd/obsidian-releases',
                'stargazers_count': 300,
              },
            ],
            'sync in:name,description,readme' => [
              {'full_name': 'other/notes-sync', 'stargazers_count': 900},
            ],
            '"notes app" in:name,description,readme' => [
              {'full_name': 'notes/plain', 'stargazers_count': 2000},
            ],
            _ => const <Map<String, dynamic>>[],
          };
          return GitHubApiResponse(
            statusCode: 200,
            body: jsonEncode({'items': items}),
          );
        },
      );

      final pending = controller.search('找一个开源的本地笔记软件');
      // 模型还没完成理解时：启发式初版已发出并展示，但整体仍处于 AI 搜索中。
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(controller.aiSearching, isTrue);
      expect(controller.discoveryResult, isNotNull);
      expect(controller.searching, isFalse);
      expect(controller.searchPhaseMessage, contains('进一步理解需求'));
      expect(requested, isNotEmpty);
      expect(requested, isNot(contains('Obsidian in:name,description')));

      ai.planCompleter.complete(modelPlan);
      await pending;

      final result = controller.discoveryResult!;
      expect(result.aiSource, 'model');
      expect(result.aiIntent, '开源本地笔记软件');
      expect(result.aiQueries, ['笔记', '同步']);
      expect(requested, isNot(contains('笔记 同步 in:name,description')));
      expect(requested, contains('Obsidian in:name,description'));
      expect(requested, contains('"notes app" in:name,description,readme'));
      expect(requested, contains('sync in:name,description,readme'));
      // 别名命中 + 两个 facet 覆盖的仓库排第一；仅有高 star 的宽泛结果靠后。
      expect(
        result.repositories.first.fullName,
        'obsidianmd/obsidian-releases',
      );
      expect(controller.searching, isFalse);
      expect(controller.aiSearching, isFalse);
      expect(controller.searchPhaseMessage, isEmpty);
    });

    test('模型分析失败回退字面规划，并在结果中标注未启用语义理解', () async {
      final ai = _FailingAiSearch();
      final store = _MemoryStore();
      final controller = AppController(
        store: AppStore(store: store),
        aiSearch: ai,
      );
      addTearDown(controller.dispose);
      // 固定为不触发在线翻译扩写的翻译源，避免测试依赖真实网络。
      controller.translation.loaded = true;
      controller.translation.settings = controller.translation.settings.clone()
        ..provider = TranslationProvider.openai;
      controller.discoveryOverride = GitHubDiscovery(
        cache: DiscoveryCache(store: store),
        apiGet: (url, options) async => GitHubApiResponse(
          statusCode: 200,
          body: jsonEncode({
            'items': [
              {'full_name': 'a/video-downloader', 'stargazers_count': 50},
            ],
          }),
        ),
      );
      await controller.search('找一个视频下载工具');
      expect(controller.discoveryResult!.aiSource, 'heuristic');
      expect(controller.discoveryResult!.repositories, isNotEmpty);
      expect(controller.searching, isFalse);
      expect(controller.searchPhaseMessage, isEmpty);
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

class _GatedAiSearch extends AiSearchController {
  final Completer<AiSearchPlan> planCompleter = Completer<AiSearchPlan>();

  _GatedAiSearch() : super(modelManager: FakeOfflineModelManagerNeverReady());

  @override
  Future<AiSearchPlan> analyze(String query) => planCompleter.future;
}

class _FailingAiSearch extends AiSearchController {
  _FailingAiSearch() : super(modelManager: FakeOfflineModelManagerNeverReady());

  @override
  Future<AiSearchPlan> analyze(String query) async {
    throw StateError('model crashed');
  }
}
