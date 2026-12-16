import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:inkfetch/core/translate/api_translators.dart';
import 'package:inkfetch/core/translate/translation_engine.dart';
import 'package:inkfetch/core/translate/translation_settings.dart';

http.Response _json(Object data, [int status = 200]) => http.Response.bytes(
  utf8.encode(jsonEncode(data)),
  status,
  headers: {'content-type': 'application/json; charset=utf-8'},
);

String? _header(http.BaseRequest request, String name) {
  for (final entry in request.headers.entries) {
    if (entry.key.toLowerCase() == name.toLowerCase()) return entry.value;
  }
  return null;
}

void main() {
  test('DeepL 使用 Free 端点、鉴权头和批量文本', () async {
    late http.Request captured;
    final client = MockClient((request) async {
      captured = request;
      return _json({
        'translations': [
          {'text': '你好'},
          {'text': '世界'},
        ],
      });
    });
    final engine = createApiEngine(
      TranslationSettings(
        provider: TranslationProvider.deepl,
        deeplKey: 'abc:fx',
      ),
      client: client,
    );
    final result = await engine.translate(['Hello', 'World'], sourceLang: 'en');
    expect(result, ['你好', '世界']);
    expect(
      captured.url.toString(),
      'https://api-free.deepl.com/v2/translate',
    );
    expect(_header(captured, 'authorization'), 'DeepL-Auth-Key abc:fx');
    final body = jsonDecode(captured.body) as Map<String, dynamic>;
    expect(body['text'], ['Hello', 'World']);
    expect(body['target_lang'], 'ZH');
    expect(body['source_lang'], 'EN');
  });

  test('Google v2 带 key 查询、数组 q 并解码 HTML 实体', () async {
    late http.Request captured;
    final client = MockClient((request) async {
      captured = request;
      return _json({
        'data': {
          'translations': [
            {'translatedText': 'Hello &amp; world'},
            {'translatedText': '&#20320;&#22909;'},
          ],
        },
      });
    });
    final engine = GoogleTranslator(
      TranslationSettings(
        provider: TranslationProvider.google,
        googleKey: 'g-key',
      ),
      client: client,
    );
    final result = await engine.translate(['Hello', 'World']);
    expect(result, ['Hello & world', '你好']);
    expect(captured.url.host, 'translation.googleapis.com');
    expect(captured.url.queryParameters['key'], 'g-key');
    final body = jsonDecode(captured.body) as Map<String, dynamic>;
    expect(body['q'], ['Hello', 'World']);
    expect(body['target'], 'zh-CN');
    expect(body['format'], 'text');
  });

  test('Azure Translator 使用 Key/Region 头和 Text 数组', () async {
    late http.Request captured;
    final client = MockClient((request) async {
      captured = request;
      return _json([
        {
          'translations': [
            {'text': '你好', 'to': 'zh-Hans'},
          ],
        },
      ]);
    });
    final engine = AzureTranslator(
      TranslationSettings(
        provider: TranslationProvider.azure,
        azureKey: 'az-key',
        azureRegion: 'eastasia',
        azureEndpoint: 'https://example.cognitive.microsoft.com/',
      ),
      client: client,
    );
    final result = await engine.translate(['Hello']);
    expect(result, ['你好']);
    expect(captured.url.host, 'example.cognitive.microsoft.com');
    expect(captured.url.path, '/translate');
    expect(captured.url.queryParameters['api-version'], '3.0');
    expect(captured.url.queryParameters['to'], 'zh-Hans');
    expect(_header(captured, 'Ocp-Apim-Subscription-Key'), 'az-key');
    expect(_header(captured, 'Ocp-Apim-Subscription-Region'), 'eastasia');
    expect(jsonDecode(captured.body), [
      {'Text': 'Hello'},
    ]);
  });

  test('百度翻译按官方规则生成 MD5 签名并批量换行请求', () async {
    late http.Request captured;
    final client = MockClient((request) async {
      captured = request;
      return _json({
        'from': 'en',
        'to': 'zh',
        'trans_result': [
          {'src': 'Hello', 'dst': '你好'},
          {'src': 'World', 'dst': '世界'},
        ],
      });
    });
    final engine = BaiduTranslator(
      TranslationSettings(
        provider: TranslationProvider.baidu,
        baiduAppId: 'appid',
        baiduSecret: 'secret',
      ),
      client: client,
    );
    final result = await engine.translate(['Hello', 'World']);
    expect(result, ['你好', '世界']);
    final form = Uri.splitQueryString(captured.body);
    expect(form['q'], 'Hello\nWorld');
    expect(form['from'], 'auto');
    expect(form['to'], 'zh');
    expect(form['appid'], 'appid');
    expect(
      form['sign'],
      md5.convert(utf8.encode('appidHello\nWorld${form['salt']}secret'))
          .toString(),
    );
  });

  test('有道智云按 v3 规则生成 SHA-256 签名', () async {
    late http.Request captured;
    final client = MockClient((request) async {
      captured = request;
      return _json({
        'errorCode': '0',
        'translation': ['你好'],
      });
    });
    final engine = YoudaoTranslator(
      TranslationSettings(
        provider: TranslationProvider.youdao,
        youdaoAppKey: 'yk',
        youdaoAppSecret: 'ys',
      ),
      client: client,
    );
    final result = await engine.translate(['Hello world']);
    expect(result, ['你好']);
    final form = Uri.splitQueryString(captured.body);
    expect(form['q'], 'Hello world');
    expect(form['to'], 'zh-CHS');
    expect(form['signType'], 'v3');
    expect(
      form['sign'],
      sha256
          .convert(
            utf8.encode(
              'ykHello world${form['salt']}${form['curtime']}ys',
            ),
          )
          .toString(),
    );
  });

  test('腾讯云 TMT 使用 TC3-HMAC-SHA256 鉴权并解析 TargetText', () async {
    late http.Request captured;
    final client = MockClient((request) async {
      captured = request;
      return _json({
        'Response': {'TargetText': '你好', 'RequestId': 'req-1'},
      });
    });
    final engine = TencentTranslator(
      TranslationSettings(
        provider: TranslationProvider.tencent,
        tencentSecretId: 'sid',
        tencentSecretKey: 'skey',
        tencentRegion: 'ap-guangzhou',
      ),
      client: client,
    );
    final result = await engine.translate(['Hello']);
    expect(result, ['你好']);
    expect(captured.url.host, 'tmt.tencentcloudapi.com');
    expect(_header(captured, 'X-TC-Action'), 'TextTranslate');
    expect(_header(captured, 'X-TC-Version'), '2018-03-21');
    expect(_header(captured, 'X-TC-Region'), 'ap-guangzhou');
    final auth = _header(captured, 'Authorization') ?? '';
    expect(auth, startsWith('TC3-HMAC-SHA256 Credential=sid/'));
    expect(auth, contains('SignedHeaders=content-type;host'));
    expect(auth, contains('Signature='));
    final body = jsonDecode(captured.body) as Map<String, dynamic>;
    expect(body['SourceText'], 'Hello');
    expect(body['Target'], 'zh');
  });

  test('阿里云机器翻译带 RPC 签名并解析 Data.Translated', () async {
    late http.Request captured;
    final client = MockClient((request) async {
      captured = request;
      return _json({
        'Code': '200',
        'Data': {'Translated': '你好'},
      });
    });
    final engine = AliyunTranslator(
      TranslationSettings(
        provider: TranslationProvider.aliyun,
        aliyunAccessKeyId: 'ak',
        aliyunAccessKeySecret: 'as',
        aliyunRegion: 'cn-hangzhou',
      ),
      client: client,
    );
    final result = await engine.translate(['Hello']);
    expect(result, ['你好']);
    expect(captured.url.host, 'mt.cn-hangzhou.aliyuncs.com');
    expect(captured.url.queryParameters['Action'], 'TranslateGeneral');
    expect(captured.url.queryParameters['Version'], '2018-10-29');
    expect(captured.url.queryParameters['SourceText'], 'Hello');
    expect(captured.url.queryParameters['TargetLanguage'], 'zh');
    expect(captured.url.queryParameters['Signature'], isNotEmpty);
    expect(
      captured.url.queryParameters['SignatureMethod'],
      'HMAC-SHA1',
    );
  });

  test('OpenAI 兼容接口提交 JSON 数组并解析译文数组', () async {
    late http.Request captured;
    final client = MockClient((request) async {
      captured = request;
      return _json({
        'choices': [
          {
            'message': {
              'content':
                  '```json\n["你好", "世界"]\n```',
            },
          },
        ],
      });
    });
    final engine = OpenAiCompatibleTranslator(
      TranslationSettings(
        provider: TranslationProvider.openai,
        openaiBaseUrl: 'https://api.example.com/v1/',
        openaiApiKey: 'ok',
        openaiModel: 'demo-model',
      ),
      client: client,
    );
    final result = await engine.translate(['Hello', 'World']);
    expect(result, ['你好', '世界']);
    expect(captured.url.toString(), 'https://api.example.com/v1/chat/completions');
    expect(_header(captured, 'authorization'), 'Bearer ok');
    final body = jsonDecode(captured.body) as Map<String, dynamic>;
    expect(body['model'], 'demo-model');
    expect(body['temperature'], 0);
    final user = (body['messages'] as List).last as Map<String, dynamic>;
    expect(jsonDecode(user['content'] as String), {
      'texts': ['Hello', 'World'],
    });
  });

  test('LibreTranslate 使用服务地址、可选 api_key 并解析译文', () async {
    late http.Request captured;
    final client = MockClient((request) async {
      captured = request;
      return _json({'translatedText': '你好'});
    });
    final engine = LibreTranslateTranslator(
      TranslationSettings(
        provider: TranslationProvider.libretranslate,
        libreUrl: 'https://lt.example.com/',
        libreApiKey: 'lt-key',
      ),
      client: client,
    );
    final result = await engine.translate(['Hello']);
    expect(result, ['你好']);
    expect(captured.url.toString(), 'https://lt.example.com/translate');
    final body = jsonDecode(captured.body) as Map<String, dynamic>;
    expect(body['q'], 'Hello');
    expect(body['target'], 'zh');
    expect(body['api_key'], 'lt-key');
  });

  test('HTTP 401/429 映射为可读错误', () async {
    final unauthorized = GoogleTranslator(
      TranslationSettings(provider: TranslationProvider.google, googleKey: 'k'),
      client: MockClient((request) async => _json({'error': 'bad key'}, 401)),
    );
    await expectLater(
      unauthorized.translate(['Hello']),
      throwsA(
        isA<TranslationException>().having(
          (e) => e.message,
          'message',
          contains('鉴权失败'),
        ),
      ),
    );
    final limited = GoogleTranslator(
      TranslationSettings(provider: TranslationProvider.google, googleKey: 'k'),
      client: MockClient((request) async => _json({'error': 'quota'}, 429)),
    );
    await expectLater(
      limited.translate(['Hello']),
      throwsA(
        isA<TranslationException>().having(
          (e) => e.message,
          'message',
          contains('限流'),
        ),
      ),
    );
  });
}
