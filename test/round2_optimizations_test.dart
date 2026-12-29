import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:inkfetch/core/ai_search/ai_intent_planner.dart';
import 'package:inkfetch/core/kv_store.dart';
import 'package:inkfetch/core/translate/api_translators.dart';
import 'package:inkfetch/core/translate/translation_cache.dart';
import 'package:inkfetch/core/translate/translation_settings.dart';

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

void main() {
  group('内置公共翻译（免密钥）', () {
    test('批量 POST 一次请求返回多段译文', () async {
      var posts = 0;
      final client = MockClient((request) async {
        if (request.url.host == 'clients5.google.com') {
          posts++;
          expect(request.method, 'POST');
          final lines = request.body
              .split('&')
              .where((part) => part.startsWith('q='))
              .toList();
          expect(lines, hasLength(2));
          return http.Response(
            jsonEncode([
              ['你好世界', 'en'],
              ['再见', 'en'],
            ]),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }
        return http.Response('unexpected', 500);
      });
      final translator = PublicWebTranslator(
        TranslationSettings(provider: TranslationProvider.publicWeb),
        client: client,
      );
      final out = await translator.translate(
        ['Hello world', 'Goodbye'],
        targetLang: 'zh',
      );
      expect(out, ['你好世界', '再见']);
      expect(posts, 1);
      await translator.dispose();
    });

    test('首选线路失败时自动降级 MyMemory，并过滤额度警告', () async {
      var myMemoryCalls = 0;
      final client = MockClient((request) async {
        if (request.url.host == 'clients5.google.com') {
          return http.Response('blocked', 429);
        }
        if (request.url.host == 'api.mymemory.translated.net') {
          myMemoryCalls++;
          return http.Response(
            jsonEncode({
              'responseStatus': 200,
              'responseData': {'translatedText': '备用译文'},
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
      );
      final out = await translator.translate(
        ['Hello world'],
        targetLang: 'zh',
      );
      expect(out, ['备用译文']);
      expect(myMemoryCalls, 1);
      await translator.dispose();
    });

    test('超过 8 段自动分组并发请求', () async {
      var posts = 0;
      final client = MockClient((request) async {
        posts++;
        final qs = request.body
            .split('&')
            .where((part) => part.startsWith('q='))
            .length;
        return http.Response(
          jsonEncode([
            for (var i = 0; i < qs; i++) ['译$i', 'en'],
          ]),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      });
      final translator = PublicWebTranslator(
        TranslationSettings(provider: TranslationProvider.publicWeb),
        client: client,
      );
      final out = await translator.translate(
        [for (var i = 0; i < 10; i++) 'paragraph $i'],
        targetLang: 'zh',
      );
      expect(out, hasLength(10));
      expect(posts, 2);
      await translator.dispose();
    });
  });

  group('翻译段落记忆批量读写', () {
    test('putParagraphs / getParagraphs 批量落盘并一次读回', () async {
      final store = _MemoryStore();
      final cache = TranslationCache(store: store);
      await cache.putParagraphs('sig', {
        'Hello.': '你好。',
        'World.': '世界。',
      });
      final out = await cache.getParagraphs('sig', [
        'Hello.',
        'Missing.',
        'World.',
      ]);
      expect(out, ['你好。', null, '世界。']);
      // 新实例模拟重启后从磁盘恢复。
      final reopened = TranslationCache(store: store);
      final again = await reopened.getParagraphs('sig', ['Hello.', 'World.']);
      expect(again, ['你好。', '世界。']);
    });
  });

  group('搜索意图规划增强', () {
    test('纯英文自然语言识别为需求描述，两词短语仍按关键词', () {
      expect(
        isNaturalLanguageQuery('I need a self hosted note taking app'),
        isTrue,
      );
      expect(isNaturalLanguageQuery('comfy ui'), isFalse);
    });

    test('英文输入直接提取关键词，不再原样整句当查询词', () {
      const query =
          'A fast open source command line downloader with multi thread support';
      final plan = heuristicPlan(query);
      expect(plan.en, isNotEmpty);
      expect(plan.en.toLowerCase(), isNot(contains('a fast')));
      expect(plan.zh, isEmpty);
      expect(plan.terms, isNotEmpty);
    });

    test('中文需求可用在线翻译结果补充英文关键词', () {
      final translated = englishKeywordsForTranslation(
        'I want a command line tool for batch downloading files',
      );
      expect(translated, isNotEmpty);
      expect(translated, contains('command line'));
      final plan = heuristicPlanWithTranslation(
        '我要一个能批量下载文件的命令行工具',
        'I want a command line tool for batch downloading files',
      );
      expect(plan.source, 'translation');
      expect(plan.zh, isNotEmpty);
      expect(plan.en.trim(), isNotEmpty);
      // 词典已经命中 downloader + cli 两个核心词，不再把 command line /
      // batch / downloading / files 继续堆成 6 词 AND 长查询。
      expect(plan.en, 'downloader cli');
      expect(
        plan.githubQueries,
        contains('downloader cli in:name,description'),
      );
    });
  });
}
