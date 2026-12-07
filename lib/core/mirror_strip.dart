import 'mirrors.dart';
import 'models.dart';

/// 镜像前缀剥离（功能 B）。
///
/// 用户经常直接粘贴一条已经被加速前缀套过的链接：
///
/// ```text
/// https://ghproxy.net/https://github.com/a/b/archive/main.zip
/// https://gh-proxy.com/https://raw.githubusercontent.com/a/b/main/x.txt
/// ```
///
/// 这些链接被当作「未知域名」拒掉太蠢了——里面明明就裹着一条合法的
/// GitHub 链接。这里负责把前缀一层层剥掉，还原成原始链接。
///
/// 支持套娃（`a.com/https://b.com/https://github.com/...`），但必须有
/// 次数上限：否则任何前缀解析 bug 都会变成死循环。

/// 最多剥离多少层前缀。
///
/// 3 层已经远超正常用法（正常最多 1 层，偶尔有人叠两层），
/// 留到 5 层是给「拿不准但别卡死」的余量。
const int kMaxMirrorStripDepth = 5;

/// 剥离结果。
class MirrorStripResult {
  /// 还原后的链接。
  final String url;

  /// 剥掉了几层。
  final int layers;

  /// 依次剥掉的镜像 base（从最外层开始），用于给用户提示。
  final List<String> strippedBases;

  /// 是否因为到达深度上限而停止（说明链接可能还有前缀）。
  final bool hitDepthLimit;

  const MirrorStripResult({
    required this.url,
    required this.layers,
    required this.strippedBases,
    this.hitDepthLimit = false,
  });

  bool get stripped => layers > 0;
}

/// 从 [mirrors] 里推导出所有 prefix 类镜像的前缀，长的优先。
///
/// 长的优先很重要：`https://ghproxy.net` 和 `https://ghproxy.net/v2`
/// 同时存在时，必须先匹配长的那个，否则会把 `/v2` 留在 URL 里。
List<String> mirrorPrefixesFrom(Iterable<MirrorSpec> mirrors) {
  final seen = <String>{};
  for (final spec in mirrors) {
    if (spec.kind != MirrorKind.prefix) continue;
    final base = spec.base.trim();
    if (base.isEmpty) continue;
    // 统一成不带结尾斜杠的形式，比较时再自己补。
    final normalized = base.endsWith('/')
        ? base.substring(0, base.length - 1)
        : base;
    if (normalized.isEmpty) continue;
    seen.add(normalized);
  }
  final list = seen.toList()
    ..sort((a, b) => b.length.compareTo(a.length));
  return list;
}

/// 内置镜像表推导出的前缀列表。
///
/// 用 final 而不是 const：`builtinMirrors` 本身是运行期构建的。
final List<String> builtinMirrorPrefixes = mirrorPrefixesFrom(builtinMirrors);

String _stripTrailingSlash(String value) =>
    value.endsWith('/') ? value.substring(0, value.length - 1) : value;

/// 尝试剥掉一层前缀。命中返回剩余部分，否则返回 null。
///
/// 匹配要求大小写不敏感，并且边界必须刚好落在 `/` 上，
/// 避免 `ghproxy.net.evil.com` 这种前缀攻击被误判。
String? _stripOne(String url, List<String> prefixes) {
  final lower = url.toLowerCase();
  for (final prefix in prefixes) {
    final p = prefix.toLowerCase();
    if (!lower.startsWith(p)) continue;
    // 前缀必须整个吃掉，后面要么直接跟 `/`，要么到此为止。
    if (lower.length > p.length && lower[p.length] != '/') continue;
    var rest = url.substring(prefix.length);
    // 去掉分隔斜杠。
    while (rest.startsWith('/')) {
      rest = rest.substring(1);
    }
    if (rest.isEmpty) continue;
    return rest;
  }
  return null;
}

/// 判断 `rest` 看起来像不像一条「可以继续剥」的链接。
///
/// 去掉了前缀之后可能是两种东西：
/// * 一条完整 URL（`https://github.com/...`）→ 继续剥；
/// * 一条省略协议的链接（`github.com/a/b`）→ 补 https 后继续。
///
/// 如果两者都不像，说明这个前缀其实不是镜像前缀（比如
/// `https://ghproxy.net/` 后面跟的是一段普通路径），应该放弃。
bool _looksRestorable(String rest) {
  final lower = rest.toLowerCase();
  if (lower.startsWith('http://') || lower.startsWith('https://')) return true;
  // 省略协议时至少要长得像域名：有主机名和路径分隔。
  final slash = lower.indexOf('/');
  if (slash <= 0) return false;
  final host = lower.substring(0, slash);
  return host.contains('.') && !host.contains(' ');
}

/// 在 path 里找「嵌进去的完整 URL」，返回它；没有则返回 null。
///
/// 这是镜像前缀的**通用**识别方式，不依赖 `mirrors.dart` 的固定列表：
///
/// ```text
/// https://任意代理.com/https://github.com/a/b   →  https://github.com/a/b
/// ```
///
/// 判据很硬：正常站点的路径不可能以 `http://` 或 `https://` 开头
/// （`/` 之后紧跟 `https:` 只会出现在反向代理的「URL-in-path」写法里）。
/// 所以即使遇到没收录在 mirrors.dart 里的新代理域名，也能剥掉。
///
/// 这样做的价值：用户从别的工具/文档里抄来的加速链接，域名往往已经
/// 换过好几茬，靠固定列表永远追不上；靠这条规则能一直有效。
String? _embeddedUrlInPath(Uri uri) {
  final path = uri.path;
  if (path.isEmpty) return null;
  var rest = path;
  while (rest.startsWith('/')) {
    rest = rest.substring(1);
  }
  if (rest.isEmpty) return null;
  final lower = rest.toLowerCase();
  if (!lower.startsWith('http://') && !lower.startsWith('https://')) {
    return null;
  }
  // 把路径里被百分号编码的字符还原：有的代理会把 :// 编码掉。
  final decoded = Uri.decodeFull(rest);
  final decodedLower = decoded.toLowerCase();
  if (!decodedLower.startsWith('http://') &&
      !decodedLower.startsWith('https://')) {
    return rest;
  }
  return decoded;
}

/// 循环剥离镜像前缀，直到不再匹配或到达深度上限。
///
/// [prefixes] 一般传 [builtinMirrorPrefixes]；测试可以传自定义列表。
/// 返回的 url 即使没剥也应原样使用（`layers == 0`）。
///
/// 两条规则按顺序尝试：
/// 1. **固定表**：命中 `mirrors.dart` 里 kind == prefix 的 base；
/// 2. **通用规则**：path 本身就以 `http(s)://` 开头（URL-in-path 写法）。
///
/// 两条都要，因为：固定表能覆盖「代理域名 + 普通路径」的形态；
/// 通用规则能覆盖「没收录的新代理域名」和任意层套娃。
MirrorStripResult stripMirrorPrefixes(
  String input, {
  List<String>? prefixes,
  int maxDepth = kMaxMirrorStripDepth,
}) {
  final list = prefixes ?? builtinMirrorPrefixes;
  var current = input.trim();
  final stripped = <String>[];
  var depth = 0;

  while (depth < maxDepth) {
    final rest = _stripOne(current, list);
    if (rest != null && _looksRestorable(rest)) {
      final consumed = current.substring(0, current.length - rest.length);
      stripped.add(_stripTrailingSlash(consumed));
      current = _normalizeRest(rest);
      depth++;
      continue;
    }

    // 固定表没命中：试试「path 里嵌了一条完整 URL」的通用形态。
    final uri = Uri.tryParse(current);
    if (uri == null) break;
    final embedded = _embeddedUrlInPath(uri);
    if (embedded == null) break;
    final origin = '${uri.scheme}://${uri.authority}';
    stripped.add(origin);
    current = _normalizeRest(embedded);
    depth++;
  }

  return MirrorStripResult(
    url: current,
    layers: depth,
    strippedBases: stripped,
    hitDepthLimit: depth >= maxDepth && _hasMorePrefixes(current, list),
  );
}

/// 到达深度上限时判断「里面可能还有前缀」，用于告诉用户别赖我们。
bool _hasMorePrefixes(String url, List<String> prefixes) {
  if (_stripOne(url, prefixes) != null) return true;
  final uri = Uri.tryParse(url);
  return uri != null && _embeddedUrlInPath(uri) != null;
}

/// 去掉前缀后，把 `github.com/a/b` 这种补成完整 URL。
String _normalizeRest(String rest) {
  final lower = rest.toLowerCase();
  if (lower.startsWith('http://') || lower.startsWith('https://')) return rest;
  return 'https://$rest';
}

/// 便捷判断：这条链接是不是套了镜像前缀。
bool hasMirrorPrefix(String input, {List<String>? prefixes}) =>
    stripMirrorPrefixes(input, prefixes: prefixes).layers > 0;

/// 已知的 GitHub 域名集合——剥离后只有落回这些域名才算「还原成功」。
const Set<String> githubHostsAfterStrip = {
  'github.com',
  'www.github.com',
  'raw.githubusercontent.com',
  'codeload.github.com',
  'gist.githubusercontent.com',
  'gist.github.com',
};

const Set<String> huggingFaceHostsAfterStrip = {
  'huggingface.co',
  'www.huggingface.co',
  'hf.co',
  'hf-mirror.com',
  'www.hf-mirror.com',
  'hf-mirror.net',
  'www.hf-mirror.net',
  'aifasthub.com',
  'www.aifasthub.com',
};

/// 任意镜像 host → 规范的官方 host。
///
/// 为什么必须统一：下载器的多源是**从 `ParsedUrl.normalized` 派生**的
/// （`mirrors.dart` 的 `domainReplace` 分支拿 normalized 的 host 做替换，
/// 换出整张 HF 镜像表）。如果解析结果里保留的是用户粘贴的那个镜像
/// host，那么「官方源」就会指向该镜像本身，其余镜像又会从它换出来，
/// 结果是同一批镜像地址被算成多个源，多源退化成一个。
///
/// 所以规则是：**识别用镜像 host，存储与派生一律用官方 host**。
/// 用户粘贴 `hf-mirror.net/a/b/resolve/main/x` 时，我们记的是
/// `huggingface.co/a/b/resolve/main/x`，镜像表由它重新展开。
const String kCanonicalHfHost = 'huggingface.co';

/// 剥离后是否落在一个已知站点上。
bool isKnownSiteHost(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null || uri.host.isEmpty) return false;
  final host = uri.host.toLowerCase();
  return githubHostsAfterStrip.contains(host) ||
      huggingFaceHostsAfterStrip.contains(host);
}
