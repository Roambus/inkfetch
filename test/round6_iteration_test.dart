import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:inkfetch/core/translate/api_translators.dart';
import 'package:inkfetch/core/translate/translation_settings.dart';

http.Response _myMemoryOk(String translated) => http.Response(
  jsonEncode({
    'responseStatus': 200,
    'responseData': {'translatedText': translated},
  }),
  200,
  headers: {'content-type': 'application/json; charset=utf-8'},
);

void main() {
  test('首选线路明确失败后同一引擎后续批次跳过首选，直接走备用线路', () async {
    var googleCalls = 0;
    var myMemoryCalls = 0;
    final client = MockClient((request) async {
      if (request.url.host == 'clients5.google.com') {
        googleCalls++;
        return http.Response('busy', 503);
      }
      if (request.url.host == 'api.mymemory.translated.net') {
        myMemoryCalls++;
        return _myMemoryOk('译:${request.url.queryParameters['q']}');
      }
      return http.Response('unexpected', 500);
    });
    final translator = PublicWebTranslator(
      TranslationSettings(provider: TranslationProvider.publicWeb),
      client: client,
      timeout: const Duration(seconds: 10),
    );

    final first = await translator.translate(
      ['First batch paragraph.'],
      sourceLang: 'en',
      targetLang: 'zh',
    );
    expect(first, ['译:First batch paragraph.']);
    expect(googleCalls, 1);
    expect(myMemoryCalls, 1);

    final watch = Stopwatch()..start();
    final second = await translator.translate(
      ['Second batch paragraph.'],
      sourceLang: 'en',
      targetLang: 'zh',
    );
    watch.stop();
    expect(second, ['译:Second batch paragraph.']);
    // 冷却期内不再发必然失败的 Google 请求，也不再等 1.5 秒对冲定时器。
    expect(googleCalls, 1);
    expect(myMemoryCalls, 2);
    expect(watch.elapsedMilliseconds, lessThan(1000));
    await translator.dispose();
  });

  test('长段落切出的 MyMemory 多段译文并发请求，不再逐段串行等待', () async {
    var active = 0;
    var maxActive = 0;
    var myMemoryCalls = 0;
    final client = MockClient((request) async {
      if (request.url.host == 'clients5.google.com') {
        return http.Response('busy', 503);
      }
      if (request.url.host == 'api.mymemory.translated.net') {
        myMemoryCalls++;
        active++;
        if (active > maxActive) maxActive = active;
        await Future<void>.delayed(const Duration(milliseconds: 280));
        active--;
        return _myMemoryOk('译${request.url.queryParameters['q']!.length}');
      }
      return http.Response('unexpected', 500);
    });
    final translator = PublicWebTranslator(
      TranslationSettings(provider: TranslationProvider.publicWeb),
      client: client,
      timeout: const Duration(seconds: 10),
    );

    // 约 1300 字符、含句号分隔，按 450 字符切成 3 段。
    final paragraph = List.generate(
      6,
      (i) => 'Sentence $i. ${'word ' * 40}',
    ).join();
    final watch = Stopwatch()..start();
    final out = await translator.translate(
      [paragraph],
      sourceLang: 'en',
      targetLang: 'zh',
    );
    watch.stop();

    expect(out, hasLength(1));
    expect(myMemoryCalls, greaterThanOrEqualTo(3));
    expect(maxActive, greaterThanOrEqualTo(2));
    expect(maxActive, lessThanOrEqualTo(4));
    // 3 段各 280ms：并发约 300–700ms；旧串行实现要 840ms 以上。
    expect(watch.elapsedMilliseconds, lessThan(850));
    expect(out.first, contains('译'));
    await translator.dispose();
  });

  test('MyMemory 额度耗尽时自动切搜狗公共接口，并复用会话与跳过失效线路', () async {
    var googleCalls = 0;
    var myMemoryCalls = 0;
    var sogouPageCalls = 0;
    var sogouTranslateCalls = 0;
    Map<String, dynamic>? lastSogouBody;
    String? lastCookie;
    final client = MockClient((request) async {
      if (request.url.host == 'clients5.google.com') {
        googleCalls++;
        return http.Response('busy', 503);
      }
      if (request.url.host == 'api.mymemory.translated.net') {
        myMemoryCalls++;
        return http.Response('quota exceeded', 429);
      }
      if (request.url.host == 'fanyi.sogou.com' &&
          request.method == 'GET' &&
          request.url.path == '/') {
        sogouPageCalls++;
        return http.Response(
          '<html>"secretCode":109984457,"uuid":"uuid-test-1"</html>',
          200,
          headers: {
            'content-type': 'text/html; charset=utf-8',
            'set-cookie': 'SUV=sogou-cookie-1; Path=/',
          },
        );
      }
      if (request.url.host == 'fanyi.sogou.com' &&
          request.method == 'POST' &&
          request.url.path == '/api/transpc/text/result') {
        sogouTranslateCalls++;
        lastCookie = request.headers['cookie'];
        lastSogouBody = jsonDecode(request.body) as Map<String, dynamic>;
        return http.Response(
          jsonEncode({
            'status': 0,
            'data': {
              'translate': {'errorCode': '0', 'dit': '搜狗译文'},
            },
          }),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }
      return http.Response('unexpected', 500);
    });
    final translator = PublicWebTranslator(
      TranslationSettings(provider: TranslationProvider.publicWeb),
      client: client,
      timeout: const Duration(seconds: 5),
    );

    final first = await translator.translate(
      ['Hello paragraph.'],
      sourceLang: 'en',
      targetLang: 'zh',
    );
    expect(first, ['搜狗译文']);
    expect(googleCalls, 1);
    expect(myMemoryCalls, 1);
    expect(sogouPageCalls, 1);
    expect(sogouTranslateCalls, 1);
    expect(lastCookie, contains('SUV=sogou-cookie-1'));
    expect(lastSogouBody?['from'], 'en');
    expect(lastSogouBody?['to'], 'zh-CHS');
    expect(lastSogouBody?['uuid'], 'uuid-test-1');
    final expectedSign = md5
        .convert(utf8.encode('enzh-CHSHello paragraph.109984457'))
        .toString();
    expect(lastSogouBody?['s'], expectedSign);

    // 同一引擎后续批次：冷却期不再打 Google，MyMemory 已标记耗尽，
    // 搜狗会话（页面 secretCode / Cookie）复用，只多一次翻译请求。
    final second = await translator.translate(
      ['Second paragraph.'],
      sourceLang: 'en',
      targetLang: 'zh',
    );
    expect(second, ['搜狗译文']);
    expect(googleCalls, 1);
    expect(myMemoryCalls, 1);
    expect(sogouPageCalls, 1);
    expect(sogouTranslateCalls, 2);
    await translator.dispose();
  });

  test('搜狗会话验证失效（s10）时刷新一次页面参数并重试', () async {
    var sogouPageCalls = 0;
    var sogouTranslateCalls = 0;
    final uuids = <String?>[];
    final signs = <String?>[];
    final client = MockClient((request) async {
      if (request.url.host == 'clients5.google.com') {
        return http.Response('busy', 503);
      }
      if (request.url.host == 'api.mymemory.translated.net') {
        return http.Response('quota exceeded', 429);
      }
      if (request.url.host == 'fanyi.sogou.com' &&
          request.method == 'GET' &&
          request.url.path == '/') {
        sogouPageCalls++;
        return http.Response(
          '<html>"secretCode":$sogouPageCalls,"uuid":"uuid-$sogouPageCalls"'
          '</html>',
          200,
          headers: {
            'content-type': 'text/html; charset=utf-8',
            'set-cookie': 'SUV=cookie-$sogouPageCalls; Path=/',
          },
        );
      }
      if (request.url.host == 'fanyi.sogou.com' &&
          request.method == 'POST' &&
          request.url.path == '/api/transpc/text/result') {
        sogouTranslateCalls++;
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        uuids.add(body['uuid'] as String?);
        signs.add(body['s'] as String?);
        if (sogouTranslateCalls == 1) {
          return http.Response(
            jsonEncode({
              'status': 0,
              'data': {
                'translate': {'errorCode': 's10', 'dit': ''},
              },
            }),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }
        return http.Response(
          jsonEncode({
            'status': 0,
            'data': {
              'translate': {'errorCode': '0', 'dit': '重试成功'},
            },
          }),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }
      return http.Response('unexpected', 500);
    });
    final translator = PublicWebTranslator(
      TranslationSettings(provider: TranslationProvider.publicWeb),
      client: client,
      timeout: const Duration(seconds: 5),
    );
    final out = await translator.translate(
      ['Retry me.'],
      sourceLang: 'en',
      targetLang: 'zh',
    );
    expect(out, ['重试成功']);
    expect(sogouPageCalls, 2);
    expect(sogouTranslateCalls, 2);
    expect(uuids, ['uuid-1', 'uuid-2']);
    expect(signs[1], md5.convert(utf8.encode('enzh-CHSRetry me.2')).toString());
    await translator.dispose();
  });

  test('搜狗请求遇到瞬时连接中断时自动重试一次，不中断整批翻译', () async {
    var sogouPageCalls = 0;
    var sogouTranslateCalls = 0;
    String? connectionHeader;
    final client = MockClient((request) async {
      if (request.url.host == 'clients5.google.com') {
        return http.Response('busy', 503);
      }
      if (request.url.host == 'api.mymemory.translated.net') {
        return http.Response('quota exceeded', 429);
      }
      if (request.url.host == 'fanyi.sogou.com' && request.method == 'GET') {
        sogouPageCalls++;
        return http.Response(
          '<html>"secretCode":7,"uuid":"uuid-retry"</html>',
          200,
          headers: {
            'content-type': 'text/html; charset=utf-8',
            'set-cookie': 'SUV=cookie-retry; Path=/',
          },
        );
      }
      if (request.url.host == 'fanyi.sogou.com' && request.method == 'POST') {
        sogouTranslateCalls++;
        connectionHeader = request.headers['connection'];
        if (sogouTranslateCalls == 1) {
          throw http.ClientException(
            'Software caused connection abort',
            request.url,
          );
        }
        return http.Response(
          jsonEncode({
            'status': 0,
            'data': {
              'translate': {'errorCode': '0', 'dit': '瞬时重试成功'},
            },
          }),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }
      return http.Response('unexpected', 500);
    });
    final translator = PublicWebTranslator(
      TranslationSettings(provider: TranslationProvider.publicWeb),
      client: client,
      timeout: const Duration(seconds: 5),
    );

    final out = await translator.translate(
      ['Transient failure.'],
      sourceLang: 'en',
      targetLang: 'zh',
    );

    expect(out, ['瞬时重试成功']);
    expect(sogouPageCalls, 1);
    expect(sogouTranslateCalls, 2);
    expect(connectionHeader?.toLowerCase(), 'close');
    await translator.dispose();
  });
}
