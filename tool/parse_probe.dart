// 手工验收脚本：打印各种链接的解析结果，肉眼确认字段对不对。
// 用法：dart run tool/parse_probe.dart
import 'dart:io';

import 'package:inkfetch/core/mirror_strip.dart';
import 'package:inkfetch/core/models.dart';
import 'package:inkfetch/core/site_parser.dart';

void show(String label, String input) {
  stdout.writeln('── $label');
  stdout.writeln('   in : $input');
  try {
    final p = parseSiteUrl(input);
    stdout.writeln('   kind=${p.kind.name} site=${p.site.name}');
    stdout.writeln('   normalized=${p.normalized}');
    stdout.writeln('   filename=${p.filename}');
    if (p.owner != null || p.repo != null) {
      stdout.writeln('   owner=${p.owner} repo=${p.repo} ref=${p.gitRef}');
    }
    if (p.path != null) stdout.writeln('   path=${p.path}');
    if (p.hfRepoType != null) {
      stdout.writeln('   hfRepoType=${p.hfRepoType!.name}');
    }
    if (p.strippedMirrors > 0) {
      stdout.writeln('   stripped=${p.strippedMirrors}');
    }
    if (p.needsUserChoice) {
      stdout.writeln('   needsUserChoice=true  (${p.choice!.length} 项)');
      for (final c in p.choice!) {
        stdout.writeln(
          '     - [${c.resourceKind.name}${c.isNotice ? ' 提示' : ''}] '
          '${c.label} | ${c.subtitle}',
        );
        if (c.url.isNotEmpty) stdout.writeln('       url=${c.url}');
      }
    }
    if (p.requiresSelectionBeforeDownload) {
      stdout.writeln('   requiresSelectionBeforeDownload=true');
    }
  } on UrlParseException catch (e) {
    stdout.writeln('   EXCEPTION: ${e.message}');
  }
  stdout.writeln();
}

void main() {
  show('GitHub blob', 'https://github.com/rust-lang/rust/blob/master/README.md');
  show('GitHub tree', 'https://github.com/owner/repo/tree/dev/src');
  show('GitHub releases page', 'https://github.com/owner/repo/releases');
  show(
    'GitHub release asset',
    'https://github.com/owner/repo/releases/download/v1.2.3/app.zip',
  );
  show(
    'GitHub archive',
    'https://github.com/owner/repo/archive/refs/heads/main.zip',
  );
  show('GitHub 仓库根', 'https://github.com/owner/repo');
  show('GitHub 带斜杠分支', 'https://github.com/o/r/tree/feature/foo');
  show(
    'GitHub blob 带斜杠分支',
    'https://github.com/o/r/blob/feature/foo/src/x.dart',
  );
  show('Gist', 'https://gist.github.com/user/abc123');
  show('codeload', 'https://codeload.github.com/o/r/tar.gz/refs/tags/v1.0');

  stdout.writeln('======== 镜像剥离 ========\n');
  show(
    '单层 ghproxy',
    'https://ghproxy.net/https://github.com/a/b/archive/main.zip',
  );
  show(
    '单层 raw',
    'https://gh-proxy.com/https://raw.githubusercontent.com/a/b/main/x.txt',
  );
  show(
    '套娃两层',
    'https://a.example.com/https://ghproxy.net/https://github.com/a/b/archive/main.zip',
  );
  show(
    '无协议套娃',
    'ghproxy.net/https://github.com/a/b/releases/download/v1/x.zip',
  );

  stdout.writeln('======== Hugging Face ========\n');
  show(
    'HF resolve',
    'https://huggingface.co/openai-community/gpt2/resolve/main/config.json',
  );
  show(
    'HF blob',
    'https://huggingface.co/openai-community/gpt2/blob/main/model.safetensors',
  );
  show('HF 仓库根', 'https://huggingface.co/openai-community/gpt2');
  show(
    'HF 带子目录文件',
    'https://huggingface.co/distilbert/distilbert-base-uncased/resolve/main/onnx/model.onnx',
  );
  show('HF dataset 根', 'https://huggingface.co/datasets/rajpurkar/squad');
  show(
    'HF dataset 文件',
    'https://huggingface.co/datasets/rajpurkar/squad/resolve/main/README.md',
  );
  show(
    'HF tree 页面',
    'https://huggingface.co/openai-community/gpt2/tree/main/onnx',
  );
  show(
    'HF 经镜像',
    'https://hf-mirror.com/openai-community/gpt2/resolve/main/config.json',
  );
  show(
    'HF 被镜像前缀套',
    'https://ghproxy.net/https://huggingface.co/openai-community/gpt2/resolve/main/config.json',
  );

  stdout.writeln('======== 错误输入 ========\n');
  show('空', '');
  show('非站点域名', 'https://example.com/file.zip');

  stdout.writeln('======== 镜像前缀表 ========');
  stdout.writeln('共 ${builtinMirrorPrefixes.length} 条前缀');
  for (final p in builtinMirrorPrefixes.take(5)) {
    stdout.writeln('  $p');
  }
  stdout.writeln('  …');
}
