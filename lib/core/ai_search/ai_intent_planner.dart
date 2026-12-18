/// AI 搜索的意图规划：把中文自然语言需求转成中英两组 GitHub 搜索关键词。
///
/// 纯 Dart 逻辑，不依赖推理库：
/// * [heuristicPlan] 零延迟回退 —— 用户点击搜索的瞬间就有一组可用关键词，
///   规则来自停用词裁剪与高频技术词的中英对照；
/// * [parseModelOutput] 解析本地小模型输出的 JSON，失败返回 null，
///   由调用方继续使用启发式结果，保证搜索永远有结果。
library;

import 'dart:convert' show JsonDecoder;

/// 一次 AI 搜索的查询计划。
class AiSearchPlan {
  /// 识别出的用户意图摘要，用于在结果页展示。
  final String intent;

  /// 中文关键词（GitHub 站内中文内容同样可检索）。
  final String zh;

  /// 英文关键词。
  final String en;

  /// 计划来源：`model`（本地模型）或 `heuristic`（规则）。
  final String source;

  const AiSearchPlan({
    required this.intent,
    required this.zh,
    required this.en,
    required this.source,
  });

  /// 传给 GitHub 搜索的去重关键词列表（保持 zh、en 顺序）。
  List<String> get terms => [
    if (zh.trim().isNotEmpty) zh.trim(),
    if (en.trim().isNotEmpty) en.trim(),
  ];

  /// 真正发给 GitHub 的结构化搜索表达式（带 `in:` / `language:` 限定符）。
  /// 不再是自然语言整句直搜，命中范围限定在仓库名、描述、主题与 README。
  List<String> get githubQueries =>
      buildGithubSearchQueries(intent: intent, zh: zh, en: en);

  Map<String, dynamic> toJson() => {
    'intent': intent,
    'zh': zh,
    'en': en,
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
  return han >= 2;
}

/// 引导词：出现在句首时对理解意图没有帮助，直接去掉。
final RegExp _leadingFillers = RegExp(
  r'^(帮我|请|我想|我想要|想要|想|需要|求|推荐|找(一|一?个|下)?|搜(一)?下?|有什么|有没有|哪个|给我|帮忙)+',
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
  '画画': 'painting',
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

/// 启发式规划：去掉引导词、按标点与停用词切分，再查中英对照表。
///
/// 模型未下载或加载失败时仍然给出一组可用的中英关键词，保证点击即搜。
AiSearchPlan heuristicPlan(String query) {
  final raw = query.trim();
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
  'free',
  'cross-platform',
  'lightweight',
  'system',
  'platform',
  'github',
};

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
  final languageKey = language?.toLowerCase();

  var enTokens = _splitQueryTokens(en);
  final filteredEn = enTokens
      .where(
        (token) => !_genericEnTerms.contains(token) && token != languageKey,
      )
      .toList();
  if (filteredEn.isNotEmpty) enTokens = filteredEn;
  if (language == 'Dart') {
    enTokens = enTokens.where((t) => t != 'flutter' && t != 'dart').toList();
  }

  var zhTokens = _splitQueryTokens(zh);
  final filteredZh = zhTokens
      .where(
        (token) => !_genericZhTerms.contains(token) && token != languageKey,
      )
      .toList();
  if (filteredZh.isNotEmpty) zhTokens = filteredZh;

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

/// 从模型输出里解析查询计划。容忍 Markdown 围栏与前后噪声，
/// 只有 zh 与 en 都非空才视为成功。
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
  String read(String key) {
    final value = decoded[key];
    if (value is String) return value.trim();
    if (value is List) {
      return value.whereType<String>().map((e) => e.trim()).join(' ').trim();
    }
    return '';
  }

  final zh = read('zh');
  final en = read('en');
  if (zh.isEmpty && en.isEmpty) return null;
  return AiSearchPlan(
    intent: read('intent').isEmpty ? zh : read('intent'),
    zh: zh,
    en: en.isEmpty ? zh : en,
    source: 'model',
  );
}
