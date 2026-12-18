import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';

import 'github_api.dart';
import 'mirrors.dart';
import 'models.dart';
import 'source_discovery.dart';
import 'source_health.dart';
import 'scheduler.dart';

/// 一次探测会话的取消信号。
///
/// 与“忽略返回值”不同，cancel 会触发注册的资源关闭回调，使正在等待的
/// HTTP 请求尽快结束。每个下载任务应持有独立实例，不能多个任务共享。
class ProbeCancelToken {
  bool _cancelled = false;
  final List<void Function()> _listeners = [];

  bool get isCancelled => _cancelled;

  void throwIfCancelled() {
    if (_cancelled) throw const ProbeCancelled();
  }

  void addListener(void Function() listener) {
    if (_cancelled) {
      listener();
      return;
    }
    _listeners.add(listener);
  }

  void removeListener(void Function() listener) => _listeners.remove(listener);

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    for (final listener in List<void Function()>.of(_listeners)) {
      try {
        listener();
      } catch (_) {
        // 取消路径不能因为某个客户端已经关闭而中断其他清理。
      }
    }
    _listeners.clear();
  }
}

class ProbeCancelled implements Exception {
  const ProbeCancelled();
}

/// 探测给出的「确定性结论」：所有源都对同一个请求给了明确的 NO。
///
/// 文件不存在（404）、私有仓库（403）这类失败和「网络太慢」不是一回事：
/// 前者再怎么重试、再怎么换镜像都不会成功，继续走两轮长超时只是让用户
/// 干等十几秒，最后还只得到一句「没有可用下载源」。把结论直接抛上来，
/// 让界面/命令行说清楚到底哪里错了。
class ProbeFailure implements Exception {
  final String message;

  const ProbeFailure(this.message);

  @override
  String toString() => message;
}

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

/// 只能单流下载的链接（仓库 ZIP、HF 仓库目录）的探测参数。
///
/// 这类链接不像分片源那样要靠 512KB 样本估带宽——它们的可用性判据只有
/// 一条「能吐出文件字节」。而 codeload 和多数镜像在慢速网络下连
/// 几十 KB 都要好几秒，用 4 秒超时去卡 512KB，等于把 20~50KB/s 的
/// 可用镜像全判死（实测 3 次仓库 ZIP 下载里挂 1 次）。
///
/// 样本降到 64KB、超时放到 12 秒，代价只是一次很轻的请求，换来的是
/// 「慢但能下」的链接不会再被误杀——反正后面是单流慢慢跑。
const int _singleStreamProbeBytes = 64 * 1024;
const Duration _singleStreamProbeTimeout = Duration(seconds: 12);

/// 每一段探测的整段预算。
///
/// 单个源的超时只约束它自己；但 DNS 卡住、TLS 握手挂死这类问题的耗时
/// 不受 [ProbeOptions.timeout] 约束（实测同一链接 14 次探测里出现过
/// 一次 131 秒）。给每一段一个硬预算，到点就带着已经测出来的结果开工，
/// 剩下的名额留给下载过程中的候选池补测——用户不用为它们等着。
const Duration _firstBatchBudget = Duration(seconds: 9);
const Duration _retryBatchBudget = Duration(seconds: 9);
const Duration _extraBatchBudget = Duration(seconds: 7);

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
      : (totalSize * _probeAllowanceRatio).round().clamp(
          _minProbeAllowanceBytes,
          _maxProbeAllowanceBytes,
        );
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

/// 换一套样本大小与超时（单流链接专用）。
ProbeOptions _withProbeShape(
  ProbeOptions options, {
  required int probeBytes,
  required Duration timeout,
}) {
  return ProbeOptions(
    maxTotalConnections: options.maxTotalConnections,
    probeBytes: probeBytes,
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
  HttpClient client, {
  ProbeCancelToken? cancelToken,
}) async {
  final probes = candidates.take(3).toList();
  if (probes.isEmpty) return null;
  final results = await Future.wait(
    probes.map((c) => _detectSizeOne(c, client, cancelToken: cancelToken)),
    eagerError: false,
  );
  for (final size in results) {
    if (size != null && size > 0) return size;
  }
  return null;
}

Future<int?> _detectSizeOne(
  SourceCandidate candidate,
  HttpClient client, {
  ProbeCancelToken? cancelToken,
}) async {
  try {
    cancelToken?.throwIfCancelled();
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
    // 大小只是预算提示，任何失败都安全回退；取消由主流程统一检查。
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
    final lastModified = response.headers.value(HttpHeaders.lastModifiedHeader);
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
        etag: etag,
        lastModified: lastModified,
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

    // 近期已经成功过的 host 缩小探测样本：身份校验只需要固定前缀哈希，
    // 测速可以直接复用健康缓存，没必要每次都重新下满 512KB。
    final cachedSpeed = status == HttpStatus.partialContent
        ? SourceHealthRegistry.instance.cachedSpeedBps(candidate.url)
        : null;
    final limit = cachedSpeed != null
        ? math.min(options.probeBytes, 128 * 1024)
        : options.probeBytes;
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
    final measuredSpeed = tailBytes > 0
        ? (tailBytes * 1000 / steadyMs).round()
        : (body.length * 1000 / bodyMs).round();
    // 128KB 小样本主要反映慢启动，速度估算失真；有近期成功速度时直接
    // 采用缓存值（仍以本轮的 Range/长度/哈希校验为准）。
    final speed = cachedSpeed != null && supportsRange
        ? math.max(cachedSpeed, measuredSpeed)
        : measuredSpeed;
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
      lastModified: lastModified,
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
  ProbeCancelToken? cancelToken,
  void Function(SourceProbe result)? onResult,
  bool Function(List<SourceProbe> results)? stopWhen,
  void Function()? onStop,
  Duration? budget,
}) async {
  final queue = candidates.toList();
  final results = <SourceProbe>[];
  var stopped = false;

  Future<void> worker() async {
    while (true) {
      cancelToken?.throwIfCancelled();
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
        if (cancelToken?.isCancelled ?? false) {
          throw const ProbeCancelled();
        }
        probe = _failedProbe(candidate, '探测超时');
      }
      cancelToken?.throwIfCancelled();
      if (stopped) return;
      if (probe.status == ProbeStatus.healthy ||
          probe.status == ProbeStatus.noRange) {
        SourceHealthRegistry.instance.recordSuccess(
          probe.url,
          speedBps: probe.speedBps,
          supportsRange: probe.supportsRange,
        );
      } else {
        SourceHealthRegistry.instance.recordFailure(
          probe.url,
          httpStatus: probe.httpStatus,
        );
      }
      results.add(probe);
      onResult?.call(probe);
      final done = results.length;
      if (done == candidates.length || done % 8 == 0) {
        onTick?.call(done, candidates.length);
      }
      if (!stopped &&
          stopWhen != null &&
          stopWhen(List<SourceProbe>.unmodifiable(results))) {
        stopped = true;
        queue.clear();
        onStop?.call();
        return;
      }
      if (stopped) return;
    }
  }

  final workers = List.generate(
    math.min(options.concurrency, candidates.length),
    (_) => worker(),
  );
  final all = Future.wait(workers);
  if (budget == null) {
    await all;
    return List<SourceProbe>.of(results);
  }
  // 整段预算：到点就带着已测出的结果返回，没跑完的源留给候选池。
  // 不直接 await workers，是因为卡住的那个请求可能永远不返回，
  // 而它的耗时并不受单个候选的超时约束。
  final gate = Completer<void>();
  final guard = Timer(budget, () {
    stopped = true;
    queue.clear();
    if (!gate.isCompleted) gate.complete();
  });
  unawaited(all.then<void>((_) {}, onError: (Object _) {}));
  try {
    await Future.any([all, gate.future]);
  } finally {
    guard.cancel();
  }
  return List<SourceProbe>.of(results);
}

bool _hasEnoughConsistentSources(List<SourceProbe> results) {
  final healthy = results
      .where(
        (s) =>
            s.status == ProbeStatus.healthy &&
            s.supportsRange &&
            s.firstHash != null &&
            s.firstHash!.isNotEmpty,
      )
      .toList();
  // TR-5.1 要求“一个快速合格源 + 一个慢候选”也能先启动。单个源没有
  // 跨源哈希可比较，但上面的 Range/长度检查已经确认它返回了可定位、
  // 非空的文件样本；一旦已有多个源，下面仍要求首段哈希与大小一致。
  if (healthy.isEmpty) return false;
  final hash = healthy.first.firstHash;
  final size = healthy.first.totalSize;
  return healthy.every(
    (s) =>
        s.firstHash == hash &&
        (size == null || s.totalSize == null || s.totalSize == size),
  );
}

/// 把所有源都拿到的「确定性失败」翻译成一句人话。
///
/// 实测（国内网络，404 资产）：镜像给的状态是混着的——一部分 404、一部分
/// 403/502、官方源直接连不上。按「全员同一个状态码」判，这条件永远不成立，
/// 于是只能把整段预算耗完（14 秒以上）再报一句含糊的「没有可用下载源」。
/// 所以改成多数派：没有源成功、且 ≥[_notFoundVotesNeeded] 个源明确回
/// 404/410，就认定文件不存在，并把这个判据当作早停条件（见 [probeSources]）。
///
/// 仓库 ZIP 不参与：不少镜像不支持 `codeload` 路径，本来就爱回 404，
/// 拿它当「文件不存在」会误伤正常仓库。
String? _definitiveFailureMessage(
  List<SourceProbe> results, {
  required UrlKind kind,
}) {
  if (kind == UrlKind.archive) return null;
  if (results.any((s) => s.status == ProbeStatus.healthy)) return null;
  final votes = _notFoundVotes(results);
  if (votes < _notFoundVotesNeeded) return null;
  final gone = results.any((s) => s.httpStatus == HttpStatus.gone);
  return gone
      ? '文件不存在（HTTP 410）：镜像站返回 410 Gone，这个版本或文件已经被删除'
      : '文件不存在（HTTP 404）：$votes 个下载源一致返回 404，请确认仓库、版本号和文件名';
}

/// 404 / 410 的票数：多个镜像同时说「没有」比一个源的状态码可信。
int _notFoundVotes(List<SourceProbe> results) => results
    .where(
      (s) =>
          s.status == ProbeStatus.failed &&
          (s.httpStatus == HttpStatus.notFound ||
              s.httpStatus == HttpStatus.gone),
    )
    .length;

/// 多少票算「确定不存在」。镜像之间状态码本来就不一致，3 票已足够
/// 排除单个镜像自己抽风的情况，又不会让 4 源小批次永远凑不够。
const int _notFoundVotesNeeded = 3;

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

Future<String?> _releaseDigest(
  ParsedUrl parsed, {
  ProbeCancelToken? cancelToken,
}) async {
  if (parsed.kind != UrlKind.release) return null;
  if (cancelToken?.isCancelled ?? false) return null;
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
  if (cancelToken?.isCancelled ?? false) return null;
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
  ProbeCancelToken? cancelToken,
  List<SourceCandidate>? candidatesOverrideForTest,
}) async {
  final started = Stopwatch()..start();
  cancelToken?.throwIfCancelled();
  final candidates = [
    ...(candidatesOverrideForTest ?? buildCandidates(parsed, disabledMirrors)),
  ];
  if (candidates.isEmpty) {
    throw StateError('该链接没有可用的下载源');
  }
  if (candidatesOverrideForTest == null && candidates.length > 1) {
    // 跨任务健康缓存：把上次成功且速度快的 host 排到首批前面；上次
    // 刚被限流/超时的 host 排到后面，避免它们占着首批超时预算。
    final now = DateTime.now();
    final originalOrder = {
      for (var i = 0; i < candidates.length; i++) candidates[i].id: i,
    };
    candidates.sort((a, b) {
      final byHealth = SourceHealthRegistry.instance
          .rankScore(b.url, now: now)
          .compareTo(SourceHealthRegistry.instance.rankScore(a.url, now: now));
      if (byHealth != 0) return byHealth;
      return (originalOrder[a.id] ?? 0).compareTo(originalOrder[b.id] ?? 0);
    });
  }
  final client = HttpClient()
    ..connectionTimeout = options.timeout
    ..autoUncompress = false
    ..idleTimeout = const Duration(seconds: 15)
    ..userAgent = 'InkFetch/3.4.0-beta.11'
    ..findProxy = ((uri) => HttpClient.findProxyFromEnvironment(uri));
  void closeClient() => client.close(force: true);
  cancelToken?.addListener(closeClient);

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

  // 单流链接换一套探测参数：样本 64KB、超时 12 秒，整段预算跟着放宽。
  final firstPhaseOptions = rangeImpossible
      ? _withProbeShape(
          options,
          probeBytes: _singleStreamProbeBytes,
          timeout: _singleStreamProbeTimeout,
        )
      : _withTimeout(options, _firstProbeTimeout);
  final firstPhaseBudget = rangeImpossible
      ? const Duration(seconds: 8)
      : _firstBatchBudget;

  final sources = <SourceProbe>[];
  try {
    final digestFuture = _releaseDigest(parsed, cancelToken: cancelToken);

    // 下载源动态发现：与第一批探测并行执行，最多等一小段宽限时间；
    // 发现失败、超时或返回空都不会拖慢或阻断原下载流程。
    Future<List<DiscoveredSource>>? discoveryFuture;
    final discoveryHost = Uri.tryParse(parsed.normalized)?.host ?? '';
    final canDiscover =
        candidatesOverrideForTest == null &&
        discoveryHost.isNotEmpty &&
        !isLocalOrPrivateHost(discoveryHost);
    if (canDiscover) {
      discoveryFuture = discoverDownloadSources(
        parsed: parsed,
        existing: candidates,
        timeout: const Duration(milliseconds: 1500),
        isCancelled: () => cancelToken?.isCancelled ?? false,
      );
      unawaited(discoveryFuture.then((_) {}, onError: (_) {}));
    }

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
        : _detectTotalSize(candidates, client, cancelToken: cancelToken);
    unawaited(
      sizeFuture.catchError((Object _) => null).then((_) {
        // 大小探测与主会话共享 client；这里只消费异常，不改变主流程。
      }),
    );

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
    final firstBatch = <SourceCandidate>[
      ...curated,
      ...standard,
    ].take(firstBatchSize).toList();
    var earlyReady = false;
    // 单流链接凑够两个能连的源就够用了：一次只用一条连接，另一个当备胎，
    // 后台候选池还会继续补。阈值定成 3 时实测往往只有 2 个源回得快，
    // 剩下两个撞满 12 秒超时，仓库 ZIP 每次白等 13 秒。
    const singleStreamEnough = 2;
    if (firstBatch.isNotEmpty) {
      onProgress?.call('正在测试镜像（共 ${firstBatch.length} 个）…');
      final batchClient = HttpClient()
        ..connectionTimeout = firstPhaseOptions.timeout
        ..autoUncompress = false
        ..idleTimeout = const Duration(seconds: 15)
        ..userAgent = 'InkFetch/3.4.0-beta.11'
        ..findProxy = HttpClient.findProxyFromEnvironment;
      void closeBatch() => batchClient.close(force: true);
      cancelToken?.addListener(closeBatch);
      try {
        sources.addAll(
          await _probeBatch(
            firstBatch,
            parsed,
            batchClient,
            firstPhaseOptions,
            onTick: (done, total) => onProgress?.call('正在测试镜像 $done/$total…'),
            cancelToken: cancelToken,
            budget: firstPhaseBudget,
            stopWhen: (results) {
              if (_hasEnoughConsistentSources(results)) {
                earlyReady = true;
                return true;
              }
              if (rangeImpossible &&
                  results.where((s) => s.usable).length >= singleStreamEnough) {
                earlyReady = true;
                return true;
              }
              // 「文件不存在」也有共识：够票就别再等剩下的源。
              return _notFoundVotes(results) >= _notFoundVotesNeeded;
            },
            onStop: closeBatch,
          ),
        );
      } finally {
        cancelToken?.removeListener(closeBatch);
        batchClient.close(force: true);
      }
      probedIds.addAll(sources.map((s) => s.id));
      cancelToken?.throwIfCancelled();
      // 多个源都明确回答「没有这个文件」时不必再等第二轮长超时。
      final firstFailure = earlyReady
          ? null
          : _definitiveFailureMessage(sources, kind: parsed.kind);
      if (firstFailure != null) throw ProbeFailure(firstFailure);
      final hasUsableFirstBatchSource = sources.any((s) => s.usable);
      if (!earlyReady && !hasUsableFirstBatchSource) {
        // 第一段没有任何可用源：多半是超时给太紧（网络慢），换回长超时再试。
        // 不能因为“只有一个可用源、尚不足以做跨源一致性确认”就清空它，
        // 否则单快源 + 慢候选会被误判为全军覆没并白等一轮长超时。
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
            onTick: (done, total) => onProgress?.call('正在测试镜像 $done/$total…'),
            cancelToken: cancelToken,
            budget: _retryBatchBudget,
          ),
        );
        cancelToken?.throwIfCancelled();
        probedIds.addAll(firstBatch.map((c) => c.id));
        // 第二轮仍然全军覆没且结论一致：同样是确定性失败，早说清楚。
        final retryFailure = _definitiveFailureMessage(
          sources,
          kind: parsed.kind,
        );
        if (retryFailure != null) throw ProbeFailure(retryFailure);
      }
    }

    if (discoveryFuture != null) {
      // 首批已经够用时只给发现结果一个很短的宽限；没赶上的源会作为
      // 候选池储备在下载过程中后台补测，不阻塞用户看到进度。
      final discovered = await discoveryFuture.timeout(
        Duration(milliseconds: earlyReady ? 250 : 700),
        onTimeout: () => const <DiscoveredSource>[],
      );
      cancelToken?.throwIfCancelled();
      if (discovered.isNotEmpty) {
        final existingIds = candidates.map((c) => c.id).toSet();
        final found = <SourceCandidate>[];
        for (var i = 0; i < discovered.length; i++) {
          final source = discovered[i];
          var id = 'discovered-$i';
          var suffix = i;
          while (!existingIds.add(id)) {
            suffix++;
            id = 'discovered-$suffix';
          }
          found.add(
            SourceCandidate(
              id: id,
              name: source.name,
              url: source.url,
              lane: source.lane,
              maxConns: 6,
              priority: 45,
              experimental: false,
            ),
          );
        }
        if (found.isNotEmpty && earlyReady) {
          // 首批已就绪：发现的镜像/CDN 直接进入候选池后台补测，
          // 不再为了测它们把「开始下载」再拖 3 秒。放在候选池最前面，
          // 让第一轮后台补测就验证它们，测通后立即参与加速。
          candidates.insertAll(0, found);
          candidateById.addEntries(found.map((c) => MapEntry(c.id, c)));
        } else if (found.isNotEmpty) {
          candidates.addAll(found);
          candidateById.addEntries(found.map((c) => MapEntry(c.id, c)));
          probedIds.addAll(found.map((c) => c.id));
          onProgress?.call('正在测试服务器发现的镜像与 CDN（共 ${found.length} 个）…');
          // 复用主探测 client：同 host 可以复用已有连接，减少一次 TLS 建连。
          sources.addAll(
            await _probeBatch(
              found,
              parsed,
              client,
              _withTimeout(options, _firstProbeTimeout),
              onTick: (done, total) =>
                  onProgress?.call('正在测试服务器发现的源 $done/$total…'),
              cancelToken: cancelToken,
              budget: const Duration(seconds: 3),
            ),
          );
        }
      }
    }
    final healthySoFar = rangeImpossible
        // 单流链接没有 Range 源，判据换成「有几个能连上的」。
        ? sources.where((s) => s.usable).length
        : sources
              .where((s) => s.status == ProbeStatus.healthy && s.supportsRange)
              .length;
    if (!earlyReady && healthySoFar < enough) {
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
            onTick: (done, total) => onProgress?.call('正在测试备用镜像 $done/$total…'),
            budget: _extraBatchBudget,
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
    final expectedSha = await digestFuture
        .timeout(
          Duration(milliseconds: earlyReady ? 250 : 650),
          onTimeout: () => null,
        )
        .catchError((Object _) => null);
    // 超时后 API 请求可能仍在使用独立客户端；主会话取消时令牌会阻止
    // 它继续处理结果，这里不再等待，也不把超时当成整个探测失败。
    unawaited(digestFuture.then((_) {}, onError: (_) {}));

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
  ProbeCancelToken? cancelToken,
}) async {
  if (candidates.isEmpty) return const [];
  cancelToken?.throwIfCancelled();
  final client = HttpClient()
    ..connectionTimeout = options.timeout
    ..autoUncompress = false
    ..idleTimeout = const Duration(seconds: 15)
    ..userAgent = 'InkFetch/3.4.0-beta.11'
    ..findProxy = ((uri) => HttpClient.findProxyFromEnvironment(uri));
  void closeClient() => client.close(force: true);
  cancelToken?.addListener(closeClient);
  try {
    final results = await _probeBatch(
      candidates,
      parsed,
      client,
      options,
      onTick: onTick,
      cancelToken: cancelToken,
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
          source.error = sizeOk ? '首段内容与基准源不一致，已隔离' : '文件大小与基准源不一致，已隔离';
        }
      }
    }
    return results;
  } finally {
    cancelToken?.removeListener(closeClient);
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
