import 'dart:convert';

import 'package:http/http.dart' as http;

import 'app_info.dart';
import 'github_api.dart';
import 'platform.dart';

class UpdateAsset {
  final String name;
  final String browserDownloadUrl;
  final int size;
  final String? digest;

  const UpdateAsset({
    required this.name,
    required this.browserDownloadUrl,
    this.size = 0,
    this.digest,
  });

  factory UpdateAsset.fromJson(Map<String, dynamic> json) {
    final digest = json['digest']?.toString();
    return UpdateAsset(
      name: json['name']?.toString() ?? '',
      browserDownloadUrl: json['browser_download_url']?.toString() ?? '',
      size: (json['size'] as num?)?.toInt() ?? 0,
      digest: digest != null && digest.startsWith('sha256:')
          ? digest.substring(7).toLowerCase()
          : null,
    );
  }

  UpdateAsset withDigest(String value) => UpdateAsset(
    name: name,
    browserDownloadUrl: browserDownloadUrl,
    size: size,
    digest: value,
  );
}

class UpdateCheckResult {
  final String latest;
  final String current;
  final String releaseUrl;
  final String notes;
  final List<UpdateAsset> assets;
  final DateTime? publishedAt;

  const UpdateCheckResult({
    required this.latest,
    required this.current,
    required this.releaseUrl,
    this.notes = '',
    this.assets = const [],
    this.publishedAt,
  });

  bool get hasUpdate => compareSemanticVersions(latest, current) > 0;

  /// Windows 只接受新的单文件便携 EXE，不把安装器误当更新包。
  UpdateAsset? assetFor({required bool android, String? androidAbi}) {
    if (assets.isEmpty) return null;
    if (!android) {
      for (final asset in assets) {
        final lower = asset.name.toLowerCase();
        if (lower.endsWith('windows-x64.exe') &&
            !lower.contains('setup') &&
            asset.browserDownloadUrl.isNotEmpty) {
          return asset;
        }
      }
      return null;
    }

    bool matches(UpdateAsset asset, String abi) {
      final lower = asset.name.toLowerCase();
      return lower.endsWith('android-$abi.apk') &&
          asset.browserDownloadUrl.isNotEmpty;
    }

    final abi = androidAbi ?? NativeBridge.androidAbi;
    if (abi != null) {
      for (final asset in assets) {
        if (matches(asset, abi)) return asset;
      }
    }
    for (final asset in assets) {
      final lower = asset.name.toLowerCase();
      if (lower.endsWith('android-universal.apk') &&
          asset.browserDownloadUrl.isNotEmpty) {
        return asset;
      }
    }
    return null;
  }
}

int compareSemanticVersions(String a, String b) {
  List<int> parts(String value) {
    final match = RegExp(r'(\d+)(?:\.(\d+))?(?:\.(\d+))?').firstMatch(value);
    if (match == null) return const [0, 0, 0];
    return [
      int.tryParse(match.group(1) ?? '') ?? 0,
      int.tryParse(match.group(2) ?? '') ?? 0,
      int.tryParse(match.group(3) ?? '') ?? 0,
    ];
  }

  final left = parts(a);
  final right = parts(b);
  for (var i = 0; i < 3; i++) {
    final diff = left[i].compareTo(right[i]);
    if (diff != 0) return diff;
  }
  return 0;
}

String normalizeVersionTag(String tag) =>
    tag.trim().replaceFirst(RegExp(r'^[vV]'), '');

class UpdateCheckException implements Exception {
  final String message;
  const UpdateCheckException(this.message);
  @override
  String toString() => message;
}

typedef UpdateGet = Future<http.Response> Function(
  Uri url,
  Map<String, String> headers,
);

Future<http.Response> _defaultGet(Uri url, Map<String, String> headers) =>
    http.get(url, headers: headers);

/// 从 Release 附件的 SHA256SUMS.txt 解析「哈希 → 文件名」对照表。
///
/// GitHub 的 Release API 不一定回传 assets 的 digest 字段；而应用内更新
/// 必须有可信摘要才允许自动下载。每次发布我们都会随附件上传
/// SHA256SUMS.txt，它就是摘要的可靠来源——没有它，更新只能跳浏览器。
Future<Map<String, String>?> _fetchChecksums(
  List<UpdateAsset> assets,
  UpdateGet get,
) async {
  final sums = assets.where(
    (a) => a.name.toLowerCase() == 'sha256sums.txt' && a.size > 0,
  );
  if (sums.isEmpty) return null;
  final sumsAsset = sums.first;
  if (sumsAsset.size > 256 * 1024) return null; // 清单不可能这么大
  try {
    final response = await get(Uri.parse(sumsAsset.browserDownloadUrl), const {
      'User-Agent': 'InkFetch-Update',
      'Accept': 'text/plain',
    }).timeout(const Duration(seconds: 20));
    if (response.statusCode != 200) return null;
    final map = <String, String>{};
    for (final rawLine in response.body.split('\n')) {
      final line = rawLine.trim();
      final match = RegExp(r'^([a-fA-F0-9]{64})\s+\*?(.+)$').firstMatch(line);
      if (match == null) continue;
      map[match.group(2)!.trim().toLowerCase()] = match.group(1)!.toLowerCase();
    }
    return map.isEmpty ? null : map;
  } catch (_) {
    // 清单拉不到不阻塞更新检查，行为退回「打开发布页」。
    return null;
  }
}

/// 只读取本仓库 GitHub Releases。官网清单不再参与版本比较。
Future<UpdateCheckResult?> checkForUpdate({
  required String currentVersion,
  bool allowGitHubApiProxy = true,
  String? endpoint,
  Future<GitHubApiResponse> Function(String url)? apiGet,
  UpdateGet? assetGet,
}) async {
  final url = endpoint ?? AppInfo.latestReleaseUrl;
  final response = apiGet != null
      ? await apiGet(url)
      : await gitHubApiGet(
          url,
          options: GitHubApiOptions(allowProxyFallback: allowGitHubApiProxy),
        );
  if (!response.ok) {
    if (response.statusCode == 404) return null;
    throw UpdateCheckException(
      response.networkError ??
          'GitHub 暂时无法访问（HTTP ${response.statusCode ?? 'network'}）',
    );
  }
  final dynamic decoded;
  try {
    decoded = jsonDecode(response.body);
  } catch (_) {
    throw const UpdateCheckException('GitHub 返回了无法识别的版本信息');
  }
  if (decoded is! Map<String, dynamic>) return null;
  if (decoded['draft'] == true || decoded['prerelease'] == true) return null;

  final tag = decoded['tag_name']?.toString() ?? '';
  final latest = normalizeVersionTag(tag);
  if (latest.isEmpty || compareSemanticVersions(latest, '0.0.0') == 0) {
    return null;
  }
  var assets = <UpdateAsset>[];
  final rawAssets = decoded['assets'];
  if (rawAssets is List) {
    for (final item in rawAssets) {
      if (item is Map<String, dynamic>) assets.add(UpdateAsset.fromJson(item));
    }
  }
  // API 没给 digest 时，从随版本发布的 SHA256SUMS.txt 补全。
  // 拿不到摘要的资产无法应用内更新，只能引导去发布页手动下载。
  final needDigest = assets.any((a) => a.digest == null || a.digest!.isEmpty);
  if (needDigest && assets.isNotEmpty) {
    final checksums = await _fetchChecksums(assets, assetGet ?? _defaultGet);
    if (checksums != null) {
      assets = [
        for (final asset in assets)
          if (asset.digest == null || asset.digest!.isEmpty)
            checksums[asset.name.toLowerCase()] != null
                ? asset.withDigest(checksums[asset.name.toLowerCase()]!)
                : asset
          else
            asset,
      ];
    }
  }
  final published = DateTime.tryParse(
    decoded['published_at']?.toString() ?? '',
  );
  return UpdateCheckResult(
    latest: latest,
    current: normalizeVersionTag(currentVersion),
    releaseUrl: decoded['html_url']?.toString() ?? AppInfo.releasePageUrl,
    notes: decoded['body']?.toString() ?? '',
    assets: assets,
    publishedAt: published,
  );
}
