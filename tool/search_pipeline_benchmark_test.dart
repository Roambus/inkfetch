import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/ai_search/ai_intent_planner.dart';
import 'package:inkfetch/core/discovery.dart';

/// 离线可复现的搜索前后对比基准。
///
/// 语料模拟真实 GitHub 搜索结果的 name/description/topics/README 文本与 star；
/// 旧流程：启发式词表规划 → 单组字面 AND 查询 → 旧关键词重排；
/// 新流程：模型结构化理解（facet/constraints/queries）→ 互补多查询 → facet 覆盖重排。
/// 重点验证模型不输出 ComfyUI 别名时，仅靠扩写检索词 + facet 重排能否召回。
void main() {
  test('搜索流水线改前（启发式字面）与改后（模型理解+facet 重排）对比', () {
    GitHubRepository repo(
      String fullName,
      String description,
      int stars, {
      List<String> topics = const [],
      String language = 'Python',
      String readme = '',
    }) => GitHubRepository(
      owner: fullName.split('/').first,
      name: fullName.split('/').last,
      fullName: fullName,
      description: description,
      topics: topics,
      language: language,
      defaultBranch: 'main',
      htmlUrl: 'https://github.com/$fullName',
      stars: stars,
    );

    final corpus = [
      repo(
        'Comfy-Org/ComfyUI',
        'The most powerful and modular diffusion model GUI, api and backend with a graph/nodes interface.',
        151851,
        topics: [
          'stable-diffusion',
          'image-generation',
          'video-generation',
          'workflow',
        ],
        readme:
            'ComfyUI is a node-based workflow interface for image generation, '
            'text-to-image, stable diffusion, video generation and text-to-video. '
            'It can run locally and offline on your own GPU.',
      ),
      repo(
        'AUTOMATIC1111/stable-diffusion-webui',
        'Stable Diffusion web UI for image generation',
        160000,
        topics: ['stable-diffusion', 'image-generation'],
        readme: 'Text-to-image web interface for stable diffusion models. Local install.',
      ),
      repo(
        'invoke-ai/InvokeAI',
        'Image generation studio for stable diffusion and creative professionals',
        25000,
        topics: ['stable-diffusion', 'image-generation'],
        readme: 'Professional text-to-image creative studio, local deployment.',
      ),
      repo(
        'zai-org/CogVideo',
        'Text-to-video and video generation models',
        13402,
        topics: ['video-generation', 'text-to-video'],
        readme: 'Video generation and text-to-video diffusion models.',
      ),
      repo(
        'Lightricks/LTX-Video',
        'Video generation model with text-to-video and image-to-video',
        11759,
        topics: ['video-generation'],
        readme: 'Video generation toolkit.',
      ),
      repo(
        'yt-dlp/yt-dlp',
        'A feature-rich command-line audio/video downloader',
        100000,
        topics: ['video-downloader', 'downloader'],
        language: 'Python',
        readme: 'Download video and audio from YouTube and many sites.',
      ),
      repo(
        'mxrch/GHunt',
        'A video downloader and OSINT toolkit',
        17000,
        topics: ['video-downloader'],
        readme: 'Video download tool.',
      ),
      repo(
        'ggml-org/llama.cpp',
        'LLM inference in C/C++ for local deployment',
        80000,
        topics: ['llm', 'inference', 'local-llm'],
        language: 'C++',
        readme: 'Run large language models locally with CPU and GPU acceleration. Offline inference framework.',
      ),
      repo(
        'ollama/ollama',
        'Get up and running with local large language models',
        140000,
        topics: ['llm', 'local-llm', 'llm-inference'],
        language: 'Go',
        readme: 'Local LLM runtime and inference server, supports GPU acceleration.',
      ),
      repo(
        'obsproject/obs-studio',
        'OBS Studio - Free and open source software for video recording and live streaming.',
        62000,
        topics: ['screen-recorder', 'live-streaming', 'recording'],
        language: 'C',
        readme: 'Open source screen recorder and live streaming software with plugins/extensions.',
      ),
      repo(
        'flameshot-org/flameshot',
        'Powerful yet simple to use screenshot software',
        26000,
        topics: ['screenshot', 'screen-capture'],
        language: 'C++',
        readme: 'Screenshot capture and annotation tool.',
      ),
      repo(
        'kiwibrowser/src.next',
        'Android browser based on Chromium with extension support and ad blocking',
        3000,
        topics: ['android-browser', 'adblock', 'extensions'],
        language: 'Kotlin',
        readme: 'Android browser supporting desktop extensions and ad blocker.',
      ),
      repo(
        'mozilla-mobile/firefox-android',
        'Firefox for Android with extension support',
        2800,
        topics: ['android-browser', 'extensions'],
        language: 'Kotlin',
        readme: 'Android web browser with add-ons support.',
      ),
      repo(
        'famous/unrelated-chat',
        'A huge unrelated chat application',
        150000,
        topics: ['chat', 'messaging'],
        readme: 'Realtime chat app with notifications.',
      ),
    ];

    List<String> tokensOf(String text) => text
        .toLowerCase()
        .split(RegExp(r'[^a-z0-9\u4e00-\u9fff-]+'))
        .map((e) => e.replaceAll(RegExp(r'^-|-$'), ''))
        .where((e) => e.isNotEmpty)
        .toList();

    final corpusReadme = {
      for (final r in corpus) r.fullName: _readmes[r.fullName] ?? '',
    };

    /// 简化但语义接近 GitHub 搜索：每个词 AND 命中在 in: 指定字段里。
    List<GitHubRepository> simulateSearch(String expression) {
      final scopeMatch = RegExp(
        r'\s+in:([a-z,]+)\s*$',
        caseSensitive: false,
      ).firstMatch(expression);
      final scope = (scopeMatch?.group(1) ?? 'name,description,readme')
          .toLowerCase()
          .split(',')
          .toSet();
      final q =
          (scopeMatch == null
                  ? expression
                  : expression.substring(0, scopeMatch.start))
              .replaceAll('"', '')
              .trim()
              .toLowerCase();
      final tokens = tokensOf(q);
      if (tokens.isEmpty) return const [];
      bool matches(GitHubRepository repo) {
        final fields = <String>[
          if (scope.contains('name'))
            '${repo.name} ${repo.owner}'.toLowerCase(),
          if (scope.contains('description')) repo.description.toLowerCase(),
          if (scope.contains('topics')) repo.topics.join(' ').toLowerCase(),
          if (scope.contains('readme'))
            corpusReadme[repo.fullName]!.toLowerCase(),
        ].join(' ');
        return tokens.every(fields.contains);
      }

      return corpus.where(matches).toList()
        ..sort((a, b) => b.stars.compareTo(a.stars));
    }

    // 每个用例：中文需求、目标仓库、模拟本地模型输出（均不包含目标项目别名，
    // 证明召回依赖模型扩写检索词 + facet 重排，而不是静态项目映射表）。
    final cases = <({String query, String target, String modelJson})>[
      (
        query: '本地部署生图生视频模型',
        target: 'Comfy-Org/ComfyUI',
        modelJson: jsonEncode({
          'need': '本地部署一个能生图、生视频的模型工具',
          'must_have': ['本地部署', '图像生成', '视频生成'],
          'nice_to_have': ['节点工作流'],
          'concepts': [
            {
              'facet': '图像生成',
              'zh': ['生图', '文生图'],
              'en': ['image generation', 'text-to-image', 'stable diffusion'],
              'aliases': [],
            },
            {
              'facet': '视频生成',
              'zh': ['生视频', '文生视频'],
              'en': ['video generation', 'text-to-video'],
              'aliases': [],
            },
            {
              'facet': '工作流',
              'zh': ['工作流'],
              'en': ['workflow', 'node-based workflow'],
              'aliases': [],
            },
          ],
          'queries': [
            {
              'q': 'image generation video generation workflow',
              'scope': 'readme',
            },
          ],
        }),
      ),
      (
        query: '找一个能把视频下载下来的工具',
        target: 'yt-dlp/yt-dlp',
        modelJson: jsonEncode({
          'need': '下载在线视频的工具',
          'must_have': ['视频下载'],
          'concepts': [
            {
              'facet': '视频下载',
              'zh': ['视频下载'],
              'en': ['video downloader', 'download video'],
              'aliases': [],
            },
          ],
          'queries': [
            {'q': 'video downloader', 'scope': 'name_description'},
          ],
        }),
      ),
      (
        query: '本地跑大语言模型的推理框架',
        target: 'ggml-org/llama.cpp',
        modelJson: jsonEncode({
          'need': '在本地运行大语言模型的推理框架，支持硬件加速',
          'must_have': ['本地运行', '大语言模型', '推理'],
          'nice_to_have': ['GPU 加速'],
          'concepts': [
            {
              'facet': '本地大模型推理',
              'zh': ['本地 大模型 推理'],
              'en': ['llm inference', 'local llm', 'run locally'],
              'aliases': [],
            },
            {
              'facet': '硬件加速',
              'zh': ['显卡加速'],
              'en': ['gpu acceleration', 'cpu gpu'],
              'aliases': [],
            },
          ],
          'queries': [
            {'q': 'llm inference local', 'scope': 'name_description'},
          ],
        }),
      ),
      (
        query: '开源的屏幕录制和直播推流软件',
        target: 'obsproject/obs-studio',
        modelJson: jsonEncode({
          'need': '开源录屏并直播推流的软件',
          'must_have': ['屏幕录制', '直播推流', '开源'],
          'concepts': [
            {
              'facet': '屏幕录制',
              'zh': ['录屏', '屏幕录制'],
              'en': ['screen recorder', 'recording'],
              'aliases': [],
            },
            {
              'facet': '直播推流',
              'zh': ['直播'],
              'en': ['live streaming', 'streaming'],
              'aliases': [],
            },
          ],
          'queries': [
            {
              'q': 'screen recorder live streaming',
              'scope': 'name_description',
            },
          ],
        }),
      ),
      (
        query: '安卓上能装扩展的广告拦截浏览器',
        target: 'kiwibrowser/src.next',
        modelJson: jsonEncode({
          'need': '安卓手机浏览器，支持安装扩展并能拦截广告',
          'must_have': ['Android', '浏览器扩展', '广告拦截'],
          'concepts': [
            {
              'facet': '安卓浏览器',
              'zh': ['安卓浏览器'],
              'en': ['android browser', 'firefox android'],
              'aliases': [],
            },
            {
              'facet': '扩展与广告拦截',
              'zh': ['广告拦截', '扩展'],
              'en': ['extension support', 'ad blocking', 'adblock'],
              'aliases': [],
            },
          ],
          'queries': [
            {'q': 'android browser ad blocking extensions', 'scope': 'readme'},
          ],
        }),
      ),
      (
        query: '网页截图并标注的工具',
        target: 'flameshot-org/flameshot',
        modelJson: jsonEncode({
          'need': '截图后能标注的桌面工具',
          'must_have': ['截图', '标注'],
          'concepts': [
            {
              'facet': '截图标注',
              'zh': ['截图', '标注'],
              'en': ['screenshot', 'screen capture', 'annotation'],
              'aliases': [],
            },
          ],
          'queries': [
            {'q': 'screenshot annotation', 'scope': 'name_description'},
          ],
        }),
      ),
    ];

    var oldTop3 = 0;
    var oldRecall10 = 0;
    var oldZero = 0;
    var oldRequests = 0;
    var newTop3 = 0;
    var newRecall10 = 0;
    var newZero = 0;
    var newRequests = 0;

    for (final c in cases) {
      // ---- 旧流程：启发式关键词表 + 单组字面查询 + 旧关键词重排 ----
      final oldPlan = heuristicPlan(c.query);
      final oldQueries = oldPlan.githubQueries.toSet().toList();
      oldRequests += oldQueries.length;
      final oldSeen = <String>{};
      final oldMerged = <GitHubRepository>[];
      for (final q in oldQueries) {
        for (final r in simulateSearch(q)) {
          if (oldSeen.add(r.fullName)) oldMerged.add(r);
        }
      }
      if (oldMerged.isEmpty) {
        oldZero++;
        for (final q in oldPlan.fallbackQueries) {
          oldRequests++;
          for (final r in simulateSearch(q)) {
            if (oldSeen.add(r.fullName)) oldMerged.add(r);
          }
        }
      }
      final oldRanked = rankRepositoriesByRelevance(
        oldMerged,
        terms: oldPlan.terms,
        intent: oldPlan.intent,
      );
      final oldIndex = oldRanked.indexWhere((r) => r.fullName == c.target);
      if (oldIndex >= 0 && oldIndex < 3) oldTop3++;
      if (oldIndex >= 0 && oldIndex < 10) oldRecall10++;

      // ---- 新流程：模型结构化理解 + 多查询互补 + facet 重排 + README 摘要 ----
      final newPlan = parseModelOutput(c.modelJson)!;
      final newQueries = newPlan.githubQueries.toSet().toList();
      newRequests += newQueries.length;
      final newSeen = <String>{};
      final newMerged = <GitHubRepository>[];
      for (final q in newQueries) {
        for (final r in simulateSearch(q)) {
          if (newSeen.add(r.fullName)) newMerged.add(r);
        }
      }
      if (newMerged.isEmpty) {
        newZero++;
        for (final q in newPlan.fallbackQueries) {
          newRequests++;
          for (final r in simulateSearch(q)) {
            if (newSeen.add(r.fullName)) newMerged.add(r);
          }
        }
      }
      final newRanked = rankRepositoriesByPlan(
        newMerged,
        newPlan,
        readmeTextByRepo: corpusReadme,
      );
      final newIndex = newRanked.indexWhere((r) => r.fullName == c.target);
      if (newIndex >= 0 && newIndex < 3) newTop3++;
      if (newIndex >= 0 && newIndex < 10) newRecall10++;

      // ignore: avoid_print
      print(
        'CASE "${c.query}" target=${c.target}\n'
        '  OLD source=${oldPlan.source} queries=${oldQueries.length} '
        'candidates=${oldRanked.length} rank=${oldIndex < 0 ? 'miss' : oldIndex + 1}\n'
        '  NEW queries=${newQueries.length} candidates=${newRanked.length} '
        'rank=${newIndex < 0 ? 'miss' : newIndex + 1} '
        'top3=${newRanked.take(3).map((r) => r.fullName).join(', ')}',
      );
    }

    // ignore: avoid_print
    print(
      'SUMMARY cases=${cases.length}\n'
      '  OLD top3=$oldTop3/${cases.length} recall@10=$oldRecall10/${cases.length} '
      'zeroResult=$oldZero/${cases.length} requests=$oldRequests\n'
      '  NEW top3=$newTop3/${cases.length} recall@10=$newRecall10/${cases.length} '
      'zeroResult=$newZero/${cases.length} requests=$newRequests',
    );

    expect(newZero, 0);
    expect(newTop3, cases.length);
    expect(newRecall10, cases.length);
    expect(newTop3, greaterThan(oldTop3));
    expect(newRecall10, greaterThanOrEqualTo(oldRecall10));
  });
}

const _readmes = <String, String>{
  'Comfy-Org/ComfyUI': 'node-based workflow image generation text-to-image stable diffusion video generation text-to-video locally offline',
  'AUTOMATIC1111/stable-diffusion-webui': 'text-to-image stable diffusion image generation web interface local install',
  'invoke-ai/InvokeAI':
      'text-to-image stable diffusion image generation studio local deployment',
  'zai-org/CogVideo': 'video generation text-to-video diffusion models',
  'Lightricks/LTX-Video': 'video generation text-to-video image-to-video',
  'yt-dlp/yt-dlp': 'download video and audio from youtube many sites',
  'mxrch/GHunt': 'video downloader osint toolkit',
  'ggml-org/llama.cpp': 'run large language models locally cpu gpu acceleration offline inference llm inference',
  'ollama/ollama': 'local llm runtime inference server gpu acceleration',
  'obsproject/obs-studio':
      'open source screen recorder live streaming software plugins extensions',
  'flameshot-org/flameshot': 'screenshot capture annotation tool',
  'kiwibrowser/src.next':
      'android browser chromium extension support ad blocking adblock',
  'mozilla-mobile/firefox-android': 'android browser add-ons extension support',
  'famous/unrelated-chat': 'realtime chat app notifications',
};
