/// 站点与中转的端点配置。
///
/// 这里**不写任何真实域名或 IP**。所有值都来自编译期注入：
///
/// ```
/// flutter build windows --release \
///   --dart-define=INKFETCH_SITE_URL=https://example.com \
///   --dart-define=INKFETCH_RELAY_URL=https://relay.example.com \
///   --dart-define=INKFETCH_RELAY_TOKEN=xxxxxxxx
/// ```
///
/// 为什么要外置：
///   - 仓库是公开的，写死域名等于把服务器暴露给所有扫描器；
///   - 换域名/换服务器时不用改代码、不用重新审阅；
///   - 口令不该出现在源码里（虽然客户端口令必然可见，
///     但至少不该出现在 Git 历史中）。
///
/// 缺省行为：未注入时功能**安全降级**，而不是崩溃或回落到写死的地址。
///   - 更新检查：直接走 GitHub Release（无需自建站点）；
///   - 中转加速：视为未配置，界面上不可用。
library;

/// 编译期注入的站点根地址，例如 `https://example.com`。
/// 未注入时为空串。
const String _siteUrlRaw = String.fromEnvironment('INKFETCH_SITE_URL');

/// 编译期注入的中转根地址。留空表示不启用自建中转。
const String _relayUrlRaw = String.fromEnvironment('INKFETCH_RELAY_URL');

/// 中转口令。
const String _relayTokenRaw = String.fromEnvironment('INKFETCH_RELAY_TOKEN');

/// 去掉末尾斜杠，避免拼接出 `//path`。
String _trimSlash(String value) {
  var v = value.trim();
  while (v.endsWith('/')) {
    v = v.substring(0, v.length - 1);
  }
  return v;
}

/// 站点根地址；未配置时为 null。
final String? kSiteBaseUrl = _siteUrlRaw.trim().isEmpty
    ? null
    : _trimSlash(_siteUrlRaw);

/// 产品主页；未配置时为 null。
String? get kHomepageUrl =>
    kSiteBaseUrl == null ? null : '$kSiteBaseUrl/inkfetch/';

/// 版本清单地址；未配置时为 null。
String? get kVersionManifestUrl =>
    kSiteBaseUrl == null ? null : '$kSiteBaseUrl/inkfetch/version.json';

/// PAC 文件的托管地址；未配置时为 null。
String? get kPacUrl =>
    kSiteBaseUrl == null ? null : '$kSiteBaseUrl/inkfetch-gh.pac';

/// 中转根地址；未配置时为 null（视为不启用中转）。
final String? kRelayBaseUrl = _relayUrlRaw.trim().isEmpty
    ? null
    : _trimSlash(_relayUrlRaw);

/// 中转口令；未配置时为空串。
const String kRelayToken = _relayTokenRaw;

/// 中转是否已配置。未配置时 UI 应隐藏加速入口。
bool get kRelayConfigured => kRelayBaseUrl != null && kRelayToken.isNotEmpty;

/// 探针地址；未配置时为 null。
String? get kRelayProbeUrl =>
    kRelayBaseUrl == null ? null : '$kRelayBaseUrl/relay-probe.txt';
