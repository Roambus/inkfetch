import 'models.dart';
import 'site_parser.dart';

/// 解析入口（向后兼容的外壳）。
///
/// 真正的实现搬到了 [site_parser.dart] 的 `parseSiteUrl`：
/// 那里用「站点适配器」组织，加新站点不用动这个文件。
///
/// 保留 `parseGitHubUrl` 这个名字是因为调用点很多（UI、探测、测试、
/// 工具脚本），而它的行为契约没变：输入一条链接，返回 [ParsedUrl]，
/// 失败抛 [UrlParseException]。
///
/// 与以前相比多做了两件事：
/// * 自动剥离套在外面的镜像前缀（`ghproxy.net/https://github.com/...`）；
/// * 现在也认 Hugging Face 链接。
ParsedUrl parseGitHubUrl(String input) => parseSiteUrl(input);

/// 统一的解析入口别名。
///
/// 新代码用这个：名字不再暗示只支持 GitHub。
ParsedUrl parseUrl(String input) => parseSiteUrl(input);
