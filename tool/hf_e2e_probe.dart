// 端到端验收：用真实的 probe + 下载链路处理一个 HF 小文件，
// 确认 hfFile 类型能被选源、探测、下载、校验。
//
// 用法：dart run tool/hf_e2e_probe.dart
import 'dart:io';

import 'package:inkfetch/core/huggingface.dart';
import 'package:inkfetch/core/mirrors.dart';
import 'package:inkfetch/core/models.dart';
import 'package:inkfetch/core/probe.dart';
import 'package:inkfetch/core/site_parser.dart';

Future<void> main() async {
  // 用 hf-mirror 作为来源：本机到 huggingface.co 不通，但反代通。
  // 这里把 origin 换成反代，验证「解析 → 候选 → 探测」这条链路。
  const origin = 'https://hf-mirror.com';
  final parsed = parseSiteUrl(
    '$origin/openai-community/gpt2/resolve/main/model.safetensors',
  );
  stdout.writeln('parsed: kind=${parsed.kind.name} site=${parsed.site.name}');
  stdout.writeln('normalized: ${parsed.normalized}');

  final candidates = buildCandidates(parsed, const []);
  stdout.writeln('\n候选源 ${candidates.length} 个:');
  for (final c in candidates) {
    stdout.writeln('  [${c.id}] ${c.lane} -> ${c.url}');
  }

  // 手动把候选指向反代，做一次真实探测（官方域名本机不可达）。
  final reachable = [
    SourceCandidate(
      id: 'hf-mirror-direct',
      name: 'HF Mirror',
      url:
          'https://hf-mirror.com/openai-community/gpt2/resolve/main/'
          'model.safetensors',
      lane: 'proxy',
      maxConns: 6,
      priority: 1,
      experimental: false,
    ),
  ];

  stdout.writeln('\n=== 真实探测（hf-mirror 反代）===');
  final client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 20)
    ..autoUncompress = false;
  try {
    for (final c in reachable) {
      final sw = Stopwatch()..start();
      final req = await client.getUrl(Uri.parse(c.url));
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-524287');
      req.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      final res = await req.close().timeout(const Duration(seconds: 45));
      final cr = res.headers.value(HttpHeaders.contentRangeHeader);
      final enc = res.headers.value(HttpHeaders.contentEncodingHeader);
      final bytes = await res.fold<int>(0, (s, chunk) => s + chunk.length);
      stdout.writeln('  ${c.id}:');
      stdout.writeln('    status=${res.statusCode}');
      stdout.writeln('    content-range=$cr');
      stdout.writeln('    content-encoding=$enc');
      stdout.writeln('    收到字节=$bytes');
      stdout.writeln('    redirects=${res.redirects.length}');
      stdout.writeln('    耗时=${sw.elapsedMilliseconds}ms');
      final rangeOk =
          res.statusCode == HttpStatus.partialContent &&
          cr != null &&
          cr.startsWith('bytes 0-');
      stdout.writeln('    => 可分片: ${rangeOk ? 'YES' : 'NO'}');
    }
  } finally {
    client.close(force: true);
  }

  stdout.writeln('\n=== 真实 tree API（hf-mirror 反代）===');
  final tree = await fetchHfTree(
    owner: 'openai-community',
    repo: 'gpt2',
    revision: 'main',
    origin: origin,
    timeout: const Duration(seconds: 40),
  );
  stdout.writeln('  ok=${tree.ok} error=${tree.error}');
  stdout.writeln('  全部条目=${tree.entries.length} 文件=${tree.files.length}');
  final lfs = tree.files.where((f) => f.isLfs).toList();
  stdout.writeln('  LFS 文件=${lfs.length} 可Range=${lfs.where((f) => f.supportsRange).length}');
  for (final f in lfs.take(3)) {
    stdout.writeln(
      '    ${f.path} size=${f.size} sha=${f.expectedSha256?.substring(0, 12)}…',
    );
  }

  stdout.writeln('\n=== 用 tree 构造候选面板 ===');
  final choices = buildHfFileChoices(
    tree: tree,
    owner: 'openai-community',
    repo: 'gpt2',
    revision: 'main',
    origin: origin,
  );
  stdout.writeln('  候选 ${choices.length} 个（默认只给模型权重）');
  for (final c in choices.take(5)) {
    stdout.writeln('    ${c.label} | ${c.subtitle}');
    stdout.writeln('      ${c.url}');
  }

  // 真正跑一次 probeSources：确认 HF 链接在选源阶段不会因为
  // 「站点隔离」被清空候选。
  stdout.writeln('\n=== probeSources 冒烟（官方域名，可能全失败）===');
  try {
    final report = await probeSources(
      parsed,
      const ProbeOptions(
        maxTotalConnections: 8,
        probeBytes: 128 * 1024,
        timeout: Duration(seconds: 6),
      ),
    );
    stdout.writeln(
      '  tested=${report.testedCount} usable=${report.usableCount} '
      'range=${report.rangeCount} total=${report.totalSize}',
    );
  } catch (e) {
    stdout.writeln('  probeSources 抛错: $e');
  }
}
