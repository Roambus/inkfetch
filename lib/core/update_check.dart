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

/// 只读取本仓库 GitHub Releases。官网清单不再参与版本比较。
Future<UpdateCheckResult?> checkForUpdate({
  required String currentVersion,
  bool allowGitHubApiProxy = true,
  String? endpoint,
  Future<GitHubApiResponse> Function(String url)? apiGet,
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
  final assets = <UpdateAsset>[];
  final rawAssets = decoded['assets'];
  if (rawAssets is List) {
    for (final item in rawAssets) {
      if (item is Map<String, dynamic>) assets.add(UpdateAsset.fromJson(item));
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
