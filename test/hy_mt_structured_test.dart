import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/translate/hy_mt_prompt.dart';
import 'package:inkfetch/core/translate/markdown_translator.dart';

void main() {
  group('Hy-MT 结构化批量输出', () {
    test('提示词包含显式编号并保留原文', () {
      final prompt = buildHyMtBatchPromptText(['Hello', 'World']);
      expect(prompt, contains('<<<1>>>'));
      expect(prompt, contains('<<<2>>>'));
      expect(prompt, contains('Hello'));
      expect(prompt, contains('World'));
    });

    test('标准编号、变体编号、多余空行和重复编号都能按编号回填', () {
      final cases = <String, String>{
        '标准': '<<<1>>>\n你好\n<<<2>>>\n世界',
        '双括号': '[[1]]\n你好\n[[2]]\n世界',
        '方头括号': '【1】\n你好\n【2】\n世界',
        '前后说明': '译文如下：\n<<<1>>>\n你好\n<<<2>>>\n世界\n完成',
        '多空行': '<<<1>>>\n\n\n你好\n\n\n<<<2>>>\n\n世界',
        '行内标记': '<<<1>>> 你好\n<<<2>>> 世界',
        '文本自带空行': '<<<1>>>\n第一段\n\n第二段\n<<<2>>>\n世界',
        'Markdown 围栏': '```\n<<<1>>>\n你好\n<<<2>>>\n世界\n```',
        '编号空格': '<<< 1 >>>\n你好\n<<< 2 >>>\n世界',
      };
      cases.forEach((name, raw) {
        final parsed = parseHyMtBatchOutput(raw, 2);
        expect(parsed, isNotNull, reason: name);
        expect(parsed!.length, 2, reason: name);
        if (name == '文本自带空行') {
          expect(parsed[0], contains('第一段'));
          expect(parsed[0], contains('第二段'));
        } else {
          expect(parsed[0], contains('你好'), reason: name);
        }
        expect(parsed[1], contains('世界'), reason: name);
      });
    });

    test('重复编号取后一个非空译文，缺段时整批返回 null 供局部重试', () {
      const raw = '<<<1>>>\n旧译文\n<<<1>>>\n新译文\n<<<3>>>\n第三段';
      final map = parseHyMtBatchOutputMap(raw);
      expect(map[0], '新译文');
      expect(map[2], '第三段');
      expect(parseHyMtBatchOutput(raw, 3), isNull);
    });

    test('流式模式不提前输出最后一个未完成编号', () {
      const partial = '<<<1>>>\n第一段完成\n<<<2>>>\n第二段写到一半';
      final map = parseHyMtBatchOutputMap(partial, completeLast: false);
      expect(map, {0: '第一段完成'});
      final complete = parseHyMtBatchOutputMap(partial);
      expect(complete.keys, containsAll([0, 1]));
    });

    test('旧版纯空行输出仍可兼容', () {
      expect(parseHyMtBatchOutput('你好\n\n世界', 2), ['你好', '世界']);
    });
  });

  test('Markdown 批量翻译支持按完成段流式回调，不等整批返回', () async {
    final gate = Completer<void>();
    final batchStarted = Completer<void>();
    final partials = <String>[];
    final future = translateMarkdownDocument(
      '# Title One\n\nFirst paragraph here.\n\nSecond paragraph here.\n',
      (texts) async {
        batchStarted.complete();
        await gate.future;
        return [for (final t in texts) '译：$t'];
      },
      translateBatchPartial: (texts, onOne) async {
        if (!batchStarted.isCompleted) batchStarted.complete();
        onOne(0, '译：${texts[0]}');
        if (texts.length > 1) {
          await gate.future;
          onOne(1, '译：${texts[1]}');
        }
        return [for (final t in texts) '译：$t'];
      },
      firstBatchItems: 2,
      onPartial: partials.add,
    );
    await batchStarted.future;
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(partials, isNotEmpty);
    expect(partials.last, contains('译：# Title One'));
    gate.complete();
    final result = await future;
    expect(result, contains('译：# Title One'));
    expect(result, contains('译：First paragraph here.'));
  });
}
