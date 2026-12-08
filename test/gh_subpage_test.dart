import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/format.dart';
import 'package:inkfetch/core/models.dart';
import 'package:inkfetch/core/site_parser.dart';

/// GitHub URL 解析的三类修正：
///
/// 1. **任意子页面仍然可用**——这是本功能的既有能力，也是一切改动的
///    前提。[GitHubSiteAdapter] 的 default 分支把未列名的子页面都当
///    仓库，这套「宽松」行为必须被锁死，否则修保留字时很容易顺手
///    把 `owner/repo/issues` 一起误杀。
/// 2. **系统页面不再被拆成假仓库**——`/topics/flutter` 以前会得到
///    `owner=topics, repo=flutter`，解析「成功」但请求必然 404。
/// 3. **用户 / 组织主页有自己的类型**——主页本身不可下载，要先列仓库
///    再选版本，比仓库链接多一层选择。
void main() {
  group('任意子页面仍是仓库（锁住 default 分支）', () {
    /// 真实存在的仓库子页面形态：改解析器时最容易被误伤的一批。
    ///
    /// 每一条都必须：owner / repo 正确、kind 是 archive、带本地候选、
    /// 标记「还要联网拉 Release 清单」。
    const subPages = <String>[
      '/issues',
      '/issues/123',
      '/pulls',
      '/pulls/42',
      '/actions',
      '/actions/workflows/ci.yml',
      '/wiki',
      '/graphs/commit-activity',
      '/commit/abc123def456',
      '/compare/v1.0...v2.0',
      '/branches',
      '/tags',
      '/network/dependencies',
      '/pulse',
      '/stargazers',
      '/forks',
      '/projects',
      '/security/advisories',
      '/blame/main/README.md',
      '/labels',
    ];

    for (final suffix in subPages) {
      test('$suffix 仍然解析成仓库并给出选择', () {
        final parsed = parseSiteUrl('https://github.com/owner/repo$suffix');
        expect(parsed.owner, 'owner', reason: suffix);
        expect(parsed.repo, 'repo', reason: suffix);
        // 未列名子页面走 default 分支 → 仓库快照 + 选择面板。
        expect(parsed.kind, UrlKind.archive, reason: suffix);
        expect(parsed.needsUserChoice, isTrue, reason: suffix);
        expect(parsed.remoteChoicesPending, isTrue, reason: suffix);
        expect(
          parsed.normalized,
          'https://github.com/owner/repo/archive/HEAD.zip',
          reason: suffix,
        );
      });
    }

    test('两段以上的正常仓库解析优先级没有被分类前移影响', () {
      // 「两段就是仓库」是最基本的前提：新加的保留字判断只否决第一段，
      // 不能让正常仓库落到别的分支里。
      final parsed = parseSiteUrl('https://github.com/torvalds/linux');
      expect(parsed.kind, UrlKind.archive);
      expect(parsed.owner, 'torvalds');
      expect(parsed.repo, 'linux');
    });

    test('owner 名与保留字同形时不影响 repo 的正确解析', () {
      // `git/git` 是 GitHub 官方仓库，`git` 也是真实账号。
      // 这类「看起来像保留字、其实是 owner」的不能误杀。
      final parsed = parseSiteUrl('https://github.com/git/git');
      expect(parsed.owner, 'git');
      expect(parsed.repo, 'git');
      expect(parsed.kind, UrlKind.archive);
    });
  });

  group('保留字：系统页面明确报错', () {
    /// 实测误判的系统页面路径，每一类都必须抛异常而不是产出假仓库。
    ///
    /// 注意 `orgs` / `users` 不在这里：`/orgs/x`、`/users/x` 的第二段是
    /// 真实账号名，属于「用户主页」而不是「无法处理的系统页面」，
    /// 由下一组用例单独覆盖。它们的错误形态是**被当成 owner**，
    /// 而不是被拒绝。
    const systemPages = <String>[
      '/topics/flutter', // a) 话题页
      '/settings/profile', // d) 账号设置
      '/marketplace/actions/foo', // e) 应用市场
      '/sponsors/someuser', // f) 赞助
      '/notifications', // 通知
      '/explore', // 发现
      '/trending', // 榜单
      '/features', // 功能页
      '/pricing', // 定价
      '/about', // 关于
      '/login', // 登录
      '/join', // 注册
      '/search?q=flutter', // 搜索
      '/dashboard', // 控制台
      '/codespaces', // 云开发环境
      '/collections', // 合集
      '/events', // 活动
    ];

    for (final path in systemPages) {
      test('$path 抛 UrlParseException 而不是产出假仓库', () {
        expect(
          () => parseSiteUrl('https://github.com$path'),
          throwsA(isA<UrlParseException>()),
          reason: path,
        );
      });
    }

    test('报错信息说清楚「这是系统页面」', () {
      try {
        parseSiteUrl('https://github.com/topics/flutter');
        fail('应当抛异常');
      } on UrlParseException catch (error) {
        // 提示要能指导用户下一步，而不只是「解析失败」。
        expect(error.message, contains('系统页面'));
        expect(error.message, contains('仓库链接'));
      }
    });

    test('保留字表包含全部实测误判的类型', () {
      // 把「实测发现的 6 类」变成表里的可执行事实：删掉任何一项都会红。
      for (final name in const [
        'topics',
        'orgs',
        'users',
        'settings',
        'marketplace',
        'sponsors',
      ]) {
        expect(
          kGitHubReservedFirstSegments.contains(name),
          isTrue,
          reason: '$name 必须在保留字表里',
        );
      }
      // 表要够用（任务要求 40-50 项），但也不能无限膨胀成黑名单。
      expect(kGitHubReservedFirstSegments.length, greaterThanOrEqualTo(40));
    });

    test('保留字判断大小写不敏感', () {
      expect(
        () => parseSiteUrl('https://github.com/SETTINGS/profile'),
        throwsA(isA<UrlParseException>()),
      );
    });

    test('系统页面不会产出任何候选（报错而不是静默降级）', () {
      // 关键性质：宁可报错，也不能返回一个「可下载」的假结果——
      // 那会让用户点了下载才发现 404。
      for (final path in ['/topics/flutter', '/settings/profile']) {
        Object? thrown;
        try {
          final parsed = parseSiteUrl('https://github.com$path');
          // 走到这里就失败了：记下来方便定位是哪条路径。
          thrown =
              '返回了结果：${parsed.normalized} '
              'choice=${parsed.choice?.length}';
        } catch (error) {
          thrown = error;
        }
        expect(thrown, isA<UrlParseException>(), reason: path);
      }
    });

    test('真实账号名不写进保留字表（否则 git/git 这类仓库会被误杀）', () {
      // 实证：GET api.github.com/users/{name} 对这三个返回 200。
      for (final realOwner in const [
        'git',
        'communities',
        'customer-stories',
      ]) {
        expect(
          kGitHubReservedFirstSegments.contains(realOwner),
          isFalse,
          reason: '$realOwner 是真实账号，不能当保留字',
        );
      }
      expect(
        parseSiteUrl('https://github.com/communities/foo').owner,
        'communities',
      );
      expect(
        parseSiteUrl('https://github.com/customer-stories/x').owner,
        'customer-stories',
      );
    });
  });

  group('用户 / 组织主页 → githubUser', () {
    test('/owner 解析成 githubUser', () {
      final parsed = parseSiteUrl('https://github.com/octocat');
      expect(parsed.kind, UrlKind.githubUser);
      expect(parsed.owner, 'octocat');
      expect(parsed.repo, isNull);
      expect(parsed.normalized, 'https://github.com/octocat');
      expect(parsed.filename, isNotEmpty);
    });

    test('用户页不带 choice（解析层不联网）', () {
      final parsed = parseSiteUrl('https://github.com/octocat');
      // 仓库列表要调 API 才拿得到，解析阶段不能假装已经有了。
      expect(parsed.needsUserChoice, isFalse);
      expect(parsed.requiresSelectionBeforeDownload, isTrue);
      expect(parsed.choiceReason, isNotNull);
    });

    test('用户页要求先选仓库 / 再选版本', () {
      final parsed = parseSiteUrl('https://github.com/octocat');
      // chainSelection 告诉 UI「选完这个还要再弹一次面板」。
      expect(parsed.chainSelection, isTrue);
      expect(parsed.remoteChoicesPending, isTrue);
      expect(parsed.choiceReason, contains('仓库'));
    });

    test('/orgs/{org} 解析成 githubUser', () {
      final parsed = parseSiteUrl('https://github.com/orgs/flutter');
      expect(parsed.kind, UrlKind.githubUser);
      expect(parsed.owner, 'flutter');
    });

    test('/users/{user} 解析成 githubUser', () {
      final parsed = parseSiteUrl('https://github.com/users/torvalds');
      expect(parsed.kind, UrlKind.githubUser);
      expect(parsed.owner, 'torvalds');
    });

    test('/orgs/{org}/repositories 这类子页面仍是 githubUser', () {
      // 子页面只是视图不同，账号还是那个账号。
      for (final suffix in const [
        '/repositories',
        '/people',
        '/settings/profile',
      ]) {
        final parsed = parseSiteUrl('https://github.com/orgs/flutter$suffix');
        expect(parsed.kind, UrlKind.githubUser, reason: suffix);
        expect(parsed.owner, 'flutter', reason: suffix);
      }
    });

    test('kindLabel 认识 githubUser', () {
      // format.dart 的 switch 是穷尽的，加枚举值必须补标签。
      expect(kindLabel(UrlKind.githubUser), isNotEmpty);
    });

    test('用户页结果可以 JSON 往返（历史记录要能存回来）', () {
      final original = parseSiteUrl('https://github.com/octocat');
      final restored = ParsedUrl.fromJson(original.toJson());
      expect(restored.kind, UrlKind.githubUser);
      expect(restored.owner, 'octocat');
      expect(restored.chainSelection, isTrue);
    });

    group('selectChoice：用户页 → 仓库', () {
      const repoChoice = ParseChoice(
        resourceKind: UrlKind.archive,
        label: 'repo',
        subtitle: '仓库',
        url: 'https://github.com/octocat/repo',
        detail: 'HEAD',
      );

      test('选中仓库后得到新的、仍需要选择的仓库结果', () {
        final base = parseSiteUrl('https://github.com/octocat');
        final chosen = selectChoice(base, repoChoice);
        // 关键：不能直接变成可下载的快照，否则用户会跳过版本选择。
        expect(chosen.kind, UrlKind.archive);
        expect(chosen.owner, 'octocat');
        expect(chosen.repo, 'repo');
        expect(chosen.needsUserChoice, isTrue);
        expect(chosen.remoteChoicesPending, isTrue);
        expect(chosen.original, base.original);

        // 第二轮选择照常工作：这才叫「链式选择」真的通到底。
        final snapshot = chosen.downloadableChoices.firstWhere(
          (c) => c.resourceKind == UrlKind.archive,
        );
        final finalResult = selectChoice(chosen, snapshot);
        expect(finalResult.kind, UrlKind.archive);
        expect(finalResult.needsUserChoice, isFalse);
        expect(finalResult.repo, 'repo');
        expect(
          finalResult.normalized,
          'https://github.com/octocat/repo/archive/HEAD.zip',
        );
      });

      test('选中的是 Release 页面时保留 releaseTag', () {
        const releasePage = ParseChoice(
          resourceKind: UrlKind.archive,
          label: 'repo v1.0.0',
          subtitle: '标签',
          url: 'https://github.com/octocat/repo/releases/tag/v1.0.0',
        );
        final chosen = selectChoice(
          parseSiteUrl('https://github.com/octocat'),
          releasePage,
        );
        expect(chosen.releaseTag, 'v1.0.0');
        expect(chosen.needsUserChoice, isTrue);
      });

      test('选中一个具体文件时直接得到可下载结果', () {
        const fileChoice = ParseChoice(
          resourceKind: UrlKind.archive,
          label: 'x.zip',
          subtitle: '',
          url: 'https://github.com/octocat/repo/archive/main.zip',
        );
        final chosen = selectChoice(
          parseSiteUrl('https://github.com/octocat'),
          fileChoice,
        );
        expect(chosen.kind, UrlKind.archive);
        expect(chosen.needsUserChoice, isFalse);
        expect(
          chosen.normalized,
          'https://github.com/octocat/repo/archive/main.zip',
        );
      });

      test('提示项仍然不能选', () {
        const notice = ParseChoice(
          resourceKind: UrlKind.archive,
          label: '只是一条提示',
          subtitle: '',
          url: '',
          isNotice: true,
        );
        expect(
          () =>
              selectChoice(parseSiteUrl('https://github.com/octocat'), notice),
          throwsA(isA<UrlParseException>()),
        );
      });
    });
  });

  group('Release 边界', () {
    test('/releases/download/{tag} 缺文件名 → 明确报错', () {
      // 以前（bug）：掉进 Release 页面分支，releaseTag 被拼成 'download/v1'，
      // API 必然 404。现在必须在解析阶段就拒绝。
      expect(
        () =>
            parseSiteUrl('https://github.com/owner/repo/releases/download/v1'),
        throwsA(
          isA<UrlParseException>().having(
            (e) => e.message,
            'message',
            contains('资产链接不完整'),
          ),
        ),
      );
    });

    test('/releases/download/{tag}/ 尾斜杠缺文件名同样报错', () {
      expect(
        () =>
            parseSiteUrl('https://github.com/owner/repo/releases/download/v1/'),
        throwsA(isA<UrlParseException>()),
      );
    });

    test('完整的资产链接行为不变', () {
      final parsed = parseSiteUrl(
        'https://github.com/owner/repo/releases/download/v1.2.3/app.zip',
      );
      expect(parsed.kind, UrlKind.release);
      expect(parsed.gitRef, 'v1.2.3');
      expect(parsed.path, 'app.zip');
      expect(parsed.filename, 'app.zip');
      expect(parsed.needsUserChoice, isFalse);
    });

    test('资产文件名带子路径时完整保留', () {
      final parsed = parseSiteUrl(
        'https://github.com/o/r/releases/download/v1/dist/app.zip',
      );
      expect(parsed.kind, UrlKind.release);
      expect(parsed.gitRef, 'v1');
      expect(parsed.path, 'dist/app.zip');
    });

    test('/releases/expanded_assets/{tag} 当作该 tag 的 Release 页面', () {
      // 新版页面异步拉的资产清单接口；语义等于「v1.2.3 这一版」。
      final parsed = parseSiteUrl(
        'https://github.com/owner/repo/releases/expanded_assets/v1.2.3',
      );
      expect(parsed.releaseTag, 'v1.2.3');
      expect(parsed.kind, UrlKind.archive);
      expect(parsed.needsUserChoice, isTrue);
      expect(parsed.choiceReason, contains('v1.2.3'));
    });

    test('/releases/expanded_assets 后面没有 tag 时不产出假 tag', () {
      final parsed = parseSiteUrl(
        'https://github.com/owner/repo/releases/expanded_assets',
      );
      expect(parsed.releaseTag, isNull);
    });

    test('/releases/tag/{tag} 记住版本（既有契约）', () {
      final parsed = parseSiteUrl(
        'https://github.com/owner/repo/releases/tag/v1.2.3',
      );
      expect(parsed.releaseTag, 'v1.2.3');
      expect(parsed.needsUserChoice, isTrue);
    });

    test('/releases/{tag} 旧写法只取一段', () {
      final parsed = parseSiteUrl(
        'https://github.com/owner/repo/releases/v2.0',
      );
      expect(parsed.releaseTag, 'v2.0');
    });

    test('多段路径不再全拼进 tag', () {
      // 这是 _tagFrom 的老 bug：sublist().join('/') 会把尾部全部拼上。
      // 逐段验证，确保以后不会退回拼接实现。
      final cases = {
        'https://github.com/o/r/releases/download/v9.9.9':
            '缺文件名时不能产出 download/v9.9.9',
      };
      for (final url in cases.keys) {
        Object? outcome;
        try {
          outcome = parseSiteUrl(url).releaseTag;
        } catch (error) {
          outcome = error;
        }
        // 要么明确报错，要么（若将来放宽）也绝不能是拼接出来的假 tag。
        if (outcome is UrlParseException) {
          expect(outcome.message, contains('不完整'), reason: url);
        } else {
          expect(outcome, isNot(contains('/')), reason: url);
        }
      }
    });

    test('/releases/latest 与分页不是具体版本', () {
      expect(
        parseSiteUrl('https://github.com/owner/repo/releases/latest')
            .releaseTag,
        isNull,
      );
      expect(
        parseSiteUrl('https://github.com/owner/repo/releases/page/2')
            .releaseTag,
        isNull,
      );
    });

    test('Release 页面仍然标记为需要联网拉候选', () {
      for (final url in const [
        'https://github.com/o/r/releases',
        'https://github.com/o/r/releases/tag/v1',
        'https://github.com/o/r/releases/expanded_assets/v1',
      ]) {
        expect(parseSiteUrl(url).remoteChoicesPending, isTrue, reason: url);
      }
      // 具体资产不需要联网拉列表。
      expect(
        parseSiteUrl('https://github.com/o/r/releases/download/v1/a.zip')
            .remoteChoicesPending,
        isFalse,
      );
    });
  });

  group('回归：既有解析结果不变', () {
    test('仓库根链接仍是 archive + 选择面板', () {
      final parsed = parseSiteUrl('https://github.com/owner/repo');
      expect(parsed.kind, UrlKind.archive);
      expect(parsed.needsUserChoice, isTrue);
      expect(
        parsed.normalized,
        'https://github.com/owner/repo/archive/HEAD.zip',
      );
    });

    test('blob 仍转 raw，且带斜杠的分支名拆分行为不变', () {
      final parsed = parseSiteUrl(
        'https://github.com/o/r/blob/feature/foo/src/x.dart',
      );
      expect(parsed.kind, UrlKind.raw);
      expect(parsed.gitRef, 'feature');
      expect(parsed.path, 'foo/src/x.dart');
    });

    test('archive / tree 行为不变', () {
      expect(
        parseSiteUrl('https://github.com/o/r/archive/refs/heads/main.zip')
            .gitRef,
        'refs/heads/main',
      );
      expect(
        parseSiteUrl('https://github.com/o/r/tree/dev/src').normalized,
        'https://github.com/o/r/archive/dev.zip',
      );
    });

    test('镜像前缀剥离后仍然是仓库', () {
      final parsed = parseSiteUrl(
        'https://ghproxy.net/https://github.com/o/r/archive/main.zip',
      );
      expect(parsed.strippedMirrors, 1);
      expect(parsed.kind, UrlKind.archive);
    });

    test('用户页也能剥镜像前缀', () {
      final parsed = parseSiteUrl(
        'https://ghproxy.net/https://github.com/octocat',
      );
      expect(parsed.strippedMirrors, 1);
      expect(parsed.kind, UrlKind.githubUser);
      expect(parsed.owner, 'octocat');
    });

    test('HF 与 gist 不受影响', () {
      expect(parseSiteUrl('https://huggingface.co/o/r').kind, UrlKind.hfRepo);
      expect(
        parseSiteUrl('https://gist.github.com/user/abc123').kind,
        UrlKind.gist,
      );
    });
  });
}
