import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'models.dart';

/// 从服务器响应中发现的一个额外下载源（镜像或 CDN）。
class DiscoveredSource {
  final String url;
  final String name;
  final String lane;
  final String origin;

  const DiscoveredSource({
    required this.url,
    required this.name,
    required this.lane,
    required this.origin,
  });
}

class _DiscoveryResponse {
  final Uri finalUri;
  final List<String> linkHeaders;
  final Map<String, String> headerValues;

  const _DiscoveryResponse({
    required this.finalUri,
    required this.linkHeaders,
    required this.headerValues,
  });
}

const _customUrlHeaders = <String>[
  'x-mirror-url',
  'x-mirror-urls',
  'x-cdn-url',
  'x-cdn-urls',
  'x-download-mirror',
];

/// 只对公网地址做额外发现；本机/内网地址（包括测试用假服务器）直接跳过。
bool isLocalOrPrivateHost(String host) {
  final value = host.toLowerCase();
  if (value.isEmpty || value == 'localhost' || value.endsWith('.local')) {
    return true;
  }
  if (value == '::1' || value.startsWith('127.')) return true;
  if (value.startsWith('10.') || value.startsWith('192.168.')) return true;
  if (value.startsWith('169.254.')) return true;
  final parts = value.split('.');
  if (parts.length == 4 &&
      parts[0] == '172' &&
      int.tryParse(parts[1]) != null) {
    final second = int.parse(parts[1]);
    if (second >= 16 && second <= 31) return true;
  }
  return false;
}

/// 对任意下载链接做一次轻量探测，读取：
/// * 重定向链最终 CDN 地址；
/// * `Link` 响应头里的 mirror / duplicate / alternate；
/// * `X-Mirror-URL(s)`、`X-CDN-URL(s)` 等常见非标准 URL 响应头；
/// * SourceForge 下载页里的 `*.dl.sourceforge.net` 镜像。
///
/// 返回结果已与 [existing]（内置源、直连源）及 [parsed] 做 URL 与端点去重。
/// 任何异常都会退化为空列表，不阻塞下载。
Future<List<DiscoveredSource>> discoverDownloadSources({
  required ParsedUrl parsed,
  required List<SourceCandidate> existing,
  HttpClient? client,
  Duration timeout = const Duration(milliseconds: 1500),
  bool Function()? isCancelled,
}) async {
  final startUri = Uri.tryParse(parsed.normalized);
  if (startUri == null ||
      startUri.host.isEmpty ||
      !(startUri.scheme == 'http' || startUri.scheme == 'https')) {
    return const [];
  }
  final owned = client == null;
  final httpClient =
      client ??
      (HttpClient()
        ..connectionTimeout = timeout
        ..autoUncompress = false
        ..userAgent = 'InkFetch/3.4.0-beta.10'
        ..findProxy = HttpClient.findProxyFromEnvironment);
  try {
    final response = await _fetchDiscoveryResponse(
      httpClient,
      startUri,
      timeout: timeout,
      isCancelled: isCancelled,
    );
    if (response == null || (isCancelled?.call() ?? false)) return const [];

    final site = _siteLabel(startUri, parsed);
    final raw = <DiscoveredSource>[];
    final finalUrl = _stripFragment(response.finalUri);
    if (_isHttpUrl(finalUrl) &&
        !_sameExactUrl(finalUrl, startUri)) {
      raw.add(
        DiscoveredSource(
          url: finalUrl.toString(),
          name: '服务器发现 · $site CDN（${finalUrl.host}）',
          lane: 'cdn',
          origin: 'redirect',
        ),
      );
    }

    for (final header in response.linkHeaders) {
      for (final link in _parseLinkHeader(header, response.finalUri)) {
        raw.add(
          DiscoveredSource(
            url: link.$1.toString(),
            name: '服务器发现 · $site 镜像（${link.$1.host}）',
            lane: 'mirror',
            origin: 'link:${link.$2}',
          ),
        );
      }
    }

    for (final entry in response.headerValues.entries) {
      for (final rawUrl in _splitHeaderUrls(entry.value)) {
        final resolved = _resolveUrl(rawUrl, response.finalUri);
        if (resolved == null) continue;
        raw.add(
          DiscoveredSource(
            url: resolved.toString(),
            name: '服务器发现 · ${entry.key.contains('cdn') ? '$site CDN' : '$site 镜像'}（${resolved.host}）',
            lane: entry.key.contains('cdn') ? 'cdn' : 'mirror',
            origin: entry.key,
          ),
        );
      }
    }

    if (_isSourceForgeHost(startUri.host)) {
      final mirrors = await _discoverSourceForgeMirrors(
        httpClient,
        startUri,
        parsed.filename,
        timeout: timeout,
        isCancelled: isCancelled,
      );
      for (final mirror in mirrors) {
        raw.add(
          DiscoveredSource(
            url: mirror.toString(),
            name: '服务器发现 · SourceForge 镜像（${mirror.host}）',
            lane: 'mirror',
            origin: 'site:sourceforge',
          ),
        );
      }
    }

    return _dedupeAndFilter(raw, existing: existing, parsed: parsed);
  } catch (_) {
    return const [];
  } finally {
    if (owned) httpClient.close(force: true);
  }
}

Future<_DiscoveryResponse?> _fetchDiscoveryResponse(
  HttpClient client,
  Uri startUri, {
  required Duration timeout,
  bool Function()? isCancelled,
}) async {
  var current = startUri;
  final visited = <String>{};
  for (var hop = 0; hop <= 5; hop++) {
    if (isCancelled?.call() ?? false) return null;
    if (!visited.add(current.toString())) return null;
    final request = await client.getUrl(current).timeout(timeout);
    request.followRedirects = false;
    request.headers.set(HttpHeaders.rangeHeader, 'bytes=0-0');
    request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
    request.headers.set(HttpHeaders.userAgentHeader, 'InkFetch/3.4.0-beta.10');
    final response = await request.close().timeout(timeout);
    final location = response.headers.value(HttpHeaders.locationHeader);
    final status = response.statusCode;
    if (location != null &&
        (status == 301 ||
            status == 302 ||
            status == 303 ||
            status == 307 ||
            status == 308)) {
      await _discardBody(response);
      final next = _resolveLocation(current, location);
      if (next == null) return null;
      current = next;
      continue;
    }

    var linkHeaders = const <String>[];
    try {
      linkHeaders = response.headers['link'] ?? const <String>[];
    } catch (_) {}
    final headerValues = <String, String>{};
    for (final name in _customUrlHeaders) {
      final value = response.headers.value(name);
      if (value != null && value.trim().isNotEmpty) {
        headerValues[name] = value.length > 8192
            ? value.substring(0, 8192)
            : value;
      }
    }
    final finalUri = current;
    await _discardBody(response);
    return _DiscoveryResponse(
      finalUri: finalUri,
      linkHeaders: linkHeaders,
      headerValues: headerValues,
    );
  }
  return null;
}

Future<void> _discardBody(HttpClientResponse response) async {
  try {
    final subscription = response.listen((_) {}, onError: (_) {});
    await subscription.cancel();
  } catch (_) {}
}

Uri? _resolveLocation(Uri base, String location) {
  try {
    final resolved = base.resolve(location.trim());
    if (!_isHttpUrl(resolved)) return null;
    return resolved;
  } catch (_) {
    return null;
  }
}

/// 解析 RFC 8288 风格 `Link` 头，只保留 mirror / duplicate / alternate。
List<(Uri, String)> _parseLinkHeader(String value, Uri base) {
  final results = <(Uri, String)>[];
  for (final match in RegExp(
    r'<([^<>]+)>\s*([^,]*)',
  ).allMatches(value)) {
    final target = match.group(1)?.trim() ?? '';
    final params = match.group(2) ?? '';
    final relMatch = RegExp(
      r'rel\s*=\s*"?([^";,]+)"?',
      caseSensitive: false,
    ).firstMatch(params);
    if (relMatch == null) continue;
    final rels = relMatch
        .group(1)!
        .trim()
        .split(RegExp(r'\s+'))
        .map((e) => e.toLowerCase())
        .where((e) => e.isNotEmpty)
        .toList();
    String? accepted;
    for (final rel in rels) {
      if (rel == 'mirror' || rel == 'duplicate' || rel == 'alternate') {
        accepted = rel;
        break;
      }
    }
    if (accepted == null) continue;
    final resolved = _resolveUrl(target, base);
    if (resolved != null) results.add((resolved, accepted));
  }
  return results;
}

List<String> _splitHeaderUrls(String? value) {
  if (value == null || value.trim().isEmpty) return const [];
  return value
      .split(RegExp(r'[\s,]+'))
      .map((e) => e.trim().replaceAll(RegExp(r'''^["']|["']$'''), ''))
      .where((e) => e.isNotEmpty)
      .take(16)
      .toList();
}

Uri? _resolveUrl(String raw, Uri base) {
  try {
    final resolved = base.resolve(raw.trim());
    if (!_isHttpUrl(resolved)) return null;
    if (resolved.userInfo.isNotEmpty) return null;
    return _stripFragment(resolved);
  } catch (_) {
    return null;
  }
}

bool _isHttpUrl(Uri uri) =>
    (uri.scheme == 'http' || uri.scheme == 'https') &&
    uri.host.isNotEmpty &&
    uri.userInfo.isEmpty;

Uri _stripFragment(Uri uri) =>
    uri.hasFragment ? uri.removeFragment() : uri;

bool _sameExactUrl(Uri a, Uri b) =>
    _normalizeUrl(a).toString() == _normalizeUrl(b).toString();

Uri _normalizeUrl(Uri uri) {
  final scheme = uri.scheme.toLowerCase();
  final host = uri.host.toLowerCase();
  final port = uri.hasPort &&
          !((scheme == 'http' && uri.port == 80) ||
              (scheme == 'https' && uri.port == 443))
      ? uri.port
      : null;
  var path = uri.path;
  if (path.isEmpty) path = '/';
  if (path.length > 1 && path.endsWith('/')) {
    path = path.substring(0, path.length - 1);
  }
  return Uri(
    scheme: scheme,
    host: host,
    port: port,
    path: path,
    query: uri.hasQuery ? uri.query : null,
  );
}

String _endpointKey(Uri uri) {
  final normalized = _normalizeUrl(uri);
  final port = normalized.hasPort ? ':${normalized.port}' : '';
  return '${normalized.scheme}://${normalized.host}$port${normalized.path}';
}

List<DiscoveredSource> _dedupeAndFilter(
  List<DiscoveredSource> raw, {
  required List<SourceCandidate> existing,
  required ParsedUrl parsed,
}) {
  final seenUrls = <String>{};
  final seenEndpoints = <String>{};
  void addExisting(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null) return;
    seenUrls.add(_normalizeUrl(uri).toString());
    seenEndpoints.add(_endpointKey(uri));
  }

  for (final candidate in existing) {
    addExisting(candidate.url);
  }
  addExisting(parsed.normalized);
  if (parsed.original.isNotEmpty) addExisting(parsed.original);

  final result = <DiscoveredSource>[];
  for (final source in raw) {
    if (result.length >= 8) break;
    final uri = Uri.tryParse(source.url);
    if (uri == null || !_isHttpUrl(uri)) continue;
    final normalized = _normalizeUrl(uri);
    final endpoint = _endpointKey(uri);
    if (seenUrls.contains(normalized.toString())) continue;
    if (seenEndpoints.contains(endpoint)) continue;
    seenUrls.add(normalized.toString());
    seenEndpoints.add(endpoint);
    result.add(source);
  }
  return result;
}

String _siteLabel(Uri uri, ParsedUrl parsed) {
  final host = uri.host.toLowerCase();
  if (parsed.site == SiteKind.github ||
      host == 'github.com' ||
      host.endsWith('githubusercontent.com') ||
      host.endsWith('github.com')) {
    return 'GitHub';
  }
  if (parsed.site == SiteKind.huggingFace ||
      host == 'huggingface.co' ||
      host.endsWith('.huggingface.co') ||
      host == 'hf.co' ||
      host == 'hf-mirror.com') {
    return 'Hugging Face';
  }
  if (_isSourceForgeHost(host)) return 'SourceForge';
  return '服务器';
}

bool _isSourceForgeHost(String host) {
  final value = host.toLowerCase();
  return value == 'sourceforge.net' ||
      value.endsWith('.sourceforge.net') ||
      value.endsWith('.dl.sourceforge.net');
}

Future<List<Uri>> _discoverSourceForgeMirrors(
  HttpClient client,
  Uri downloadUri,
  String filename, {
  required Duration timeout,
  bool Function()? isCancelled,
}) async {
  final host = downloadUri.host.toLowerCase();
  Uri? page;
  if (host == 'sourceforge.net' || host == 'www.sourceforge.net') {
    var path = downloadUri.path;
    if (path.endsWith('/download')) {
      path = path.substring(0, path.length - '/download'.length);
    }
    if (!path.endsWith('/')) path = '$path/';
    page = downloadUri.replace(path: path, query: null);
  } else if (host.startsWith('downloads.')) {
    final parts = downloadUri.pathSegments;
    // /project/<project>/<rest...>
    if (parts.length >= 3 && parts.first == 'project') {
      final project = parts[1];
      final rest = parts.skip(2).join('/');
      page = Uri.https('sourceforge.net', '/projects/$project/files/$rest/');
    }
  }
  if (page == null) return const [];
  try {
    final request = await client.getUrl(page).timeout(timeout);
    request.followRedirects = true;
    request.headers.set(HttpHeaders.userAgentHeader, 'InkFetch/3.4.0-beta.10');
    final response = await request.close().timeout(timeout);
    if (response.statusCode != 200) {
      await _discardBody(response);
      return const [];
    }
    final bytes = <int>[];
    await for (final chunk in response.timeout(timeout)) {
      bytes.addAll(chunk);
      if (bytes.length > 256 * 1024) break;
    }
    if (isCancelled?.call() ?? false) return const [];
    final html = utf8.decode(bytes, allowMalformed: true);
    return extractSourceForgeMirrorLinks(
      html,
      filename,
      base: page,
    );
  } catch (_) {
    return const [];
  }
}

/// 从 SourceForge 下载页 HTML/JSON 中提取镜像链接（纯函数，便于测试）。
List<Uri> extractSourceForgeMirrorLinks(
  String content,
  String filename, {
  Uri? base,
}) {
  final results = <Uri>[];
  final seen = <String>{};
  final decoded = content
      .replaceAll(r'\/', '/')
      .replaceAll('\\u002F', '/')
      .replaceAll('&amp;', '&');
  final matches = RegExp(
    r"""https?://[a-z0-9.-]+\.dl\.sourceforge\.net/[^\s"'<>\\]+""",
    caseSensitive: false,
  ).allMatches(decoded);
  for (final match in matches) {
    var raw = match.group(0)!;
    raw = raw.replaceAll(RegExp(r'[),;]+$'), '');
    Uri? uri = Uri.tryParse(raw);
    if (uri == null && base != null) uri = Uri.tryParse(base.resolve(raw).toString());
    if (uri == null || !_isHttpUrl(uri)) continue;
    if (filename.isNotEmpty &&
        !uri.path.toLowerCase().endsWith('/${filename.toLowerCase()}')) {
      continue;
    }
    final normalized = _stripFragment(uri).toString();
    if (seen.add(normalized)) results.add(uri);
    if (results.length >= 12) break;
  }
  return results;
}
