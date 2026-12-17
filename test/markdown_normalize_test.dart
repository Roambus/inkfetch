import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/markdown_normalize.dart';

void main() {
  group('README Markdown 预处理', () {
    test('HTML 图片、链接、强调与换行转为 Markdown', () {
      const source = '''
<p align="center">
  <img src="docs/logo.png" width="120" alt="Logo &amp; Icon">
</p>

<a href="https://example.com"><img src="https://example.com/a.png" alt="Badge"></a>

<strong>Bold</strong> and <em>Italic</em> with <kbd>Ctrl</kbd><br>C
''';
      final output = normalizeGitHubMarkdown(source);
      expect(output, contains('![Logo & Icon](docs/logo.png)'));
      expect(
        output,
        contains('[![Badge](https://example.com/a.png)](https://example.com)'),
      );
      expect(output, contains('**Bold**'));
      expect(output, contains('*Italic*'));
      expect(output, contains('`Ctrl`'));
      expect(output, contains('  \nC'));
      expect(output, isNot(contains('<img')));
      expect(output, isNot(contains('<p')));
      expect(output, isNot(contains('<strong>')));
    });

    test('details/summary 与 HTML 表格转为可渲染 Markdown', () {
      const source = '''
<details>
<summary>More screenshots</summary>

<img src="assets/shot.png" alt="Shot">

</details>

<table>
  <tr><th>Name</th><th>Value</th></tr>
  <tr><td>InkFetch</td><td>line 1<br>line 2</td></tr>
</table>
''';
      final output = normalizeGitHubMarkdown(source);
      expect(output, contains('**More screenshots**'));
      expect(output, contains('![Shot](assets/shot.png)'));
      expect(output, contains('| Name | Value |'));
      expect(output, contains('| --- | --- |'));
      expect(output, contains(r'| InkFetch | line 1 line 2 |'));
      expect(output, isNot(contains('<details')));
      expect(output, isNot(contains('<table')));
      expect(output, isNot(contains('<summary')));
    });

    test('围栏代码块里的 HTML 保持原样', () {
      const source = '''
```html
<div class="demo"><img src="a.png"></div>
```
''';
      final output = normalizeGitHubMarkdown(source);
      expect(output.trim(), source.trim());
    });

    test('折叠预览截断长文档并在代码块截断处自动补全围栏', () {
      final long = [
        '# Title',
        '',
        '```dart',
        for (var i = 0; i < 40; i++) 'final line$i = "some code content";',
        '```',
        '',
        'Tail paragraph.',
      ].join('\n');
      final preview = sliceMarkdownPreview(long, maxChars: 160, maxLines: 10);
      expect(preview.truncated, isTrue);
      expect(preview.data, isNot(contains('Tail paragraph')));
      final fenceCount = RegExp(r'^```', multiLine: true)
          .allMatches(preview.data)
          .length;
      expect(fenceCount.isEven, isTrue);
    });

    test('短文档不截断', () {
      final preview = sliceMarkdownPreview('# Hello\n\nShort text.');
      expect(preview.truncated, isFalse);
      expect(preview.data, '# Hello\n\nShort text.');
    });
  });
}
