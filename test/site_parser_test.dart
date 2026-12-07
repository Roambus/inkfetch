import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/format.dart';
import 'package:inkfetch/core/github_release.dart';
import 'package:inkfetch/core/huggingface.dart';
import 'package:inkfetch/core/mirror_strip.dart';
import 'package:inkfetch/core/models.dart';
import 'package:inkfetch/core/mirrors.dart';
import 'package:inkfetch/core/scheduler.dart';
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
      // 没指定版本，按最新 Release 处理。
      expect(parsed.releaseTag, isNull);
    });

    test('/releases/tag/{tag} 记住是哪一版', () {
      final parsed = parseSiteUrl(
        'https://github.com/owner/repo/releases/tag/v1.2.3',
      );
      expect(parsed.kind, UrlKind.archive);
      expect(parsed.needsUserChoice, isTrue);
      expect(parsed.releaseTag, 'v1.2.3');
      // 说明文字里也要提到这一版，否则用户不知道看的是哪一版。
      expect(parsed.choiceReason, contains('v1.2.3'));
    });

    test('/releases/latest 不是具体版本', () {
      final parsed = parseSiteUrl(
        'https://github.com/owner/repo/releases/latest',
      );
      expect(parsed.releaseTag, isNull);
    });

    test('仓库与 Release 页面都标记为需要联网拉候选', () {
      for (final url in [
        'https://github.com/owner/repo',
        'https://github.com/owner/repo/releases',
        'https://github.com/owner/repo/releases/tag/v1',
      ]) {
        expect(
          parseSiteUrl(url).remoteChoicesPending,
          isTrue,
          reason: url,
        );
      }
      // 单文件直链不需要联网拉列表。
      expect(
        parseSiteUrl(
          'https://github.com/o/r/releases/download/v1/a.zip',
        ).remoteChoicesPending,
        isFalse,
      );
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

    test('剥离后是不认识的域名时兜底为通用直链', () {
      // 行为变更：以前这里报「无法识别剥离镜像后的链接」。
      // 现在任意 http(s) 直链都该能下，所以剥完不认识也照样解析成功，
      // 但必须保住两件事：确实剥了 1 层、确实没被误认成 GitHub / HF。
      final parsed = parseSiteUrl(
        'https://ghproxy.net/https://example.com/file.zip',
      );
      expect(parsed.kind, UrlKind.generic);
      expect(parsed.site, SiteKind.other);
      expect(parsed.strippedMirrors, 1);
      expect(parsed.normalized, 'https://example.com/file.zip');
      expect(parsed.filename, 'file.zip');
      expect(parsed.note, contains('已自动剥离 1 层镜像前缀'));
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

/// 功能 D：通用直链（任意 HTTP(S) 链接）。
void _genericUrls() {
  group('D. 通用直链', () {
    group('解析', () {
      test('普通 HTTPS 直链解析成 generic', () {
        final parsed = parseSiteUrl(
          'https://cdn.example.com/releases/tool-1.2.3.zip',
        );
        expect(parsed.kind, UrlKind.generic);
        expect(parsed.site, SiteKind.other);
        expect(parsed.filename, 'tool-1.2.3.zip');
        expect(
          parsed.normalized,
          'https://cdn.example.com/releases/tool-1.2.3.zip',
        );
        expect(parsed.strippedMirrors, 0);
        // 通用直链没有 GitHub 语义的字段，不能瞎填。
        expect(parsed.owner, isNull);
        expect(parsed.repo, isNull);
        expect(parsed.gitRef, isNull);
        expect(parsed.path, isNull);
        expect(parsed.choice, isNull);
        expect(parsed.needsUserChoice, isFalse);
      });

      test('http 也支持（不只是 https）', () {
        final parsed = parseSiteUrl('http://mirror.lan:8080/pkg/app.deb');
        expect(parsed.kind, UrlKind.generic);
        expect(parsed.filename, 'app.deb');
      });

      test('带查询参数时 filename 不含 ? 和参数', () {
        final parsed = parseSiteUrl(
          'https://example.com/download?id=123&token=abc',
        );
        expect(parsed.filename, 'download');
        expect(parsed.filename.contains('?'), isFalse);
        expect(parsed.filename.contains('='), isFalse);
        // 签名参数必须整条保留，否则下载会 403。
        expect(
          parsed.normalized,
          'https://example.com/download?id=123&token=abc',
        );
      });

      test('有文件名时查询参数同样不污染 filename', () {
        final parsed = parseSiteUrl(
          'https://example.com/a/b/data.csv?version=2&sig=deadbeef',
        );
        expect(parsed.filename, 'data.csv');
        expect(parsed.normalized, contains('sig=deadbeef'));
      });

      test('路径以 / 结尾时用回退名', () {
        final parsed = parseSiteUrl('https://example.com/dir/');
        expect(parsed.kind, UrlKind.generic);
        expect(parsed.filename, 'download.bin');
        expect(parsed.normalized, 'https://example.com/dir/');
      });

      test('根路径同样用回退名', () {
        expect(parseSiteUrl('https://example.com').filename, 'download.bin');
        expect(parseSiteUrl('https://example.com/').filename, 'download.bin');
      });

      test('无扩展名的链接也能解析', () {
        final parsed = parseSiteUrl('https://example.com/api/export');
        expect(parsed.kind, UrlKind.generic);
        // 没有扩展名不是错误：最后一段就是能拿到的最好线索。
        expect(parsed.filename, 'export');
      });

      test('中文 / 编码文件名被正确解码', () {
        final parsed = parseSiteUrl(
          'https://example.com/files/%E8%AF%B4%E6%98%8E%E6%96%87%E6%A1%A3.pdf',
        );
        expect(parsed.filename, '说明文档.pdf');
      });

      test('URL 编码的空格被解码', () {
        final parsed = parseSiteUrl(
          'https://example.com/files/%E6%88%91%20%E7%9A%84%20file.zip',
        );
        expect(parsed.filename, '我 的 file.zip');
      });

      test('百分号编码的斜杠不会变成路径分隔符', () {
        // %2F 解码后是 `/`，sanitizeFilename 会保留最后一段而不是拆开。
        final parsed = parseSiteUrl('https://example.com/file%2Fname.bin');
        expect(parsed.kind, UrlKind.generic);
        expect(parsed.filename, isNot(contains('/')));
      });

      test('note 说明这是通用直链', () {
        final parsed = parseSiteUrl('https://example.com/file.zip');
        expect(parsed.note, contains('通用直链'));
      });

      test('非 http(s) 协议仍然拒绝（下游 HTTP 客户端下不了）', () {
        expect(
          () => parseSiteUrl('ftp://example.com/file.zip'),
          throwsA(
            isA<UrlParseException>().having(
              (e) => e.message,
              'message',
              contains('只支持 http:// 或 https://'),
            ),
          ),
        );
        // file:// 有 path 但没有 host，会在更前面就被拦下。
        expect(
          () => parseSiteUrl('file:///C:/x.bin'),
          throwsA(isA<UrlParseException>()),
        );
      });
    });

    group('镜像前缀', () {
      test('套了镜像前缀的通用链接：剥离后是 generic 且层数正确', () {
        final parsed = parseSiteUrl(
          'https://ghproxy.net/https://files.example.com/tool.zip',
        );
        expect(parsed.kind, UrlKind.generic);
        expect(parsed.site, SiteKind.other);
        expect(parsed.strippedMirrors, 1);
        expect(parsed.normalized, 'https://files.example.com/tool.zip');
        expect(parsed.filename, 'tool.zip');
        // original 保留用户的原始输入，UI 才能回显「你粘的是什么」。
        expect(
          parsed.original,
          'https://ghproxy.net/https://files.example.com/tool.zip',
        );
      });

      test('多层前缀也全部剥掉', () {
        final parsed = parseSiteUrl(
          'https://ghproxy.net/https://gh-proxy.com/https://x.example.com/a.bin',
        );
        expect(parsed.kind, UrlKind.generic);
        expect(parsed.strippedMirrors, 2);
        expect(parsed.normalized, 'https://x.example.com/a.bin');
        expect(parsed.filename, 'a.bin');
      });

      test('剥离提示只出现一次，不重复拼接', () {
        final parsed = parseSiteUrl(
          'https://ghproxy.net/https://files.example.com/tool.zip',
        );
        final note = parsed.note!;
        expect(note, contains('已自动剥离 1 层镜像前缀'));
        // 曾经有两条 note 路径各加一遍导致文案重复，钉住它。
        expect(
          '已自动剥离'.allMatches(note).length,
          1,
          reason: 'note 被重复追加了：$note',
        );
      });

      test('没剥前缀时 note 不提剥离，避免误导', () {
        final parsed = parseSiteUrl('https://example.com/file.zip');
        expect(parsed.note, isNot(contains('剥离')));
      });
    });

    group('与站点的互不干扰', () {
      test('GitHub / HF 链接不会被兜底成 generic', () {
        expect(
          parseSiteUrl('https://github.com/o/r/archive/main.zip').kind,
          UrlKind.archive,
        );
        expect(
          parseSiteUrl(
            'https://huggingface.co/o/r/resolve/main/config.json',
          ).kind,
          UrlKind.hfFile,
        );
        expect(
          parseSiteUrl('https://raw.githubusercontent.com/o/r/main/a.bin').kind,
          UrlKind.raw,
        );
      });

      test('相似域名不会被误认成 GitHub', () {
        // 主机名比对必须整段相等，不能是后缀匹配。
        final parsed = parseSiteUrl('https://github.com.evil.example/a/b.zip');
        expect(parsed.kind, UrlKind.generic);
        expect(parsed.site, SiteKind.other);
      });
    });

    group('候选源', () {
      test('通用直链只有一个直连源', () {
        final parsed = parseSiteUrl('https://example.com/file.zip');
        final candidates = buildCandidates(parsed, const []);
        expect(candidates.length, 1);
        final direct = candidates.single;
        expect(direct.id, 'direct');
        expect(direct.name, '直连');
        expect(direct.url, 'https://example.com/file.zip');
        expect(direct.lane, 'official');
        expect(direct.priority, 0);
        expect(direct.experimental, isFalse);
        // 这条源要独自承载全部分片，maxConns 卡小了就没有多线程。
        expect(direct.maxConns, greaterThanOrEqualTo(32));
      });

      test('GitHub 镜像不会去拼通用链接', () {
        // 内置镜像的 supports 都不含 generic，这是站点隔离的关键：
        // ghproxy 之类会把通用链接拼成必然 404 的地址。
        final parsed = parseSiteUrl('https://example.com/file.zip');
        final candidates = buildCandidates(parsed, const []);
        expect(candidates.any((c) => c.id == 'official'), isFalse);
        expect(candidates.any((c) => c.id == 'ghproxy'), isFalse);
        expect(candidates.any((c) => c.url != parsed.normalized), isFalse);
      });

      test('禁用列表不影响直连源（它不是可开关的镜像）', () {
        final parsed = parseSiteUrl('https://example.com/file.zip');
        final candidates = buildCandidates(parsed, const [
          'official',
          'direct',
        ]);
        expect(candidates.length, 1);
        expect(candidates.single.url, 'https://example.com/file.zip');
      });

      test('GitHub 链接的候选里没有 direct', () {
        final parsed = parseSiteUrl('https://github.com/o/r/archive/main.zip');
        final candidates = buildCandidates(parsed, const []);
        expect(candidates, isNotEmpty);
        expect(candidates.any((c) => c.id == 'direct'), isFalse);
      });

      test('直连源的 maxConns 能一路传到 planThreads（不是白给 32）', () {
        // 这是本层对下游唯一的硬要求：maxConns 是 SiteAllocation 的上限，
        // 卡小了分片数量就被卡小。用一个「探测完了，Range 可用」的源
        // 走一遍真实的 planThreads，确认 32 真的落到了 connections 上。
        final parsed = parseSiteUrl('https://example.com/big.bin');
        final candidate = buildCandidates(parsed, const []).single;
        final probe = SourceProbe(
          id: candidate.id,
          name: candidate.name,
          url: candidate.url,
          lane: candidate.lane,
          status: ProbeStatus.healthy,
          httpStatus: 206,
          supportsRange: true,
          totalSize: 200 * 1024 * 1024,
          latencyMs: 40,
          speedBps: 4000000,
          score: 4000000,
          maxConns: candidate.maxConns,
          experimental: candidate.experimental,
        );
        final plan = planThreads([probe], 200 * 1024 * 1024, 32);
        expect(plan.singleStream, isFalse);
        expect(plan.sites.length, 1);
        expect(plan.totalConnections, 32, reason: '单源时全部连接都应给它');
        expect(plan.sites.single.maxConns, candidate.maxConns);
      });

      test('放到 4 条会卡住多线程（反向验证 32 的必要性）', () {
        // 把同一个源人为改成 maxConns: 4，planThreads 就只能给 4 条。
        // 这条用例的作用是把「为什么必须 32」从注释变成可执行事实。
        final parsed = parseSiteUrl('https://example.com/big.bin');
        final candidate = buildCandidates(parsed, const []).single;
        final cramped = SourceProbe(
          id: candidate.id,
          name: candidate.name,
          url: candidate.url,
          lane: candidate.lane,
          status: ProbeStatus.healthy,
          httpStatus: 206,
          supportsRange: true,
          totalSize: 200 * 1024 * 1024,
          latencyMs: 40,
          speedBps: 4000000,
          score: 4000000,
          maxConns: 4,
          experimental: candidate.experimental,
        );
        final plan = planThreads([cramped], 200 * 1024 * 1024, 32);
        expect(plan.totalConnections, 4);
      });
    });

    group('选择项', () {
      test('selectChoice 对 generic 候选抛异常', () {
        final base = parseSiteUrl('https://example.com/file.zip');
        final choice = ParseChoice(
          resourceKind: UrlKind.generic,
          label: 'file.zip',
          subtitle: '',
          url: 'https://example.com/file.zip',
        );
        expect(
          () => selectChoice(base, choice),
          throwsA(
            isA<UrlParseException>().having(
              (e) => e.message,
              'message',
              contains('不是可下载的资源'),
            ),
          ),
        );
      });
    });

    group('标签与序列化', () {
      test('generic 有中文标签', () {
        expect(kindLabel(UrlKind.generic), contains('直链'));
      });

      test('other 站点有中文标签', () {
        expect(siteLabel(SiteKind.other), isNotEmpty);
      });

      test('每一个 kind / site 都有非空标签（防止将来加值忘补）', () {
        for (final kind in UrlKind.values) {
          expect(kindLabel(kind), isNotEmpty, reason: 'kind $kind 缺标签');
        }
        for (final site in SiteKind.values) {
          expect(siteLabel(site), isNotEmpty, reason: 'site $site 缺标签');
        }
      });

      test('generic 结果可以 JSON 往返', () {
        final original = parseSiteUrl(
          'https://ghproxy.net/https://files.example.com/'
          '%E6%96%87%E6%A1%A3.pdf?x=1',
        );
        final restored = ParsedUrl.fromJson(original.toJson());
        expect(restored.kind, UrlKind.generic);
        expect(restored.site, SiteKind.other);
        expect(restored.filename, '文档.pdf');
        expect(restored.normalized, original.normalized);
        expect(restored.strippedMirrors, 1);
      });

      test('老数据里的未知 kind 仍兜底为 raw（新枚举值不破坏兜底）', () {
        final restored = ParsedUrl.fromJson({
          'original': 'https://x/a',
          'normalized': 'https://x/a',
          'kind': 'kindFromTheFuture',
          'filename': 'a',
        });
        expect(restored.kind, UrlKind.raw);
        expect(restored.site, SiteKind.github);
      });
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

    test('不再拒绝非支持域名：未知域名解析为通用直链', () {
      // 行为变更：以前这里抛 UrlParseException（「暂不支持该域名」）。
      // 现在任意域名都走通用单文件直链；但**不能**因此把它误认成
      // GitHub / HF —— 那会让它套上无效的镜像规则。
      final parsed = parseSiteUrl('https://example.com/file.zip');
      expect(parsed.kind, UrlKind.generic);
      expect(parsed.site, SiteKind.other);
      expect(parsed.owner, isNull);
      expect(parsed.repo, isNull);
      expect(parsed.strippedMirrors, 0);
      expect(parsed.normalized, 'https://example.com/file.zip');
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

    test('全部 release 都是预发布时 /latest 404，退到列表而不是说「没有 release」', () async {
      final paths = <String>[];
      final server = await _serve((request) {
        final path = request.uri.path;
        paths.add(path);
        if (path.endsWith('/releases/latest')) {
          request.response.statusCode = 404;
          request.response.write('{"message":"Not Found"}');
          return;
        }
        if (path.endsWith('/releases')) {
          request.response.write('''
[
 {"tag_name":"v2.0.0-rc1","prerelease":true,"assets":[
   {"name":"beta.zip","size":10,
    "browser_download_url":"https://x/beta.zip"}
 ]}
]
''');
          return;
        }
        request.response.statusCode = 404;
      });
      addTearDown(() => server.close(force: true));

      final result = await fetchLatestGitHubRelease(
        owner: 'o',
        repo: 'r',
        apiOrigin: 'http://127.0.0.1:${server.port}',
      );
      expect(result.ok, isTrue);
      expect(result.release!.tag, 'v2.0.0-rc1');
      expect(result.toChoices().single.label, 'beta.zip');
      // 真的去拉了列表，而不是直接信 404。
      expect(paths.any((p) => p.endsWith('/releases')), isTrue);
    });

    test('两个接口都没 release 时才报「没有发布 Release」', () async {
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
      expect(result.noRelease, isTrue);
      expect(result.error, contains('没有发布 Release'));
    });

    test('指定 tag 时拉那一版，而不是 latest', () async {
      final paths = <String>[];
      final server = await _serve((request) {
        paths.add(request.uri.path);
        request.response.write('''
{"tag_name":"v1.4.0","assets":[
 {"name":"old.zip","size":10,
  "browser_download_url":"https://x/old.zip"}
]}
''');
      });
      addTearDown(() => server.close(force: true));

      final result = await fetchGitHubRelease(
        owner: 'o',
        repo: 'r',
        tag: 'v1.4.0',
        apiOrigin: 'http://127.0.0.1:${server.port}',
      );
      expect(result.ok, isTrue);
      expect(result.release!.tag, 'v1.4.0');
      expect(paths.single, endsWith('/releases/tags/v1.4.0'));
    });

    test('指定 tag 不存在时说清是哪个 tag', () async {
      final server = await _serve((request) {
        request.response.statusCode = 404;
        request.response.write('{"message":"Not Found"}');
      });
      addTearDown(() => server.close(force: true));
      final result = await fetchGitHubRelease(
        owner: 'o',
        repo: 'r',
        tag: 'v9.9.9',
        apiOrigin: 'http://127.0.0.1:${server.port}',
      );
      expect(result.ok, isFalse);
      expect(result.error, contains('v9.9.9'));
    });

    test('空名字 / 空链接的脏资产不会进面板', () async {
      final server = await _serve((request) {
        request.response.write('''
{"tag_name":"v1","assets":[
 {"name":"","size":0,"browser_download_url":""},
 {"name":"ok.zip","size":10,"browser_download_url":"https://x/ok.zip"},
 {"name":"no-url.zip","size":10,"browser_download_url":""}
]}
''');
      });
      addTearDown(() => server.close(force: true));
      final result = await fetchLatestGitHubRelease(
        owner: 'o',
        repo: 'r',
        apiOrigin: 'http://127.0.0.1:${server.port}',
      );
      final choices = result.toChoices();
      expect(choices.length, 1);
      expect(choices.single.label, 'ok.zip');
      expect(choices.single.selectable, isTrue);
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
    _genericUrls();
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
