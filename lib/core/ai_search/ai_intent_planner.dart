/// AI 搜索的意图规划：把中文自然语言需求转成中英两组 GitHub 搜索关键词。
///
/// 纯 Dart 逻辑，不依赖推理库：
/// * [heuristicPlan] 零延迟回退 —— 用户点击搜索的瞬间就有一组可用关键词，
///   规则来自停用词裁剪与高频技术词的中英对照；
/// * [parseModelOutput] 解析本地小模型输出的 JSON，失败返回 null，
///   由调用方继续使用启发式结果，保证搜索永远有结果。
library;

import 'dart:convert' show JsonDecoder;

/// 一个能力/需求侧面，由模型理解需求后拆出。
///
/// zh/en 是同义词和技术表达，aliases 是可选的常见项目名（模型想不起来时
/// 必须为空，不能编造）。这些都是模型每次查询动态产出的，不做静态项目映射。
class AiFacet {
  final String facet;
  final List<String> zh;
  final List<String> en;
  final List<String> aliases;

  const AiFacet({
    required this.facet,
    this.zh = const [],
    this.en = const [],
    this.aliases = const [],
  });

  Map<String, dynamic> toJson() => {
    'facet': facet,
    if (zh.isNotEmpty) 'zh': zh,
    if (en.isNotEmpty) 'en': en,
    if (aliases.isNotEmpty) 'aliases': aliases,
  };
}

/// 模型直接建议的一条 GitHub 搜索表达式及范围。
class AiQuerySpec {
  final String q;
  final String scope;

  const AiQuerySpec({required this.q, this.scope = 'name_description'});

  Map<String, dynamic> toJson() => {'q': q, 'scope': scope};
}

/// 一次 AI 搜索的查询计划。
class AiSearchPlan {
  /// 识别出的用户意图摘要，用于在结果页展示。
  final String intent;

  /// 中文关键词（GitHub 站内中文内容同样可检索）。
  final String zh;

  /// 英文关键词。
  final String en;

  /// 计划来源：`model`（本地模型）、`translation`（模型未就绪时用在线
  /// 翻译扩写关键词）、`heuristic`（规则兜底）或 `heuristic-fallback`。
  final String source;

  /// 模型对用户真实需求的完整复述。
  final String need;

  /// 必须满足的能力/约束与加分项，用于重排而不是全部塞进 AND 查询。
  final List<String> mustHave;
  final List<String> niceToHave;

  /// 模型拆出的能力组及扩写词。
  final List<AiFacet> facets;

  /// 模型给出的结构化检索词（代码仍会校验与补齐作用域）。
  final List<AiQuerySpec> queries;

  const AiSearchPlan({
    required this.intent,
    required this.zh,
    required this.en,
    required this.source,
    this.need = '',
    this.mustHave = const [],
    this.niceToHave = const [],
    this.facets = const [],
    this.queries = const [],
  });

  bool get hasStructuredUnderstanding =>
      facets.isNotEmpty ||
      queries.isNotEmpty ||
      mustHave.isNotEmpty ||
      niceToHave.isNotEmpty;

  /// 传给 GitHub 搜索的去重关键词列表（保持 zh、en 顺序）。
  List<String> get terms => [
    if (zh.trim().isNotEmpty) zh.trim(),
    if (en.trim().isNotEmpty) en.trim(),
  ];

  /// 页面上展示的“理解结果”：优先展示模型拆出的能力组。
  List<String> get displayQueries {
    if (facets.isNotEmpty) {
      return [
        for (final facet in facets)
          if (facet.facet.trim().isNotEmpty) facet.facet.trim(),
      ].take(6).toList();
    }
    return terms;
  }

  /// 宽松兜底查询：只在某条精确查询零命中或全部查询无结果时使用。
  List<String> get fallbackQueries {
    if (facets.isNotEmpty) {
      final loose = <String>[];
      for (final facet in facets) {
        if (facet.en.isNotEmpty) loose.add(facet.en.first);
        if (facet.zh.isNotEmpty) loose.add(facet.zh.join(' '));
      }
      if (loose.isNotEmpty) return loose.take(6).toList();
    }
    if (source == 'translation') {
      // 翻译扩写结果通常是 3 个左右的核心词；再准备去掉末尾限定词的
      // 两词宽松版，避免全词 AND 在 README 里也零命中时直接无结果。
      final loose = <String>[...terms];
      final enTokens = _queryableEnglishTokens(en);
      if (enTokens.length > 2) loose.add(enTokens.take(2).join(' '));
      final zhTokens = zh
          .trim()
          .split(RegExp(r'\s+'))
          .where(
            (token) => token.isNotEmpty && !_genericZhTerms.contains(token),
          )
          .toList();
      if (zhTokens.length > 2) loose.add(zhTokens.take(2).join(' '));
      final unique = <String>[];
      final seen = <String>{};
      for (final raw in loose) {
        final query = raw.trim();
        if (query.isEmpty || !seen.add(query.toLowerCase())) continue;
        unique.add(query);
      }
      return unique;
    }
    return terms;
  }

  /// 真正发给 GitHub 的结构化搜索表达式。
  ///
  /// 结构化计划会把模型的理解结果编译成多条互补查询；旧版或无模型兜底仍走
  /// [buildGithubSearchQueries] 的单组字面查询。
  List<String> get githubQueries => hasStructuredUnderstanding
      ? compileStructuredGithubQueries(this)
      : buildGithubSearchQueries(intent: intent, zh: zh, en: en);

  String get summary => need.trim().isNotEmpty
      ? need.trim()
      : (intent.trim().isNotEmpty ? intent.trim() : zh.trim());

  Map<String, dynamic> toJson() => {
    'intent': intent,
    'need': need,
    'zh': zh,
    'en': en,
    if (mustHave.isNotEmpty) 'must_have': mustHave,
    if (niceToHave.isNotEmpty) 'nice_to_have': niceToHave,
    if (facets.isNotEmpty) 'concepts': [for (final f in facets) f.toJson()],
    if (queries.isNotEmpty) 'queries': [for (final q in queries) q.toJson()],
    'source': source,
  };
}

/// 是否是需要 AI 意图分析的中文自然语言查询。
///
/// 含有 CJK 字符、不是 URL / owner-repo / GitHub 搜索语法（带 `in:`、
/// `stars:`、`language:` 等限定符）的输入才交给 AI 搜索；纯英文关键词
/// 走原有直搜路径。
bool isNaturalLanguageQuery(String input) {
  final query = input.trim();
  if (query.isEmpty) return false;
  final lower = query.toLowerCase();
  if (lower.startsWith('http://') ||
      lower.startsWith('https://') ||
      lower.startsWith('www.') ||
      lower.startsWith('github.com/') ||
      lower.startsWith('huggingface.co/')) {
    return false;
  }
  // owner/repo、owner/repo/tree 等残缺链接不是自然语言。
  if (!query.contains(RegExp(r'\s')) &&
      RegExp(r'^[\w.-]+/[\w.-]+(/[\w./-]*)?$').hasMatch(query)) {
    return false;
  }
  // 已经是 GitHub 搜索语法的输入直接按原语义搜索。
  if (RegExp(r'\b(in:|stars:|language:|topic:|user:|org:|sort:|is:|archived:)')
      .hasMatch(lower)) {
    return false;
  }
  var han = 0;
  for (final rune in query.runes) {
    if ((rune >= 0x3400 && rune <= 0x4DBF) ||
        (rune >= 0x4E00 && rune <= 0x9FFF)) {
      han++;
    }
  }
  if (han >= 2) return true;
  // 英文自然语言：不是两三个关键词，而是带请求/描述结构的完整短语。
  // 例：`best open source local image generation ui with comfyui support`
  // 或 `how to download videos on android`。这类输入如果只做字面 AND
  // 搜索几乎必然零命中，需要进入意图分析/关键词扩写路径。
  final words = lower
      .split(RegExp(r'[^a-z0-9+#._-]+'))
      .where((w) => w.isNotEmpty)
      .toList();
  if (words.length < 4) return false;
  const cues = {
    'best',
    'how',
    'to',
    'for',
    'with',
    'that',
    'which',
    'can',
    'i',
    'my',
    'need',
    'want',
    'good',
    'looking',
    'find',
    'recommend',
    'recommendation',
    'local',
    'offline',
    'free',
    'support',
    'supports',
    'using',
    'without',
    'open',
    'source',
    'tool',
    'app',
    'software',
    'library',
    'framework',
    'ui',
    'android',
    'windows',
    'linux',
  };
  final cueHits = words.where(cues.contains).length;
  return cueHits >= 2 || words.length >= 7;
}

/// 引导词：出现在句首时对理解意图没有帮助，直接去掉。
final RegExp _leadingFillers = RegExp(
  // 注意备选项按长度从长到短排列：「找一个…」必须先匹配「一个」，
  // 否则正则会先吃掉单字「一」，把意图摘要截成「个能…」这种残句。
  r'^(帮我|请|我想|我想要|想要|想|需要|求|推荐|找(一个|一下|一|个|下)?|搜(一下|一|下)?|有什么|有没有|哪个|给我|帮忙)+',
);

/// 结尾的礼貌/泛化词：不影响搜索语义。
final RegExp _trailingFillers = RegExp(r'(下|啊|呢|吧|呀|么|吗|呗|了)$');

/// 高频技术词对照。模型不可用时用这张表把中文描述转成英文关键词；
/// 覆盖下载器、播放器、开发框架、AI、运维、桌面/安卓工具等常见意图。
const Map<String, String> _zhEnTerms = {
  '视频': 'video',
  '下载': 'downloader',
  '下载器': 'downloader',
  '电影': 'movie',
  '字幕': 'subtitle',
  '直播': 'livestream',
  '音乐': 'music',
  '播放器': 'player',
  '音频': 'audio',
  '电子书': 'ebook',
  '阅读': 'reader',
  '漫画': 'manga',
  '图片': 'image',
  '相册': 'photo album',
  '照片': 'photo',
  '截图': 'screenshot',
  '壁纸': 'wallpaper',
  '绘画': 'painting',
  '生图': 'image generation',
  '图片生成': 'image generation',
  '图像生成': 'image generation',
  '文生图': 'text to image',
  '图生图': 'image to image',
  '生视频': 'video generation',
  '视频生成': 'video generation',
  '文生视频': 'text to video',
  '模型': 'model',
  '大语言模型': 'llm',
  '推理框架': 'inference framework',
  '部署': 'deployment',
  '本地部署': 'local deployment',
  '本地': 'local',
  '离线': 'offline',
  '离线翻译': 'offline translation',
  '生成': 'generation',
  '界面': 'ui',
  '前端': 'frontend',
  '后端': 'backend',
  '客户端': 'client',
  '移动端': 'mobile',
  '手机端': 'mobile',
  '量化': 'quantization',
  '种子': 'torrent',
  '磁力': 'magnet',
  '便携': 'portable',
  '配置': 'config',
  '语音转文字': 'speech to text',
  '文字转语音': 'text to speech',
  '安卓应用': 'android app',
  '绘图': 'drawing',
  '作图': 'drawing',
  '动画': 'animation',
  '剪辑': 'video editing',
  '浏览器': 'browser',
  '广告': 'ad block',
  '屏蔽': 'block',
  '标签页': 'tab',
  '书签': 'bookmark',
  '代理': 'proxy',
  '加速': 'accelerator',
  '网络': 'network',
  '防火墙': 'firewall',
  '抓包': 'packet capture',
  '密码': 'password',
  '加密': 'encryption',
  '解密': 'decrypt',
  '翻译': 'translation',
  '词典': 'dictionary',
  '笔记': 'notes',
  '文档': 'documents',
  '知识库': 'knowledge base',
  '日记': 'journal',
  '待办': 'todo',
  '清单': 'checklist',
  '日历': 'calendar',
  '日程': 'schedule',
  '时间管理': 'time tracking',
  '专注': 'focus',
  '习惯': 'habit tracker',
  '记账': 'expense tracker',
  '理财': 'finance',
  '购物': 'shopping',
  '邮件': 'email',
  '聊天': 'chat',
  '即时通讯': 'messaging',
  '论坛': 'forum',
  '社区': 'community',
  '博客': 'blog',
  '网站': 'website',
  '建站': 'website builder',
  '服务器': 'server',
  '面板': 'panel',
  '运维': 'devops',
  '监控': 'monitoring',
  '日志': 'logging',
  '备份': 'backup',
  '同步': 'sync',
  '网盘': 'cloud drive',
  '自托管': 'self-hosted',
  '内网穿透': 'tunnel',
  'nas': 'nas',
  '智能家居': 'smart home',
  '物联网': 'iot',
  '串口': 'serial',
  '蓝牙': 'bluetooth',
  '输入法': 'ime',
  '键盘': 'keyboard',
  '启动器': 'launcher',
  '桌面': 'desktop',
  '窗口': 'window',
  '任务栏': 'taskbar',
  '文件管理': 'file manager',
  '清理': 'cleanup',
  '卸载': 'uninstaller',
  '压缩': 'compression',
  '解压': 'unzip',
  '格式转换': 'converter',
  'ocr': 'ocr',
  '文字识别': 'ocr',
  '语音识别': 'speech recognition',
  '语音合成': 'tts',
  '朗读': 'tts',
  '语音': 'voice',
  '人脸识别': 'face recognition',
  '图像识别': 'image recognition',
  '机器学习': 'machine learning',
  '深度学习': 'deep learning',
  '大模型': 'llm',
  '本地大模型': 'local llm',
  '推理': 'inference',
  '微调': 'fine-tune',
  '智能体': 'agent',
  '爬虫': 'crawler',
  '采集': 'scraper',
  '机器人': 'bot',
  '插件': 'plugin',
  '扩展': 'extension',
  '主题': 'theme',
  '图标': 'icons',
  '编辑器': 'editor',
  '代码': 'code',
  '编程': 'programming',
  '终端': 'terminal',
  '命令行': 'cli',
  '数据库': 'database',
  '缓存': 'cache',
  '消息队列': 'message queue',
  '游戏': 'game',
  '模拟器': 'emulator',
  '手游': 'mobile game',
  '挂机': 'macro',
  '自动化': 'automation',
  '测试': 'testing',
  '安全': 'security',
  '扫描': 'scanner',
  '渗透': 'pentest',
  '匿名': 'anonymous',
  '隐私': 'privacy',
  '安卓': 'android',
  '手机': 'android',
  '苹果': 'ios',
  'windows': 'windows',
  'linux': 'linux',
  'macos': 'macos',
  '显卡': 'gpu',
  'cuda': 'cuda',
  'cpu': 'cpu',
  'docker': 'docker',
  'k8s': 'kubernetes',
  'git': 'git',
  'ai': 'ai',
  '人工智能': 'ai',
  '开源': 'open source',
  '免费': 'free',
  '轻量级': 'lightweight',
  '跨平台': 'cross-platform',
  '可视化': 'visualization',
  '拖拽': 'drag and drop',
  '节点': 'node-based',
  '连线': 'node-based',
  '工作流': 'workflow',
  // 编程语言直接作为关键词与 language: 限定符的来源。
  'python': 'python',
  'java': 'java',
  'kotlin': 'kotlin',
  'golang': 'golang',
  'rust': 'rust',
  'javascript': 'javascript',
  'typescript': 'typescript',
  'flutter': 'flutter',
  'dart': 'dart',
  'swift': 'swift',
  'php': 'php',
  'ruby': 'ruby',
  'react': 'react',
  'vue': 'vue',
};

/// 完全没命中对照表时兜底用的功能词映射，避免英文关键词为空。
const Map<String, String> _categoryFallbacks = {
  '工具': 'tool',
  '软件': 'software',
  '应用': 'app',
  '程序': 'program',
  '框架': 'framework',
  '库': 'library',
  '项目': 'project',
  '开源项目': 'open source',
  '管理': 'manager',
  '助手': 'assistant',
  '系统': 'system',
  '平台': 'platform',
};

/// 英文停用词/请求词：提取搜索关键词时直接丢弃。
const Set<String> _enStopWords = {
  'a', 'an', 'the', 'and', 'or', 'but', 'if', 'then', 'so', 'of', 'in', 'on',
  'at', 'to', 'for', 'with', 'without', 'from', 'by', 'as', 'is', 'are', 'was',
  'were', 'be', 'been', 'being', 'am', 'do', 'does', 'did', 'doing', 'have',
  'has', 'had', 'having', 'i', 'me', 'my', 'we', 'our', 'you', 'your', 'it',
  'its', 'they', 'them', 'their', 'this', 'that', 'these', 'those', 'there',
  'here', 'what', 'which', 'who', 'whom', 'whose', 'when', 'where', 'why',
  'how', 'can', 'could', 'should', 'would', 'will', 'shall', 'may', 'might',
  'must', 'need', 'want', 'wanted', 'looking', 'find', 'search', 'searching',
  'recommend', 'recommendation', 'recommendations', 'suggest', 'suggestion',
  'best', 'good', 'great', 'top', 'nice', 'simple', 'easy', 'easiest', 'fast',
  'fastest', 'open', 'source', 'free', 'tool', 'tools', 'app', 'apps',
  'application', 'applications', 'software', 'program', 'programs', 'project',
  'projects', 'library', 'libraries', 'framework', 'frameworks', 'system',
  'platform', 'please', 'help', 'show', 'give', 'github', 'use', 'using',
  'used', 'supports', 'support', 'supported', 'supporting', 'something',
};

List<String> _extractEnglishKeywords(String text, {int limit = 8}) {
  final lower = text.toLowerCase().replaceAll(RegExp(r"['’]s\b"), '');
  final tokens = lower
      .split(RegExp(r'[^a-z0-9+#.]+'))
      .map((token) => token.replaceAll(RegExp(r'^[.\-]+|[.\-]+$'), ''))
      .where((token) => token.isNotEmpty && token.length > 1)
      .where((token) => !_enStopWords.contains(token))
      .toList();
  final seen = <String>{};
  final out = <String>[];
  for (final token in tokens) {
    if (!seen.add(token)) continue;
    out.add(token);
    if (out.length >= limit) break;
  }
  return out;
}

/// 启发式规划：去掉引导词、按标点与停用词切分，再查中英对照表。
///
/// 模型未下载或加载失败时仍然给出一组可用的中英关键词，保证点击即搜。
/// 纯英文自然语言输入会提取停用词之外的关键词，而不是整体直搜。
AiSearchPlan heuristicPlan(String query) {
  final raw = query.trim();
  final hasHan = RegExp(r'[\u3400-\u4DBF\u4E00-\u9FFF]').hasMatch(raw);
  if (!hasHan) {
    final keywords = _extractEnglishKeywords(raw);
    final fallback = raw
        .toLowerCase()
        .split(RegExp(r'\s+'))
        .where((w) => w.isNotEmpty)
        .take(4)
        .join(' ');
    final en = keywords.isEmpty ? fallback : keywords.join(' ');
    return AiSearchPlan(
      intent: raw,
      zh: '',
      en: en.isEmpty ? 'github' : en,
      source: 'heuristic',
    );
  }
  var zh = raw
      .replaceAll(_leadingFillers, '')
      .replaceAll(_trailingFillers, '')
      .trim();
  if (zh.isEmpty) zh = raw;

  // 按标点、连词与常见助词切成短语，逐段查表。
  final pieces = zh
      .split(
        RegExp(
          r'[,，。.！!？?、;；：:\s]+|'
          r'(?<=的)|(?<=能)|(?<=可以)|(?<=并且)|(?<=而且)|(?<=还有)|(?<=或者)|(?=支持)|(?=带)|(?=用)',
        ),
      )
      .map((piece) => piece.trim())
      .where((piece) => piece.isNotEmpty)
      .toList();

  final enWords = <String>[];
  final zhWords = <String>[];
  void matchPiece(String piece) {
    // 整段优先（如「本地大模型」），再从头开始贪心匹配最长词。
    final whole = _zhEnTerms[piece.toLowerCase()];
    if (whole != null) {
      enWords.add(whole);
      zhWords.add(piece);
      return;
    }
    var rest = piece;
    var offset = 0;
    while (rest.isNotEmpty) {
      var matched = false;
      for (var len = rest.length; len >= 1; len--) {
        final head = rest.substring(0, len).toLowerCase();
        final term = _zhEnTerms[head] ?? _categoryFallbacks[head];
        if (term != null) {
          enWords.add(term);
          zhWords.add(piece.substring(offset, offset + len));
          rest = rest.substring(len);
          offset += len;
          matched = true;
          break;
        }
      }
      if (!matched) {
        rest = rest.substring(1);
        offset++;
      }
    }
  }

  for (final piece in pieces) {
    matchPiece(piece);
  }
  final en = enWords.toSet().toList().take(6).join(' ');
  // 中文查询用命中的核心词（空格分隔）而不是整句：GitHub 对整句自然语言
  // 几乎无命中，拆成关键词后中文仓库描述才有可检索性。
  final zhKeywords = zhWords.toSet().toList().take(6).join(' ');
  return AiSearchPlan(
    intent: zh,
    zh: zhKeywords.isEmpty ? zh : zhKeywords,
    en: en.isEmpty ? 'github' : en,
    source: 'heuristic',
  );
}

/// 模型未就绪时的语义增强规划：用在线翻译把整句需求翻成英文，再提取
/// 英文技术关键词与词典命中的词合并，替代“只靠词典/字面”的启发式结果。
AiSearchPlan heuristicPlanWithTranslation(
  String query,
  String englishTranslation,
) {
  final base = heuristicPlan(query);
  // 翻译整句前先把通用短语剔除，避免把“open source / command line /
  // tool”这类类别词塞进 AND 查询。优先使用词典命中的高置信技术词（最多
  // 4 个）；词典只给出 0~1 个词时才从译文末尾补足核心宾语（英文技术
  // 短语的重心通常在句尾，例如 convert long links into QR codes）。
  final baseTokens = _queryableEnglishTokens(base.en).take(4).toList();
  final translated = _extractEnglishKeywords(
    englishTranslation.replaceAll(_genericEnPhrasePattern, ' '),
  ).where((token) => !_genericEnTerms.contains(token)).toList();
  if (translated.isEmpty) return base;
  final merged = <String>[...baseTokens];
  final seen = {...merged.map((word) => word.toLowerCase())};
  if (merged.length < 2) {
    final additions = <String>[];
    var total = merged.length;
    for (var i = translated.length - 1; i >= 0 && total < 3; i--) {
      final word = translated[i];
      if (seen.add(word.toLowerCase())) {
        additions.add(word);
        total++;
      }
    }
    merged.addAll(additions.reversed);
  }
  if (merged.isEmpty) return base;
  return AiSearchPlan(
    intent: base.intent,
    zh: base.zh,
    en: merged.join(' '),
    source: 'translation',
  );
}

/// 供 AI 搜索在模型未就绪时做翻译扩写：返回可读的英文短语。
String englishKeywordsForTranslation(String text) =>
    _extractEnglishKeywords(text, limit: 10).join(' ');

/// GitHub 仓库搜索里纯属“类别词”的英文词：单独出现会让查询过宽或过窄，
/// 组装查询时在没有更具体词的前提下剔除。
const Set<String> _genericEnTerms = {
  'tool',
  'tools',
  'app',
  'apps',
  'software',
  'program',
  'project',
  'framework',
  'library',
  'open source',
  'command line',
  'free',
  'cross-platform',
  'lightweight',
  'system',
  'platform',
  'github',
};

/// `_genericEnTerms` 里的多词项在按空白分词后永远匹配不到单个 token，
/// 因此在分词前先把它们从整句中剔除（兼容 open-source / command-line）。
final RegExp _genericEnPhrasePattern = RegExp(
  r'\b(?:open[\s-]+source|command[\s-]+line)\b',
  caseSensitive: false,
);

/// 拆成可用于 GitHub 搜索表达式的英文 token：剔除停用词、通用类别词、
/// 无意义占位 `github`，并保持原文顺序。
List<String> _queryableEnglishTokens(String text) {
  return _splitQueryTokens(text.replaceAll(_genericEnPhrasePattern, ' '))
      .where(
        (token) =>
            token.isNotEmpty &&
            token != 'github' &&
            !_genericEnTerms.contains(token),
      )
      .toList();
}

const Set<String> _genericZhTerms = {
  '工具',
  '软件',
  '应用',
  '程序',
  '框架',
  '库',
  '项目',
  '系统',
  '平台',
  '开源',
  '免费',
  '跨平台',
  '轻量级',
};

/// 用户在句子里明确点名的编程语言 → GitHub `language:` 取值。
const Map<String, String> _languageNames = {
  'python': 'Python',
  'java': 'Java',
  'kotlin': 'Kotlin',
  'golang': 'Go',
  'rust': 'Rust',
  'c++': 'C++',
  'cpp': 'C++',
  'c#': 'C#',
  'csharp': 'C#',
  'javascript': 'JavaScript',
  'js': 'JavaScript',
  'typescript': 'TypeScript',
  'ts': 'TypeScript',
  'flutter': 'Dart',
  'dart': 'Dart',
  'swift': 'Swift',
  'php': 'PHP',
  'ruby': 'Ruby',
  'scala': 'Scala',
  'lua': 'Lua',
  'react': 'JavaScript',
  'vue': 'Vue',
};

String? _detectLanguage(String text) {
  final lower = text.toLowerCase();
  for (final entry in _languageNames.entries) {
    final key = entry.key;
    if (RegExp(r'^[a-z0-9+#]+$').hasMatch(key)) {
      // 拉丁词按词边界匹配，避免把 English 里的 go/js 当成语言。
      if (RegExp('(?<![a-z0-9+#])${RegExp.escape(key)}(?![a-z0-9+#])')
          .hasMatch(lower)) {
        return entry.value;
      }
    } else if (lower.contains(key)) {
      return entry.value;
    }
  }
  return null;
}

List<String> _splitQueryTokens(String value) {
  return value
      .toLowerCase()
      .split(RegExp(r'''[\s,，。;；、/\\|()（）\[\]【】"“”'`]+'''))
      .map((token) => token.trim())
      .where((token) => token.isNotEmpty)
      .toList();
}

/// 把关键词计划组装成 GitHub 支持的搜索表达式。
///
/// 例如「视频 下载 工具 / video downloader tool」会生成：
/// * `video downloader in:name,description`
/// * `视频 下载 in:name,description,readme`
///
/// 用户明确指定语言时追加 `language:Python` 之类的限定符。
List<String> buildGithubSearchQueries({
  required String intent,
  required String zh,
  required String en,
}) {
  final language = _detectLanguage('$intent $zh $en');

  // GitHub repo 搜索按空格做 AND，关键词堆到 5 个以上几乎必然零命中，
  // 还会白白消耗一次搜索额度并多等一轮放宽。最多保留 4 个核心词。
  var enTokens = _queryableEnglishTokens(en);
  final languageKey = language?.toLowerCase();
  if (language != null) {
    enTokens = enTokens.where((token) => token != languageKey).toList();
  }
  if (language == 'Dart') {
    enTokens = enTokens.where((t) => t != 'flutter' && t != 'dart').toList();
  }
  enTokens = enTokens.take(4).toList();

  var zhTokens = _splitQueryTokens(zh);
  final filteredZh = zhTokens
      .where(
        (token) => !_genericZhTerms.contains(token) && token != languageKey,
      )
      .toList();
  if (filteredZh.isNotEmpty) zhTokens = filteredZh;
  zhTokens = zhTokens.take(4).toList();

  final queries = <String>[];
  if (enTokens.isNotEmpty) {
    final langPart = language == null ? '' : ' language:$language';
    queries.add('${enTokens.join(' ')} in:name,description$langPart');
  }
  if (zhTokens.isNotEmpty) {
    final langPart = language == null ? '' : ' language:$language';
    queries.add('${zhTokens.join(' ')} in:name,description,readme$langPart');
  }
  if (queries.isEmpty) {
    final fallback = en.trim().isNotEmpty
        ? en.trim()
        : (zh.trim().isNotEmpty ? zh.trim() : intent.trim());
    if (fallback.isNotEmpty) {
      queries.add('$fallback in:name,description,readme');
    }
  }
  // 同一表达式只发一次；保持英文精确查询在前。
  return queries.toSet().take(3).toList();
}

String _normalizeFacetScope(String raw) {
  final lower = raw.toLowerCase().replaceAll(RegExp(r'[\s-]+'), '_');
  if (lower.contains('readme')) return 'name,description,readme';
  if (lower.contains('name') && lower.contains('description')) {
    return 'name,description';
  }
  if (lower.contains('topic')) return 'name,description,topics';
  if (lower.contains('name')) return 'name';
  return 'name,description';
}

String _quoteIfPhrase(String term) {
  final cleaned = term.replaceAll('"', '').trim();
  if (cleaned.isEmpty) return '';
  return cleaned.contains(RegExp(r'\s')) ? '"$cleaned"' : cleaned;
}

/// 把模型的结构化理解结果编译成 4~6 条互补的 GitHub 查询。
///
/// 每一条只承担一个召回目标，避免把多个能力 AND 在一起导致零命中：
/// 1. 模型给出的项目别名/精确查询（仅模型主动给出时才使用）；
/// 2. 每个能力 facet 一条英文技术表达查询（优先 README 范围，提高召回）；
/// 3. 一条中文同义词并集查询，照顾中文 README；
/// 4. 模型直接生成的 queries（如果与前面不同）。
///
/// 所有查询都走 GitHub 默认的 best match 排序（调用方不再强制 sort=stars）；
/// “本地/离线/开源/热门”等约束保留在 must_have/nice_to_have，由重排打分。
List<String> compileStructuredGithubQueries(AiSearchPlan plan) {
  final queries = <String>[];
  final seen = <String>{};
  void add(String query) {
    final cleaned = query.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (cleaned.isEmpty) return;
    final key = cleaned.toLowerCase().replaceAll('"', '');
    if (seen.add(key)) queries.add(cleaned);
  }

  String withScope(String raw, String scope) {
    final q = raw.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (q.isEmpty) return '';
    if (RegExp(r'\bin:', caseSensitive: false).hasMatch(q)) return q;
    return '$q in:$scope';
  }

  // 1) 别名：只使用模型这次动态给出的项目名，不做静态映射。
  var aliasCount = 0;
  for (final facet in plan.facets) {
    for (final alias in facet.aliases) {
      final cleaned = alias.replaceAll('"', '').trim();
      if (cleaned.isEmpty) continue;
      add('${_quoteIfPhrase(cleaned)} in:name,description');
      aliasCount++;
      if (aliasCount >= 2) break;
    }
    if (aliasCount >= 2) break;
  }

  // 2) 核心能力组合查询：覆盖全部核心 facet 交集（通常最相关、命中量适中），
  // 例如 image generation video generation workflow in:name,description,readme。
  final combinedTerms = <String>[];
  for (final facet in plan.facets) {
    if (facet.en.isEmpty) continue;
    final term = facet.en.first.replaceAll('"', '').trim();
    if (term.isNotEmpty) combinedTerms.add(term);
    if (combinedTerms.length >= 3) break;
  }
  if (combinedTerms.length >= 2) {
    add('${combinedTerms.join(' ')} in:name,description,readme');
  }

  // 3) 模型主动给出的检索词：校验并补齐 in: 范围，最多取 2 条。
  for (final spec in plan.queries.take(2)) {
    add(withScope(spec.q, _normalizeFacetScope(spec.scope)));
  }

  // 4) 每个 facet 取一个英文技术表达单独召回（并集补充，避免跨 facet AND）。
  var facetCount = 0;
  for (final facet in plan.facets) {
    if (facet.en.isEmpty) continue;
    final phrase = _quoteIfPhrase(facet.en.first);
    if (phrase.isNotEmpty) add('$phrase in:name,description,readme');
    facetCount++;
    if (facetCount >= 2) break;
  }

  // 5) 中文查询：把各 facet 的首个中文同义词拼成一条宽松查询。
  final zhTerms = <String>[];
  for (final facet in plan.facets) {
    if (facet.zh.isEmpty) continue;
    final term = facet.zh.first.replaceAll('"', '').trim();
    if (term.isNotEmpty && !zhTerms.contains(term)) zhTerms.add(term);
    if (zhTerms.length >= 3) break;
  }
  if (zhTerms.isNotEmpty) {
    add('${zhTerms.join(' ')} in:name,description,readme');
  }

  // 6) 仍然不足时用 zh/en 兜底补足至少一条。
  if (queries.isEmpty) {
    final en = _quoteIfPhrase(plan.en);
    final zh = plan.zh.trim();
    if (en.isNotEmpty) add('$en in:name,description,readme');
    if (zh.isNotEmpty) add('$zh in:name,description,readme');
  }
  if (queries.isEmpty) {
    final intent = plan.intent.trim();
    if (intent.isNotEmpty) add('$intent in:name,description,readme');
  }
  return queries.take(6).toList();
}

String _readPlainString(Object? value) {
  if (value is String) return value.trim();
  if (value is List) {
    return value
        .whereType<String>()
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .join(' ')
        .trim();
  }
  return '';
}

List<String> _readStringList(Object? value) {
  if (value is String) {
    final trimmed = value.trim();
    if (trimmed.isEmpty) return const [];
    return [trimmed];
  }
  if (value is List) {
    return [
      for (final item in value)
        if (item is String && item.trim().isNotEmpty) item.trim(),
    ];
  }
  return const [];
}

List<AiFacet> _readFacets(Object? value) {
  if (value is! List) return const [];
  final result = <AiFacet>[];
  for (final item in value) {
    if (item is! Map) continue;
    final map = item.cast<Object?, Object?>();
    final name = _readPlainString(
      map['facet'] ?? map['name'] ?? map['capability'],
    );
    final zh = _readStringList(map['zh'] ?? map['zh_terms'] ?? map['中文']);
    final en = _readStringList(
      map['en'] ?? map['en_terms'] ?? map['terms'] ?? map['english'],
    );
    final aliases = _readStringList(
      map['aliases'] ?? map['project_aliases'] ?? map['projects'],
    );
    if (name.isEmpty && zh.isEmpty && en.isEmpty && aliases.isEmpty) continue;
    result.add(
      AiFacet(
        facet: name.isEmpty ? (zh.isNotEmpty ? zh.first : en.first) : name,
        zh: zh,
        en: en,
        aliases: aliases,
      ),
    );
    if (result.length >= 8) break;
  }
  return result;
}

List<AiQuerySpec> _readQuerySpecs(Object? value) {
  if (value is! List) return const [];
  final result = <AiQuerySpec>[];
  for (final item in value) {
    if (item is String) {
      final q = item.trim();
      if (q.isNotEmpty) result.add(AiQuerySpec(q: q));
    } else if (item is Map) {
      final map = item.cast<Object?, Object?>();
      final q = _readPlainString(map['q'] ?? map['query'] ?? map['terms']);
      if (q.isEmpty) continue;
      final scope = _readPlainString(
        map['scope'] ?? map['in'] ?? map['field'] ?? 'name_description',
      );
      result.add(
        AiQuerySpec(q: q, scope: scope.isEmpty ? 'name_description' : scope),
      );
    }
    if (result.length >= 8) break;
  }
  return result;
}

/// 从模型输出里解析查询计划。容忍 Markdown 围栏与前后噪声。
///
/// 新格式优先读取 need / must_have / nice_to_have / concepts / queries；
/// 同时兼容旧模型输出的 `{"intent","zh","en"}`。只有理解结果与关键词全部
/// 为空时才视为失败。
AiSearchPlan? parseModelOutput(String raw) {
  if (raw.trim().isEmpty) return null;
  var text = raw.trim();
  final fence = RegExp(r'```[A-Za-z]*\s*([\s\S]*?)```').firstMatch(text);
  if (fence != null) text = fence.group(1)!.trim();
  final start = text.indexOf('{');
  final end = text.lastIndexOf('}');
  if (start < 0 || end <= start) return null;
  final jsonText = text.substring(start, end + 1);
  Map<String, dynamic> decoded;
  try {
    decoded = (const JsonDecoder().convert(jsonText) as Map)
        .cast<String, dynamic>();
  } on FormatException {
    return null;
  }
  String read(String key) => _readPlainString(decoded[key]);

  final need = read('need');
  final intentRaw = read('intent');
  final mustHave = _readStringList(decoded['must_have'] ?? decoded['mustHave']);
  final niceToHave = _readStringList(
    decoded['nice_to_have'] ?? decoded['niceToHave'],
  );
  final facets = _readFacets(
    decoded['concepts'] ?? decoded['facets'] ?? decoded['capabilities'],
  );
  final queries = _readQuerySpecs(
    decoded['queries'] ?? decoded['search_queries'],
  );

  var zh = read('zh');
  var en = read('en');
  if (zh.isEmpty && facets.isNotEmpty) {
    zh = [
      for (final facet in facets)
        if (facet.zh.isNotEmpty) facet.zh.first,
    ].join(' ').trim();
  }
  if (en.isEmpty && facets.isNotEmpty) {
    en = [
      for (final facet in facets)
        if (facet.en.isNotEmpty) facet.en.first,
    ].join(' ').trim();
  }
  final hasUnderstanding =
      need.isNotEmpty ||
      mustHave.isNotEmpty ||
      niceToHave.isNotEmpty ||
      facets.isNotEmpty ||
      queries.isNotEmpty;
  if (zh.isEmpty && en.isEmpty && !hasUnderstanding) return null;
  final intent = intentRaw.isNotEmpty
      ? intentRaw
      : (need.isNotEmpty ? need : zh);
  return AiSearchPlan(
    intent: intent,
    zh: zh.isEmpty ? en : zh,
    en: en.isEmpty ? zh : en,
    source: 'model',
    need: need,
    mustHave: mustHave,
    niceToHave: niceToHave,
    facets: facets,
    queries: queries,
  );
}
