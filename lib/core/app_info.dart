/// 应用自身的 GitHub 身份与示例资源。
abstract final class AppInfo {
  static const String owner = 'Roambus';
  static const String repository = 'inkfetch';
  static const String repoFullName = '$owner/$repository';
  static const String htmlUrl = 'https://github.com/$repoFullName';
  static const String apiBase = 'https://api.github.com/repos/$repoFullName';
  static const String latestReleaseUrl = '$apiBase/releases/latest';
  static const String readmeUrl = '$htmlUrl#readme';
  static const String licenseUrl = '$htmlUrl/blob/main/LICENSE';
  static const String masterZipUrl = '$htmlUrl/archive/refs/heads/main.zip';
  static const String releasePageUrl = '$htmlUrl/releases/latest';
  static const String issuesUrl = '$htmlUrl/issues';

  /// 首页示例只指向本仓库真实存在的入口。
  static const String exampleProject = 'inkfetch';
  static const String exampleUser = owner;
  static const String exampleRepository = repoFullName;
  static const String exampleDirectLink = masterZipUrl;

  static String releaseAssetPattern(String version, String platform) =>
      'InkFetch-$version-$platform';
}
