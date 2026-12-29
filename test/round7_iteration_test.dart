import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/translate/markdown_translator.dart';
import 'package:inkfetch/core/translate/translation_engine.dart';

final RegExp _marker = RegExp(r'\[INKP[A-Z]+X\]');

void main() {
  test('译名重复输出普通专名占位符时直接还原，不再触发整段重试', () async {
    const input =
        'A parser for YAML, a human-friendly data serialization standard';
    var batchCalls = 0;
    var retryingSeen = false;

    final output = await translateMarkdownDocument(
      input,
      (texts) async {
        batchCalls++;
        return [
          for (final template in texts)
            () {
              final token = _marker.firstMatch(template)!.group(0)!;
              // 模拟搜狗真实译文：同一 YAML 占位符在中文里出现两次。
              return '一个用于$token的解析器，$token是一种易于人类使用的数据序列化标准';
            }(),
        ];
      },
      onStructuredProgress: (progress) {
        if (progress.phase == TranslationPhase.retrying) retryingSeen = true;
      },
      firstBatchItems: 1,
      batchItems: 12,
    );

    expect(batchCalls, 1);
    expect(retryingSeen, isFalse);
    expect(
      output,
      '一个用于YAML的解析器，YAML是一种易于人类使用的数据序列化标准',
    );
  });

  test('重复输出链接等结构占位符仍走逐段回退，不会生成重复链接', () async {
    const input = 'See [docs](https://example.com) now.';
    var calls = 0;
    final fallbackInputs = <List<String>>[];

    final output = await translateMarkdownDocument(
      input,
      (texts) async {
        calls++;
        if (texts.any((text) => text.contains('[INKP'))) {
          final token = _marker.firstMatch(texts.first)!.group(0)!;
          // 引擎把链接左括号占位符复制了一份。
          return [for (final _ in texts) '参见$token$token文档'];
        }
        fallbackInputs.add(texts);
        return [for (final text in texts) '译[$text]'];
      },
      firstBatchItems: 1,
      batchItems: 12,
    );

    expect(calls, 2);
    expect(fallbackInputs, isNotEmpty);
    expect(output, '译[See ][译[docs]](https://example.com)译[ now.]');
    expect('https://example.com'.allMatches(output).length, 1);
    expect(output.contains('[INKP'), isFalse);
  });
}