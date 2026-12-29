import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'ai_search/ai_intent_planner.dart';
import 'github_api.dart';
import 'github_release.dart';
import 'kv_store.dart';
import 'models.dart';
import 'site_parser.dart';

/// 统一搜索结果的形态。UI 只负责按这些状态渲染，不再自行猜测输入类型。
enum DiscoveryKind { idle, file, repositories, userRepositories, repository }

class GitHubRepository {
  final String owner;
  final String name;
  final String fullName;
  final String description;
  final List<String> topics;
  final String? language;
  final String defaultBranch;
  final String htmlUrl;
  final int stars;
  final int forks;
  final bool archived;
  final bool fork;
  final DateTime? updatedAt;

  const GitHubRepository({
    required this.owner,
    required this.name,
    required this.fullName,
    required this.description,
    this.topics = const [],
    required this.defaultBranch,
    required this.htmlUrl,
    this.language,
    this.stars = 0,
    this.forks = 0,
    this.archived = false,
    this.fork = false,
    this.updatedAt,
  });

  factory GitHubRepository.fromJson(Map<String, dynamic> json) {
    final fullName = json['full_name'] as String? ?? '';
    final ownerJson = json['owner'];
    final owner = ownerJson is Map<String, dynamic>
        ? ownerJson['login'] as String? ?? ''
        : (fullName.contains('/') ? fullName.split('/').first : '');
    final name =
        json['name'] as String? ??
        (fullName.contains('/') ? fullName.split('/').last : fullName);
    return GitHubRepository(
      owner: owner,
      name: name,
      fullName: fullName.isEmpty ? '$owner/$name' : fullName,
      description: (json['description'] as String? ?? '').trim(),
      topics: [
        if (json['topics'] is List)
          for (final topic in json['topics'] as List)
            if (topic is String && topic.trim().isNotEmpty) topic.trim(),
      ],
      language: json['language'] as String?,
      defaultBranch: json['default_branch'] as String? ?? 'HEAD',
      htmlUrl:
          json['html_url'] as String? ??
          (owner.isNotEmpty && name.isNotEmpty
              ? 'https://github.com/$owner/$name'
              : ''),
      stars: (json['stargazers_count'] as num?)?.toInt() ?? 0,
      forks: (json['forks_count'] as num?)?.toInt() ?? 0,
      archived: json['archived'] as bool? ?? false,
      fork: json['fork'] as bool? ?? false,
      updatedAt: DateTime.tryParse(
        json['pushed_at'] as String? ?? json['updated_at'] as String? ?? '',
      ),
    );
  }

  Map<String, dynamic> toJson() => {
    'full_name': fullName,
    'name': name,
    'owner': {'login': owner},
    'description': description,
    if (topics.isNotEmpty) 'topics': topics,
    'language': language,
    'default_branch': defaultBranch,
    'html_url': htmlUrl,
    'stargazers_count': stars,
    'forks_count': forks,
    'archived': archived,
    'fork': fork,
    'pushed_at': updatedAt?.toIso8601String(),
  };
}

const Set<String> _relevanceStopWords = {
  'tool',
  'tools',
  'app',
  'apps',
  'software',
  'program',
  'project',
  'framework',
  'library',
  'open',
  'source',
  'free',
  'cross-platform',
  'lightweight',
  'system',
  'platform',
  'github',
  '工具',
  '软件',
  '应用',
  '程序',
  '框架',
  '项目',
  '系统',
  '平台',
  '开源',
  '免费',
  '跨平台',
  '轻量级',
};

List<String> _relevanceKeywords(Iterable<String> values) {
  final result = <String>[];
  final seen = <String>{};
  for (final value in values) {
    for (final raw in value.toLowerCase().split(
      RegExp(r'[\s,，。;；、/\\|()（）]+'),
    )) {
      final token = raw.trim();
      if (token.length < 2 || _relevanceStopWords.contains(token)) continue;
      if (seen.add(token)) result.add(token);
    }
  }
  return result;
}

/// AI 搜索结果重排：名称/主题命中 > 描述命中 > 语言命中，同分再按 star。
///
/// 查询限定符已经缩小了候选集合，这里只做本地轻量打分，不增加网络请求；
/// 没有任何关键词命中时退化为原来的 star 排序。
List<GitHubRepository> rankRepositoriesByRelevance(
  Iterable<GitHubRepository> repositories, {
  List<String> terms = const [],
  String? intent,
}) {
  final keywords = _relevanceKeywords([...terms, ?intent]);
  if (keywords.isEmpty) {
    final list = [...repositories]..sort((a, b) => b.stars.compareTo(a.stars));
    return list;
  }
  int score(GitHubRepository repo) {
    final name = '${repo.name} ${repo.owner}'.toLowerCase();
    final topics = repo.topics.join(' ').toLowerCase();
    final description = repo.description.toLowerCase();
    final language = (repo.language ?? '').toLowerCase();
    var value = 0;
    for (final keyword in keywords) {
      if (name.contains(keyword)) value += 12;
      if (topics.contains(keyword)) value += 8;
      if (description.contains(keyword)) value += 4;
      if (language.isNotEmpty && language == keyword) value += 10;
    }
    return value;
  }

  final scored =
      [for (final repo in repositories) (repo: repo, score: score(repo))]
        ..sort((a, b) {
          final byScore = b.score.compareTo(a.score);
          if (byScore != 0) return byScore;
          final byStars = b.repo.stars.compareTo(a.repo.stars);
          if (byStars != 0) return byStars;
          return a.repo.fullName.compareTo(b.repo.fullName);
        });
  return [for (final item in scored) item.repo];
}

/// 按模型拆出的能力 facet 与约束重排候选。
///
/// 目标不是简单数关键词，而是判断仓库是否覆盖了用户需求的核心能力：
/// * 每个 facet 至少命中一次记 [covered] 权重，覆盖 facet 越多越靠前；
/// * 同一 facet 在仓库名/别名里的命中权重高于 topics、描述、README；
/// * must_have / nice_to_have 只加分、不硬过滤，避免“本地/离线”这类约束
///   把 README 没写对应中文词的仓库直接排除；
/// * star、更新时间、archived 只在最终得分相同时用于打破平局。
List<GitHubRepository> rankRepositoriesByPlan(
  Iterable<GitHubRepository> repositories,
  AiSearchPlan plan, {
  Map<String, String> readmeTextByRepo = const {},
}) {
  final facets = plan.facets;
  if (facets.isEmpty) {
    return rankRepositoriesByRelevance(
      repositories,
      terms: [...plan.terms, ...plan.mustHave, ...plan.niceToHave],
      intent: plan.intent,
    );
  }
  final constraints = _relevanceKeywords([
    ...plan.mustHave,
    ...plan.niceToHave,
  ]);

  int score(GitHubRepository repo) {
    final name = '${repo.name} ${repo.owner}'.toLowerCase();
    final fullName = repo.fullName.toLowerCase();
    final topics = repo.topics.join(' ').toLowerCase();
    final description = repo.description.toLowerCase();
    final language = (repo.language ?? '').toLowerCase();
    final readme =
        readmeTextByRepo[fullName]?.toLowerCase() ??
        readmeTextByRepo[repo.fullName]?.toLowerCase() ??
        '';
    var total = 0;
    var covered = 0;
    for (final facet in facets) {
      final alternatives = <String>{
        facet.facet,
        ...facet.zh,
        ...facet.en,
      }.map((e) => e.toLowerCase().trim()).where((e) => e.length >= 2);
      final aliases = facet.aliases
          .map((e) => e.toLowerCase().trim())
          .where((e) => e.length >= 2);
      var facetHit = false;
      for (final keyword in alternatives) {
        if (name.contains(keyword)) {
          total += 16;
          facetHit = true;
        }
        if (topics.contains(keyword)) {
          total += 10;
          facetHit = true;
        }
        if (description.contains(keyword)) {
          total += 7;
          facetHit = true;
        }
        if (readme.contains(keyword)) {
          total += 4;
          facetHit = true;
        }
        if (language.isNotEmpty && language == keyword) {
          total += 8;
          facetHit = true;
        }
      }
      for (final alias in aliases) {
        if (fullName.contains(alias) || name.contains(alias)) {
          total += 38;
          facetHit = true;
        } else if (description.contains(alias)) {
          total += 18;
          facetHit = true;
        } else if (topics.contains(alias) || readme.contains(alias)) {
          total += 8;
          facetHit = true;
        }
      }
      if (facetHit) covered++;
    }
    total += covered * 100;
    if (covered == facets.length) total += 25;
    for (final constraint in constraints) {
      if (fullName.contains(constraint) ||
          name.contains(constraint) ||
          topics.contains(constraint) ||
          description.contains(constraint) ||
          readme.contains(constraint)) {
        total += 6;
      }
    }
    // 名称完全等于模型给出的别名时额外抬高，避免被同名片段干扰。
    return total;
  }

  final scored =
      [for (final repo in repositories) (repo: repo, score: score(repo))]
        ..sort((a, b) {
          final byScore = b.score.compareTo(a.score);
          if (byScore != 0) return byScore;
          if (a.repo.archived != b.repo.archived) {
            return a.repo.archived ? 1 : -1;
          }
          final byStars = b.repo.stars.compareTo(a.repo.stars);
          if (byStars != 0) return byStars;
          final aUpdated = a.repo.updatedAt;
          final bUpdated = b.repo.updatedAt;
          if (aUpdated != null && bUpdated != null) {
            final byUpdated = bUpdated.compareTo(aUpdated);
            if (byUpdated != 0) return byUpdated;
          }
          return a.repo.fullName.compareTo(b.repo.fullName);
        });
  return [for (final item in scored) item.repo];
}

class RepositoryDiscovery {
  final GitHubRepository repository;
  final String? readme;
  final String? readmePath;
  final GitHubRelease? stable;
  final GitHubRelease? preview;

  /// 首屏已加载的 Release（保留 API 顺序），供历史版本区继续分页。
  final List<GitHubRelease> releases;
  final int releasePage;
  final bool releaseHasMore;
  final DateTime? releasesUpdatedAt;
  final String? warning;
  final bool fromCache;

  const RepositoryDiscovery({
    required this.repository,
    this.readme,
    this.readmePath,
    this.stable,
    this.preview,
    this.releases = const [],
    this.releasePage = 1,
    this.releaseHasMore = false,
    this.releasesUpdatedAt,
    this.warning,
    this.fromCache = false,
  });

  String get archiveUrl =>
      'https://github.com/${repository.fullName}/archive/HEAD.zip';

  String get archiveFilename => '${repository.name}-HEAD.zip';

  List<GitHubReleaseAsset> assetsOf(GitHubRelease? release) {
    final assets = [...?release?.assets]
        .where((a) => a.name.isNotEmpty && a.downloadUrl.isNotEmpty)
        .toList();
    assets.sort((a, b) => b.downloadCount.compareTo(a.downloadCount));
    return assets;
  }
}

/// 资产平台筛选。`any` 不过滤；选定平台时仍保留未标平台的校验/辅助文件。
enum ReleaseAssetPlatform { any, windows, android, macos, linux, other }

/// 资产形态筛选。安装包同时覆盖 Windows 安装程序、APK、deb/rpm 等。
enum ReleaseAssetKind {
  any,
  installer,
  portable,
  archive,
  package,
  checksum,
  executable,
  other,
}

extension ReleaseAssetPlatformLabel on ReleaseAssetPlatform {
  String get label => switch (this) {
    ReleaseAssetPlatform.any => '全部平台',
    ReleaseAssetPlatform.windows => 'Windows',
    ReleaseAssetPlatform.android => 'Android',
    ReleaseAssetPlatform.macos => 'macOS',
    ReleaseAssetPlatform.linux => 'Linux',
    ReleaseAssetPlatform.other => '其他平台',
  };
}

extension ReleaseAssetKindLabel on ReleaseAssetKind {
  String get label => switch (this) {
    ReleaseAssetKind.any => '全部类型',
    ReleaseAssetKind.installer => '安装版/安装包',
    ReleaseAssetKind.portable => '便携版/单文件',
    ReleaseAssetKind.archive => '压缩包',
    ReleaseAssetKind.package => '其他软件包',
    ReleaseAssetKind.checksum => '校验/辅助文件',
    ReleaseAssetKind.executable => '可执行文件',
    ReleaseAssetKind.other => '其他文件',
  };
}

class ReleaseAssetFilter {
  final String query;
  final ReleaseAssetPlatform platform;
  final ReleaseAssetKind kind;

  const ReleaseAssetFilter({
    this.query = '',
    this.platform = ReleaseAssetPlatform.any,
    this.kind = ReleaseAssetKind.any,
  });

  bool get isActive =>
      query.trim().isNotEmpty ||
      platform != ReleaseAssetPlatform.any ||
      kind != ReleaseAssetKind.any;

  ReleaseAssetFilter copyWith({
    String? query,
    ReleaseAssetPlatform? platform,
    ReleaseAssetKind? kind,
  }) => ReleaseAssetFilter(
    query: query ?? this.query,
    platform: platform ?? this.platform,
    kind: kind ?? this.kind,
  );
}

class ReleaseDeviceProfile {
  final ReleaseAssetPlatform platform;

  /// Android 首选 ABI，例如 `arm64-v8a`。
  final String? androidAbi;

  const ReleaseDeviceProfile({
    this.platform = ReleaseAssetPlatform.other,
    this.androidAbi,
  });

  bool get isAndroid => platform == ReleaseAssetPlatform.android;
}

class ReleaseAssetRating {
  /// 越大越靠前；下载量只作为同分时的次级排序。
  final int score;
  final bool recommended;
  final List<String> reasons;

  const ReleaseAssetRating({
    this.score = 0,
    this.recommended = false,
    this.reasons = const [],
  });
}

ReleaseAssetPlatform classifyReleaseAssetPlatform(String rawName) {
  final name = rawName.toLowerCase();
  // darwin 中包含 win 字样，必须先识别 macOS。
  if (name.contains('darwin') ||
      name.contains('macos') ||
      name.contains('mac-os') ||
      name.contains('mac_os') ||
      name.contains('osx') ||
      name.contains('os-x') ||
      name.endsWith('.dmg') ||
      name.endsWith('.pkg')) {
    return ReleaseAssetPlatform.macos;
  }
  if (name.contains('android') ||
      name.endsWith('.apk') ||
      name.endsWith('.aab') ||
      name.contains('armeabi') ||
      name.contains('arm64-v8a') ||
      name.contains('armeabi-v7a')) {
    return ReleaseAssetPlatform.android;
  }
  if (RegExp(
    r'(^|[^a-z])(windows|win32|win64|win-x86|win-x64|win-arm64|pc-windows)([^a-z]|$)',
  ).hasMatch(name)) {
    return ReleaseAssetPlatform.windows;
  }
  if (name.endsWith('.exe') ||
      name.endsWith('.msi') ||
      name.endsWith('.msix') ||
      name.endsWith('.msixbundle') ||
      name.endsWith('.appx') ||
      name.endsWith('.appxbundle')) {
    return ReleaseAssetPlatform.windows;
  }
  if (name.contains('linux') ||
      name.contains('appimage') ||
      name.endsWith('.deb') ||
      name.endsWith('.rpm')) {
    return ReleaseAssetPlatform.linux;
  }
  return ReleaseAssetPlatform.other;
}

ReleaseAssetKind classifyReleaseAssetKind(String rawName) {
  final name = rawName.toLowerCase();
  if (name.endsWith('.sha256') ||
      name.endsWith('.sha512') ||
      name.endsWith('.sha1') ||
      name.endsWith('.md5') ||
      name.endsWith('.sig') ||
      name.endsWith('.asc') ||
      name.contains('sha256sums') ||
      name.contains('sha512sums') ||
      name.contains('checksums') ||
      name.contains('checksum')) {
    return ReleaseAssetKind.checksum;
  }
  if (name.endsWith('.deb') || name.endsWith('.rpm')) {
    return ReleaseAssetKind.package;
  }
  // 便携版经常以 zip/7z 发布，显式的 portable 标记优先于扩展名。
  if (name.contains('portable') ||
      name.contains('green') ||
      name.contains('standalone') ||
      name.contains('single-file') ||
      name.contains('single_exe') ||
      name.endsWith('.appimage')) {
    return ReleaseAssetKind.portable;
  }
  if (name.endsWith('.apk') ||
      name.endsWith('.aab') ||
      name.endsWith('.msi') ||
      name.endsWith('.msix') ||
      name.endsWith('.msixbundle') ||
      name.endsWith('.appx') ||
      name.endsWith('.appxbundle') ||
      name.endsWith('.dmg') ||
      name.endsWith('.pkg') ||
      RegExp(r'(setup|installer|install[-_ ]|[-_ ]install([-_ .]|$))')
          .hasMatch(name)) {
    return ReleaseAssetKind.installer;
  }
  if (name.endsWith('.zip') ||
      name.endsWith('.7z') ||
      name.endsWith('.rar') ||
      name.endsWith('.tar') ||
      name.endsWith('.gz') ||
      name.endsWith('.xz') ||
      name.endsWith('.bz2') ||
      name.endsWith('.tgz')) {
    return ReleaseAssetKind.archive;
  }
  if (name.endsWith('.exe')) {
    return ReleaseAssetKind.executable;
  }
  return ReleaseAssetKind.other;
}

bool _matchesAndroidAbi(String name, String? abi) {
  if (abi == null || abi.isEmpty) return true;
  final normalized = abi.toLowerCase().replaceAll('_', '-');
  if (name.contains('universal') ||
      name.contains('all-abi') ||
      name.contains('noabi') ||
      (!name.contains('arm64') &&
          !name.contains('armeabi') &&
          !name.contains('x86') &&
          !name.contains('x64'))) {
    return true;
  }
  if (normalized.contains('arm64')) return name.contains('arm64');
  if (normalized.contains('armeabi') || normalized.contains('armv7')) {
    return name.contains('armeabi') ||
        name.contains('armv7') ||
        name.contains('arm32');
  }
  if (normalized.contains('x86-64') || normalized.contains('x64')) {
    return name.contains('x86_64') ||
        name.contains('x86-64') ||
        name.contains('x64');
  }
  if (normalized.contains('x86')) {
    return name.contains('x86') && !name.contains('x86_64');
  }
  return true;
}

String? _androidAbiReason(String name, String? abi) {
  if (abi == null || abi.isEmpty) return null;
  if (name.contains('universal') ||
      name.contains('all-abi') ||
      name.contains('noabi')) {
    return '通用 ABI';
  }
  final hasAbiMarker =
      name.contains('arm64') ||
      name.contains('armeabi') ||
      name.contains('armv7') ||
      name.contains('x86') ||
      name.contains('x64');
  if (!hasAbiMarker) return null;
  if (_matchesAndroidAbi(name, abi)) return '匹配当前 ABI';
  return '其他 ABI';
}

ReleaseAssetRating rateReleaseAsset(
  GitHubReleaseAsset asset,
  ReleaseDeviceProfile device,
) {
  final name = asset.name.toLowerCase();
  final platform = classifyReleaseAssetPlatform(asset.name);
  final kind = classifyReleaseAssetKind(asset.name);
  final reasons = <String>[];
  var score = 0;
  var recommended = false;

  if (kind == ReleaseAssetKind.checksum) {
    score += 5;
    reasons.add('校验文件');
  }
  if (kind == ReleaseAssetKind.installer) {
    score += 12;
    reasons.add('安装版');
  } else if (kind == ReleaseAssetKind.portable) {
    score += 12;
    reasons.add('便携版');
  } else if (kind == ReleaseAssetKind.archive) {
    reasons.add('压缩包');
  }

  if (device.platform != ReleaseAssetPlatform.other &&
      platform == device.platform) {
    score += 100;
    reasons.add('当前平台');
    recommended = true;
    if (device.isAndroid) {
      final abiReason = _androidAbiReason(name, device.androidAbi);
      if (abiReason != null) reasons.add(abiReason);
      if (abiReason == '其他 ABI') {
        score -= 70;
        recommended = false;
      } else if (abiReason == '匹配当前 ABI') {
        score += 60;
      } else if (abiReason == '通用 ABI') {
        score += 25;
      }
    }
  } else if (platform == ReleaseAssetPlatform.other) {
    score += 8;
  } else if (device.platform != ReleaseAssetPlatform.other) {
    reasons.add('其他平台');
  }

  return ReleaseAssetRating(
    score: score,
    recommended: recommended,
    reasons: reasons,
  );
}

/// 名称使用不区分大小写的多关键词 AND 匹配；显式平台过滤保留未标注平台的
/// 辅助文件，避免校验清单被平台条件一并藏掉。
List<GitHubReleaseAsset> filterAndRankReleaseAssets(
  Iterable<GitHubReleaseAsset> assets, {
  ReleaseAssetFilter filter = const ReleaseAssetFilter(),
  ReleaseDeviceProfile device = const ReleaseDeviceProfile(),
}) {
  final terms = filter.query
      .trim()
      .toLowerCase()
      .split(RegExp(r'\s+'))
      .where((term) => term.isNotEmpty)
      .toList();
  final filtered = <GitHubReleaseAsset>[];
  for (final asset in assets) {
    final name = asset.name.toLowerCase();
    if (terms.any((term) => !name.contains(term))) continue;
    final platform = classifyReleaseAssetPlatform(asset.name);
    if (filter.platform != ReleaseAssetPlatform.any &&
        platform != ReleaseAssetPlatform.other &&
        platform != filter.platform) {
      continue;
    }
    if (filter.kind != ReleaseAssetKind.any &&
        classifyReleaseAssetKind(asset.name) != filter.kind) {
      continue;
    }
    filtered.add(asset);
  }
  filtered.sort((a, b) {
    final byScore = rateReleaseAsset(
      b,
      device,
    ).score.compareTo(rateReleaseAsset(a, device).score);
    if (byScore != 0) return byScore;
    final byDownloads = b.downloadCount.compareTo(a.downloadCount);
    if (byDownloads != 0) return byDownloads;
    return a.name.toLowerCase().compareTo(b.name.toLowerCase());
  });
  return filtered;
}

/// 只记住平台和类型，不记住一次性的名称搜索词。
class ReleaseAssetPreferences {
  static const storageKey = 'inkfetch.release.asset-filter.v1';
  final KeyValueStore _store;

  ReleaseAssetPreferences({KeyValueStore? store})
    : _store = store ?? defaultKeyValueStore();

  Future<ReleaseAssetFilter> load() async {
    try {
      final raw = await _store.read(storageKey);
      if (raw == null || raw.isEmpty) return const ReleaseAssetFilter();
      final json = jsonDecode(raw);
      if (json is! Map) return const ReleaseAssetFilter();
      return ReleaseAssetFilter(
        platform: _platformByName(json['platform'] as String?),
        kind: _kindByName(json['kind'] as String?),
      );
    } catch (_) {
      return const ReleaseAssetFilter();
    }
  }

  Future<void> save(ReleaseAssetFilter filter) async {
    try {
      await _store.write(
        storageKey,
        jsonEncode({
          'platform': filter.platform.name,
          'kind': filter.kind.name,
        }),
      );
    } catch (_) {
      // 偏好无法持久化时仍保留本次会话内的筛选能力。
    }
  }

  ReleaseAssetPlatform _platformByName(String? name) =>
      ReleaseAssetPlatform.values.firstWhere(
        (value) => value.name == name,
        orElse: () => ReleaseAssetPlatform.any,
      );

  ReleaseAssetKind _kindByName(String? name) =>
      ReleaseAssetKind.values.firstWhere(
        (value) => value.name == name,
        orElse: () => ReleaseAssetKind.any,
      );
}

class GitHubReleasePage {
  final List<GitHubRelease> releases;
  final int page;
  final bool hasMore;
  final bool fromCache;
  final bool stale;
  final DateTime? updatedAt;

  const GitHubReleasePage({
    required this.releases,
    required this.page,
    required this.hasMore,
    this.fromCache = false,
    this.stale = false,
    this.updatedAt,
  });

  String? get warning {
    if (stale) return '网络不可用，当前显示缓存中的 Release 列表';
    if (fromCache) return '当前显示最近一次缓存的 Release 列表';
    return null;
  }
}

class DiscoveryResult {
  final DiscoveryKind kind;
  final String query;
  final ParsedUrl? file;
  final List<GitHubRepository> repositories;
  final String? owner;
  final String? warning;
  final bool fromCache;

  /// 是否因网络失败或 API 限流回退到了陈旧缓存。
  ///
  /// 正常的未过期缓存命中虽然 `fromCache` 也为 true，但数据依旧新鲜，
  /// 不应向用户弹出“网络不可用”之类的告警。
  final bool stale;
  final int page;
  final bool hasMore;
  final String? searchTerm;

  /// AI 搜索：识别出的用户意图摘要（仅中文自然语言搜索时有值）。
  final String? aiIntent;

  /// AI 搜索：实际使用的中英关键词。
  final List<String> aiQueries;

  /// AI 搜索：查询计划来源（`model`/`heuristic`/null）。
  final String? aiSource;

  const DiscoveryResult({
    required this.kind,
    required this.query,
    this.file,
    this.repositories = const [],
    this.owner,
    this.warning,
    this.fromCache = false,
    this.stale = false,
    this.page = 1,
    this.hasMore = false,
    this.searchTerm,
    this.aiIntent,
    this.aiQueries = const [],
    this.aiSource,
  });

  DiscoveryResult withAiPlan({
    String? intent,
    List<String>? queries,
    String? source,
    List<GitHubRepository>? repositories,
    String? warning,
    bool? fromCache,
    bool? stale,
  }) => DiscoveryResult(
    kind: kind,
    query: query,
    file: file,
    repositories: repositories ?? this.repositories,
    owner: owner,
    warning: warning ?? this.warning,
    fromCache: fromCache ?? this.fromCache,
    stale: stale ?? this.stale,
    page: page,
    hasMore: hasMore,
    searchTerm: searchTerm,
    aiIntent: intent ?? aiIntent,
    aiQueries: queries ?? aiQueries,
    aiSource: source ?? aiSource,
  );
}

class DiscoveryException implements Exception {
  final String message;
  const DiscoveryException(this.message);

  @override
  String toString() => message;
}

/// 搜索响应缓存。键经过哈希，避免把用户查询或长 URL 直接写进注册表键名。
class DiscoveryCache {
  static const _prefix = 'inkfetch.discovery.cache.v1.';
  final KeyValueStore _store;
  final Duration maxAge;

  DiscoveryCache({KeyValueStore? store, this.maxAge = const Duration(days: 7)})
    : _store = store ?? defaultKeyValueStore();

  Future<String?> readRaw(String key) async {
    try {
      return await _store.read(_storageKey(key));
    } catch (_) {
      return null;
    }
  }

  Future<void> writeRaw(String key, String value) async {
    try {
      await _store.write(_storageKey(key), value);
    } catch (_) {
      // 缓存只是加速能力，存储不可用不应影响搜索。
    }
  }

  String _storageKey(String key) =>
      _prefix + sha256.convert(utf8.encode(key)).toString().substring(0, 32);
}

class _CachedJson {
  final dynamic value;
  final bool stale;
  final bool fromCache;
  final DateTime? cachedAt;

  /// 回退到陈旧缓存时，上游失败是否由 GitHub API 限流/额度耗尽引起。
  final bool rateLimited;

  /// 回退这次失败请求是否携带了用户 GitHub Token（仅直连通道会携带）。
  final bool authenticated;

  const _CachedJson(
    this.value, {
    this.stale = false,
    this.fromCache = false,
    this.cachedAt,
    this.rateLimited = false,
    this.authenticated = false,
  });
}

/// GitHub 搜索接口的限流提示：匿名 10 次/分钟，配置 Token 后 30 次/分钟。
String _searchRateLimitMessage({required bool authenticated}) => authenticated
    ? 'GitHub 搜索额度受限（当前 Token 的 30 次/分钟已用尽），部分查询使用了缓存；请稍后重试'
    : 'GitHub 搜索额度受限（匿名 10 次/分钟，配置 Token 后 30 次/分钟），部分查询使用了缓存；可在「设置 → AI 搜索」填写 GitHub Token';

String _searchRateLimitError({required bool authenticated}) => authenticated
    ? 'GitHub 搜索额度受限（当前 Token 的 30 次/分钟已用尽），请稍后重试'
    : 'GitHub 搜索额度受限（匿名 10 次/分钟）；可在「设置 → AI 搜索」填写 GitHub Token 提升到 30 次/分钟，或稍后重试';

class _MemoryJsonEntry {
  final dynamic value;
  final String body;
  final DateTime cachedAt;

  const _MemoryJsonEntry(this.value, this.body, this.cachedAt);
}

/// GitHub 元数据统一入口：识别输入、搜索、用户仓库、仓库详情和 README。
/// 所有第三方转发都只接触公开 API；下载字节仍走原有多源下载器。
class GitHubDiscovery {
  /// 常见存放多语言 README 的目录。
  ///
  /// 只在根目录没有中文版、且根目录里确实存在这些目录时才会去翻，
  /// 所以绝大多数仓库一个额外请求都不会有。
  static const _readmeLocaleDirs = <String>[
    'readme_i18n',
    'readme_i18ns',
    'i18n',
    'translations',
    'translation',
    'locales',
    'docs',
    'doc',
  ];

  final String apiOrigin;
  final Duration timeout;
  final bool allowProxyFallback;
  final HttpClient? client;
  final DiscoveryCache cache;

  /// 进程内响应缓存：重复搜索/重进同一仓库时直接命中内存，不再读磁盘并
  /// 重新解析 JSON；相同请求并发时复用同一个 Future，避免重复打接口。
  final Map<String, _MemoryJsonEntry> _memoryCache = {};
  final Map<String, Future<_CachedJson>> _pendingRequests = {};

  /// 可替换的 JSON 通道，测试与离线网页适配使用。
  final Future<GitHubApiResponse> Function(
    String url,
    GitHubApiOptions options,
  )?
  apiGet;

  GitHubDiscovery({
    this.apiOrigin = kGitHubApiOrigin,
    this.timeout = const Duration(seconds: 8),
    this.allowProxyFallback = true,
    this.client,
    this.apiGet,
    DiscoveryCache? cache,
  }) : cache = cache ?? DiscoveryCache();

  Future<DiscoveryResult> search(String rawQuery) async {
    final query = rawQuery.trim();
    if (query.isEmpty) {
      throw const DiscoveryException('输入项目名、仓库地址或文件链接');
    }

    final special = _parseGitHubSearch(query);
    if (special != null) return _searchRepositories(special, query);

    ParsedUrl parsed;
    try {
      parsed = parseSiteUrl(_normalizeBareRepository(query));
    } on UrlParseException {
      // 非 URL 的普通文本按项目名搜索；明显是一条写坏的 URL 时保留具体错误。
      if (_looksLikeUrl(query)) rethrow;
      return _searchRepositories(query, query);
    }

    if (parsed.kind == UrlKind.githubUser) {
      return _userRepositories(parsed.owner!, query);
    }
    final githubUri = Uri.tryParse(cleanInput(query));
    final segments = githubUri?.pathSegments ?? const <String>[];
    final section = segments.length >= 3 ? segments[2].toLowerCase() : '';
    final isGithubRepository =
        parsed.site == SiteKind.github &&
        parsed.owner != null &&
        parsed.repo != null &&
        parsed.owner!.isNotEmpty &&
        parsed.repo!.isNotEmpty &&
        segments.length >= 2;
    final isRepositoryPage =
        isGithubRepository &&
        (section.isEmpty ||
            const {
              'tree',
              'tags',
              'actions',
              'issues',
              'pull',
              'wiki',
            }.contains(section) ||
            (section == 'releases' &&
                !(segments.length >= 4 && segments[3] == 'download')) ||
            // blob/raw 是明确的文件路由，不能再被候选状态提升为仓库页。
            ((section != 'blob' && section != 'raw') &&
                (parsed.needsUserChoice || parsed.remoteChoicesPending)));
    if (isRepositoryPage) {
      final repo = GitHubRepository(
        owner: parsed.owner!,
        name: parsed.repo!,
        fullName: '${parsed.owner}/${parsed.repo}',
        description: '',
        defaultBranch: parsed.gitRef?.isNotEmpty == true
            ? parsed.gitRef!
            : 'HEAD',
        htmlUrl: 'https://github.com/${parsed.owner}/${parsed.repo}',
      );
      final result = DiscoveryResult(
        kind: DiscoveryKind.repository,
        query: query,
        repositories: [repo],
      );
      return result;
    }

    // 其余能解析的地址都先作为文件/文件树处理；HF 仓库仍由旧文件树面板接手。
    return DiscoveryResult(
      kind: DiscoveryKind.file,
      query: query,
      file: parsed,
    );
  }

  String? _parseGitHubSearch(String input) {
    final uri = Uri.tryParse(cleanInput(input));
    if (uri != null &&
        uri.host.toLowerCase().endsWith('github.com') &&
        uri.pathSegments.isNotEmpty &&
        uri.pathSegments.first.toLowerCase() == 'search') {
      final q = uri.queryParameters['q']?.trim() ?? '';
      return q.isEmpty ? null : q;
    }
    return null;
  }

  String _normalizeBareRepository(String input) {
    if (input.contains('://') || input.startsWith('github.com/')) return input;
    // owner/repo、owner/repo/releases 等残缺链接直接补全。
    final parts = input.split('/').where((p) => p.isNotEmpty).toList();
    if (parts.length >= 2 &&
        !input.contains(RegExp(r'\s')) &&
        !parts.first.contains('.')) {
      return 'https://github.com/${parts.join('/')}';
    }
    return input;
  }

  bool _looksLikeUrl(String input) {
    final lower = input.toLowerCase();
    return lower.startsWith('http://') ||
        lower.startsWith('https://') ||
        lower.startsWith('www.') ||
        lower.startsWith('github.com/') ||
        lower.startsWith('huggingface.co/');
  }

  Future<DiscoveryResult> searchMore(DiscoveryResult current) async {
    if (current.kind != DiscoveryKind.repositories || !current.hasMore) {
      return current;
    }
    final nextPage = current.page + 1;
    final next = await _searchRepositories(
      current.searchTerm ?? current.query,
      current.query,
      page: nextPage,
    );
    return DiscoveryResult(
      kind: current.kind,
      query: current.query,
      repositories: [...current.repositories, ...next.repositories],
      warning: next.stale
          ? (next.warning ?? current.warning)
          : (current.stale ? current.warning : null),
      fromCache: current.fromCache || next.fromCache,
      stale: current.stale || next.stale,
      page: nextPage,
      hasMore: next.hasMore,
      searchTerm: current.searchTerm,
    );
  }

  Future<DiscoveryResult> _searchRepositories(
    String term,
    String original, {
    int page = 1,
    int perPage = 30,
    bool bestMatch = false,
  }) async {
    // 普通搜索保持 star 排序；AI 多查询走 GitHub 默认 best match，
    // 避免把“相关但 star 不高”的项目（如专业工具）压在热门无关项目后面。
    final order = bestMatch ? '' : '&sort=stars&order=desc';
    final path =
        '/search/repositories?q=${Uri.encodeQueryComponent(term)}'
        '&per_page=$perPage&page=$page$order';
    final data = await _getJson(path, ttl: const Duration(hours: 1));
    final decoded = data.value;
    if (decoded is! Map || decoded['items'] is! List) {
      throw const DiscoveryException('搜索结果格式不正确，请换个关键词');
    }
    final repos = [
      for (final item in decoded['items'] as List)
        if (item is Map<String, dynamic>) GitHubRepository.fromJson(item),
    ];
    if (!bestMatch) {
      repos.sort((a, b) => b.stars.compareTo(a.stars));
    }
    return DiscoveryResult(
      kind: DiscoveryKind.repositories,
      query: original,
      repositories: repos,
      warning: data.stale
          ? (data.rateLimited
                ? _searchRateLimitMessage(authenticated: data.authenticated)
                : '网络暂时不可用，当前显示缓存搜索结果')
          : null,
      fromCache: data.fromCache,
      stale: data.stale,
      page: page,
      hasMore: repos.length >= perPage,
      searchTerm: term,
    );
  }

  /// 把一条过窄或零命中的查询放宽：去引号、去掉最细的 field 限制或截断为前几个词。
  String? _relaxQuery(String term) {
    var relaxed = term
        .replaceAll('"', '')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (relaxed.isEmpty) return null;
    // 去掉 `in:` 限定符只保留关键词，让 GitHub 在全字段（含 README）搜索。
    relaxed = relaxed
        .replaceAll(RegExp(r'\s+in:[A-Za-z,]+', caseSensitive: false), '')
        .trim();
    final tokens = relaxed.split(' ').where((e) => e.isNotEmpty).toList();
    if (tokens.length > 4) relaxed = tokens.take(4).join(' ');
    if (relaxed.trim().isEmpty) return null;
    return relaxed.trim();
  }

  /// 读取 README 摘要（仅给模型重排的少量头部候选补拉，24 小时缓存）。
  ///
  /// 优先用 `Accept: application/vnd.github.raw` 直接拿纯文本：省去 base64
  /// 膨胀传输与本地解码，且不占用 JSON 响应体；不支持（如测试注入的
  /// apiGet）时回退旧的 JSON+base64 通道。
  Future<Map<String, String>> _readmeSummaries(
    List<GitHubRepository> repositories,
  ) async {
    final result = <String, String>{};
    await Future.wait([
      for (final repo in repositories)
        () async {
          if (repo.fullName.isEmpty) return;
          final raw = await _readmeRaw(repo.fullName);
          if (raw != null && raw.trim().isNotEmpty) {
            result[repo.fullName] = raw.length > 5000
                ? raw.substring(0, 5000)
                : raw;
            return;
          }
          if (apiGet == null) return;
          try {
            final data = await _getJson(
              '/repos/${repo.fullName}/readme',
              ttl: const Duration(hours: 24),
            );
            final decoded = data.value;
            if (decoded is! Map || decoded['content'] is! String) return;
            final encoded = (decoded['content'] as String).replaceAll(
              RegExp(r'\s+'),
              '',
            );
            if (encoded.isEmpty) return;
            final text = utf8.decode(
              base64Decode(encoded),
              allowMalformed: true,
            );
            if (text.trim().isNotEmpty) {
              result[repo.fullName] = text.length > 5000
                  ? text.substring(0, 5000)
                  : text;
            }
          } catch (_) {
            // README 拉取失败不影响搜索，只少一点重排信号。
          }
        }(),
    ]);
    return result;
  }

  Future<String?> _readmeRaw(String fullName) async {
    if (apiGet != null) return null;
    if (client != null) return null; // 注入自定义 client 时沿用 JSON 通道
    final cacheKey = 'raw-readme|$fullName';
    final cached = _memoryCache[cacheKey];
    if (cached != null &&
        DateTime.now().difference(cached.cachedAt) <=
            const Duration(hours: 24)) {
      return cached.value as String?;
    }
    try {
      final raw = await cache.readRaw(cacheKey);
      if (raw != null) {
        final envelope = jsonDecode(raw);
        if (envelope is Map && envelope['text'] is String) {
          final at = DateTime.tryParse(envelope['at'] as String? ?? '');
          if (at != null &&
              DateTime.now().difference(at) <= const Duration(hours: 24)) {
            final text = envelope['text'] as String;
            _memoryCache[cacheKey] = _MemoryJsonEntry(text, raw, at);
            return text;
          }
        }
      }
    } catch (_) {}
    try {
      final response = await gitHubApiGet(
        '/repos/$fullName/readme',
        options: GitHubApiOptions(
          timeout: timeout,
          allowProxyFallback: allowProxyFallback,
        ),
        headers: const {'Accept': 'application/vnd.github.raw'},
      );
      if (!response.ok || response.body.trim().isEmpty) {
        // 大仓库 README 超过 1MB 或 rate limit 时回退 JSON 通道。
        if (response.statusCode == 404 || response.rateLimited) return null;
        final data = await _getJson(
          '/repos/$fullName/readme',
          ttl: const Duration(hours: 24),
        );
        final decoded = data.value;
        if (decoded is Map && decoded['content'] is String) {
          final encoded = (decoded['content'] as String).replaceAll(
            RegExp(r'\s+'),
            '',
          );
          return utf8.decode(base64Decode(encoded), allowMalformed: true);
        }
        return null;
      }
      final text = response.body;
      final at = DateTime.now();
      final stored = jsonEncode({'at': at.toIso8601String(), 'text': text});
      _memoryCache[cacheKey] = _MemoryJsonEntry(text, stored, at);
      try {
        await cache.writeRaw(cacheKey, stored);
      } catch (_) {}
      return text;
    } catch (_) {
      return null;
    }
  }

  /// AI 搜索：并行执行多组互补 GitHub 查询，合并去重后按模型理解结果重排。
  ///
  /// 每个查询只承担一个召回目标；某条查询零命中时只放宽该条（去引号、
  /// 取消字段限制），不会等到全部为空才整体兜底。全部失败才抛出明确错误。
  /// 传入 [aiPlan] 时按能力 facet 覆盖度重排，并对头部候选补拉 README 摘要。
  Future<DiscoveryResult> searchRepositoriesMerged(
    List<String> terms,
    String originalQuery, {
    String? aiIntent,
    String? aiSource,
    List<String> fallbackQueries = const [],
    List<String> displayQueries = const [],
    List<String> relevanceTerms = const [],
    AiSearchPlan? aiPlan,
    void Function(DiscoveryResult result)? onPartialResult,
  }) async {
    final cleaned = [
      for (final term in terms)
        if (term.trim().isNotEmpty) term.trim(),
    ];
    if (cleaned.isEmpty) {
      throw const DiscoveryException('没有可用的搜索关键词');
    }
    final unique = <String>{...cleaned}.toList();
    final seenQueries = <String>{...unique.map((e) => e.toLowerCase())};
    final seen = <String>{};
    final merged = <GitHubRepository>[];
    var fromCache = false;
    var stale = false;
    String? staleWarning;
    String? firstQueryError;
    var succeeded = 0;

    void absorb(Iterable<GitHubRepository> repositories) {
      for (final repo in repositories.take(40)) {
        final key = repo.fullName.isEmpty ? repo.htmlUrl : repo.fullName;
        if (key.isEmpty || !seen.add(key)) continue;
        merged.add(repo);
      }
    }

    Future<List<String>> runQueries(
      List<String> queries, {
      bool allowRelax = true,
    }) async {
      final outcomes = await Future.wait([
        for (final term in queries)
          () async {
            try {
              return (
                term: term,
                result: await _searchRepositories(
                  term,
                  originalQuery,
                  perPage: 40,
                  bestMatch: true,
                ),
              );
            } catch (error) {
              // 保留首个具体错误（尤其限流），全部查询失败时不再统一吞成
              // “搜索暂时不可用”。
              firstQueryError ??= error is DiscoveryException
                  ? error.message
                  : null;
              return (term: term, result: null); // 失败标记，与空结果区分开。
            }
          }(),
      ]);
      final emptyTerms = <String>[];
      for (final outcome in outcomes) {
        final result = outcome.result;
        if (result == null) continue; // 该查询搜索失败
        succeeded++;
        fromCache |= result.fromCache;
        if (result.stale) {
          stale = true;
          staleWarning ??= result.warning;
        }
        absorb(result.repositories);
        if (result.repositories.isEmpty) emptyTerms.add(outcome.term);
      }
      if (!allowRelax || emptyTerms.isEmpty) return const [];
      final relaxed = <String>[];
      for (final term in emptyTerms) {
        final candidate = _relaxQuery(term);
        if (candidate == null) continue;
        if (!seenQueries.add(candidate.toLowerCase())) continue;
        relaxed.add(candidate);
      }
      return relaxed;
    }

    final relaxedFirst = await runQueries(unique);
    if (relaxedFirst.isNotEmpty) {
      // 零命中的精确查询单独放宽后再查一轮，其它已命中查询的结果保留。
      await runQueries(relaxedFirst, allowRelax: false);
    }
    if (merged.isEmpty && fallbackQueries.isNotEmpty) {
      final loose = <String>[];
      for (final raw in fallbackQueries) {
        final query = raw.trim();
        if (query.isEmpty || !seenQueries.add(query.toLowerCase())) continue;
        loose.add(query);
      }
      if (loose.isNotEmpty) {
        await runQueries(loose, allowRelax: false);
      }
    }
    if (succeeded == 0) {
      throw DiscoveryException(firstQueryError ?? '搜索暂时不可用，请稍后重试');
    }
    final wanted = displayQueries.isEmpty
        ? unique
        : [
            for (final raw in displayQueries)
              if (raw.trim().isNotEmpty) raw.trim(),
          ];
    final wantedQueries = wanted.isEmpty ? unique : wanted;
    List<GitHubRepository> ranked;
    if (aiPlan != null) {
      if (aiPlan.hasStructuredUnderstanding && merged.isNotEmpty) {
        // 先用轻量文本预估一轮并立刻回调给界面渲染首屏，再只给头部候选
        // 补拉 README 摘要做二次重排（候选由 8 个收到 5 个）。
        final preliminary = rankRepositoriesByPlan(merged, aiPlan);
        onPartialResult?.call(
          DiscoveryResult(
            kind: DiscoveryKind.repositories,
            query: originalQuery,
            repositories: preliminary.take(60).toList(),
            warning: stale
                ? (staleWarning ?? '网络暂时不可用，当前显示缓存搜索结果')
                : null,
            fromCache: fromCache,
            stale: stale,
            hasMore: false,
            aiIntent: aiIntent,
            aiQueries: wantedQueries,
            aiSource: aiSource,
          ),
        );
        final readmes = await _readmeSummaries(preliminary.take(5).toList());
        ranked = rankRepositoriesByPlan(
          merged,
          aiPlan,
          readmeTextByRepo: readmes,
        );
      } else {
        ranked = rankRepositoriesByPlan(merged, aiPlan);
      }
    } else {
      ranked = rankRepositoriesByRelevance(
        merged,
        terms: relevanceTerms.isEmpty ? wanted : relevanceTerms,
        intent: aiIntent,
      );
    }
    final capped = ranked.take(60).toList();
    return DiscoveryResult(
      kind: DiscoveryKind.repositories,
      query: originalQuery,
      repositories: capped,
      warning: stale
          ? (staleWarning ?? '网络暂时不可用，当前显示缓存搜索结果')
          : null,
      fromCache: fromCache,
      stale: stale,
      hasMore: false,
      aiIntent: aiIntent,
      aiQueries: wantedQueries,
      aiSource: aiSource,
    );
  }

  Future<DiscoveryResult> _userRepositories(
    String owner,
    String original,
  ) async {
    final path =
        '/users/${Uri.encodeComponent(owner)}'
        '/repos?per_page=100&sort=pushed&type=all';
    final data = await _getJson(path, ttl: const Duration(hours: 3));
    final decoded = data.value;
    if (decoded is! List) {
      throw DiscoveryException('无法读取 $owner 的公开仓库');
    }
    final repos = [
      for (final item in decoded)
        if (item is Map<String, dynamic>) GitHubRepository.fromJson(item),
    ]..sort((a, b) => b.stars.compareTo(a.stars));
    return DiscoveryResult(
      kind: DiscoveryKind.userRepositories,
      query: original,
      owner: owner,
      repositories: repos,
      warning: data.stale
          ? (data.rateLimited
                ? 'GitHub API 额度受限，当前显示缓存仓库列表；可在「设置 → AI 搜索」填写 GitHub Token（匿名 60 次/小时，配置后 5000 次/小时）'
                : '网络暂时不可用，当前显示缓存仓库列表')
          : null,
      fromCache: data.fromCache,
      stale: data.stale,
    );
  }

  GitHubRepository? repositoryFromQuery(String query) {
    final normalized = _normalizeBareRepository(query.trim());
    final parsed = parseSiteUrl(normalized);
    if (parsed.site != SiteKind.github ||
        parsed.owner == null ||
        parsed.repo == null) {
      return null;
    }
    return GitHubRepository(
      owner: parsed.owner!,
      name: parsed.repo!,
      fullName: '${parsed.owner}/${parsed.repo}',
      description: '',
      defaultBranch: parsed.gitRef?.isNotEmpty == true
          ? parsed.gitRef!
          : 'HEAD',
      htmlUrl: 'https://github.com/${parsed.owner}/${parsed.repo}',
    );
  }

  Future<RepositoryDiscovery> openRepository(
    GitHubRepository fallback, {
    bool refresh = false,
  }) async {
    final owner = fallback.owner;
    final repo = fallback.name;
    final basePath =
        '/repos/${Uri.encodeComponent(owner)}/${Uri.encodeComponent(repo)}';
    final warnings = <String>[];
    var fromCache = false;
    GitHubRepository repository = fallback;
    GitHubRelease? stable;
    GitHubRelease? preview;
    final loadedReleases = <GitHubRelease>[];
    DateTime? releasesUpdatedAt;
    var releaseHasMore = false;
    String? readme;
    String? readmePath;

    final results = await Future.wait([
      _optionalJson(basePath, const Duration(hours: 6), refresh),
      _optionalJson(
        '$basePath/releases?per_page=30',
        const Duration(minutes: 30),
        refresh,
      ),
      _loadReadme(owner, repo, fallback.defaultBranch, refresh),
    ]);

    final info = results[0] as _CachedJson?;
    if (info?.value is Map<String, dynamic>) {
      repository = GitHubRepository.fromJson(
        info!.value as Map<String, dynamic>,
      );
    } else if (info == null) {
      warnings.add('仓库信息暂时不可用，已保留 ZIP 下载入口');
    }
    fromCache |= info?.fromCache ?? false;
    if (info?.stale == true) {
      warnings.add('仓库信息来自缓存');
    }

    final releases = results[1] as _CachedJson?;
    final releaseJson = releases?.value;
    final items = <dynamic>[
      if (releaseJson is List) ...releaseJson,
      if (releaseJson is Map<String, dynamic>) releaseJson,
    ];
    for (final item in items) {
      if (item is! Map<String, dynamic>) continue;
      final release = GitHubRelease.fromJson(item);
      if (release.draft || release.tag.isEmpty) continue;
      loadedReleases.add(release);
      if (release.prerelease) {
        preview ??= release;
      } else {
        stable ??= release;
      }
    }
    // 满页判断基于 API 原始条目数；即使其中包含草稿，也不能提前终止翻页。
    if (releaseJson is List && releaseJson.length >= 30) {
      releaseHasMore = true;
    }
    releasesUpdatedAt = releases?.cachedAt;
    if (releases == null) {
      warnings.add('Release 列表暂不可用，仍可下载源码 ZIP 或从网页查看');
    } else if (releases.stale) {
      warnings.add('Release 信息来自缓存');
    }
    fromCache |= releases?.fromCache ?? false;

    final readmeResult = results[2] as _ReadmeResult?;
    readme = readmeResult?.content;
    readmePath = readmeResult?.path;
    if (readmeResult == null) {
      warnings.add('README 暂时未能读取');
    } else {
      fromCache |= readmeResult.fromCache;
    }

    return RepositoryDiscovery(
      repository: repository,
      readme: readme,
      readmePath: readmePath,
      stable: stable,
      preview: preview,
      releases: loadedReleases,
      releaseHasMore: releaseHasMore,
      releasesUpdatedAt: releasesUpdatedAt,
      warning: warnings.isEmpty ? null : warnings.join('；'),
      fromCache: fromCache,
    );
  }

  /// 读取指定页的历史 Release。调用方负责把结果合并进已有列表；这里不抛掉
  /// 首屏数据，失败时由 UI 保留旧页并提供重试。
  Future<GitHubReleasePage> loadMoreReleases(
    GitHubRepository repository, {
    required int page,
    bool refresh = false,
  }) async {
    final path =
        '/repos/${Uri.encodeComponent(repository.owner)}'
        '/${Uri.encodeComponent(repository.name)}'
        '/releases?per_page=30&page=$page';
    final data = await _getJson(
      path,
      ttl: const Duration(minutes: 30),
      refresh: refresh,
    );
    final value = data.value;
    if (value is! List) {
      throw const DiscoveryException('Release 列表格式不正确，请稍后重试');
    }
    final releases = <GitHubRelease>[];
    for (final item in value) {
      if (item is! Map<String, dynamic>) continue;
      final release = GitHubRelease.fromJson(item);
      if (!release.draft && release.tag.isNotEmpty) releases.add(release);
    }
    return GitHubReleasePage(
      releases: releases,
      page: page,
      // 即使这一页全是草稿，只要 API 仍返回满页，就允许继续尝试下一页。
      hasMore: value.length >= 30,
      fromCache: data.fromCache,
      stale: data.stale,
      updatedAt: data.cachedAt,
    );
  }

  Future<_CachedJson?> _optionalJson(
    String path,
    Duration ttl,
    bool refresh,
  ) async {
    try {
      return await _getJson(path, ttl: ttl, refresh: refresh);
    } on DiscoveryException {
      return null;
    }
  }

  Future<_ReadmeResult?> _loadReadme(
    String owner,
    String repo,
    String branch,
    bool refresh,
  ) async {
    try {
      final ref = branch.isEmpty || branch == 'HEAD'
          ? ''
          : '?ref=${Uri.encodeQueryComponent(branch)}';
      final basePath = '/repos/$owner/$repo';
      // 并发请求默认 README 与根目录列表：多数仓库用 /readme 一次往返就拿到
      // 内容，不必像旧实现那样「列目录 → 取文件」串行两次往返；同时仍能发现
      // 根目录或子目录里的中文 README。
      final parallel = await Future.wait([
        _optionalJson(
          '$basePath/readme$ref',
          const Duration(hours: 6),
          refresh,
        ),
        _optionalJson(
          '$basePath/contents/$ref',
          const Duration(hours: 6),
          refresh,
        ),
      ]);
      final readmeData = parallel[0];
      final listingData = parallel[1];
      final readmeJson = readmeData?.value;
      final files = listingData?.value;
      final defaultJson = readmeJson is Map<String, dynamic>
          ? readmeJson
          : null;
      final candidates = <Map<String, dynamic>>[];
      final localeDirs = <String>[];
      if (files is List) {
        for (final item in files) {
          if (item is! Map<String, dynamic>) continue;
          final type = item['type'] as String? ?? '';
          final name = item['name'] as String? ?? '';
          if (type == 'dir') {
            // 记下可能存放多语言 README 的目录，等下再决定要不要翻。
            if (_readmeLocaleDirs.contains(name.toLowerCase())) {
              localeDirs.add(name);
            }
            continue;
          }
          if (type != 'file') continue;
          if (!_looksLikeReadme(name)) continue;
          candidates.add(item);
        }
      } else if (defaultJson != null) {
        final name = defaultJson['name'] as String? ?? '';
        if (name.isNotEmpty && _looksLikeReadme(name)) {
          candidates.add({
            'name': name,
            'path': defaultJson['path'] ?? name,
            'type': 'file',
          });
        }
      }

      // 根目录没有中文版时，再去多语言目录里找。
      //
      // 很多项目把中文 README 放在子目录里（immich 的 readme_i18n/、
      // 各类 docs/ 目录），只看根目录就永远只能拿到英文版——而中文用户
      // 最想看的就是中文版。
      //
      // 这些目录是否存在，从根目录的列表里就能看出来：不存在就一个
      // 额外请求都不会发。
      var hasChinese = candidates.any(
        (c) => _isChineseReadmeName(c['name'] as String? ?? ''),
      );
      if (!hasChinese && localeDirs.isNotEmpty) {
        // 按「最可能有中文版」的顺序翻：readme_i18n 这类专门的目录
        // 排在 docs/doc 前面，一次请求就能命中。
        localeDirs.sort(
          (a, b) => _readmeLocaleDirs
              .indexOf(a.toLowerCase())
              .compareTo(_readmeLocaleDirs.indexOf(b.toLowerCase())),
        );
        final localized = await _findLocalizedReadme(
          owner,
          repo,
          localeDirs,
          ref,
          refresh,
        );
        candidates.addAll(localized);
        hasChinese = candidates.any(
          (c) => _isChineseReadmeName(c['name'] as String? ?? ''),
        );
      }

      void sortCandidates() {
        candidates.sort((a, b) {
          final byScore = _readmeScore(b['name'] as String? ?? '')
              .compareTo(_readmeScore(a['name'] as String? ?? ''));
          if (byScore != 0) return byScore;
          // 同分时按路径排，保证同一个仓库每次拿到的都是同一个文件。
          return (a['path'] as String? ?? '').compareTo(
            b['path'] as String? ?? '',
          );
        });
      }

      // 有中文 README 候选时优先取中文；否则直接使用 /readme 已拿到的内容，
      // 省掉第二次内容请求。
      if (hasChinese && candidates.isNotEmpty) {
        sortCandidates();
        final chosen = candidates.first;
        final path =
            chosen['path'] as String? ?? chosen['name'] as String? ?? '';
        final defaultPath = defaultJson?['path'] as String? ?? '';
        if (defaultJson != null && defaultPath == path) {
          final decoded = await _decodeReadmeJson(
            defaultJson,
            readmeData?.fromCache ?? false,
            fallbackPath: path,
          );
          if (decoded != null) return decoded;
        }
        return await _fetchReadmeByPath(owner, repo, path, ref, refresh);
      }
      if (defaultJson != null) {
        final decoded = await _decodeReadmeJson(
          defaultJson,
          readmeData?.fromCache ?? false,
          fallbackPath:
              defaultJson['path'] as String? ??
              defaultJson['name'] as String? ??
              '',
        );
        if (decoded != null) return decoded;
      }
      if (candidates.isEmpty) return null;
      sortCandidates();
      final chosen = candidates.first;
      final path = chosen['path'] as String? ?? chosen['name'] as String? ?? '';
      return await _fetchReadmeByPath(owner, repo, path, ref, refresh);
    } catch (_) {
      return null;
    }
  }

  Future<_ReadmeResult?> _fetchReadmeByPath(
    String owner,
    String repo,
    String path,
    String ref,
    bool refresh,
  ) async {
    final encodedPath = path.split('/').map(Uri.encodeComponent).join('/');
    final contentResult = await _getJson(
      '/repos/$owner/$repo/contents/$encodedPath$ref',
      ttl: const Duration(hours: 6),
      refresh: refresh,
    );
    final json = contentResult.value;
    if (json is! Map<String, dynamic>) return null;
    return _decodeReadmeJson(json, contentResult.fromCache, fallbackPath: path);
  }

  Future<_ReadmeResult?> _decodeReadmeJson(
    Map<String, dynamic> json,
    bool fromCache, {
    String? fallbackPath,
  }) async {
    var content = '';
    final encoded = json['content'] as String?;
    if (encoded != null && encoded.isNotEmpty) {
      try {
        content = utf8.decode(
          base64Decode(encoded.replaceAll(RegExp(r'\s'), '')),
        );
      } catch (_) {}
    }
    if (content.isEmpty) {
      final downloadUrl = json['download_url'] as String?;
      if (downloadUrl != null) content = await _fetchRawText(downloadUrl);
    }
    if (content.trim().isEmpty) return null;
    final path =
        fallbackPath ??
        json['path'] as String? ??
        json['name'] as String? ??
        '';
    return _ReadmeResult(content, path, fromCache);
  }

  /// 到多语言目录里找 README。
  ///
  /// 只在根目录没有中文版、且根目录里确实存在这些目录时才调用，
  /// 所以绝大多数仓库一个额外请求都不会有。
  Future<List<Map<String, dynamic>>> _findLocalizedReadme(
    String owner,
    String repo,
    List<String> dirs,
    String ref,
    bool refresh,
  ) async {
    final listings = await Future.wait(
      dirs.take(4).map((dir) async {
        try {
          final encoded = dir.split('/').map(Uri.encodeComponent).join('/');
          final listing = await _getJson(
            '/repos/$owner/$repo/contents/$encoded$ref',
            ttl: const Duration(hours: 6),
            refresh: refresh,
          );
          return listing.value;
        } catch (_) {
          // 目录读不到就跳过：没有中文版也只是回到英文版，不该因此报错。
          return null;
        }
      }),
    );
    final found = <Map<String, dynamic>>[];
    for (final files in listings) {
      if (files is! List) continue;
      for (final item in files) {
        if (item is! Map<String, dynamic>) continue;
        if ((item['type'] as String? ?? '') != 'file') continue;
        if (!_looksLikeReadme(item['name'] as String? ?? '')) continue;
        found.add(item);
      }
    }
    return found;
  }

  /// 这个文件名像不像 README。
  ///
  /// 原来要求名字以 readme 开头，把「中文README.md」「README中文.md」
  /// 这类中文项目常见的命名全漏掉了。
  bool _looksLikeReadme(String name) {
    final lower = name.toLowerCase();
    if (lower.startsWith('readme')) return true;
    if (!lower.endsWith('.md') && !lower.endsWith('.markdown')) return false;
    // 名字里带中文、又提到 readme 的，也当 README 候选。
    return lower.contains('readme') && _hasChineseChars(name);
  }

  /// 名字里有没有「这是中文版」的标记。
  ///
  /// 覆盖两类写法：语言/地区代码（zh、zh-CN、zh_CN、cn、chinese…），
  /// 以及直接写中文（中文、简体、繁体）。
  bool _isChineseReadmeName(String name) {
    final lower = name.toLowerCase();
    if (lower.contains('zh-cn') ||
        lower.contains('zh_cn') ||
        lower.contains('zh-hans') ||
        lower.contains('zh-hant') ||
        lower.contains('zh-tw') ||
        lower.contains('chinese') ||
        lower.contains('hans') ||
        lower.contains('hant')) {
      return true;
    }
    if (lower.contains('zh') || lower.contains('cn')) return true;
    return _hasChineseChars(name);
  }

  /// 字符串里有没有中日韩统一表意文字。
  bool _hasChineseChars(String value) {
    for (final rune in value.runes) {
      // CJK 统一表意文字：U+4E00–U+9FFF
      if (rune >= 0x4E00 && rune <= 0x9FFF) return true;
      // CJK 扩展 A：U+3400–U+4DBF
      if (rune >= 0x3400 && rune <= 0x4DBF) return true;
    }
    return false;
  }

  /// README 的优先级打分：分高的先选。
  ///
  /// 中文版排在最前面——这是中文用户最想看到的那一份。
  int _readmeScore(String name) {
    final lower = name.toLowerCase();
    if (!lower.endsWith('.md') && !lower.endsWith('.markdown')) return 0;
    var score = 1;
    if (_isChineseReadmeName(name)) {
      score += 100;
    }
    if (lower == 'readme.md') score += 10;
    return score;
  }

  Future<String> _fetchRawText(String url) async {
    final http = client ?? HttpClient()
      ..connectionTimeout = timeout
      ..userAgent = 'InkFetch/3.0';
    final ownClient = client == null;
    try {
      final request = await http.getUrl(Uri.parse(url)).timeout(timeout);
      final response = await request.close().timeout(timeout);
      if (response.statusCode != 200) return '';
      return await response.transform(utf8.decoder).join().timeout(timeout);
    } catch (_) {
      return '';
    } finally {
      if (ownClient) http.close(force: true);
    }
  }

  String _urlFor(String pathOrUrl) {
    if (pathOrUrl.startsWith('http')) return pathOrUrl;
    final origin = apiOrigin == kGitHubApiOrigin ? '' : apiOrigin;
    return '$origin$pathOrUrl';
  }

  Future<_CachedJson> _getJson(
    String path, {
    required Duration ttl,
    bool refresh = false,
  }) async {
    final cacheKey = '${apiOrigin.toLowerCase()}|$path';
    final memory = _memoryCache[cacheKey];
    if (!refresh &&
        memory != null &&
        DateTime.now().difference(memory.cachedAt) <= ttl) {
      return _CachedJson(
        memory.value,
        fromCache: true,
        cachedAt: memory.cachedAt,
      );
    }
    // 同一请求正在路上时直接复用，避免仓库详情并发/重复点击重复消耗额度。
    final pending = _pendingRequests[cacheKey];
    if (pending != null) return pending;
    final future = _loadJson(cacheKey, path, ttl: ttl, refresh: refresh);
    _pendingRequests[cacheKey] = future;
    try {
      return await future;
    } finally {
      if (identical(_pendingRequests[cacheKey], future)) {
        _pendingRequests.remove(cacheKey);
      }
    }
  }

  Future<_CachedJson> _loadJson(
    String cacheKey,
    String path, {
    required Duration ttl,
    required bool refresh,
  }) async {
    DateTime? cachedAt;
    String? cachedBody;
    final memory = _memoryCache[cacheKey];
    if (memory != null) {
      cachedAt = memory.cachedAt;
      cachedBody = memory.body;
    } else {
      final cachedRaw = await cache.readRaw(cacheKey);
      if (cachedRaw != null) {
        try {
          final envelope = jsonDecode(cachedRaw) as Map<String, dynamic>;
          cachedAt = DateTime.tryParse(envelope['at'] as String? ?? '');
          cachedBody = envelope['body'] as String?;
        } catch (_) {}
      }
    }
    final fresh =
        cachedAt != null &&
        cachedBody != null &&
        !refresh &&
        DateTime.now().difference(cachedAt) <= ttl;
    if (fresh) {
      final value = _decode(cachedBody);
      if (value != null) {
        _remember(cacheKey, value, cachedBody, cachedAt);
        return _CachedJson(value, fromCache: true, cachedAt: cachedAt);
      }
    }

    final url = _urlFor(path);
    final options = GitHubApiOptions(
      timeout: timeout,
      allowProxyFallback: allowProxyFallback,
      client: client,
    );
    final response = await (apiGet != null
        ? apiGet!(url, options)
        : gitHubApiGet(url, options: options));
    if (response.ok) {
      final value = response.json;
      if (value != null) {
        final fetchedAt = DateTime.now();
        _remember(cacheKey, value, response.body, fetchedAt);
        await cache.writeRaw(
          cacheKey,
          jsonEncode({
            'at': fetchedAt.toIso8601String(),
            'body': response.body,
          }),
        );
        return _CachedJson(value, cachedAt: fetchedAt);
      }
    }
    if (cachedBody != null) {
      final value = _decode(cachedBody);
      if (value != null) {
        return _CachedJson(
          value,
          stale: true,
          fromCache: true,
          cachedAt: cachedAt,
          rateLimited:
              response.statusCode == 403 ||
              response.statusCode == 429 ||
              response.rateLimited,
          authenticated: response.authenticated,
        );
      }
    }
    if (response.statusCode == 403 || response.statusCode == 429) {
      if (response.rateLimited && path.startsWith('/search/')) {
        throw DiscoveryException(
          _searchRateLimitError(authenticated: response.authenticated),
        );
      }
      if (response.rateLimited && !response.authenticated) {
        throw const DiscoveryException(
          'GitHub API 额度受限（匿名 60 次/小时）；可在「设置 → AI 搜索」填写 GitHub Token 提升到 5000 次/小时，或稍后重试',
        );
      }
      throw const DiscoveryException('GitHub API 额度受限或请求被拒绝，请稍后重试');
    }
    if (response.statusCode == 404) {
      throw const DiscoveryException('没有找到对应的用户、仓库或公开内容');
    }
    throw DiscoveryException(
      response.networkError ??
          'GitHub 请求失败（HTTP ${response.statusCode ?? '网络错误'}）',
    );
  }

  void _remember(String key, dynamic value, String body, DateTime cachedAt) {
    if (_memoryCache.length > 300) {
      final oldest = _memoryCache.keys.take(60).toList();
      for (final item in oldest) {
        _memoryCache.remove(item);
      }
    }
    _memoryCache[key] = _MemoryJsonEntry(value, body, cachedAt);
  }

  dynamic _decode(String? body) {
    if (body == null || body.isEmpty) return null;
    try {
      return jsonDecode(body);
    } catch (_) {
      return null;
    }
  }
}

class _ReadmeResult {
  final String content;
  final String path;
  final bool fromCache;

  const _ReadmeResult(this.content, this.path, this.fromCache);
}
