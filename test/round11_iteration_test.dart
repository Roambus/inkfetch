import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/ai_search/ai_intent_planner.dart';

void main() {
  group('AI 搜索翻译扩写：紧凑查询与逐级放宽', () {
    test('词典命中 3 个技术词时不再叠加通用短语，查询词不超过 4 个', () {
      final plan = heuristicPlanWithTranslation(
        '找一个能批量压缩图片的开源命令行工具',
        'Find an open source command line tool that can compress images in batches',
      );
      expect(plan.source, 'translation');
      expect(plan.en, 'compression image cli');
      expect(
        plan.githubQueries.first,
        'compression image cli in:name,description',
      );
      expect(plan.githubQueries.first, isNot(contains('command line')));
      expect(plan.githubQueries.first, isNot(contains('open source')));
      for (final query in plan.githubQueries) {
        final keywords = query
            .replaceAll(RegExp(r'\s+in:[A-Za-z,]+'), '')
            .split(' ')
            .where(
              (token) => token.isNotEmpty && !token.startsWith('language:'),
            );
        expect(keywords.length, lessThanOrEqualTo(4), reason: query);
      }
      expect(
        plan.fallbackQueries,
        containsAll(['compression image cli', 'compression image']),
      );
    });

    test('词典只命中 1 个词时从译文句尾补核心宾语，保留 QR 关键词', () {
      final plan = heuristicPlanWithTranslation(
        '推荐一个能把长链接转成二维码的桌面工具',
        'Recommend a desktop tool that can convert long links into QR codes',
      );
      expect(plan.source, 'translation');
      expect(plan.en, 'desktop qr codes');
      expect(plan.githubQueries.first, 'desktop qr codes in:name,description');
      expect(plan.fallbackQueries, contains('desktop qr'));
    });

    test('词典命中 4 个词时直接用词典结果，不再追加 recognize/translate', () {
      final plan = heuristicPlanWithTranslation(
        '有没有能离线识别字幕并自动翻译的播放器',
        'Is there a player that can recognize subtitles offline and translate them automatically',
      );
      expect(plan.source, 'translation');
      expect(
        plan.githubQueries.first,
        'offline subtitle translation player in:name,description',
      );
      expect(
        plan.fallbackQueries,
        containsAll([
          'offline subtitle translation player',
          'offline subtitle',
        ]),
      );
    });

    test('词典已覆盖核心需求时初版与翻译扩写查询一致，不再重复搜一轮', () {
      const query = '找一个能批量压缩图片的开源命令行工具';
      const translation =
          'Find an open source command line tool that can compress images in batches';
      final initial = heuristicPlan(query);
      final refined = heuristicPlanWithTranslation(query, translation);
      expect(refined.githubQueries, initial.githubQueries);
      expect(
        initial.githubQueries.first,
        'compression image cli in:name,description',
      );
    });

    test('纯英文长句同样剔除 open source / command line 并限制 4 词', () {
      final plan = heuristicPlan(
        'A fast open source command line downloader with multi thread support and resume',
      );
      expect(
        plan.githubQueries.first,
        'downloader multi thread resume in:name,description',
      );
      expect(plan.githubQueries.first, isNot(contains('command line')));
      expect(plan.githubQueries.first, isNot(contains('open source')));
    });

    test('词典未覆盖的技术宾语由译文补足', () {
      final plan = heuristicPlanWithTranslation(
        '有什么能生成二维码的软件',
        'What software can generate QR codes',
      );
      expect(plan.source, 'translation');
      expect(plan.en, contains('qr'));
      expect(plan.githubQueries.first, contains('in:name,description'));
      expect(plan.fallbackQueries.length, greaterThanOrEqualTo(2));
    });
  });
}
