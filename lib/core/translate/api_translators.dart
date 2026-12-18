import 'dart:async';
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
  Duration timeout = const Duration(seconds: 25),
}) {
  final source = provider ?? settings.provider;
  return switch (source) {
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

abstract class _HttpTranslator implements TranslationEngine {
  final TranslationSettings settings;
  final http.Client? _injectedClient;
  final Duration? timeout;
  http.Client? _ownedClient;

  _HttpTranslator(this.settings, {http.Client? client, this.timeout})
    : _injectedClient = client;

  http.Client get _client =>
      _injectedClient ?? (_ownedClient ??= http.Client());

  @override
  Future<void> dispose() async {
    _ownedClient?.close();
    _ownedClient = null;
  }

  /// 发送请求并带有限重试：超时、连接抖动、429 限流、502/503/504 都会
  /// 按指数退避重试（遵守 Retry-After，最长等 5 秒），最多 3 次尝试。
  Future<http.Response> _send(
    Future<http.Response> Function(http.Client client) call,
  ) async {
    const maxAttempts = 3;
    for (var attempt = 0; attempt < maxAttempts; attempt++) {
      try {
        final response = await call(_client)
            .timeout(timeout ?? const Duration(seconds: 25));
        final status = response.statusCode;
        final retryable =
            status == 429 || status == 502 || status == 503 || status == 504;
        if (retryable && attempt < maxAttempts - 1) {
          await Future<void>.delayed(
            _retryDelay(response.headers['retry-after'], attempt),
          );
          continue;
        }
        return response;
      } on TimeoutException {
        if (attempt < maxAttempts - 1) {
          await Future<void>.delayed(_backoff(attempt));
          continue;
        }
        throw const TranslationException('翻译服务请求超时，请检查网络或稍后重试');
      } on SocketException {
        if (attempt < maxAttempts - 1) {
          await Future<void>.delayed(_backoff(attempt));
          continue;
        }
        throw const TranslationException('无法连接翻译服务，请检查网络或服务地址');
      } on http.ClientException catch (error) {
        if (attempt < maxAttempts - 1) {
          await Future<void>.delayed(_backoff(attempt));
          continue;
        }
        throw TranslationException('翻译服务连接失败：${error.message}');
      } catch (error) {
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
    final result = <String>[];
    for (final text in texts) {
      result.add(await _translateOne(text, sourceLang: sourceLang));
    }
    return result;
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
    final result = <String>[];
    for (final text in texts) {
      result.add(await _translateOne(text, sourceLang: sourceLang));
    }
    return result;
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
    final result = <String>[];
    for (final text in texts) {
      result.add(await _translateOne(text, sourceLang: sourceLang));
    }
    return result;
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
    final result = <String>[];
    for (final text in texts) {
      final single = await _requestBatch([text]);
      if (single.length != 1) {
        throw const TranslationException('OpenAI 兼容接口返回结果数量不正确');
      }
      result.add(single.single);
    }
    return result;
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
    final result = <String>[];
    for (final text in texts) {
      result.add(await _translateOne(text, sourceLang: sourceLang));
    }
    return result;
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
