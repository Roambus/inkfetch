import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

import 'translation_engine.dart';
import 'translation_settings.dart';

/// 根据设置创建在线翻译引擎。离线引擎由 TranslationService 单独创建。
TranslationEngine createApiEngine(
  TranslationSettings settings, {
  TranslationProvider? provider,
  http.Client? client,
  Duration timeout = const Duration(seconds: 10),
}) {
  final source = provider ?? settings.provider;
  return switch (source) {
    TranslationProvider.publicWeb => PublicWebTranslator(
      settings,
      client: client,
      timeout: timeout,
    ),
    TranslationProvider.deepl => DeepLTranslator(
      settings,
      client: client,
      timeout: timeout,
    ),
    TranslationProvider.google => GoogleTranslator(
      settings,
      client: client,
      timeout: timeout,
    ),
    TranslationProvider.azure => AzureTranslator(
      settings,
      client: client,
      timeout: timeout,
    ),
    TranslationProvider.baidu => BaiduTranslator(
      settings,
      client: client,
      timeout: timeout,
    ),
    TranslationProvider.tencent => TencentTranslator(
      settings,
      client: client,
      timeout: timeout,
    ),
    TranslationProvider.aliyun => AliyunTranslator(
      settings,
      client: client,
      timeout: timeout,
    ),
    TranslationProvider.youdao => YoudaoTranslator(
      settings,
      client: client,
      timeout: timeout,
    ),
    TranslationProvider.openai => OpenAiCompatibleTranslator(
      settings,
      client: client,
      timeout: timeout,
    ),
    TranslationProvider.libretranslate => LibreTranslateTranslator(
      settings,
      client: client,
      timeout: timeout,
    ),
    TranslationProvider.offline => throw const TranslationException(
      '离线翻译不使用在线 API 适配器',
    ),
  };
}

abstract class _HttpTranslator
    implements TranslationEngine, AbortableTranslationEngine {
  final TranslationSettings settings;
  final http.Client? _injectedClient;
  final Duration? timeout;
  final int maxAttempts;
  http.Client? _ownedClient;
  bool _aborted = false;

  _HttpTranslator(
    this.settings, {
    http.Client? client,
    this.timeout,
    this.maxAttempts = 3,
  }) : _injectedClient = client;

  http.Client get _client =>
      _injectedClient ?? (_ownedClient ??= http.Client());

  bool get _isAborted => _aborted;

  @override
  void abort() {
    _aborted = true;
    _ownedClient?.close();
    _ownedClient = null;
  }

  @override
  Future<void> dispose() async {
    _ownedClient?.close();
    _ownedClient = null;
  }

  Never _throwAborted() => throw const TranslationException('已取消翻译');

  /// 按有限并发执行逐条请求（依赖同一引擎的云 API 用），并发度默认 4。
  Future<List<R>> _mapConcurrently<T, R>(
    List<T> items,
    Future<R> Function(T item) action, {
    int concurrency = 4,
  }) async {
    if (items.isEmpty) return const [];
    final results = List<R?>.filled(items.length, null);
    var next = 0;
    var failed = false;
    Future<void> worker() async {
      while (true) {
        if (failed) return;
        if (_aborted) _throwAborted();
        final index = next++;
        if (index >= items.length) return;
        try {
          results[index] = await action(items[index]);
        } catch (_) {
          failed = true;
          rethrow;
        }
      }
    }

    await Future.wait([
      for (var i = 0; i < min(concurrency, items.length); i++) worker(),
    ]);
    return [for (final item in results) item as R];
  }

  /// 发送请求并带有限重试：超时、连接抖动、429 限流、502/503/504 都会
  /// 按指数退避重试（遵守 Retry-After，最长等 5 秒），最多 3 次尝试。
  Future<http.Response> _send(
    Future<http.Response> Function(http.Client client) call, {
    int? attemptsOverride,
  }) async {
    final configured = attemptsOverride ?? maxAttempts;
    final attempts = configured < 1 ? 1 : configured;
    for (var attempt = 0; attempt < attempts; attempt++) {
      if (_aborted) _throwAborted();
      try {
        final response = await call(_client)
            .timeout(timeout ?? const Duration(seconds: 10));
        if (_aborted) _throwAborted();
        final status = response.statusCode;
        final retryable =
            status == 429 || status == 502 || status == 503 || status == 504;
        if (retryable && attempt < attempts - 1) {
          await Future<void>.delayed(
            _retryDelay(response.headers['retry-after'], attempt),
          );
          continue;
        }
        return response;
      } on TimeoutException {
        if (_aborted) _throwAborted();
        if (attempt < attempts - 1) {
          await Future<void>.delayed(_backoff(attempt));
          continue;
        }
        throw const TranslationException('翻译服务请求超时，请检查网络或稍后重试');
      } on SocketException {
        if (_aborted) _throwAborted();
        if (attempt < attempts - 1) {
          await Future<void>.delayed(_backoff(attempt));
          continue;
        }
        throw const TranslationException('无法连接翻译服务，请检查网络或服务地址');
      } on http.ClientException catch (error) {
        if (_aborted) _throwAborted();
        if (attempt < attempts - 1) {
          await Future<void>.delayed(_backoff(attempt));
          continue;
        }
        throw TranslationException('翻译服务连接失败：${error.message}');
      } catch (error) {
        if (_aborted) _throwAborted();
        if (error is TranslationException) rethrow;
        throw TranslationException('翻译请求失败：$error');
      }
    }
    throw const TranslationException('翻译请求失败');
  }

  Duration _backoff(int attempt) =>
      Duration(milliseconds: 350 * (1 << attempt));

  Duration _retryDelay(String? retryAfter, int attempt) {
    if (retryAfter != null) {
      final seconds = int.tryParse(retryAfter.trim());
      if (seconds != null && seconds >= 0) {
        return Duration(
          milliseconds: (seconds * 1000).clamp(200, 5000).toInt(),
        );
      }
      try {
        final date = HttpDate.parse(retryAfter);
        final wait = date.difference(DateTime.now());
        if (!wait.isNegative) {
          return wait > const Duration(seconds: 5)
              ? const Duration(seconds: 5)
              : wait;
        }
      } catch (_) {}
    }
    return _backoff(attempt);
  }

  Map<String, dynamic> _jsonObject(http.Response response) {
    try {
      final decoded = jsonDecode(utf8.decode(response.bodyBytes));
      if (decoded is Map<String, dynamic>) return decoded;
    } catch (_) {
      // 交给下面统一报错。
    }
    throw TranslationException('翻译服务返回了无法解析的内容（HTTP ${response.statusCode}）');
  }

  Never _throwHttpError(http.Response response, {String? detail}) {
    final status = response.statusCode;
    final body = detail ?? _extractErrorText(response);
    if (status == 401 || status == 403) {
      throw TranslationException('翻译服务鉴权失败，请检查 API 密钥或权限$body');
    }
    if (status == 429) {
      throw TranslationException('翻译服务限流或额度不足，请稍后重试$body');
    }
    if (status >= 500) {
      throw TranslationException('翻译服务暂时不可用（HTTP $status）$body');
    }
    throw TranslationException('翻译请求失败（HTTP $status）$body');
  }

  String _extractErrorText(http.Response response) {
    try {
      final text = utf8.decode(response.bodyBytes).trim();
      if (text.isEmpty) return '';
      if (text.length > 200) return '：${text.substring(0, 200)}';
      return '：$text';
    } catch (_) {
      return '';
    }
  }
}

// ── 内置公共翻译（免密钥，开箱即用）────────────────────────────────

/// 极简异步信号量：限制并发请求数，等待者按 FIFO 唤醒。
class _AsyncSemaphore {
  final int maxPermits;
  int _inUse = 0;
  final Queue<Completer<void>> _waiters = Queue<Completer<void>>();

  _AsyncSemaphore(this.maxPermits) : assert(maxPermits > 0);

  Future<void> acquire() {
    if (_inUse < maxPermits) {
      _inUse++;
      return Future<void>.value();
    }
    final waiter = Completer<void>();
    _waiters.add(waiter);
    return waiter.future;
  }

  void release() {
    if (_waiters.isNotEmpty) {
      // 直接把释放出来的名额移交给队首等待者，_inUse 保持不变。
      _waiters.removeFirst().complete();
    } else if (_inUse > 0) {
      _inUse--;
    }
  }
}

class _SogouSession {
  final String secretCode;
  final String uuid;
  final String cookieHeader;

  const _SogouSession({
    required this.secretCode,
    required this.uuid,
    required this.cookieHeader,
  });
}

/// 不依赖用户填 Key 的内置在线翻译渠道：
///   1. 首选 clients5.google.com 批量接口（一次请求最多 8 段 / 1600 字符）；
///   2. 失败时自动降级到 MyMemory 公共接口（自动按 450 字符切段）；
///   3. 支持取消令牌中止在途请求，与其它在线渠道共用重试/超时逻辑。
class PublicWebTranslator extends _HttpTranslator {
  // 首选 Google 线路失败时已经有 MyMemory 兜底，重试首选只会把等待时间
  // 成倍放大（尤其是移动网络下首选不可达时）；默认单次尝试、快速降级。
  PublicWebTranslator(
    super.settings, {
    super.client,
    super.timeout,
    super.maxAttempts = 1,
  });

  static const int _maxBatchItems = 8;
  static const int _maxBatchChars = 1600;
  static const int _maxGoogleItemChars = 1800;
  static const int _maxMyMemoryChunk = 450;

  /// 备用线路全局并发上限：文档翻译会同时运行多个批次与分组，备用线路
  /// 同时收到几十个请求时容易被公共接口/移动网络重置连接（表现为
  /// SocketException「无法连接翻译服务」）。在引擎实例内统一限流，避免
  /// 各分组各自并发叠加造成突发连接风暴。
  static const int _maxMyMemoryConcurrency = 4;
  final _AsyncSemaphore _myMemoryLimiter = _AsyncSemaphore(
    _maxMyMemoryConcurrency,
  );

  /// 短查询快速通道的备用线路对冲延迟：首选线路超过该时间仍未返回，
  /// 立即并行启动 MyMemory，谁先返回有效译文就用谁，避免把超时全部耗在
  /// 一条卡住的线路上。
  static const Duration _fastHedgeDelay = Duration(milliseconds: 900);

  /// 文档/段落翻译的对冲延迟：比短查询更宽松，优先等首选线路给出更稳定的
  /// 整批译文；1.5 秒仍未返回（例如移动网络下首选不可达）就并行启动备用
  /// 线路，不再干等 10 秒超时。
  static const Duration _batchHedgeDelay = Duration(milliseconds: 1500);

  /// 首选线路明确失败后，在本次翻译引擎实例内短暂跳过首选，避免长文档
  /// 后续每一批都重复等待一次 1.5 秒对冲延迟。首选恢复后会自动清除。
  DateTime? _primaryRetryAfter;
  static const Duration _primaryCooldown = Duration(seconds: 45);

  bool get _primaryCoolingDown {
    final until = _primaryRetryAfter;
    return until != null && DateTime.now().isBefore(until);
  }

  void _markPrimaryFailure() {
    _primaryRetryAfter = DateTime.now().add(_primaryCooldown);
  }

  void _markPrimarySuccess() {
    _primaryRetryAfter = null;
  }

  /// MyMemory 匿名接口有每日字符额度；一旦本引擎实例收到额度/限流信号，
  /// 后续分段直接切到搜狗公共网页接口，避免反复请求已失效的额度。
  bool _myMemoryExhausted = false;
  final _AsyncSemaphore _sogouLimiter = _AsyncSemaphore(
    _maxMyMemoryConcurrency,
  );

  /// 搜狗网页翻译未公开的会话参数（secretCode + uuid + Cookie）按需拉取，
  /// 同一引擎内并发请求共享一次初始化；签名失效（s10）时刷新一次。
  static const String _sogouUserAgent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) '
      'AppleWebKit/537.36 (KHTML, like Gecko) '
      'Chrome/131.0.0.0 Safari/537.36';
  _SogouSession? _sogouSession;
  Future<_SogouSession>? _sogouSessionFuture;

  @override
  String get displayName => '内置公共翻译';

  /// 单条短查询（不超过 MyMemory 单段上限）走更激进的对冲延迟。
  bool _useFastHedge(List<String> texts) {
    if (texts.length != 1) return false;
    final text = texts.first;
    return text.trim().isNotEmpty && text.length <= _maxMyMemoryChunk;
  }

  bool _isValidOutput(List<String> texts, List<String> values) {
    if (values.length != texts.length) return false;
    for (var i = 0; i < texts.length; i++) {
      if (texts[i].trim().isNotEmpty && values[i].trim().isEmpty) {
        return false;
      }
    }
    return true;
  }

  /// 首选 Google 与备用 MyMemory 的对冲竞速：
  ///   - 首选正常时（通常 0.3–1.2 秒）直接采用，不触发备用请求，质量优先；
  ///   - 首选超过 [hedgeDelay] 仍未返回，或提前失败，则立即并发启动
  ///     MyMemory；谁先给出有效译文就采用谁，另一条线路的结果/错误被安静丢弃；
  ///   - 两条都失败时才把错误抛给上层。
  Future<List<String>> _hedgedBatch(
    List<String> texts, {
    required String sourceLang,
    required String target,
    Duration hedgeDelay = _batchHedgeDelay,
    int fallbackConcurrency = 4,
  }) {
    final completer = Completer<List<String>>();
    var finished = false;
    var fallbackStarted = false;
    var primaryDone = false;
    var fallbackDone = false;
    Object? primaryError;
    StackTrace? primaryStack;
    Object? fallbackError;
    StackTrace? fallbackStack;
    Timer? timer;

    void succeed(List<String> values) {
      if (finished) return;
      finished = true;
      timer?.cancel();
      completer.complete(values);
    }

    void maybeFail() {
      if (finished || !primaryDone || !fallbackDone) return;
      finished = true;
      timer?.cancel();
      final error = fallbackError ?? primaryError ?? '翻译请求失败';
      final stack = fallbackError != null ? fallbackStack : primaryStack;
      if (error is TranslationException) {
        completer.completeError(error, stack);
      } else {
        completer.completeError(TranslationException('翻译请求失败：$error'), stack);
      }
    }

    void startFallback() {
      if (fallbackStarted || finished) return;
      fallbackStarted = true;
      timer?.cancel();
      if (_isAborted) {
        fallbackDone = true;
        fallbackError = const TranslationException('已取消翻译');
        maybeFail();
        return;
      }
      _mapConcurrently(
        texts,
        (text) => _myMemory(text, sourceLang: sourceLang, target: target),
        concurrency: fallbackConcurrency,
      ).then(
        (values) {
          if (!_isValidOutput(texts, values)) {
            fallbackDone = true;
            fallbackError = const TranslationException('内置公共翻译备用线路返回了空结果');
            maybeFail();
            return;
          }
          succeed(values);
        },
        onError: (Object error, StackTrace stack) {
          fallbackDone = true;
          fallbackError = error;
          fallbackStack = stack;
          maybeFail();
        },
      );
    }

    if (_primaryCoolingDown) {
      // 本次引擎里首选线路刚明确失败过：后续批次直接走备用线路，省掉
      // 每批 1.5 秒的无效等待，也不重复发注定失败的首选请求。
      primaryDone = true;
      primaryError = const TranslationException('内置公共翻译首选线路暂时不可用');
      startFallback();
      return completer.future;
    }

    timer = Timer(hedgeDelay, () {
      // 短查询扩写（900ms 快速对冲）到点仍没有首选结果，说明首选在当前
      // 网络下明显卡顿或不可达：记录冷却，让同一引擎后续查询直接走备用，
      // 不再每次搜索都白等一次对冲。若首选稍后成功返回，会清除冷却。
      if (hedgeDelay == _fastHedgeDelay && !_isAborted) {
        _markPrimaryFailure();
      }
      startFallback();
    });
    _googleBatch(texts, sourceLang: sourceLang, target: target).then(
      (values) {
        if (!_isValidOutput(texts, values)) {
          _markPrimaryFailure();
          primaryDone = true;
          primaryError = const TranslationException('内置公共翻译返回了空结果');
          if (!fallbackStarted) startFallback();
          maybeFail();
          return;
        }
        _markPrimarySuccess();
        succeed(values);
      },
      onError: (Object error, StackTrace stack) {
        _markPrimaryFailure();
        primaryDone = true;
        primaryError = error;
        primaryStack = stack;
        if (!fallbackStarted) startFallback();
        maybeFail();
      },
    );
    return completer.future;
  }

  @override
  Future<List<String>> translate(
    List<String> texts, {
    String sourceLang = 'auto',
    String targetLang = 'zh',
  }) async {
    if (texts.isEmpty) return const [];
    final source = sourceLang.isEmpty ? 'auto' : sourceLang;
    final target = _webLang(targetLang);
    if (_useFastHedge(texts)) {
      return _hedgedBatch(
        texts,
        sourceLang: source,
        target: target,
        hedgeDelay: _fastHedgeDelay,
        fallbackConcurrency: 1,
      );
    }
    final results = List<String>.filled(texts.length, '');
    final batchable = <int>[];
    final longItems = <int>[];
    for (var i = 0; i < texts.length; i++) {
      if (texts[i].length > _maxGoogleItemChars) {
        longItems.add(i);
      } else {
        batchable.add(i);
      }
    }
    final jobs = <Future<void>>[];
    // 长段落按句切分后单独走同一套批量/降级逻辑
    for (final index in longItems) {
      final chunks = _splitText(texts[index], 1200);
      if (chunks.length == 1) {
        batchable.add(index);
        continue;
      }
      jobs.add(() async {
        final parts = <String>[];
        for (var offset = 0; offset < chunks.length; offset += 6) {
          final window = chunks.sublist(offset, min(offset + 6, chunks.length));
          parts.addAll(
            await _hedgedBatch(window, sourceLang: source, target: target),
          );
        }
        results[index] = parts.join();
      }());
    }
    final groups = <List<int>>[];
    var current = <int>[];
    var chars = 0;
    for (final index in batchable) {
      final length = texts[index].length;
      if (current.isNotEmpty &&
          (current.length >= _maxBatchItems ||
              chars + length > _maxBatchChars)) {
        groups.add(current);
        current = <int>[];
        chars = 0;
      }
      current.add(index);
      chars += length;
    }
    if (current.isNotEmpty) groups.add(current);
    if (groups.isNotEmpty) {
      jobs.add(
        _mapConcurrently(groups, (indices) async {
          final groupTexts = [for (final index in indices) texts[index]];
          return _hedgedBatch(groupTexts, sourceLang: source, target: target);
        }, concurrency: 2).then((translatedGroups) {
          for (var g = 0; g < groups.length; g++) {
            final indices = groups[g];
            final translated = translatedGroups[g];
            for (var k = 0; k < indices.length; k++) {
              results[indices[k]] = k < translated.length ? translated[k] : '';
            }
          }
        }),
      );
    }
    await Future.wait(jobs);
    return results;
  }

  Future<List<String>> _googleBatch(
    List<String> texts, {
    required String sourceLang,
    required String target,
  }) async {
    final uri = Uri.parse(
      'https://clients5.google.com/translate_a/t'
      '?client=dict-chrome-ex&sl=${Uri.encodeQueryComponent(sourceLang)}'
      '&tl=${Uri.encodeQueryComponent(target)}',
    );
    final body = texts
        .map((text) => 'q=${Uri.encodeQueryComponent(text)}')
        .join('&');
    final response = await _send(
      (client) => client.post(
        uri,
        headers: const {
          HttpHeaders.contentTypeHeader:
              'application/x-www-form-urlencoded; charset=utf-8',
          HttpHeaders.acceptHeader: 'application/json',
        },
        body: body,
      ),
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw TranslationException('内置公共翻译暂时不可用（HTTP ${response.statusCode}）');
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(response.bodyBytes));
    } catch (_) {
      throw const TranslationException('内置公共翻译返回了无法解析的内容');
    }
    final parsed = _parseClients5(decoded);
    if (parsed.length != texts.length) {
      throw TranslationException(
        '内置公共翻译返回条数不匹配（${parsed.length}/${texts.length}）',
      );
    }
    return parsed;
  }

  Future<String> _myMemory(
    String text, {
    required String sourceLang,
    required String target,
  }) async {
    if (text.trim().isEmpty) return text;
    final chunks = _splitText(text, _maxMyMemoryChunk);
    if (chunks.length == 1) {
      return _myMemoryChunk(
        chunks.first,
        sourceLang: sourceLang,
        target: target,
      );
    }
    // 长段落切出的多段译文并发请求（仍受全局信号量 ≤4 约束），避免 3 段
    // 串行 3 个 RTT 把首屏译文拖慢到 8 秒以上。
    final translated = await _mapConcurrently(
      chunks,
      (chunk) => _myMemoryChunk(chunk, sourceLang: sourceLang, target: target),
      concurrency: min(_maxMyMemoryConcurrency, chunks.length),
    );
    return translated.join();
  }

  Future<String> _myMemoryChunk(
    String chunk, {
    required String sourceLang,
    required String target,
  }) async {
    if (chunk.trim().isEmpty) return chunk;
    if (_myMemoryExhausted) {
      return _sogouTranslateWithLimit(
        chunk,
        sourceLang: sourceLang,
        target: target,
      );
    }
    // MyMemory 不支持 auto 源语言；以前一律写成 en，导致中文查询在
    // 首选线路失败、降级备用线路时被当成 en→en，译文质量直接失效。
    final source = sourceLang == 'auto'
        ? (_hasHan(chunk) ? 'zh-CN' : 'en')
        : _webLang(sourceLang);
    final uri = Uri.https('api.mymemory.translated.net', '/get', {
      'q': chunk,
      'langpair': '$source|$target',
    });
    await _myMemoryLimiter.acquire();
    try {
      if (_isAborted) _throwAborted();
      if (_myMemoryExhausted) {
        return await _sogouTranslateWithLimit(
          chunk,
          sourceLang: sourceLang,
          target: target,
        );
      }
      try {
        final response = await _send((client) => client.get(uri));
        if (response.statusCode < 200 || response.statusCode >= 300) {
          throw TranslationException(
            '内置公共翻译备用线路暂时不可用（HTTP ${response.statusCode}）',
          );
        }
        final json = _jsonObject(response);
        final status = json['responseStatus']?.toString();
        final data = json['responseData'];
        final raw = data is Map ? data['translatedText']?.toString() : null;
        if (raw == null ||
            raw.isEmpty ||
            (status != null && status != '200') ||
            raw.contains('MYMEMORY WARNING') ||
            raw.contains('QUERY LENGTH LIMIT')) {
          throw const TranslationException('内置公共翻译备用线路额度不足或暂不可用');
        }
        return raw;
      } catch (error) {
        if (_isAborted) rethrow;
        // 额度用尽/限流/瞬时故障：本引擎实例后续分段不再消耗 MyMemory，
        // 改走搜狗公共网页接口；当前分段失败则抛回原始错误。
        _myMemoryExhausted = true;
        try {
          return await _sogouTranslateWithLimit(
            chunk,
            sourceLang: sourceLang,
            target: target,
          );
        } catch (_) {
          if (_isAborted) _throwAborted();
          throw error;
        }
      }
    } finally {
      _myMemoryLimiter.release();
    }
  }

  Future<String> _sogouTranslateWithLimit(
    String text, {
    required String sourceLang,
    required String target,
  }) async {
    await _sogouLimiter.acquire();
    try {
      if (_isAborted) _throwAborted();
      return await _sogouTranslate(
        text,
        sourceLang: sourceLang,
        target: target,
      );
    } finally {
      _sogouLimiter.release();
    }
  }

  Future<String> _sogouTranslate(
    String text, {
    required String sourceLang,
    required String target,
  }) async {
    if (text.trim().isEmpty) return text;
    var session = await _ensureSogouSession();
    var refreshed = false;
    while (true) {
      if (_isAborted) _throwAborted();
      final from = _sogouLang(sourceLang, allowAuto: true);
      final to = _sogouLang(target);
      final signature = md5
          .convert(utf8.encode('$from$to$text${session.secretCode}'))
          .toString();
      final payload = jsonEncode({
        'from': from,
        'to': to,
        'text': text,
        'client': 'pc',
        'fr': 'browser_pc',
        'needQc': 1,
        's': signature,
        'uuid': session.uuid,
        'exchange': false,
      });
      final response = await _send(
        (client) => client.post(
          Uri.parse('https://fanyi.sogou.com/api/transpc/text/result'),
          headers: {
            HttpHeaders.userAgentHeader: _sogouUserAgent,
            HttpHeaders.refererHeader: 'https://fanyi.sogou.com/text',
            HttpHeaders.contentTypeHeader: 'application/json;charset=UTF-8',
            // 公共网页接口对复用的空闲 keep-alive 连接较敏感，在移动网络下
            // 可能表现为 Software caused connection abort；明确关闭复用并
            // 为同一分段再做一次瞬时重试，避免整批文档翻译因此失败。
            HttpHeaders.connectionHeader: 'close',
            if (session.cookieHeader.isNotEmpty)
              HttpHeaders.cookieHeader: session.cookieHeader,
          },
          body: payload,
        ),
        attemptsOverride: 2,
      );
      if (response.statusCode < 200 || response.statusCode >= 300) {
        if (!refreshed &&
            (response.statusCode == 403 || response.statusCode == 401)) {
          refreshed = true;
          session = await _ensureSogouSession(session);
          continue;
        }
        throw TranslationException(
          '内置公共翻译备用线路暂时不可用（HTTP ${response.statusCode}）',
        );
      }
      Object? decoded;
      try {
        decoded = jsonDecode(utf8.decode(response.bodyBytes));
      } catch (_) {
        throw const TranslationException('内置公共翻译备用线路返回了无法解析的内容');
      }
      final data = decoded is Map ? decoded['data'] : null;
      final translated = data is Map ? data['translate'] : null;
      final code = translated is Map
          ? translated['errorCode']?.toString()
          : null;
      if (code == '10' || code == 's10') {
        if (!refreshed) {
          refreshed = true;
          session = await _ensureSogouSession(session);
          continue;
        }
        throw const TranslationException('内置公共翻译备用线路会话失效，请稍后重试');
      }
      final dit = translated is Map ? translated['dit']?.toString() : null;
      if ((code != null && code != '0') || dit == null || dit.trim().isEmpty) {
        throw TranslationException(
          '内置公共翻译备用线路额度不足或暂不可用'
          '${code != null && code != '0' ? '（$code）' : ''}',
        );
      }
      return dit;
    }
  }

  Future<_SogouSession> _ensureSogouSession([_SogouSession? stale]) {
    final current = _sogouSession;
    if (current != null && !identical(current, stale)) {
      return Future.value(current);
    }
    final pending = _sogouSessionFuture;
    if (pending != null) return pending;
    late final Future<_SogouSession> future;
    future = _fetchSogouSession().then(
      (session) {
        _sogouSession = session;
        if (identical(_sogouSessionFuture, future)) {
          _sogouSessionFuture = null;
        }
        return session;
      },
      onError: (Object error, StackTrace stack) {
        if (identical(_sogouSessionFuture, future)) {
          _sogouSessionFuture = null;
        }
        Error.throwWithStackTrace(error, stack);
      },
    );
    _sogouSessionFuture = future;
    return future;
  }

  Future<_SogouSession> _fetchSogouSession() async {
    if (_isAborted) _throwAborted();
    final response = await _send(
      (client) => client.get(
        Uri.parse('https://fanyi.sogou.com/'),
        headers: {
          HttpHeaders.userAgentHeader: _sogouUserAgent,
          HttpHeaders.acceptHeader:
              'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
          HttpHeaders.connectionHeader: 'close',
        },
      ),
      attemptsOverride: 2,
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw TranslationException(
        '内置公共翻译备用线路暂时不可用（HTTP ${response.statusCode}）',
      );
    }
    final html = utf8.decode(response.bodyBytes, allowMalformed: true);
    final secret = RegExp(r'"secretCode"\s*:\s*"?(\d+)"?')
        .firstMatch(html)
        ?.group(1);
    final uuid = RegExp(r'"uuid"\s*:\s*"([^"]+)"').firstMatch(html)?.group(1);
    if (secret == null || uuid == null) {
      throw const TranslationException('内置公共翻译备用线路初始化失败');
    }
    final cookies = <String, String>{};
    for (final raw
        in response.headersSplitValues['set-cookie'] ?? const <String>[]) {
      try {
        final cookie = Cookie.fromSetCookieValue(raw);
        if (cookie.name.isNotEmpty) {
          cookies[cookie.name] = cookie.value;
        }
      } catch (_) {}
    }
    return _SogouSession(
      secretCode: secret,
      uuid: uuid,
      cookieHeader: cookies.entries
          .map((entry) => '${entry.key}=${entry.value}')
          .join('; '),
    );
  }

  static String _sogouLang(String lang, {bool allowAuto = false}) {
    final lower = lang.trim().toLowerCase();
    if (allowAuto && (lower.isEmpty || lower == 'auto')) return 'auto';
    if (lower.isEmpty ||
        lower == 'zh' ||
        lower == 'zh-cn' ||
        lower == 'zh-hans') {
      return 'zh-CHS';
    }
    if (lower == 'zh-tw' || lower == 'zh-hant' || lower == 'zh-hk') {
      return 'zh-CHT';
    }
    if (lower == 'en' || lower == 'en-us' || lower == 'en-gb') return 'en';
    return lang.trim();
  }

  static bool _hasHan(String text) =>
      RegExp(r'[\u3400-\u4DBF\u4E00-\u9FFF]').hasMatch(text);

  static String _webLang(String lang) {
    final lower = lang.trim().toLowerCase();
    if (lower.isEmpty ||
        lower == 'zh' ||
        lower == 'zh-cn' ||
        lower == 'zh-hans') {
      return 'zh-CN';
    }
    if (lower == 'zh-tw' || lower == 'zh-hant') return 'zh-TW';
    return lang.trim();
  }

  static List<String> _parseClients5(Object? decoded) {
    if (decoded is! List || decoded.isEmpty) {
      throw const TranslationException('内置公共翻译返回格式不正确');
    }
    if (decoded.first is String) {
      return [decoded.first.toString()];
    }
    final out = <String>[];
    for (final item in decoded) {
      if (item is String) {
        out.add(item);
        continue;
      }
      if (item is List && item.isNotEmpty) {
        final first = item.first;
        if (first is String) {
          out.add(first);
          continue;
        }
        if (first is List && first.isNotEmpty) {
          final inner = first.first;
          if (inner is List && inner.isNotEmpty) {
            out.add(inner.first?.toString() ?? '');
          } else {
            out.add(inner?.toString() ?? '');
          }
          continue;
        }
        out.add(first?.toString() ?? '');
        continue;
      }
      throw const TranslationException('内置公共翻译返回格式不正确');
    }
    return out;
  }

  static List<String> _splitText(String text, int maxChars) {
    if (text.length <= maxChars) return [text];
    final chunks = <String>[];
    var start = 0;
    while (start < text.length) {
      var end = min(text.length, start + maxChars);
      if (end < text.length) {
        final window = text.substring(start, end);
        var cut = -1;
        for (final separator in const [
          '\n\n',
          '\n',
          '. ',
          '! ',
          '? ',
          '。',
          '！',
          '？',
          '；',
          '; ',
          '，',
          ', ',
          ' ',
        ]) {
          final index = window.lastIndexOf(separator);
          if (index >= (maxChars * 0.4).round()) {
            cut = index + separator.length;
            break;
          }
        }
        if (cut > 0) end = start + cut;
      }
      chunks.add(text.substring(start, end));
      start = end;
    }
    return chunks;
  }
}

// ── DeepL ─────────────────────────────────────────────────────────

class DeepLTranslator extends _HttpTranslator {
  DeepLTranslator(super.settings, {super.client, super.timeout});

  @override
  String get displayName => 'DeepL';

  @override
  Future<List<String>> translate(
    List<String> texts, {
    String sourceLang = 'auto',
    String targetLang = 'zh',
  }) async {
    if (texts.isEmpty) return const [];
    final key = settings.deeplKey.trim();
    final free = settings.deeplFree || key.endsWith(':fx');
    final endpoint = free
        ? 'https://api-free.deepl.com/v2/translate'
        : 'https://api.deepl.com/v2/translate';
    final body = <String, dynamic>{
      'text': texts,
      'target_lang': targetLang.toUpperCase().startsWith('ZH')
          ? 'ZH'
          : targetLang.toUpperCase(),
      if (sourceLang.isNotEmpty && sourceLang != 'auto')
        'source_lang': sourceLang.toUpperCase(),
    };
    final response = await _send(
      (client) => client.post(
        Uri.parse(endpoint),
        headers: {
          HttpHeaders.authorizationHeader: 'DeepL-Auth-Key $key',
          HttpHeaders.contentTypeHeader: 'application/json',
        },
        body: jsonEncode(body),
      ),
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      _throwHttpError(response);
    }
    final json = _jsonObject(response);
    final list = json['translations'];
    if (list is! List) {
      throw const TranslationException('DeepL 返回格式不正确');
    }
    return [
      for (final item in list)
        item is Map<String, dynamic> ? (item['text']?.toString() ?? '') : '',
    ];
  }
}

// ── Google Cloud Translation v2 ────────────────────────────────────

class GoogleTranslator extends _HttpTranslator {
  GoogleTranslator(super.settings, {super.client, super.timeout});

  @override
  String get displayName => 'Google 翻译';

  @override
  Future<List<String>> translate(
    List<String> texts, {
    String sourceLang = 'auto',
    String targetLang = 'zh',
  }) async {
    if (texts.isEmpty) return const [];
    final key = settings.googleKey.trim();
    final uri = Uri.https(
      'translation.googleapis.com',
      '/language/translate/v2',
      {'key': key},
    );
    final body = <String, dynamic>{
      'q': texts,
      'target': 'zh-CN',
      'format': 'text',
      if (sourceLang.isNotEmpty && sourceLang != 'auto') 'source': sourceLang,
    };
    final response = await _send(
      (client) => client.post(
        uri,
        headers: {HttpHeaders.contentTypeHeader: 'application/json'},
        body: jsonEncode(body),
      ),
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      _throwHttpError(response);
    }
    final json = _jsonObject(response);
    final data = json['data'];
    final list = data is Map<String, dynamic> ? data['translations'] : null;
    if (list is! List) {
      throw const TranslationException('Google 翻译返回格式不正确');
    }
    return [
      for (final item in list)
        item is Map<String, dynamic>
            ? _decodeHtmlEntities(item['translatedText']?.toString() ?? '')
            : '',
    ];
  }
}

// ── Azure Translator ───────────────────────────────────────────────

class AzureTranslator extends _HttpTranslator {
  AzureTranslator(super.settings, {super.client, super.timeout});

  @override
  String get displayName => 'Azure 翻译';

  @override
  Future<List<String>> translate(
    List<String> texts, {
    String sourceLang = 'auto',
    String targetLang = 'zh',
  }) async {
    if (texts.isEmpty) return const [];
    var endpoint = settings.azureEndpoint.trim();
    if (endpoint.isEmpty) {
      endpoint = 'https://api.cognitive.microsofttranslator.com';
    }
    endpoint = endpoint.replaceAll(RegExp(r'/+$'), '');
    final query = <String, String>{
      'api-version': '3.0',
      'to': 'zh-Hans',
      if (sourceLang.isNotEmpty && sourceLang != 'auto') 'from': sourceLang,
    };
    final uri = Uri.parse('$endpoint/translate')
        .replace(queryParameters: query);
    final region = settings.azureRegion.trim();
    final response = await _send(
      (client) => client.post(
        uri,
        headers: {
          HttpHeaders.contentTypeHeader: 'application/json',
          'Ocp-Apim-Subscription-Key': settings.azureKey.trim(),
          if (region.isNotEmpty) 'Ocp-Apim-Subscription-Region': region,
        },
        body: jsonEncode([
          for (final text in texts) {'Text': text},
        ]),
      ),
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      _throwHttpError(response);
    }
    final decoded = jsonDecode(utf8.decode(response.bodyBytes));
    if (decoded is! List) {
      throw const TranslationException('Azure 翻译返回格式不正确');
    }
    final result = <String>[];
    for (final item in decoded) {
      final translations = item is Map<String, dynamic>
          ? item['translations']
          : null;
      final first = translations is List && translations.isNotEmpty
          ? translations.first
          : null;
      if (first is! Map<String, dynamic>) {
        throw const TranslationException('Azure 翻译返回内容缺少译文');
      }
      result.add(first['text']?.toString() ?? '');
    }
    return result;
  }
}

// ── 百度翻译 ───────────────────────────────────────────────────────

class BaiduTranslator extends _HttpTranslator {
  BaiduTranslator(super.settings, {super.client, super.timeout});

  @override
  String get displayName => '百度翻译';

  @override
  Future<List<String>> translate(
    List<String> texts, {
    String sourceLang = 'auto',
    String targetLang = 'zh',
  }) async {
    if (texts.isEmpty) return const [];
    // 百度批量接口用换行分隔多条文本；含换行的条目单独请求。
    final hasNewline = texts.any((t) => t.contains('\n'));
    if (hasNewline) {
      final result = <String>[];
      for (final text in texts) {
        result.addAll(
          await _request(
            [text],
            sourceLang: sourceLang,
            targetLang: targetLang,
          ),
        );
      }
      return result;
    }
    return _request(texts, sourceLang: sourceLang, targetLang: targetLang);
  }

  Future<List<String>> _request(
    List<String> texts, {
    required String sourceLang,
    required String targetLang,
  }) async {
    final q = texts.join('\n');
    final appId = settings.baiduAppId.trim();
    final secret = settings.baiduSecret.trim();
    final salt = DateTime.now().millisecondsSinceEpoch.toString();
    final sign = md5.convert(utf8.encode('$appId$q$salt$secret')).toString();
    final response = await _send(
      (client) => client.post(
        Uri.parse('https://fanyi-api.baidu.com/api/trans/vip/translate'),
        headers: {
          HttpHeaders.contentTypeHeader:
              'application/x-www-form-urlencoded; charset=utf-8',
        },
        body: {
          'q': q,
          'from': sourceLang.isEmpty ? 'auto' : sourceLang,
          'to': targetLang == 'zh-Hans' || targetLang == 'zh-CN'
              ? 'zh'
              : targetLang,
          'appid': appId,
          'salt': salt,
          'sign': sign,
        },
      ),
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      _throwHttpError(response);
    }
    final json = _jsonObject(response);
    final errorCode = json['error_code']?.toString();
    if (errorCode != null && errorCode != '0' && errorCode.isNotEmpty) {
      throw TranslationException(
        '百度翻译错误（$errorCode）：${json['error_msg'] ?? ''}',
      );
    }
    final list = json['trans_result'];
    if (list is! List) {
      throw const TranslationException('百度翻译返回格式不正确');
    }
    return [
      for (final item in list)
        item is Map<String, dynamic> ? (item['dst']?.toString() ?? '') : '',
    ];
  }
}

// ── 腾讯云 TMT ─────────────────────────────────────────────────────

class TencentTranslator extends _HttpTranslator {
  TencentTranslator(super.settings, {super.client, super.timeout});

  @override
  String get displayName => '腾讯云翻译';

  @override
  Future<List<String>> translate(
    List<String> texts, {
    String sourceLang = 'auto',
    String targetLang = 'zh',
  }) async {
    // 腾讯云单次请求只支持一段文本；并发 4 条显著缩短多段翻译的总耗时。
    return _mapConcurrently(
      texts,
      (text) => _translateOne(text, sourceLang: sourceLang),
    );
  }

  Future<String> _translateOne(
    String text, {
    required String sourceLang,
  }) async {
    final secretId = settings.tencentSecretId.trim();
    final secretKey = settings.tencentSecretKey.trim();
    final region = settings.tencentRegion.trim().isEmpty
        ? 'ap-guangzhou'
        : settings.tencentRegion.trim();
    const host = 'tmt.tencentcloudapi.com';
    const service = 'tmt';
    const contentType = 'application/json; charset=utf-8';
    const action = 'TextTranslate';
    const version = '2018-03-21';
    final timestamp = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final payload = jsonEncode({
      'SourceText': text,
      'Source': sourceLang.isEmpty ? 'auto' : sourceLang,
      'Target': 'zh',
      'ProjectId': 0,
    });
    final date = DateTime.fromMillisecondsSinceEpoch(
      timestamp * 1000,
      isUtc: true,
    );
    final dateStr =
        '${date.year.toString().padLeft(4, '0')}-'
        '${date.month.toString().padLeft(2, '0')}-'
        '${date.day.toString().padLeft(2, '0')}';
    final canonicalRequest =
        'POST\n/\n\n'
        'content-type:$contentType\n'
        'host:$host\n\n'
        'content-type;host\n'
        '${sha256.convert(utf8.encode(payload))}';
    final scope = '$dateStr/$service/tc3_request';
    final stringToSign =
        'TC3-HMAC-SHA256\n$timestamp\n$scope\n'
        '${sha256.convert(utf8.encode(canonicalRequest))}';
    List<int> hmacSha256(List<int> key, String data) =>
        Hmac(sha256, key).convert(utf8.encode(data)).bytes;
    final secretDate = hmacSha256(utf8.encode('TC3$secretKey'), dateStr);
    final secretService = hmacSha256(secretDate, service);
    final secretSigning = hmacSha256(secretService, 'tc3_request');
    final signature = Hmac(
      sha256,
      secretSigning,
    ).convert(utf8.encode(stringToSign)).toString();
    final authorization =
        'TC3-HMAC-SHA256 Credential=$secretId/$scope, '
        'SignedHeaders=content-type;host, Signature=$signature';

    final response = await _send(
      (client) => client.post(
        Uri.parse('https://$host'),
        headers: {
          HttpHeaders.contentTypeHeader: contentType,
          HttpHeaders.authorizationHeader: authorization,
          'X-TC-Action': action,
          'X-TC-Version': version,
          'X-TC-Timestamp': timestamp.toString(),
          'X-TC-Region': region,
        },
        body: payload,
      ),
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      _throwHttpError(response);
    }
    final json = _jsonObject(response);
    final resp = json['Response'];
    if (resp is! Map<String, dynamic>) {
      throw const TranslationException('腾讯云翻译返回格式不正确');
    }
    final error = resp['Error'];
    if (error is Map<String, dynamic>) {
      throw TranslationException(
        '腾讯云翻译失败：${error['Message'] ?? error['Code'] ?? '未知错误'}',
      );
    }
    return resp['TargetText']?.toString() ?? '';
  }
}

// ── 阿里云机器翻译 ─────────────────────────────────────────────────

class AliyunTranslator extends _HttpTranslator {
  AliyunTranslator(super.settings, {super.client, super.timeout});

  @override
  String get displayName => '阿里云翻译';

  @override
  Future<List<String>> translate(
    List<String> texts, {
    String sourceLang = 'auto',
    String targetLang = 'zh',
  }) async {
    return _mapConcurrently(
      texts,
      (text) => _translateOne(text, sourceLang: sourceLang),
    );
  }

  Future<String> _translateOne(
    String text, {
    required String sourceLang,
  }) async {
    final region = settings.aliyunRegion.trim().isEmpty
        ? 'cn-hangzhou'
        : settings.aliyunRegion.trim();
    final host = 'mt.$region.aliyuncs.com';
    final now = DateTime.now().toUtc();
    String two(int v) => v.toString().padLeft(2, '0');
    final timestamp =
        '${now.year.toString().padLeft(4, '0')}-${two(now.month)}-${two(now.day)}'
        'T${two(now.hour)}:${two(now.minute)}:${two(now.second)}Z';
    final params = <String, String>{
      'AccessKeyId': settings.aliyunAccessKeyId.trim(),
      'Action': 'TranslateGeneral',
      'Format': 'JSON',
      'FormatType': 'text',
      'Scene': 'general',
      'SignatureMethod': 'HMAC-SHA1',
      'SignatureNonce':
          '${DateTime.now().microsecondsSinceEpoch}-${Random().nextInt(1 << 30)}',
      'SignatureVersion': '1.0',
      'SourceLanguage': sourceLang.isEmpty ? 'auto' : sourceLang,
      'SourceText': text,
      'TargetLanguage': 'zh',
      'Timestamp': timestamp,
      'Version': '2018-10-29',
    };
    final canonical = params.keys.toList()..sort();
    final canonicalQuery = canonical
        .map(
          (key) =>
              '${_percentEncode(key)}=${_percentEncode(params[key] ?? '')}',
        )
        .join('&');
    final stringToSign =
        'GET&${_percentEncode('/')}&${_percentEncode(canonicalQuery)}';
    final signature = base64Encode(
      Hmac(
        sha1,
        utf8.encode('${settings.aliyunAccessKeySecret.trim()}&'),
      ).convert(utf8.encode(stringToSign)).bytes,
    );
    final signedQuery =
        '$canonicalQuery&Signature=${_percentEncode(signature)}';
    final response = await _send(
      (client) => client.get(Uri.parse('https://$host/?$signedQuery')),
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      _throwHttpError(response);
    }
    final json = _jsonObject(response);
    final code = json['Code']?.toString();
    if (code != null && code != '200') {
      throw TranslationException('阿里云翻译失败：${json['Message'] ?? code}');
    }
    final data = json['Data'];
    if (data is! Map<String, dynamic>) {
      throw const TranslationException('阿里云翻译返回格式不正确');
    }
    return data['Translated']?.toString() ?? '';
  }
}

// ── 有道智云 ───────────────────────────────────────────────────────

class YoudaoTranslator extends _HttpTranslator {
  YoudaoTranslator(super.settings, {super.client, super.timeout});

  @override
  String get displayName => '有道翻译';

  @override
  Future<List<String>> translate(
    List<String> texts, {
    String sourceLang = 'auto',
    String targetLang = 'zh',
  }) async {
    return _mapConcurrently(
      texts,
      (text) => _translateOne(text, sourceLang: sourceLang),
    );
  }

  Future<String> _translateOne(
    String text, {
    required String sourceLang,
  }) async {
    final appKey = settings.youdaoAppKey.trim();
    final appSecret = settings.youdaoAppSecret.trim();
    final salt = DateTime.now().millisecondsSinceEpoch.toString();
    final curtime = (DateTime.now().millisecondsSinceEpoch ~/ 1000).toString();
    final input = _youdaoTruncate(text);
    final sign = sha256
        .convert(utf8.encode('$appKey$input$salt$curtime$appSecret'))
        .toString();
    final response = await _send(
      (client) => client.post(
        Uri.parse('https://openapi.youdao.com/api'),
        headers: {
          HttpHeaders.contentTypeHeader:
              'application/x-www-form-urlencoded; charset=utf-8',
        },
        body: {
          'q': text,
          'from': sourceLang.isEmpty ? 'auto' : sourceLang,
          'to': 'zh-CHS',
          'appKey': appKey,
          'salt': salt,
          'sign': sign,
          'signType': 'v3',
          'curtime': curtime,
        },
      ),
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      _throwHttpError(response);
    }
    final json = _jsonObject(response);
    final errorCode = json['errorCode']?.toString();
    if (errorCode != null && errorCode != '0') {
      throw TranslationException('有道翻译失败（错误码 $errorCode）');
    }
    final list = json['translation'];
    if (list is! List) {
      throw const TranslationException('有道翻译返回格式不正确');
    }
    return list.map((e) => e.toString()).join('\n');
  }

  static String _youdaoTruncate(String text) {
    if (text.length <= 20) return text;
    return '${text.substring(0, 10)}${text.length}${text.substring(text.length - 10)}';
  }
}

// ── OpenAI 兼容接口 ────────────────────────────────────────────────

class OpenAiCompatibleTranslator extends _HttpTranslator {
  OpenAiCompatibleTranslator(super.settings, {super.client, super.timeout});

  @override
  String get displayName => 'OpenAI 兼容接口';

  @override
  Future<List<String>> translate(
    List<String> texts, {
    String sourceLang = 'auto',
    String targetLang = 'zh',
  }) async {
    if (texts.isEmpty) return const [];
    try {
      final batch = await _requestBatch(texts);
      if (batch.length == texts.length) return batch;
    } catch (_) {
      // 批量解析失败时退化为逐条请求，保证结果可恢复。
    }
    // 批量失败时并发 4 条逐条兜底，不再串行排队。
    return _mapConcurrently(texts, (text) async {
      final single = await _requestBatch([text]);
      if (single.length != 1) {
        throw const TranslationException('OpenAI 兼容接口返回结果数量不正确');
      }
      return single.single;
    });
  }

  Uri get _endpoint {
    var base = settings.openaiBaseUrl.trim();
    if (base.isEmpty) base = 'https://api.openai.com/v1';
    base = base.replaceAll(RegExp(r'/+$'), '');
    if (!base.endsWith('/chat/completions')) base = '$base/chat/completions';
    return Uri.parse(base);
  }

  Future<List<String>> _requestBatch(List<String> texts) async {
    final user = jsonEncode({'texts': texts});
    final response = await _send(
      (client) => client.post(
        _endpoint,
        headers: {
          HttpHeaders.contentTypeHeader: 'application/json',
          HttpHeaders.authorizationHeader:
              'Bearer ${settings.openaiApiKey.trim()}',
        },
        body: jsonEncode({
          'model': settings.openaiModel.trim(),
          'temperature': 0,
          'messages': [
            {
              'role': 'system',
              'content':
                  'You are a professional translator. Translate every string in the '
                  'input JSON array into Simplified Chinese. Keep Markdown syntax, '
                  'code blocks, inline code, URLs, proper nouns and placeholder '
                  'tokens like INKP0X unchanged. Return only a JSON array of '
                  'translated strings with the same length and order.',
            },
            {'role': 'user', 'content': user},
          ],
        }),
      ),
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      _throwHttpError(response);
    }
    final json = _jsonObject(response);
    final choices = json['choices'];
    if (choices is! List || choices.isEmpty) {
      throw const TranslationException('OpenAI 兼容接口返回内容为空');
    }
    final first = choices.first;
    final message = first is Map<String, dynamic> ? first['message'] : null;
    final content = message is Map<String, dynamic>
        ? message['content']?.toString() ?? ''
        : '';
    final parsed = _parseStringArray(content);
    if (parsed == null) {
      throw const TranslationException('OpenAI 兼容接口未返回 JSON 字符串数组');
    }
    return parsed;
  }

  static List<String>? _parseStringArray(String raw) {
    var text = raw.trim();
    if (text.startsWith('```')) {
      text = text.replaceFirst(RegExp(r'^```[a-zA-Z]*\s*'), '');
      text = text.replaceFirst(RegExp(r'\s*```$'), '');
    }
    final start = text.indexOf('[');
    final end = text.lastIndexOf(']');
    if (start < 0 || end <= start) return null;
    try {
      final decoded = jsonDecode(text.substring(start, end + 1));
      if (decoded is List && decoded.every((e) => e is String)) {
        return decoded.cast<String>();
      }
    } catch (_) {}
    return null;
  }
}

// ── LibreTranslate ─────────────────────────────────────────────────

class LibreTranslateTranslator extends _HttpTranslator {
  LibreTranslateTranslator(super.settings, {super.client, super.timeout});

  @override
  String get displayName => 'LibreTranslate';

  @override
  Future<List<String>> translate(
    List<String> texts, {
    String sourceLang = 'auto',
    String targetLang = 'zh',
  }) async {
    return _mapConcurrently(
      texts,
      (text) => _translateOne(text, sourceLang: sourceLang),
    );
  }

  Future<String> _translateOne(
    String text, {
    required String sourceLang,
  }) async {
    var base = settings.libreUrl.trim();
    base = base.replaceAll(RegExp(r'/+$'), '');
    if (!base.endsWith('/translate')) base = '$base/translate';
    final apiKey = settings.libreApiKey.trim();
    final response = await _send(
      (client) => client.post(
        Uri.parse(base),
        headers: {HttpHeaders.contentTypeHeader: 'application/json'},
        body: jsonEncode({
          'q': text,
          'source': sourceLang.isEmpty ? 'auto' : sourceLang,
          'target': 'zh',
          'format': 'text',
          if (apiKey.isNotEmpty) 'api_key': apiKey,
        }),
      ),
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      _throwHttpError(response);
    }
    final json = _jsonObject(response);
    final translated = json['translatedText'];
    if (translated == null) {
      throw TranslationException(
        'LibreTranslate 返回格式不正确：${json['error'] ?? '缺少 translatedText'}',
      );
    }
    return translated.toString();
  }
}

String _decodeHtmlEntities(String input) {
  if (!input.contains('&')) return input;
  return input
      .replaceAll('&quot;', '"')
      .replaceAll('&#39;', "'")
      .replaceAll('&#x27;', "'")
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&amp;', '&')
      .replaceAllMapped(RegExp(r'&#(\d+);'), (m) {
        final code = int.tryParse(m.group(1) ?? '');
        return code == null ? m.group(0)! : String.fromCharCode(code);
      })
      .replaceAllMapped(RegExp(r'&#x([0-9a-fA-F]+);'), (m) {
        final code = int.tryParse(m.group(1) ?? '', radix: 16);
        return code == null ? m.group(0)! : String.fromCharCode(code);
      });
}

String _percentEncode(String value) {
  const unreserved =
      'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.~';
  final bytes = utf8.encode(value);
  final buffer = StringBuffer();
  for (final byte in bytes) {
    final char = String.fromCharCode(byte);
    if (unreserved.contains(char)) {
      buffer.write(char);
    } else {
      buffer.write('%${byte.toRadixString(16).padLeft(2, '0').toUpperCase()}');
    }
  }
  return buffer.toString();
}
