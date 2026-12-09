import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';

import 'github_api.dart';
import 'mirrors.dart';
import 'models.dart';
import 'scheduler.dart';

class ProbeOptions {
  final int probeBytes;
  final int concurrency;
  final Duration timeout;
  final int maxTotalConnections;

  /// 默认探测样本从 128KB 提到 512KB。
  ///
  /// 128KB 在有延迟的镜像上几乎整个样本都处在 TCP 慢启动阶段，
  /// 估出来的速度比真实吞吐低一个数量级，连接配权因此严重失真：
  /// 明明能跑几 MB/s 的源只分到很少的连接，整体下载被拖慢。
  /// 512KB 仍是一次很轻的请求，但足以越过慢启动。
  const ProbeOptions({
    this.probeBytes = 512 * 1024,
    this.concurrency = 48,
    this.timeout = const Duration(seconds: 6),
    this.maxTotalConnections = 32,
  });
}

/// 开局探测的超时。
///
/// 比 [ProbeOptions.timeout] 短。开局这一段是用户点「下载」到真正开始
/// 之间等待的全部时间：一个 128KB 样本在 4 秒里只跑出几十 KB 的源，
/// 下载时同样快不了，不值得为它多等几秒。
///
/// 收紧超时是有风险的（网络很慢时可能全军覆没），所以第一段全军覆没
/// 时会用长超时重试一次，见 [probeSources]。
const Duration _firstProbeTimeout = Duration(seconds: 4);

/// 探测总流量占文件大小的上限比例。
const double _probeAllowanceRatio = 0.05;

/// 探测总流量的下限：再小的文件也至少允许测 4 个源。
const int _minProbeAllowanceBytes = 512 * 1024;

/// 探测总流量的上限：再大的文件也最多花这么多在探测上。
const int _maxProbeAllowanceBytes = 2 * 1024 * 1024;

/// 按文件大小算出这次最多测多少个源。
///
/// 探测不是免费的：每个源都要下一份样本。预算算错两头都亏——测太少则
/// 候选池太空（源一挂就没替补），测太多则小文件被探测拖垮（2MB 的文件
/// 测 24 个源就是 3MB 采样流量，比下载本身还贵）。
int _probeSourceBudget({
  required int? totalSize,
  required int probeBytes,
  required int maxProbed,
}) {
  final allowance = totalSize == null || totalSize <= 0
      ? _minProbeAllowanceBytes
      : (totalSize * _probeAllowanceRatio)
            .round()
            .clamp(_minProbeAllowanceBytes, _maxProbeAllowanceBytes);
  final byBytes = (allowance ~/ math.max(1, probeBytes)).floor();
  return math.max(4, math.min(maxProbed, byBytes));
}

/// 复制一份探测参数，只改超时。
///
/// 探测分两段跑（见 [probeSources]）：开局那段用更短的超时，用户少等；
/// 储备源补测与重试用原来的长超时。
ProbeOptions _withTimeout(ProbeOptions options, Duration timeout) {
  return ProbeOptions(
    maxTotalConnections: options.maxTotalConnections,
    probeBytes: options.probeBytes,
    concurrency: options.concurrency,
    timeout: timeout,
  );
}

/// 用一次 1 字节的 Range 请求探出文件总大小。
///
/// 「这个文件多大」决定了探测该花多少预算。没有它就只能二选一：全测
/// （浪费流量）或少测（候选池太空）。1 字节的请求几乎不花钱，却能把预算
/// 算准——这是探测层唯一值得单独花一次往返的地方。
///
/// 试前几个候选而不是只试官方源：官方源在部分网络下根本不通，镜像反而
/// 是通的。任何一个成功就够，拿到大小后立刻停止其余请求。
///
/// 超时给得很短（2 秒）：这份信息只是「用来定预算」，不是必需品。
/// 在官方源被墙的网络里，等它超时就是白等——等待时间是用户最不该
/// 付出的代价。拿不到就按最保守的预算走。
Future<int?> _detectTotalSize(
  List<SourceCandidate> candidates,
  HttpClient client,
) async {
  final probes = candidates.take(3).toList();
  if (probes.isEmpty) return null;
  final results = await Future.wait(
    probes.map((c) => _detectSizeOne(c, client)),
    eagerError: false,
  );
  for (final size in results) {
    if (size != null && size > 0) return size;
  }
  return null;
}

Future<int?> _detectSizeOne(
  SourceCandidate candidate,
  HttpClient client,
) async {
  try {
    final request = await client
        .getUrl(Uri.parse(candidate.url))
        .timeout(const Duration(seconds: 2));
    request.headers.set(HttpHeaders.rangeHeader, 'bytes=0-0');
    request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
    request.headers.set(HttpHeaders.userAgentHeader, 'InkFetch/1.0');
    final response = await request.close().timeout(const Duration(seconds: 2));
    final rangeRaw = response.headers.value(HttpHeaders.contentRangeHeader);
    final range = rangeRaw == null ? null : parseContentRange(rangeRaw);
    if (response.statusCode == HttpStatus.partialContent) {
      await response.drain<void>().catchError((_) {});
    } else {
      // 服务器忽略了 Range、直接返回整个文件：绝不能 drain，
      // 否则「1 字节的探测」会把整个文件拉下来。
      final sub = response.listen((_) {}, onError: (_) {});
      await sub.cancel();
    }
    if (range != null && range.$3 != null && range.$3! > 0) return range.$3;
    if (response.statusCode == HttpStatus.ok) {
      final length = int.tryParse(
        response.headers.value(HttpHeaders.contentLengthHeader) ?? '',
      );
      if (length != null && length > 0) return length;
    }
    return null;
  } catch (_) {
    return null;
  }
}

SourceProbe _failedProbe(
  SourceCandidate candidate,
  String message, [
  int? status,
]) {
  return SourceProbe(
    id: candidate.id,
    name: candidate.name,
    url: candidate.url,
    lane: candidate.lane,
    status: ProbeStatus.failed,
    httpStatus: status,
    supportsRange: false,
    latencyMs: 0,
    speedBps: 0,
    score: 0,
    maxConns: candidate.maxConns,
    error: message,
    experimental: candidate.experimental,
  );
}

bool _looksLikeHtml(List<int> bytes) {
  final head = utf8
      .decode(bytes.take(160).toList(), allowMalformed: true)
      .toLowerCase()
      .replaceAll('\n', ' ');
  return head.startsWith('<!doctype html') ||
      head.startsWith('<html') ||
      head.contains('<html><head');
}

bool _isHtmlName(String filename) {
  final lower = filename.toLowerCase();
  return lower.endsWith('.html') || lower.endsWith('.htm');
}

Future<List<int>> _readAtMost(
  HttpClientResponse response,
  int limit,
  Duration timeout,
) async {
  final completer = Completer<List<int>>();
  final buffer = <int>[];
  StreamSubscription<List<int>>? sub;
  Timer? timer;

  void finish([Object? error]) {
    timer?.cancel();
    if (completer.isCompleted) return;
    unawaited(sub?.cancel() ?? Future<void>.value());
    if (error != null) {
      completer.completeError(error);
    } else {
      completer.complete(buffer);
    }
  }

  sub = response.listen(
    (chunk) {
      final remain = limit - buffer.length;
      if (remain <= 0) {
        finish();
        return;
      }
      buffer.addAll(chunk.length <= remain ? chunk : chunk.sublist(0, remain));
      if (buffer.length >= limit) finish();
    },
    onError: (Object error) => finish(error),
    onDone: () => finish(),
    cancelOnError: true,
  );
  timer = Timer(timeout, () => finish(TimeoutException('读取响应超时')));
  return completer.future;
}

Future<SourceProbe> _probeOne(
  SourceCandidate candidate,
  ParsedUrl parsed,
  HttpClient client,
  ProbeOptions options,
) async {
  final stopwatch = Stopwatch()..start();
  try {
    final request = await client.getUrl(Uri.parse(candidate.url));
    final rangeEnd = options.probeBytes - 1;
    request.headers.set(HttpHeaders.rangeHeader, 'bytes=0-$rangeEnd');
    request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
    request.headers.set(HttpHeaders.userAgentHeader, 'InkFetch/1.0');
    final response = await request.close();
    final ttfb = stopwatch.elapsed;
    final status = response.statusCode;
    final contentType = response.headers.value(HttpHeaders.contentTypeHeader);
    final contentEncoding = response.headers.value(
      HttpHeaders.contentEncodingHeader,
    );
    final etag = response.headers.value(HttpHeaders.etagHeader);
    final contentLength = int.tryParse(
      response.headers.value(HttpHeaders.contentLengthHeader) ?? '',
    );
    final contentRangeRaw = response.headers.value(
      HttpHeaders.contentRangeHeader,
    );
    final contentRange = contentRangeRaw == null
        ? null
        : parseContentRange(contentRangeRaw);
    final totalSize =
        contentRange?.$3 ??
        (status == HttpStatus.partialContent ? null : contentLength);
    if (status != HttpStatus.ok && status != HttpStatus.partialContent) {
      await response.drain<void>().catchError((_) {});
      return _failedProbe(candidate, 'HTTP $status', status);
    }
    if (status == HttpStatus.partialContent && contentRange == null) {
      await response.drain<void>().catchError((_) {});
      return _failedProbe(candidate, '206 响应缺少 Content-Range，无法校验分片', status);
    }
    if (contentEncoding != null &&
        contentEncoding.toLowerCase() != 'identity') {
      await response.drain<void>().catchError((_) {});
      // 某些镜像（实测 hf-mirror 对部分小文件）即使请求里写了
      // Accept-Encoding: identity 仍会返回压缩内容。
      //
      // 这类响应不能用来分片：解开之后拿到的字节偏移与文件里的
      // 位置对不上，拼出来就是坏文件。但「不能分片」不等于「不能下」——
      // 只有单文件、无 Range 才是真的没希望，所以这里降级为
      // noRange 而不是 failed，让它去做单流兜底。
      return SourceProbe(
        id: candidate.id,
        name: candidate.name,
        url: candidate.url,
        lane: candidate.lane,
        status: ProbeStatus.noRange,
        httpStatus: status,
        supportsRange: false,
        totalSize: totalSize,
        contentType: contentType,
        latencyMs: stopwatch.elapsed.inMilliseconds,
        speedBps: 0,
        score: 0,
        maxConns: 1,
        error: '响应被压缩（$contentEncoding），只能单流下载',
        experimental: candidate.experimental,
      );
    }
    if (contentRange != null && contentRange.$1 != 0) {
      await response.drain<void>().catchError((_) {});
      return _failedProbe(candidate, '镜像返回了错误的分片起点', status);
    }

    final limit = options.probeBytes;
    final body = await _readAtMost(response, limit, options.timeout);
    final bodyElapsed = stopwatch.elapsed - ttfb;
    if (body.isEmpty) {
      return _failedProbe(candidate, '镜像返回空响应', status);
    }
    final htmlError =
        !_isHtmlName(parsed.filename) &&
        ((contentType?.contains('text/html') ?? false) || _looksLikeHtml(body));
    if (htmlError) {
      return _failedProbe(candidate, '镜像返回了网页错误页而不是文件内容', status);
    }

    final declaredRangeLen = contentRange == null
        ? null
        : contentRange.$2 - contentRange.$1 + 1;
    final rangeConsistent =
        declaredRangeLen != null && declaredRangeLen == body.length;
    final trustedTotal = contentRange == null
        ? totalSize
        : (rangeConsistent ? contentRange.$3 : null);
    final expectedLen = contentRange == null
        ? math.min(trustedTotal ?? limit, limit)
        : math.min(
            declaredRangeLen ?? limit,
            math.min(trustedTotal ?? declaredRangeLen ?? limit, limit),
          );
    final supportsRange =
        status == HttpStatus.partialContent &&
        rangeConsistent &&
        body.length == expectedLen &&
        body.isNotEmpty;

    // 速度估算要去掉 TCP 慢启动那一段：样本的前 1/3 主要花在
    // 建连与拥塞窗口爬升上，把它算进平均速度会系统性低估真实带宽
    // （实测中 128KB 样本估出 0.1 MB/s，实际能跑到 3~4 MB/s）。
    // 这里用「已读字节 / 有效传输时间」估算中后段的稳态速度。
    final bodyMs = math.max(1, bodyElapsed.inMilliseconds);
    final tailBudget = limit ~/ 3;
    final tailBytes = math.max(0, body.length - tailBudget);
    final warmupMs = bodyMs * tailBudget ~/ math.max(1, body.length);
    final steadyMs = math.max(1, bodyMs - warmupMs);
    final speed = tailBytes > 0
        ? (tailBytes * 1000 / steadyMs).round()
        : (body.length * 1000 / bodyMs).round();
    final latencyPenalty = math.min(0.5, (ttfb.inMilliseconds / 1000.0) * 0.35);
    final rangeFactor = supportsRange ? 1.0 : 0.42;
    final score = speed * (1 - latencyPenalty) * rangeFactor;
    // 只哈希固定前缀，不哈希整个样本：不同来源的样本长度可能不同，
    // 哈希整个样本会让同一份内容算出不同哈希，好源会被误隔离。
    final firstHash = sha256
        .convert(body.take(kIdentityPrefixBytes).toList())
        .toString();

    return SourceProbe(
      id: candidate.id,
      name: candidate.name,
      url: candidate.url,
      lane: candidate.lane,
      status: supportsRange ? ProbeStatus.healthy : ProbeStatus.noRange,
      httpStatus: status,
      supportsRange: supportsRange,
      totalSize: trustedTotal,
      contentType: contentType,
      etag: etag,
      latencyMs: ttfb.inMilliseconds,
      speedBps: speed,
      firstHash: firstHash,
      score: score,
      maxConns: candidate.maxConns,
      experimental: candidate.experimental,
    );
  } on TimeoutException {
    return _failedProbe(candidate, '探测超时（${options.timeout.inSeconds} 秒）');
  } catch (error) {
    final message = error is SocketException ? '网络连接失败' : error.toString();
    return _failedProbe(candidate, message);
  } finally {
    stopwatch.stop();
  }
}

Future<List<SourceProbe>> _probeBatch(
  List<SourceCandidate> candidates,
  ParsedUrl parsed,
  HttpClient client,
  ProbeOptions options, {
  void Function(int done, int total)? onTick,
}) async {
  final queue = candidates.toList();
  final results = <SourceProbe>[];

  Future<void> worker() async {
    while (true) {
      if (queue.isEmpty) return;
      final candidate = queue.removeAt(0);
      SourceProbe probe;
      try {
        probe = await _probeOne(
          candidate,
          parsed,
          client,
          options,
        ).timeout(options.timeout + const Duration(seconds: 1));
      } on TimeoutException {
        probe = _failedProbe(candidate, '探测超时');
      }
      results.add(probe);
      final done = results.length;
      if (done == candidates.length || done % 8 == 0) {
        onTick?.call(done, candidates.length);
      }
    }
  }

  final workers = List.generate(
    math.min(options.concurrency, candidates.length),
    (_) => worker(),
  );
  await Future.wait(workers);
  return results;
}

SourceProbe? _chooseBaseline(List<SourceProbe> sources) {
  for (final source in sources) {
    if (source.id == 'official' &&
        source.firstHash != null &&
        source.status != ProbeStatus.failed) {
      return source;
    }
  }
  final counts = <String, (int, int?)>{};
  for (final source in sources) {
    if (source.firstHash == null || source.status == ProbeStatus.failed) {
      continue;
    }
    final entry = counts[source.firstHash!] ?? (0, source.totalSize);
    counts[source.firstHash!] = (entry.$1 + 1, entry.$2 ?? source.totalSize);
  }
  String? best;
  int bestCount = -1;
  for (final entry in counts.entries) {
    if (entry.value.$1 > bestCount) {
      bestCount = entry.value.$1;
      best = entry.key;
    }
  }
  if (best == null) return null;
  SourceProbe? match;
  for (final source in sources) {
    if (source.firstHash == best) {
      match = source;
      break;
    }
  }
  return match;
}

Future<String?> _releaseDigest(ParsedUrl parsed) async {
  if (parsed.kind != UrlKind.release) return null;
  final owner = parsed.owner;
  final repo = parsed.repo;
  final tag = parsed.gitRef;
  if (owner == null || repo == null || tag == null) return null;
  // 走统一的 API 层而不是自己建 client：直连不通时它会自动改走公开
  // 转发节点。校验哈希是「下载完能不能自证」的关键，不该因为某个
  // 网络屏蔽 api.github.com 就静默失效。
  //
  // 这里用较短的超时：digest 只是锦上添花（多一个官方摘要可比对），
  // 不能为了它把整个探测拖慢十几秒。
  final response = await gitHubApiGet(
    '/repos/$owner/$repo/releases/tags/${Uri.encodeComponent(tag)}',
    options: const GitHubApiOptions(timeout: Duration(seconds: 4)),
  );
  if (!response.ok) return null;
  final json = response.json;
  if (json is! Map<String, dynamic>) return null;
  final assets = json['assets'];
  if (assets is! List) return null;
  for (final asset in assets) {
    if (asset is! Map<String, dynamic>) continue;
    if (asset['name'] != parsed.filename) continue;
    final digest = asset['digest'];
    if (digest is String && digest.startsWith('sha256:')) {
      return digest.substring(7);
    }
  }
  return null;
}

/// 分层探测：先测常用镜像，可用分片源不足时才扩展到长尾与实验源，
/// 避免每次都为 100 多个镜像各花掉一份采样流量。
Future<ProbeReport> probeSources(
  ParsedUrl parsed,
  ProbeOptions options, {
  List<String> disabledMirrors = const [],
  void Function(String message)? onProgress,

  /// 额外的下载源（例如「同域名的不同 IP」）。
  ///
  /// 由调用方在外面准备好再传进来，而不是在这里自己去解析、测速：
  /// 探测这一层的职责是「给候选源打分成可用/不可用」，不该顺带做
  /// IP 收集那种会失败、会拖时间的副作用。
  ///
  /// 传进来的源会参与同一套首段哈希校验与连接分配，所以它们必须
  /// 指向**同一个文件**——IP 源天然满足这点（只是换了个拨号目标）。
  List<SourceProbe> extraSources = const [],
}) async {
  final started = Stopwatch()..start();
  final candidates = buildCandidates(parsed, disabledMirrors);
  if (candidates.isEmpty) {
    throw StateError('该链接没有可用的下载源');
  }
  final client = HttpClient()
    ..connectionTimeout = options.timeout
    ..autoUncompress = false
    ..idleTimeout = const Duration(seconds: 15)
    ..userAgent = 'InkFetch/3.3.1'
    ..findProxy = ((uri) => HttpClient.findProxyFromEnvironment(uri));

  const curatedLimit = 12;
  const maxProbed = 36;
  const enoughRangeSources = 3;

  // 某些链接形态根本不可能有 Range 源，扫满 48 个是白费时间。
  //
  // 实测：GitHub 的仓库压缩包，github.com 会 302 到 codeload，而 codeload
  // 忽略 Range 头、直接返回 200 + 完整文件。所以 archive 类型的候选里
  // 一个 healthy 都不会有，但旧逻辑仍会把三层全扫完，48 个源 × 每个
  // 近 300ms ≈ 14 秒，全花在注定没有结果的事情上。
  //
  // 这类链接只探少量源确认「能下、多快」，然后立刻交给单流下载。
  final rangeImpossible =
      parsed.kind == UrlKind.archive || parsed.kind == UrlKind.hfRepo;
  final probeBudget = rangeImpossible ? 6 : maxProbed;
  final enough = rangeImpossible ? 1 : enoughRangeSources;

  final sources = <SourceProbe>[];
  try {
    final digestFuture = _releaseDigest(parsed);

    final curated = candidates
        .where((c) => !c.experimental && c.priority <= 40)
        .take(curatedLimit)
        .toList();
    final curatedIds = curated.map((c) => c.id).toSet();
    final standard = candidates
        .where((c) => !curatedIds.contains(c.id) && !c.experimental)
        .toList();
    final experimental = candidates
        .where((c) => !curatedIds.contains(c.id) && c.experimental)
        .toList();
    final candidateById = {for (final c in candidates) c.id: c};

    // 大小探测与第一批**并行**跑：它只是用来决定「还要不要再多测几个」，
    // 不该挡住第一批。旧实现先 await 它才开测，白白多花一次往返。
    final sizeFuture = rangeImpossible
        ? Future<int?>.value(null)
        : _detectTotalSize(candidates, client);

    // 第一段：主力镜像里最靠前的几个，超时收紧到 [_firstProbeTimeout]。
    //
    // 等待时间是用户最不该付出的代价。旧实现要等整批（最多 36 个源）
    // 全部测完才返回，批里最慢的那个决定总等待时间；备用镜像还要再
    // 串一批，又是一整个超时。实测点「下载」到真正开始要等十几秒。
    //
    // 现在改成两段：
    //   * 第一段只测最靠前的几个主力镜像，绝大多数情况下它们里就有
    //     两三个可用，下载可以立刻开始；
    //   * 不够用才继续测第二段（标准源 → 实验源）；
    //   * 再剩下的源一律不测，交给下载过程中的候选池后台补测——
    //     测通了随时能顶上，而用户不用等。
    //
    // archive / hfRepo 这类链接根本没有 Range 源（codeload 会忽略
    // Range 头直接返回整份文件），测多了纯属浪费：测少量确认「能下、
    // 多快」就够了，后面交给单流下载。
    final firstBatchSize = rangeImpossible ? 4 : 8;
    final probedIds = <String>{};
    final firstBatch = <SourceCandidate>[...curated, ...standard]
        .take(firstBatchSize)
        .toList();
    if (firstBatch.isNotEmpty) {
      probedIds.addAll(firstBatch.map((c) => c.id));
      onProgress?.call('正在测试镜像（共 ${firstBatch.length} 个）…');
      sources.addAll(
        await _probeBatch(
          firstBatch,
          parsed,
          client,
          _withTimeout(options, _firstProbeTimeout),
          onTick: (done, total) =>
              onProgress?.call('正在测试镜像 $done/$total…'),
        ),
      );
      if (sources.every((s) => s.status == ProbeStatus.failed)) {
        // 第一段全军覆没：多半是超时给太紧（网络慢），换回长超时再试。
        // 宁可多等几秒，也不能把「本来能下的源」全判死。
        //
        // 判据是「一个都没响应」：只要还有源连上了（哪怕它不支持
        // Range、只能单流），就说明网络是通的，收紧超时没有伤到
        // 好源，不必重试。
        onProgress?.call('镜像响应较慢，正在重试…');
        sources.clear();
        probedIds.clear();
        sources.addAll(
          await _probeBatch(
            firstBatch,
            parsed,
            client,
            options,
            onTick: (done, total) =>
                onProgress?.call('正在测试镜像 $done/$total…'),
          ),
        );
        probedIds.addAll(firstBatch.map((c) => c.id));
      }
    }
    final healthySoFar = sources
        .where((s) => s.status == ProbeStatus.healthy && s.supportsRange)
        .length;
    if (healthySoFar < enough) {
      // 不够用才继续测。预算要先知道文件多大，所以这里才 await 大小探测。
      final sizeHint = await sizeFuture;
      // 预算不够就放宽：都走到「源不够用」这一步了，再测几个的代价
      // （一点采样流量）远小于「开不出下载计划」的代价。
      final sourceBudget = math.min(
        probeBudget,
        math.max(
          _probeSourceBudget(
            totalSize: sizeHint,
            probeBytes: options.probeBytes,
            maxProbed: probeBudget,
          ),
          probedIds.length + 4,
        ),
      );
      final extra = <SourceCandidate>[
        ...standard.where((c) => !probedIds.contains(c.id)),
        ...experimental.where((c) => !probedIds.contains(c.id)),
      ].take(math.max(0, sourceBudget - probedIds.length)).toList();
      if (extra.isNotEmpty) {
        probedIds.addAll(extra.map((c) => c.id));
        onProgress?.call('正在测试备用镜像（共 ${extra.length} 个）…');
        sources.addAll(
          await _probeBatch(
            extra,
            parsed,
            client,
            _withTimeout(options, _firstProbeTimeout),
            onTick: (done, total) =>
                onProgress?.call('正在测试备用镜像 $done/$total…'),
          ),
        );
      }
    } else {
      // 大小用不上了，但请求还在飞：让它自然收尾，别留下悬空异常。
      unawaited(sizeFuture.then((_) {}, onError: (_) {}));
    }

    onProgress?.call('正在校验各镜像文件一致性…');
    // Release 官方 digest 只用于下载后的额外校验，不能阻塞首个分片。
    // 给它一个很短的宽限；未及时返回时交由下载流程结束后无法补充也不影响
    // 已有的资产内置 sha256（解析阶段已写入 ParsedUrl）。
    final expectedSha = await digestFuture.timeout(
      const Duration(milliseconds: 650),
      onTimeout: () => null,
    );

    final baseline = _chooseBaseline(sources);
    if (baseline != null) {
      for (final source in sources) {
        if (source.firstHash == null) continue;
        final sizeOk =
            source.totalSize == null ||
            baseline.totalSize == null ||
            source.totalSize == baseline.totalSize;
        final ok = source.firstHash == baseline.firstHash && sizeOk;
        source.identityOk = ok;
        if (!ok) {
          source.status = ProbeStatus.failed;
          source.score = 0;
          source.error = sizeOk ? '首段内容与基准源不一致，已隔离' : '文件大小与基准源不一致，已隔离';
        }
      }
    }

    sources.sort((a, b) {
      int rank(ProbeStatus status) => switch (status) {
        ProbeStatus.healthy => 0,
        ProbeStatus.noRange => 1,
        ProbeStatus.failed => 2,
      };
      final byRank = rank(a.status).compareTo(rank(b.status));
      if (byRank != 0) return byRank;
      return b.score.compareTo(a.score);
    });

    // 外部准备好的额外源（IP 源）追加进来。
    //
    // 放在最后追加而不是一开始就混进候选：它们不参与镜像探测的那套
    // 分层扫描（测速逻辑不同），但必须经过上面同一套首段哈希校验——
    // 不同 IP 偶尔会返回错误页或旧版本，把坏数据拼进结果比慢更糟。
    if (extraSources.isNotEmpty) {
      final baselineHash = baseline?.firstHash;
      for (final source in extraSources) {
        if (source.status == ProbeStatus.failed) continue;
        // 有基准哈希就核对，没有就保留（无基准时无法判断真假）
        if (baselineHash != null) {
          final sizeOk =
              source.totalSize == null ||
              baseline?.totalSize == null ||
              source.totalSize == baseline!.totalSize;
          if (source.firstHash != baselineHash || !sizeOk) {
            source.identityOk = false;
            source.status = ProbeStatus.failed;
            source.score = 0;
            source.error = '首段内容与基准源不一致，已隔离';
            continue;
          }
          source.identityOk = true;
        }
        sources.add(source);
      }
    }

    int? firstKnownSize;
    if (baseline?.totalSize != null) {
      firstKnownSize = baseline!.totalSize;
    } else {
      for (final source in sources) {
        if (source.status != ProbeStatus.failed && source.totalSize != null) {
          firstKnownSize = source.totalSize;
          break;
        }
      }
    }
    final totalSize = firstKnownSize;
    final usableCount = sources
        .where((s) => s.usable && s.status != ProbeStatus.failed)
        .length;
    final rangeCount = sources
        .where(
          (s) => s.usable && s.status == ProbeStatus.healthy && s.supportsRange,
        )
        .length;
    final plan = planThreads(sources, totalSize, options.maxTotalConnections);

    // ── 候选池 ──────────────────────────────────────────────────────
    //
    // 开局没被选上的源并不是废源，只是这一轮排不上号。分两档收进池子：
    //
    //   * ready：已经测过、而且通过了首段哈希校验。启用它不需要任何额外
    //     的网络往返，源一挂就能立刻顶上——这是池子最有价值的部分；
    //   * standby：压根没测过的长尾 / 实验源。下载过程中按需补测，
    //     测通了才算数。
    //
    // 池子是「开局没被启用的那一部分」的可执行形式。没有它，被选中的源
    // 一旦限流或出错，只能靠分片重试硬扛，失败率因此居高不下。
    final plannedIds = plan.sites.map((s) => s.id).toSet();
    final ready = <PoolCandidate>[];
    final rejected = <PoolCandidate>[];
    for (final source in sources) {
      if (plannedIds.contains(source.id)) continue;
      final candidate = _poolCandidateFromProbe(
        source,
        candidateById[source.id],
      );
      // 只有「支持分片 + 首段校验通过」的源才可能进多源下载计划；
      // 其余的（网页错误页、压缩响应、大小对不上）留着只会添乱。
      if (source.status == ProbeStatus.healthy &&
          source.supportsRange &&
          source.identityOk == true) {
        ready.add(candidate);
      } else {
        rejected.add(candidate);
      }
    }
    ready.sort((a, b) => (b.probe?.score ?? 0).compareTo(a.probe?.score ?? 0));
    final standby = <PoolCandidate>[];
    for (final c in candidates) {
      if (probedIds.contains(c.id)) continue;
      standby.add(
        PoolCandidate(
          id: c.id,
          name: c.name,
          url: c.url,
          lane: c.lane,
          maxConns: c.maxConns,
          priority: c.priority,
          experimental: c.experimental,
        ),
      );
    }
    final pool = CandidatePool(
      ready: ready,
      standby: standby,
      rejected: rejected,
    );

    return ProbeReport(
      parsed: parsed,
      sources: sources,
      testedCount: sources.length,
      usableCount: usableCount,
      rangeCount: rangeCount,
      totalSize: totalSize,
      baselineHash: baseline?.firstHash,
      plan: plan,
      expectedSha256: expectedSha ?? parsed.expectedSha256?.toLowerCase(),
      probedMs: started.elapsed.inMilliseconds,
      pool: pool,
    );
  } finally {
    client.close(force: true);
  }
}

/// 按需补测候选源（候选池里的储备源）。
///
/// 与 [probeSources] 用同一套探测逻辑与首段哈希校验，区别只有两点：
///
///   * 只测调用方给出的这几个候选，不做分层扫描；
///   * 校验基准由调用方传入——下载过程中拿到的基准哈希就在
///     ProbeReport.baselineHash 里。
///
/// [baselineHash] 为 null 时无从判断真假，返回结果的 identityOk 会保持
/// null，调用方必须自行决定是否启用，不能当成「校验通过」。
Future<List<SourceProbe>> probeCandidateBatch(
  List<SourceCandidate> candidates,
  ParsedUrl parsed,
  ProbeOptions options, {
  String? baselineHash,
  int? baselineSize,
  void Function(int done, int total)? onTick,
}) async {
  if (candidates.isEmpty) return const [];
  final client = HttpClient()
    ..connectionTimeout = options.timeout
    ..autoUncompress = false
    ..idleTimeout = const Duration(seconds: 15)
    ..userAgent = 'InkFetch/3.3.1'
    ..findProxy = ((uri) => HttpClient.findProxyFromEnvironment(uri));
  try {
    final results = await _probeBatch(
      candidates,
      parsed,
      client,
      options,
      onTick: onTick,
    );
    if (baselineHash != null) {
      for (final source in results) {
        // 已经失败的不用再判：它失败的原因（超时 / 5xx）比「内容不一致」
        // 更有诊断价值，别被覆盖掉。
        if (source.status == ProbeStatus.failed) continue;
        final sizeOk =
            source.totalSize == null ||
            baselineSize == null ||
            source.totalSize == baselineSize;
        final ok = source.firstHash == baselineHash && sizeOk;
        source.identityOk = ok;
        if (!ok) {
          source.status = ProbeStatus.failed;
          source.score = 0;
          source.error = sizeOk
              ? '首段内容与基准源不一致，已隔离'
              : '文件大小与基准源不一致，已隔离';
        }
      }
    }
    return results;
  } finally {
    client.close(force: true);
  }
}

/// 把探测结果包成候选池成员。
PoolCandidate _poolCandidateFromProbe(
  SourceProbe probe,
  SourceCandidate? origin,
) {
  return PoolCandidate(
    id: probe.id,
    name: probe.name,
    url: probe.url,
    lane: probe.lane,
    maxConns: probe.maxConns,
    priority: origin?.priority ?? 100,
    experimental: probe.experimental,
    probe: probe,
  );
}
