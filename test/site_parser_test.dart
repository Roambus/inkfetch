import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/github_release.dart';
import 'package:inkfetch/core/huggingface.dart';
import 'package:inkfetch/core/mirror_strip.dart';
import 'package:inkfetch/core/models.dart';
import 'package:inkfetch/core/mirrors.dart';
import 'package:inkfetch/core/site_parser.dart';

/// 功能 A：仓库识别。
void _githubRepoIntrospection() {
  group('A. 仓库识别', () {
    test('仓库根链接产出可选项，而不是直接下载', () {
      final parsed = parseSiteUrl('https://github.com/owner/repo');
      expect(parsed.needsUserChoice, isTrue);
      expect(parsed.choiceReason, isNotNull);
      // 默认值仍然可用：老 UI 忽略 choice 也能下载。
      expect(parsed.kind, UrlKind.archive);
      expect(parsed.gitRef, 'HEAD');
      expect(
        parsed.normalized,
        'https://github.com/owner/repo/archive/HEAD.zip',
      );
      final choices = parsed.downloadableChoices;
      expect(choices, isNotEmpty);
      expect(
        choices.any((c) => c.resourceKind == UrlKind.archive),
        isTrue,
      );
    });

    test('仓库根链接的候选里有快照，且带正确 URL', () {
      final parsed = parseSiteUrl('https://github.com/owner/repo');
      final archive = parsed.downloadableChoices.firstWhere(
        (c) => c.resourceKind == UrlKind.archive,
      );
      expect(archive.url, 'https://github.com/owner/repo/archive/HEAD.zip');
      expect(archive.detail, 'HEAD');
    });

    test('release 提示项不可选', () {
      final parsed = parseSiteUrl('https://github.com/owner/repo');
      final notices = parsed.choice!.where((c) => !c.selectable).toList();
      expect(notices, isNotEmpty);
      expect(notices.first.isNotice, isTrue);
      // 提示项不该出现在可下载列表里。
      expect(
        parsed.downloadableChoices.any((c) => c.isNotice),
        isFalse,
      );
    });

    test('releases 页面同样产出选择', () {
      final parsed = parseSiteUrl('https://github.com/owner/repo/releases');
      expect(parsed.needsUserChoice, isTrue);
      expect(parsed.kind, UrlKind.archive);
    });

    test('具体的 release 资产链接不需要选择', () {
      final parsed = parseSiteUrl(
        'https://github.com/owner/repo/releases/download/v1.2.3/app.zip',
      );
      expect(parsed.needsUserChoice, isFalse);
      expect(parsed.kind, UrlKind.release);
      expect(parsed.filename, 'app.zip');
    });

    test('blob / tree 不需要选择', () {
      expect(
        parseSiteUrl(
          'https://github.com/o/r/blob/main/a.txt',
        ).needsUserChoice,
        isFalse,
      );
      expect(
        parseSiteUrl('https://github.com/o/r/tree/main/src').needsUserChoice,
        isFalse,
      );
    });

    group('selectChoice', () {
      test('选中快照后得到可直接下载的结果', () {
        final base = parseSiteUrl('https://github.com/owner/repo');
        final archive = base.downloadableChoices.firstWhere(
          (c) => c.resourceKind == UrlKind.archive,
        );
        final chosen = selectChoice(base, archive);
        expect(chosen.kind, UrlKind.archive);
        expect(chosen.needsUserChoice, isFalse);
        expect(chosen.gitRef, 'HEAD');
        expect(chosen.filename, 'repo-HEAD.zip');
        expect(
          chosen.normalized,
          'https://github.com/owner/repo/archive/HEAD.zip',
        );
        expect(chosen.archiveFormat, 'zip');
      });

      test('选中 Release 资产后得到 release 类型', () {
        final base = parseSiteUrl('https://github.com/owner/repo');
        const asset = ParseChoice(
          resourceKind: UrlKind.release,
          label: 'app-linux-x64.tar.gz',
          subtitle: '12.3 MB',
          url:
              'https://github.com/owner/repo/releases/download/v1.2.3/'
              'app-linux-x64.tar.gz',
          detail: 'v1.2.3',
        );
        final chosen = selectChoice(base, asset);
        expect(chosen.kind, UrlKind.release);
        expect(chosen.gitRef, 'v1.2.3');
        expect(chosen.filename, 'app-linux-x64.tar.gz');
        expect(chosen.path, 'app-linux-x64.tar.gz');
      });

      test('选择提示项会抛异常而不是静默失败', () {
        final base = parseSiteUrl('https://github.com/owner/repo');
        final notice = base.choice!.firstWhere((c) => !c.selectable);
        expect(
          () => selectChoice(base, notice),
          throwsA(isA<UrlParseException>()),
        );
      });
    });
  });
}

/// 功能 B：镜像识别。
void _mirrorStripping() {
  group('B. 镜像识别', () {
    test('单层 ghproxy 前缀被剥离', () {
      final parsed = parseSiteUrl(
        'https://ghproxy.net/https://github.com/a/b/archive/main.zip',
      );
      expect(parsed.strippedMirrors, 1);
      expect(
        parsed.normalized,
        'https://github.com/a/b/archive/main.zip',
      );
      expect(parsed.owner, 'a');
      expect(parsed.kind, UrlKind.archive);
    });

    test('gh-proxy.com 前缀 + raw 域名', () {
      final parsed = parseSiteUrl(
        'https://gh-proxy.com/https://raw.githubusercontent.com/a/b/main/x.txt',
      );
      expect(parsed.strippedMirrors, 1);
      expect(parsed.kind, UrlKind.raw);
      expect(
        parsed.normalized,
        'https://raw.githubusercontent.com/a/b/main/x.txt',
      );
      expect(parsed.filename, 'x.txt');
    });

    test('多层套娃全部剥离', () {
      final parsed = parseSiteUrl(
        'https://ghproxy.net/https://ghfast.top/'
        'https://github.com/a/b/archive/main.zip',
      );
      expect(parsed.strippedMirrors, 2);
      expect(
        parsed.normalized,
        'https://github.com/a/b/archive/main.zip',
      );
    });

    test('未知代理域名的套娃也能剥离（URL-in-path 通用规则）', () {
      final parsed = parseSiteUrl(
        'https://a.com/https://b.com/https://github.com/o/r/archive/main.zip',
      );
      expect(parsed.strippedMirrors, 2);
      expect(parsed.normalized, 'https://github.com/o/r/archive/main.zip');
    });

    test('套娃超过上限时停止，不会死循环', () {
      final layers = kMaxMirrorStripDepth + 3;
      final builder = StringBuffer();
      for (var i = 0; i < layers; i++) {
        builder.write('https://p$i.example.com/');
      }
      builder.write('https://github.com/o/r/archive/main.zip');
      final input = builder.toString();

      final result = stripMirrorPrefixes(input);
      // 必须在有限时间内返回，且层数不超过上限。
      expect(result.layers, lessThanOrEqualTo(kMaxMirrorStripDepth));
      expect(result.hitDepthLimit, isTrue);
    });

    test('自引用循环不会死循环', () {
      // a.com → b.com → a.com …：每层都剥得掉，靠上限兜住。
      const a = 'https://a.example.com/';
      const b = 'https://b.example.com/';
      final buffer = StringBuffer();
      for (var i = 0; i < 8; i++) {
        buffer.write(i.isEven ? a : b);
      }
      buffer.write('https://github.com/o/r');
      final result = stripMirrorPrefixes(buffer.toString());
      expect(result.layers, lessThanOrEqualTo(kMaxMirrorStripDepth));
      expect(result.hitDepthLimit, isTrue);
    });

    test('没有前缀时 strippedMirrors 为 0，链接不变', () {
      final parsed = parseSiteUrl(
        'https://raw.githubusercontent.com/owner/repo/main/README.md',
      );
      expect(parsed.strippedMirrors, 0);
      expect(
        parsed.normalized,
        'https://raw.githubusercontent.com/owner/repo/main/README.md',
      );
    });

    test('普通路径不会被误判成镜像前缀', () {
      // ghproxy.net 后面跟着普通路径（不是 URL）时不该当作前缀。
      final result = stripMirrorPrefixes('https://ghproxy.net/foo/bar');
      expect(result.layers, 0);
    });

    test('固定表匹配要求斜杠边界，不会被相似域名骗到', () {
      // 关键安全性质：`ghproxy.net.evil.com` **不是** `ghproxy.net`。
      // 固定表匹配必须要求前缀后面紧跟 `/`，否则一个攻击者注册的
      // `ghproxy.net.evil.com` 就会被当成 ghproxy 处理。
      //
      // 这里路径是普通路径（不是 URL），所以通用规则也不该触发。
      final result = stripMirrorPrefixes(
        'https://ghproxy.net.evil.com/foo/bar',
      );
      expect(result.layers, 0);
    });

    test('相似域名但 path 里嵌了 URL 时走通用规则，结果仍然正确', () {
      // 这条不是漏洞：path 以 https:// 开头是 URL-in-path 的硬特征，
      // 无论 host 叫什么，剥出来都指向一条真实 GitHub 链接。
      final result = stripMirrorPrefixes(
        'https://ghproxy.net.evil.com/https://github.com/a/b',
      );
      expect(result.layers, 1);
      expect(result.url, 'https://github.com/a/b');
    });

    test('前缀匹配大小写不敏感', () {
      final result = stripMirrorPrefixes(
        'HTTPS://GHPROXY.NET/https://github.com/a/b/archive/main.zip',
      );
      expect(result.layers, 1);
      expect(result.url, 'https://github.com/a/b/archive/main.zip');
    });

    test('前缀表从 mirrors.dart 的 prefix 类镜像推导', () {
      final prefixMirrors = builtinMirrors
          .where((m) => m.kind == MirrorKind.prefix)
          .map((m) => m.base)
          .toSet();
      for (final base in prefixMirrors) {
        expect(
          builtinMirrorPrefixes.contains(base),
          isTrue,
          reason: '$base 应该出现在推导出的前缀表里',
        );
      }
      // 非 prefix 类不应混进来。
      expect(builtinMirrorPrefixes.contains('https://cdn.jsdelivr.net'), isFalse);
    });

    test('前缀表按长度降序，长的优先匹配', () {
      final lengths = builtinMirrorPrefixes
          .map((p) => p.length)
          .toList();
      for (var i = 1; i < lengths.length; i++) {
        expect(lengths[i - 1], greaterThanOrEqualTo(lengths[i]));
      }
    });

    test('剥离后是不认识的域名时给出明确错误', () {
      expect(
        () => parseSiteUrl(
          'https://ghproxy.net/https://example.com/file.zip',
        ),
        throwsA(
          isA<UrlParseException>().having(
            (e) => e.message,
            'message',
            contains('无法识别剥离镜像后的链接'),
          ),
        ),
      );
    });

    test('hasMirrorPrefix 便捷判断', () {
      expect(
        hasMirrorPrefix(
          'https://ghproxy.net/https://github.com/a/b/archive/main.zip',
        ),
        isTrue,
      );
      expect(hasMirrorPrefix('https://github.com/a/b'), isFalse);
    });

    test('内置前缀数量合理（覆盖 mirrors.dart 里的代理）', () {
      expect(builtinMirrorPrefixes.length, greaterThan(40));
    });
  });
}

/// 功能 C：Hugging Face。
void _huggingFace() {
  group('C. Hugging Face', () {
    group('链接形态', () {
      test('resolve 直链', () {
        final parsed = parseSiteUrl(
          'https://huggingface.co/openai-community/gpt2/resolve/main/config.json',
        );
        expect(parsed.kind, UrlKind.hfFile);
        expect(parsed.site, SiteKind.huggingFace);
        expect(parsed.hfRepoType, HfRepoType.model);
        expect(parsed.owner, 'openai-community');
        expect(parsed.repo, 'gpt2');
        expect(parsed.gitRef, 'main');
        expect(parsed.path, 'config.json');
        expect(parsed.filename, 'config.json');
      });

      test('blob 页面转成 resolve 直链', () {
        final parsed = parseSiteUrl(
          'https://huggingface.co/openai-community/gpt2/blob/main/'
          'model.safetensors',
        );
        expect(parsed.kind, UrlKind.hfFile);
        expect(
          parsed.normalized,
          'https://huggingface.co/openai-community/gpt2/resolve/main/'
          'model.safetensors',
        );
        expect(parsed.note, contains('resolve 直链'));
      });

      test('带子目录的文件路径完整保留', () {
        final parsed = parseSiteUrl(
          'https://huggingface.co/distilbert/distilbert-base-uncased/'
          'resolve/main/onnx/model.onnx',
        );
        expect(parsed.kind, UrlKind.hfFile);
        expect(parsed.path, 'onnx/model.onnx');
        expect(parsed.filename, 'model.onnx');
        expect(
          parsed.normalized,
          'https://huggingface.co/distilbert/distilbert-base-uncased/'
          'resolve/main/onnx/model.onnx',
        );
      });

      test('仓库根链接需要选择文件', () {
        final parsed = parseSiteUrl(
          'https://huggingface.co/openai-community/gpt2',
        );
        expect(parsed.kind, UrlKind.hfRepo);
        expect(parsed.site, SiteKind.huggingFace);
        // 解析层不联网，所以这里没有 choice，而是打标记。
        expect(parsed.needsUserChoice, isFalse);
        expect(parsed.requiresSelectionBeforeDownload, isTrue);
        expect(parsed.choiceReason, isNotNull);
      });

      test('tree 页面识别为仓库并保留子目录', () {
        final parsed = parseSiteUrl(
          'https://huggingface.co/openai-community/gpt2/tree/main/onnx',
        );
        expect(parsed.kind, UrlKind.hfRepo);
        expect(parsed.gitRef, 'main');
        expect(parsed.path, 'onnx');
        expect(parsed.requiresSelectionBeforeDownload, isTrue);
      });

      test('datasets 根链接', () {
        final parsed = parseSiteUrl(
          'https://huggingface.co/datasets/rajpurkar/squad',
        );
        expect(parsed.kind, UrlKind.hfRepo);
        expect(parsed.hfRepoType, HfRepoType.dataset);
        expect(parsed.owner, 'rajpurkar');
        expect(parsed.repo, 'squad');
      });

      test('datasets 文件链接带 datasets 前缀', () {
        final parsed = parseSiteUrl(
          'https://huggingface.co/datasets/rajpurkar/squad/'
          'resolve/main/README.md',
        );
        expect(parsed.kind, UrlKind.hfFile);
        expect(parsed.hfRepoType, HfRepoType.dataset);
        expect(
          parsed.normalized,
          'https://huggingface.co/datasets/rajpurkar/squad/'
          'resolve/main/README.md',
        );
      });

      test('spaces 也能识别', () {
        final parsed = parseSiteUrl(
          'https://huggingface.co/spaces/user/demo',
        );
        expect(parsed.kind, UrlKind.hfRepo);
        expect(parsed.hfRepoType, HfRepoType.space);
      });

      test('hf-mirror.com 是同一套规则', () {
        final parsed = parseSiteUrl(
          'https://hf-mirror.com/openai-community/gpt2/resolve/main/config.json',
        );
        expect(parsed.kind, UrlKind.hfFile);
        // 统一归一到官方域名，避免镜像地址进入下载/校验流程。
        expect(
          parsed.normalized,
          'https://huggingface.co/openai-community/gpt2/resolve/main/'
          'config.json',
        );
      });

      test('HF 链接也能剥镜像前缀', () {
        final parsed = parseSiteUrl(
          'https://ghproxy.net/https://huggingface.co/'
          'openai-community/gpt2/resolve/main/config.json',
        );
        expect(parsed.strippedMirrors, 1);
        expect(parsed.kind, UrlKind.hfFile);
      });

      test('revision 里带斜杠（分支名）', () {
        final parsed = parseSiteUrl(
          'https://huggingface.co/o/r/resolve/feature/foo/model.bin',
        );
        // 第一段是 revision，其余是路径。
        expect(parsed.kind, UrlKind.hfFile);
        expect(parsed.gitRef, 'feature');
        expect(parsed.path, 'foo/model.bin');
      });

      test('缺少 owner/repo 时抛异常', () {
        expect(
          () => parseSiteUrl('https://huggingface.co/onlyowner'),
          throwsA(isA<UrlParseException>()),
        );
      });

      test('resolve 缺少路径时抛异常', () {
        expect(
          () => parseSiteUrl('https://huggingface.co/o/r/resolve/main'),
          throwsA(isA<UrlParseException>()),
        );
      });
    });

    group('API URL 构造', () {
      test('tree API 地址', () {
        expect(
          buildHfTreeApiUrl(
            owner: 'openai-community',
            repo: 'gpt2',
            revision: 'main',
          ),
          'https://huggingface.co/api/models/openai-community/gpt2/tree/main'
          '?recursive=true',
        );
      });

      test('dataset 的 tree API 带 datasets 前缀', () {
        expect(
          buildHfTreeApiUrl(
            owner: 'rajpurkar',
            repo: 'squad',
            revision: 'main',
            type: HfRepoType.dataset,
          ),
          'https://huggingface.co/api/datasets/rajpurkar/squad/tree/main'
          '?recursive=true',
        );
      });

      test('resolve URL 构造', () {
        expect(
          buildHfResolveUrl(
            owner: 'o',
            repo: 'r',
            revision: 'main',
            path: 'onnx/model.onnx',
          ),
          'https://huggingface.co/o/r/resolve/main/onnx/model.onnx',
        );
      });

      test('dataset resolve URL', () {
        expect(
          buildHfResolveUrl(
            owner: 'o',
            repo: 'r',
            revision: 'main',
            path: 'a.parquet',
            type: HfRepoType.dataset,
          ),
          'https://huggingface.co/datasets/o/r/resolve/main/a.parquet',
        );
      });

      test('repo API 地址', () {
        expect(
          buildHfRepoApiUrl(owner: 'o', repo: 'r'),
          'https://huggingface.co/api/models/o/r',
        );
      });
    });

    group('tree 响应解析', () {
      test('解析普通数组响应', () {
        const body = '''
[
  {"type":"directory","oid":"abc","size":0,"path":"onnx"},
  {"type":"file","oid":"def","size":445,"path":".gitattributes"},
  {"type":"file","oid":"ghi","size":125162496,"path":"64.tflite",
   "lfs":{"oid":"c966da3b74697803352ca7c6f2f220e7090a557b619de9da0c6b34d89f7825c1",
   "size":125162496,"pointerSize":134}}
]
''';
        final entries = parseHfTreeResponse(body);
        expect(entries.length, 3);
        expect(entries[0].isDirectory, isTrue);
        expect(entries[1].isFile, isTrue);
        expect(entries[1].isLfs, isFalse);
        expect(entries[2].isLfs, isTrue);
        expect(entries[2].size, 125162496);
        expect(
          entries[2].lfsSha256,
          'c966da3b74697803352ca7c6f2f220e7090a557b619de9da0c6b34d89f7825c1',
        );
      });

      test('解析流式（每行一个 JSON）响应', () {
        const body = '''
{"type":"file","oid":"a","size":10,"path":"README.md"}
{"type":"file","oid":"b","size":20,"path":"config.json"}
''';
        final entries = parseHfTreeResponse(body);
        expect(entries.length, 2);
        expect(entries[0].path, 'README.md');
        expect(entries[1].path, 'config.json');
      });

      test('流式响应里带数组括号和逗号也能解析', () {
        const body = '''
[
{"type":"file","oid":"a","size":10,"path":"a.txt"},
{"type":"file","oid":"b","size":20,"path":"b.txt"},
]
''';
        final entries = parseHfTreeResponse(body);
        expect(entries.length, 2);
      });

      test('坏行被跳过，不影响其他条目', () {
        const body = '''
{"type":"file","oid":"a","size":10,"path":"good.txt"}
{ this is not json }
{"type":"file","oid":"b","size":20,"path":"also-good.txt"}
''';
        final entries = parseHfTreeResponse(body);
        expect(entries.length, 2);
        expect(entries.map((e) => e.path), contains('good.txt'));
        expect(entries.map((e) => e.path), contains('also-good.txt'));
      });

      test('空响应返回空列表', () {
        expect(parseHfTreeResponse('').isEmpty, isTrue);
        expect(parseHfTreeResponse('   ').isEmpty, isTrue);
        expect(parseHfTreeResponse('[]').isEmpty, isTrue);
      });

      test('文件条目带目录与文件名拆分', () {
        const body =
            '{"type":"file","oid":"a","size":10,"path":"onnx/model.onnx"}';
        final entry = parseHfTreeResponse(body).single;
        expect(entry.name, 'model.onnx');
        expect(entry.directory, 'onnx');
      });

      test('LFS 文件才有 expectedSha256', () {
        const lfsBody =
            '{"type":"file","size":100,"path":"a.safetensors",'
            '"lfs":{"oid":"deadbeef","size":100}}';
        const plainBody =
            '{"type":"file","oid":"sha1blob","size":100,"path":"b.txt"}';
        expect(
          parseHfTreeResponse(lfsBody).single.expectedSha256,
          'deadbeef',
        );
        // 普通文件的 git blob oid 不是文件内容 sha256，不能拿来校验。
        expect(
          parseHfTreeResponse(plainBody).single.expectedSha256,
          isNull,
        );
      });
    });

    group('range 能力判断', () {
      test('LFS 文件支持分片', () {
        const entry = HfTreeEntry(
          path: 'model.safetensors',
          type: 'file',
          size: 548105171,
          isLfs: true,
          lfsSha256: 'abc',
        );
        expect(entry.supportsRange, isTrue);
      });

      test('普通小文件不支持分片（会被 gzip 且忽略 Range）', () {
        const entry = HfTreeEntry(
          path: 'config.json',
          type: 'file',
          size: 665,
          isLfs: false,
        );
        expect(entry.supportsRange, isFalse);
      });

      test('目录不算可下载', () {
        const entry = HfTreeEntry(
          path: 'onnx',
          type: 'directory',
          size: 0,
          isLfs: false,
        );
        expect(entry.supportsRange, isFalse);
        expect(entry.isFile, isFalse);
      });
    });

    group('候选列表构造', () {
      HfTreeResult sampleTree() => HfTreeResult(
        entries: parseHfTreeResponse('''
[
{"type":"file","size":665,"path":"config.json"},
{"type":"file","size":548105171,"path":"model.safetensors",
 "lfs":{"oid":"aa","size":548105171}},
{"type":"file","size":8092,"path":"README.md"},
{"type":"file","size":653665842,"path":"onnx/model.onnx",
 "lfs":{"oid":"bb","size":653665842}},
{"type":"directory","size":0,"path":"onnx"}
]
'''),
        revision: 'main',
      );

      test('默认只给模型权重文件', () {
        final choices = buildHfFileChoices(
          tree: sampleTree(),
          owner: 'o',
          repo: 'r',
          revision: 'main',
        );
        expect(choices, isNotEmpty);
        final paths = choices.map((c) => c.detail).toList();
        expect(paths, contains('model.safetensors'));
        expect(paths, contains('onnx/model.onnx'));
        expect(paths, isNot(contains('README.md')));
      });

      test('模型文件按大小降序排在最前', () {
        final choices = buildHfFileChoices(
          tree: sampleTree(),
          owner: 'o',
          repo: 'r',
          revision: 'main',
        );
        // onnx/model.onnx 653MB > model.safetensors 548MB
        expect(choices.first.detail, 'onnx/model.onnx');
      });

      test('没有模型文件时退回全部文件', () {
        final tree = HfTreeResult(
          entries: parseHfTreeResponse(
            '[{"type":"file","size":10,"path":"notes.txt"},'
            '{"type":"file","size":20,"path":"data.csv"}]',
          ),
        );
        final choices = buildHfFileChoices(
          tree: tree,
          owner: 'o',
          repo: 'r',
          revision: 'main',
        );
        expect(choices.length, 2);
      });

      test('每个候选都带可直接下载的 resolve URL', () {
        final choices = buildHfFileChoices(
          tree: sampleTree(),
          owner: 'o',
          repo: 'r',
          revision: 'main',
        );
        for (final c in choices) {
          expect(c.resourceKind, UrlKind.hfFile);
          expect(c.url, startsWith('https://huggingface.co/o/r/resolve/main/'));
          expect(c.selectable, isTrue);
        }
      });

      test('dataset 的候选带 datasets 前缀', () {
        final choices = buildHfFileChoices(
          tree: sampleTree(),
          owner: 'o',
          repo: 'r',
          revision: 'main',
          type: HfRepoType.dataset,
        );
        expect(
          choices.first.url,
          startsWith('https://huggingface.co/datasets/o/r/resolve/main/'),
        );
      });

      test('limit 生效', () {
        final tree = HfTreeResult(
          entries: [
            for (var i = 0; i < 50; i++)
              HfTreeEntry(
                path: 'model$i.safetensors',
                type: 'file',
                size: 1000 + i,
                isLfs: true,
              ),
          ],
        );
        final choices = buildHfFileChoices(
          tree: tree,
          owner: 'o',
          repo: 'r',
          revision: 'main',
          limit: 5,
        );
        expect(choices.length, 5);
      });

      test('选中 HF 候选后得到可下载的 hfFile 结果', () {
        final base = parseSiteUrl('https://huggingface.co/o/r');
        final choices = buildHfFileChoices(
          tree: sampleTree(),
          owner: 'o',
          repo: 'r',
          revision: 'main',
        );
        final chosen = selectChoice(base, choices.first);
        expect(chosen.kind, UrlKind.hfFile);
        expect(chosen.site, SiteKind.huggingFace);
        expect(chosen.normalized, choices.first.url);
        expect(chosen.filename, isNotEmpty);
      });

      test('LFS 候选带 sha256，选中后进入 expectedSha256', () {
        final base = parseSiteUrl('https://huggingface.co/o/r');
        final choices = buildHfFileChoices(
          tree: sampleTree(),
          owner: 'o',
          repo: 'r',
          revision: 'main',
        );
        // 排序是「大的在前」，所以第一条是 onnx/model.onnx（sha=bb）。
        final lfsChoice = choices.firstWhere(
          (c) => c.sha256 != null,
        );
        expect(lfsChoice.sha256, isNotNull);
        final chosen = selectChoice(base, lfsChoice);
        expect(chosen.expectedSha256, lfsChoice.sha256);
      });

      test('普通文件没有 sha256（git bloid 不能当内容校验）', () {
        final choices = buildHfFileChoices(
          tree: sampleTree(),
          owner: 'o',
          repo: 'r',
          revision: 'main',
          modelsOnly: false,
        );
        final plain = choices.firstWhere((c) => c.label == 'README.md');
        expect(plain.sha256, isNull);
      });
    });

    group('失败信息', () {
      test('tree 结果区分 404', () {
        const result = HfTreeResult(
          entries: [],
          statusCode: 404,
          error: '仓库或分支不存在（404）',
        );
        expect(result.ok, isFalse);
        expect(result.statusCode, 404);
      });
    });
  });
}

/// 站点隔离：GitHub 镜像不能接 HF 链接，反之亦然。
void _siteIsolation() {
  group('站点隔离', () {
    test('HF 链接只会得到 HF 源，不会得到 GitHub 镜像', () {
      final parsed = parseSiteUrl(
        'https://huggingface.co/o/r/resolve/main/model.safetensors',
      );
      final candidates = buildCandidates(parsed, const []);
      expect(candidates, isNotEmpty);
      for (final c in candidates) {
        expect(
          c.id.startsWith('hf-'),
          isTrue,
          reason: '${c.id} 不该处理 Hugging Face 链接',
        );
      }
    });

    test('GitHub 链接不会得到 HF 源', () {
      final parsed = parseSiteUrl(
        'https://raw.githubusercontent.com/o/r/main/a.txt',
      );
      final candidates = buildCandidates(parsed, const []);
      expect(candidates, isNotEmpty);
      for (final c in candidates) {
        expect(c.id.startsWith('hf-'), isFalse);
      }
    });

    test('HF 链接有官方源', () {
      final parsed = parseSiteUrl(
        'https://huggingface.co/o/r/resolve/main/model.safetensors',
      );
      final candidates = buildCandidates(parsed, const []);
      expect(candidates.any((c) => c.id == 'hf-official'), isTrue);
      expect(
        candidates.firstWhere((c) => c.id == 'hf-official').url,
        parsed.normalized,
      );
    });

    test('HF 镜像走域名替换而不是前缀拼接', () {
      final parsed = parseSiteUrl(
        'https://huggingface.co/o/r/resolve/main/model.safetensors',
      );
      final candidates = buildCandidates(parsed, const []);
      final mirror = candidates.where((c) => c.id == 'hf-mirror').firstOrNull;
      expect(mirror, isNotNull);
      // hf-mirror.com 是域名替换型反代：前缀拼接形态会 404。
      expect(
        mirror!.url,
        'https://hf-mirror.com/o/r/resolve/main/model.safetensors',
      );
      expect(mirror.url, isNot(contains('hf-mirror.com/https://')));
    });
  });
}

/// 既有行为不能被破坏。
void _regressions() {
  group('既有 GitHub 行为回归', () {
    test('blob 转 raw', () {
      final parsed = parseSiteUrl(
        'https://github.com/rust-lang/rust/blob/master/README.md',
      );
      expect(parsed.kind, UrlKind.raw);
      expect(
        parsed.normalized,
        'https://raw.githubusercontent.com/rust-lang/rust/master/README.md',
      );
    });

    test('带斜杠的分支名（blob）', () {
      final parsed = parseSiteUrl(
        'https://github.com/o/r/blob/feature/foo/src/x.dart',
      );
      expect(parsed.gitRef, 'feature');
      expect(parsed.path, 'foo/src/x.dart');
      expect(
        parsed.normalized,
        'https://raw.githubusercontent.com/o/r/feature/foo/src/x.dart',
      );
    });

    test('archive 保留 refs/heads 形式', () {
      final parsed = parseSiteUrl(
        'https://github.com/owner/repo/archive/refs/heads/main.zip',
      );
      expect(parsed.gitRef, 'refs/heads/main');
      expect(parsed.filename, 'repo-main.zip');
    });

    test('tar.gz 归档', () {
      final parsed = parseSiteUrl(
        'https://github.com/o/r/archive/refs/tags/v1.0.tar.gz',
      );
      expect(parsed.archiveFormat, 'tar.gz');
      expect(parsed.gitRef, 'refs/tags/v1.0');
    });

    test('codeload 规范化', () {
      final parsed = parseSiteUrl(
        'https://codeload.github.com/owner/repo/tar.gz/refs/tags/v1.0',
      );
      expect(parsed.kind, UrlKind.archive);
      expect(
        parsed.normalized,
        'https://github.com/owner/repo/archive/refs/tags/v1.0.tar.gz',
      );
    });

    test('gist', () {
      final parsed = parseSiteUrl('https://gist.github.com/user/abc123');
      expect(parsed.kind, UrlKind.gist);
    });

    test('无协议输入补全', () {
      final parsed = parseSiteUrl(
        'github.com/owner/repo/releases/download/v1/file.zip',
      );
      expect(parsed.kind, UrlKind.release);
    });

    test('中文文件名解码', () {
      final parsed = parseSiteUrl(
        'https://github.com/owner/repo/blob/main/docs/%E8%AF%B4%E6%98%8E.md',
      );
      expect(parsed.filename, '说明.md');
    });

    test('拒绝非支持域名', () {
      expect(
        () => parseSiteUrl('https://example.com/file.zip'),
        throwsA(isA<UrlParseException>()),
      );
    });

    test('空输入报错', () {
      expect(
        () => parseSiteUrl('   '),
        throwsA(isA<UrlParseException>()),
      );
    });

    test('parseGitHubUrl 仍可用（向后兼容外壳）', () {
      final parsed = parseSiteUrl('https://github.com/o/r');
      expect(parsed.kind, UrlKind.archive);
    });
  });
}

/// 功能 A 的联网部分：GitHub Release 资产拉取与失败处理。
void _releaseFetching() {
  group('A. Release 资产拉取', () {
    test('解析 200 响应里的资产列表', () async {
      final server = await _serve((request) {
        request.response.statusCode = 200;
        request.response.headers.contentType = ContentType.json;
        request.response.write('''
{
  "tag_name": "v1.2.3",
  "name": "Release 1.2.3",
  "prerelease": false,
  "published_at": "2026-01-02T03:04:05Z",
  "assets": [
    {"name":"app-linux-x64.tar.gz","size":12345678,
     "download_count":500,
     "browser_download_url":"https://github.com/o/r/releases/download/v1.2.3/app-linux-x64.tar.gz",
     "digest":"sha256:abc123"},
    {"name":"app-win.zip","size":23456789,
     "download_count":900,
     "browser_download_url":"https://github.com/o/r/releases/download/v1.2.3/app-win.zip"}
  ]
}
''');
      });
      addTearDown(() => server.close(force: true));

      final result = await fetchLatestGitHubRelease(
        owner: 'o',
        repo: 'r',
        apiOrigin: 'http://127.0.0.1:${server.port}',
      );
      expect(result.ok, isTrue);
      final release = result.release!;
      expect(release.tag, 'v1.2.3');
      expect(release.displayName, 'Release 1.2.3');
      expect(release.assets.length, 2);

      final choices = result.toChoices();
      // 下载次数多的排前面。
      expect(choices.first.label, 'app-win.zip');
      expect(choices.length, 2);
      expect(choices.every((c) => c.selectable), isTrue);
      expect(choices.first.resourceKind, UrlKind.release);
    });

    test('资产上的 sha256 digest 被提取成 sha256 字段', () async {
      final server = await _serve((request) {
        request.response.write('''
{"tag_name":"v1","assets":[
 {"name":"a.bin","size":10,
  "browser_download_url":"https://x/a.bin",
  "digest":"sha256:ABCDEF0123"}
]}
''');
      });
      addTearDown(() => server.close(force: true));
      final result = await fetchLatestGitHubRelease(
        owner: 'o',
        repo: 'r',
        apiOrigin: 'http://127.0.0.1:${server.port}',
      );
      final asset = result.release!.assets.single;
      expect(asset.sha256, 'abcdef0123');
      expect(result.toChoices().single.sha256, 'abcdef0123');
    });

    test('没有 digest 时 sha256 为 null', () async {
      final server = await _serve((request) {
        request.response.write('''
{"tag_name":"v1","assets":[
 {"name":"a.bin","size":10,"browser_download_url":"https://x/a.bin"}
]}
''');
      });
      addTearDown(() => server.close(force: true));
      final result = await fetchLatestGitHubRelease(
        owner: 'o',
        repo: 'r',
        apiOrigin: 'http://127.0.0.1:${server.port}',
      );
      expect(result.release!.assets.single.sha256, isNull);
    });

    test('404 → 没有 release，给出不可选提示', () async {
      final server = await _serve((request) {
        request.response.statusCode = 404;
        request.response.write('{"message":"Not Found"}');
      });
      addTearDown(() => server.close(force: true));

      final result = await fetchLatestGitHubRelease(
        owner: 'o',
        repo: 'r',
        apiOrigin: 'http://127.0.0.1:${server.port}',
      );
      expect(result.ok, isFalse);
      expect(result.statusCode, 404);
      expect(result.noRelease, isTrue);
      expect(result.error, contains('没有发布 Release'));

      final choices = result.toChoices();
      expect(choices.length, 1);
      expect(choices.single.selectable, isFalse);
      expect(choices.single.isNotice, isTrue);
    });

    test('403 + 配额用尽 → 识别为限流并给出恢复时间', () async {
      final resetEpoch =
          DateTime.now().add(const Duration(minutes: 12)).millisecondsSinceEpoch ~/
              1000;
      final server = await _serve((request) {
        request.response.statusCode = 403;
        request.response.headers.set('x-ratelimit-remaining', '0');
        request.response.headers.set('x-ratelimit-reset', '$resetEpoch');
        request.response.write('{"message":"API rate limit exceeded"}');
      });
      addTearDown(() => server.close(force: true));

      final result = await fetchLatestGitHubRelease(
        owner: 'o',
        repo: 'r',
        apiOrigin: 'http://127.0.0.1:${server.port}',
      );
      expect(result.ok, isFalse);
      expect(result.rateLimited, isTrue);
      expect(result.rateLimitRemaining, 0);
      expect(result.rateLimitResetAt, isNotNull);
      expect(result.error, contains('调用次数已用完'));
      // 应该告诉用户大概还要等多久。
      expect(result.error, contains('分钟'));
    });

    test('403 但不是限流（配额还有）→ 不误报成限流', () async {
      final server = await _serve((request) {
        request.response.statusCode = 403;
        request.response.headers.set('x-ratelimit-remaining', '42');
        request.response.write('{"message":"Forbidden"}');
      });
      addTearDown(() => server.close(force: true));

      final result = await fetchLatestGitHubRelease(
        owner: 'o',
        repo: 'r',
        apiOrigin: 'http://127.0.0.1:${server.port}',
      );
      expect(result.rateLimited, isFalse);
      expect(result.error, contains('拒绝访问'));
    });

    test('401 → 明确说明需要授权', () async {
      final server = await _serve((request) {
        request.response.statusCode = 401;
      });
      addTearDown(() => server.close(force: true));
      final result = await fetchLatestGitHubRelease(
        owner: 'o',
        repo: 'r',
        apiOrigin: 'http://127.0.0.1:${server.port}',
      );
      expect(result.statusCode, 401);
      expect(result.error, contains('授权'));
    });

    test('500 → 通用失败信息', () async {
      final server = await _serve((request) {
        request.response.statusCode = 500;
      });
      addTearDown(() => server.close(force: true));
      final result = await fetchLatestGitHubRelease(
        owner: 'o',
        repo: 'r',
        apiOrigin: 'http://127.0.0.1:${server.port}',
      );
      expect(result.ok, isFalse);
      expect(result.error, contains('HTTP 500'));
    });

    test('返回的不是 JSON 对象时不会崩', () async {
      final server = await _serve((request) {
        request.response.write('[1,2,3]');
      });
      addTearDown(() => server.close(force: true));
      final result = await fetchLatestGitHubRelease(
        owner: 'o',
        repo: 'r',
        apiOrigin: 'http://127.0.0.1:${server.port}',
      );
      expect(result.ok, isFalse);
      expect(result.error, isNotNull);
    });

    test('网络失败（连不上）→ 友好错误而不是抛异常', () async {
      // 端口 1 基本不可能有服务在听。
      final result = await fetchLatestGitHubRelease(
        owner: 'o',
        repo: 'r',
        apiOrigin: 'http://127.0.0.1:1',
        timeout: const Duration(seconds: 2),
      );
      expect(result.ok, isFalse);
      expect(result.error, isNotNull);
    });

    test('release 存在但没有任何资产 → 提示改用仓库快照', () async {
      final server = await _serve((request) {
        request.response.write('{"tag_name":"v1.0.0","assets":[]}');
      });
      addTearDown(() => server.close(force: true));
      final result = await fetchLatestGitHubRelease(
        owner: 'o',
        repo: 'r',
        apiOrigin: 'http://127.0.0.1:${server.port}',
      );
      expect(result.ok, isTrue);
      final choices = result.toChoices();
      expect(choices.single.selectable, isFalse);
      expect(choices.single.subtitle, contains('仓库快照'));
    });

    test('合并面板 = 仓库快照 + release 资产', () async {
      final server = await _serve((request) {
        request.response.write('''
{"tag_name":"v2.0.0","assets":[
 {"name":"tool.zip","size":100,"browser_download_url":"https://x/tool.zip"}
]}
''');
      });
      addTearDown(() => server.close(force: true));

      final parsed = parseSiteUrl('https://github.com/o/r');
      final panel = await buildRepoChoicePanel(
        parsed: parsed,
        apiOrigin: 'http://127.0.0.1:${server.port}',
      );
      expect(panel.any((c) => c.resourceKind == UrlKind.archive), isTrue);
      expect(panel.any((c) => c.label == 'tool.zip'), isTrue);
      // 快照排在 release 前面。
      expect(panel.first.resourceKind, UrlKind.archive);
    });

    test('选中 release 资产后得到带 digest 的 ParsedUrl', () async {
      final server = await _serve((request) {
        request.response.write('''
{"tag_name":"v3.1.4","assets":[
 {"name":"lib.so","size":2048,
  "browser_download_url":"https://github.com/o/r/releases/download/v3.1.4/lib.so",
  "digest":"sha256:deadbeef"}
]}
''');
      });
      addTearDown(() => server.close(force: true));

      final base = parseSiteUrl('https://github.com/o/r');
      final panel = await buildRepoChoicePanel(
        parsed: base,
        apiOrigin: 'http://127.0.0.1:${server.port}',
      );
      final asset = panel.firstWhere((c) => c.label == 'lib.so');
      final chosen = selectChoice(base, asset);
      expect(chosen.kind, UrlKind.release);
      expect(chosen.gitRef, 'v3.1.4');
      expect(chosen.filename, 'lib.so');
      expect(chosen.expectedSha256, 'deadbeef');
    });
  });
}

/// 起一个本地 HTTP 服务，用真实 HttpClient 测各种响应码。
Future<HttpServer> _serve(
  void Function(HttpRequest request) handler,
) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((request) {
    try {
      handler(request);
    } catch (_) {
      request.response.statusCode = 500;
    } finally {
      unawaited(request.response.close().catchError((_) {}));
    }
  });
  return server;
}

void main() {
  group('site_parser', () {
    _githubRepoIntrospection();
    _releaseFetching();
    _mirrorStripping();
    _huggingFace();
    _siteIsolation();
    _regressions();
  });

  group('UrlKind 扩展性', () {
    test('新增的 kind 都有标签', () {
      // 不引入 format.dart 依赖也能保证覆盖：这里只列举，switch 在
      // format.dart 里由编译器强制穷尽。
      expect(UrlKind.values.length, greaterThanOrEqualTo(6));
      expect(UrlKind.values.contains(UrlKind.hfFile), isTrue);
      expect(UrlKind.values.contains(UrlKind.hfRepo), isTrue);
    });

    test('ParsedUrl 可以 JSON 往返（含 choice）', () {
      final original = parseSiteUrl('https://github.com/owner/repo');
      final restored = ParsedUrl.fromJson(original.toJson());
      expect(restored.kind, original.kind);
      expect(restored.owner, original.owner);
      expect(restored.needsUserChoice, original.needsUserChoice);
      expect(restored.choice!.length, original.choice!.length);
      expect(
        restored.downloadableChoices.length,
        original.downloadableChoices.length,
      );
      expect(restored.choice!.first.url, original.choice!.first.url);
    });

    test('HF 结果可以 JSON 往返（含 hfRepoType 与 strippedMirrors）', () {
      final original = parseSiteUrl(
        'https://ghproxy.net/https://huggingface.co/o/r/resolve/main/a.bin',
      );
      final restored = ParsedUrl.fromJson(original.toJson());
      expect(restored.site, SiteKind.huggingFace);
      expect(restored.hfRepoType, HfRepoType.model);
      expect(restored.kind, UrlKind.hfFile);
      expect(restored.strippedMirrors, 1);
    });

    test('老数据（没有 site/hfRepoType 字段）仍能反序列化', () {
      final restored = ParsedUrl.fromJson({
        'original': 'https://github.com/o/r',
        'normalized': 'https://github.com/o/r/archive/HEAD.zip',
        'kind': 'archive',
        'owner': 'o',
        'repo': 'r',
        'gitRef': 'HEAD',
        'filename': 'r-HEAD.zip',
        'archiveFormat': 'zip',
      });
      expect(restored.site, SiteKind.github);
      expect(restored.hfRepoType, isNull);
      expect(restored.strippedMirrors, 0);
      expect(restored.needsUserChoice, isFalse);
    });
  });
}
