import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:inkfetch/core/github_api.dart';
import 'package:inkfetch/core/kv_store.dart';
import 'package:inkfetch/core/translate/api_translators.dart';
import 'package:inkfetch/core/translate/translation_service.dart';
import 'package:inkfetch/core/translate/translation_settings.dart';
import 'package:inkfetch/state/translation_controller.dart';

class _MemoryStore implements KeyValueStore {
  final Map<String, String> values = {};

  @override
  Future<void> clear() async => values.clear();

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<Map<String, String>> readAll({String? prefix}) async => {
    for (final entry in values.entries)
      if (prefix == null || entry.key.startsWith(prefix))
        entry.key: entry.value,
  };

  @override
  Future<void> remove(String key) async => values.remove(key);

  @override
  Future<void> write(String key, String value) async => values[key] = value;
}

class _CountingTranslationService extends TranslationService {
  _CountingTranslationService({super.store});

  int calls = 0;
  Completer<void>? gate;

  @override
  Future<String> translatePlainText({
    required String text,
    required TranslationSettings settings,
    String sourceLang = 'auto',
    String targetLang = 'en',
    Duration timeout = const Duration(seconds: 10),
    int maxAttempts = 3,
  }) async {
    calls++;
    if (gate != null) await gate!.future;
    return 'Help me find an open source video downloader';
  }
}

void main() {
  test('降级 MyMemory 时按中文内容使用 zh-CN|en，且单次尝试不重试首选线路', () async {
    var googleCalls = 0;
    String? langpair;
    final client = MockClient((request) async {
      if (request.url.host == 'clients5.google.com') {
        googleCalls++;
        return http.Response('busy', 503);
      }
      if (request.url.host == 'api.mymemory.translated.net') {
        langpair = request.url.queryParameters['langpair'];
        return http.Response(
          jsonEncode({
            'responseStatus': 200,
            'responseData': {'translatedText': 'Find a video downloader'},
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
      timeout: const Duration(seconds: 2),
      maxAttempts: 1,
    );
    final out = await translator.translate(
      ['帮我找能下载视频的开源工具'],
      sourceLang: 'auto',
      targetLang: 'en',
    );
    expect(out, ['Find a video downloader']);
    expect(googleCalls, 1);
    expect(langpair, 'zh-CN|en');
    await translator.dispose();
  });

  test('translatePlainText 透传短超时与单次尝试，失败后立即走备用线路', () async {
    var googleCalls = 0;
    var myMemoryCalls = 0;
    final client = MockClient((request) async {
      if (request.url.host == 'clients5.google.com') {
        googleCalls++;
        return http.Response('busy', 503);
      }
      if (request.url.host == 'api.mymemory.translated.net') {
        myMemoryCalls++;
        expect(request.url.queryParameters['langpair'], 'zh-CN|en');
        return http.Response(
          jsonEncode({
            'responseStatus': 200,
            'responseData': {'translatedText': 'Video downloader tool'},
          }),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }
      return http.Response('unexpected', 500);
    });
    final service = TranslationService(
      store: _MemoryStore(),
      apiClient: client,
    );
    addTearDown(service.dispose);
    final out = await service.translatePlainText(
      text: '视频下载工具',
      settings: TranslationSettings(provider: TranslationProvider.publicWeb),
      sourceLang: 'auto',
      targetLang: 'en',
      timeout: const Duration(seconds: 2),
      maxAttempts: 1,
    );
    expect(out, 'Video downloader tool');
    expect(googleCalls, 1);
    expect(myMemoryCalls, 1);
  });

  test('GitHub Token 验证结果解析额度与错误文案', () {
    const ok = GitHubApiResponse(
      statusCode: 200,
      body:
          '{"resources":{"core":{"limit":5000,"remaining":4990},'
          '"search":{"limit":30,"remaining":29}}}',
      authenticated: true,
    );
    expect(
      describeGitHubTokenCheck(ok),
      'Token 有效 · 核心 4990/5000 次/小时 · 搜索 29/30 次/分钟',
    );
    expect(
      describeGitHubTokenCheck(const GitHubApiResponse(statusCode: 401)),
      contains('Token 无效或已过期'),
    );
    expect(
      describeGitHubTokenCheck(
        const GitHubApiResponse(networkError: '请求超时（8 秒）'),
      ),
      contains('无法连接 api.github.com'),
    );
    expect(
      describeGitHubTokenCheck(const GitHubApiResponse(statusCode: 403)),
      contains('HTTP 403'),
    );
  });

  test('查询翻译合并并发请求并缓存到磁盘，重复搜索不再走网络', () async {
    final store = _MemoryStore();
    final firstService = _CountingTranslationService(store: store)
      ..gate = Completer<void>();
    final first =
        TranslationController(
            store: store,
            service: firstService,
            mobileOverride: false,
          )
          ..loaded = true
          ..settings = TranslationSettings(
            provider: TranslationProvider.publicWeb,
          );
    addTearDown(first.dispose);

    const query = '帮我找能下载视频的开源工具';
    final call1 = first.translateQueryToEnglish(query);
    final call2 = first.translateQueryToEnglish(query);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(firstService.calls, 1);
    firstService.gate!.complete();
    expect(await call1, 'Help me find an open source video downloader');
    expect(await call2, 'Help me find an open source video downloader');
    expect(firstService.calls, 1);

    // 进程内缓存命中。
    expect(
      await first.translateQueryToEnglish(query),
      'Help me find an open source video downloader',
    );
    expect(firstService.calls, 1);
    await Future<void>.delayed(const Duration(milliseconds: 20));

    // 新实例模拟重启：从段落翻译记忆恢复，不再请求翻译服务。
    final secondService = _CountingTranslationService(store: store);
    final second =
        TranslationController(
            store: store,
            service: secondService,
            mobileOverride: false,
          )
          ..loaded = true
          ..settings = TranslationSettings(
            provider: TranslationProvider.publicWeb,
          );
    addTearDown(second.dispose);
    expect(
      await second.translateQueryToEnglish(query),
      'Help me find an open source video downloader',
    );
    expect(secondService.calls, 0);

    // 清除缓存后失效，重新请求。
    await second.clearCache();
    expect(
      await second.translateQueryToEnglish(query),
      'Help me find an open source video downloader',
    );
    expect(secondService.calls, 1);
  });
}
