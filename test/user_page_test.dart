import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/cli.dart';
import 'package:inkfetch/core/github_user.dart';
import 'package:inkfetch/core/models.dart';
import 'package:inkfetch/core/remote_choices.dart';
import 'package:inkfetch/core/site_parser.dart';
import 'package:inkfetch/ui/choice_picker.dart';
import 'package:inkfetch/ui/home_page.dart';

/// 「用户页 → 所有仓库 → 各自最新版本」这条链路的锁定测试。
///
/// 这里钉住三件互相独立的事：
/// 1. 仓库列表的拉取与 archived / fork 过滤（`github_user.dart`）；
/// 2. 选择面板渲染分组标题、并让它们不可选（`choice_picker.dart`）；
/// 3. **选择链的循环**（`ChoiceChain`）——不循环就会在用户页选完仓库后
///    静默下载 HEAD.zip，这是本任务最重要的一个修复点。
void main() {
  // 这个文件同时有 widget 测试与「本地假服务器」测试。flutter_test 的
  // binding 一旦初始化，会把全局 HttpOverrides 换成「所有请求返回 400」
  // 的假实现——那会让假服务器测试全部失败。这里显式恢复真实实现，
  // widget 测试本身不依赖那个假实现。
  setUp(() => HttpOverrides.global = null);

  group('fetchUserRepos', () {
    test('拉回仓库列表并算出 candidates / skipped', () async {
      final paths = <String>[];
      final server = await _serve((request) {
        paths.add('${request.uri.path}?${request.uri.query}');
        request.response.write('''
[
 {"name":"live","full_name":"o/live","archived":false,"fork":false,
  "private":false,"size":100,"default_branch":"main","html_url":"https://github.com/o/live"},
 {"name":"old","full_name":"o/old","archived":true,"fork":false,
  "private":false,"size":100,"default_branch":"master","html_url":"https://github.com/o/old"},
 {"name":"forked","full_name":"o/forked","archived":false,"fork":true,
  "private":false,"size":100,"default_branch":"main","html_url":"https://github.com/o/forked"},
 {"name":"empty","full_name":"o/empty","archived":false,"fork":false,
  "private":false,"size":0,"default_branch":"main","html_url":"https://github.com/o/empty"}
]
''');
      });
      addTearDown(() => server.close(force: true));

      final repos = await fetchUserRepos(
        owner: 'o',
        apiOrigin: 'http://127.0.0.1:${server.port}',
      );

      expect(repos.ok, isTrue, reason: repos.error);
      expect(repos.repos, hasLength(4));
      // 只有 live 值得查 Release：archived 不会再发版、fork 是别人的代码、
      // 空仓库根本没有内容。
      expect(repos.candidates.map((r) => r.name), ['live']);
      expect(repos.skipped, 3);
      // 用 /users/... 一个端点覆盖用户与组织两种情况。
      expect(paths.single, contains('/users/o/repos'));
      expect(paths.single, contains('per_page=100'));
      expect(paths.single, contains('sort=pushed'));
    });

    test('worthChecking 不拿 has_downloads 过滤', () async {
      // 实测该字段连 neovim 自己都是 false，用它筛会把所有仓库筛掉。
      // fromJson 里没有 has_downloads，所以任何真实仓库都该通过。
      final repo = GitHubUserRepo.fromJson(const {
        'name': 'neovim',
        'full_name': 'neovim/neovim',
        'archived': false,
        'fork': false,
        'private': false,
        'size': 12345,
        'default_branch': 'master',
      });
      expect(repo.worthChecking, isTrue);
    });

    test('用户不存在时给明确原因', () async {
      final server = await _serve((request) {
        request.response.statusCode = 404;
      });
      addTearDown(() => server.close(force: true));

      final repos = await fetchUserRepos(
        owner: 'nobody-here',
        apiOrigin: 'http://127.0.0.1:${server.port}',
      );
      expect(repos.ok, isFalse);
      expect(repos.error, contains('不存在'));
    });

    test('限额时不当成「用户没有仓库」', () async {
      final server = await _serve((request) {
        request.response.statusCode = 403;
        request.response.headers.set('x-ratelimit-remaining', '0');
      });
      addTearDown(() => server.close(force: true));

      final repos = await fetchUserRepos(
        owner: 'o',
        apiOrigin: 'http://127.0.0.1:${server.port}',
      );
      expect(repos.ok, isFalse);
      expect(repos.error, contains('调用次数已用完'));
    });
  });

  group('选择面板的分组渲染', () {
    Widget host(Widget child) => MaterialApp(home: Scaffold(body: child));

    testWidgets('分组标题被画出来、且点了不会变成选中', (tester) async {
      final parsed = parseSiteUrl('https://github.com/o/r');

      await tester.pumpWidget(
        host(
          ChoicePicker(
            parsed: parsed,
            loader: (_) async => const RemoteChoices(
              choices: [
                ParseChoice(
                  resourceKind: UrlKind.release,
                  label: '稳定版 · v1.2.3',
                  subtitle: '2 个文件',
                  url: '',
                  isNotice: true,
                  group: 'v1.2.3#stable',
                  channel: ReleaseChannel.stable,
                  detail: 'v1.2.3',
                ),
                ParseChoice(
                  resourceKind: UrlKind.release,
                  label: 'win.zip',
                  subtitle: '12 MB',
                  url:
                      'https://github.com/o/r/releases/download/v1.2.3/win.zip',
                  detail: 'v1.2.3',
                  group: 'v1.2.3#stable',
                  channel: ReleaseChannel.stable,
                ),
                ParseChoice(
                  resourceKind: UrlKind.release,
                  label: '预览版 · v2.0.0-rc.1',
                  subtitle: '1 个文件',
                  url: '',
                  isNotice: true,
                  group: 'v2.0.0-rc.1#preview',
                  channel: ReleaseChannel.preview,
                  detail: 'v2.0.0-rc.1',
                ),
                ParseChoice(
                  resourceKind: UrlKind.release,
                  label: 'rc.zip',
                  subtitle: '11 MB',
                  url: 'https://github.com/o/r/releases/download/v2.0.0-rc.1/rc.zip',
                  detail: 'v2.0.0-rc.1',
                  group: 'v2.0.0-rc.1#preview',
                  channel: ReleaseChannel.preview,
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 两个通道的标题都在，且归属关系清清楚楚。
      expect(find.text('稳定版 · v1.2.3'), findsOneWidget);
      expect(find.text('预览版 · v2.0.0-rc.1'), findsOneWidget);
      expect(find.text('win.zip'), findsOneWidget);
      expect(find.text('rc.zip'), findsOneWidget);

      // 点分组标题不该选中它——它不是候选。
      await tester.tap(find.text('稳定版 · v1.2.3'));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, '请选择'))
            .onPressed,
        isNull,
      );

      // 点真正的资产才能选中。
      await tester.tap(find.text('rc.zip'));
      await tester.pumpAndSettle();
      expect(find.text('下载这个'), findsOneWidget);
      // 「共 N 项」只数可下载的，标题行不算；仓库快照也在列表里，
      // 所以是「快照 + 2 个资产」= 3。
      expect(find.text('共 3 项'), findsOneWidget);
    });

    testWidgets('搜索能按分组名整体命中', (tester) async {
      final parsed = parseSiteUrl('https://github.com/o/r');
      // 超过 8 项才出搜索框。
      final choices = <ParseChoice>[
        ParseChoice(
          resourceKind: UrlKind.release,
          label: '稳定版 · v1.0.0',
          subtitle: '5 个文件',
          url: '',
          isNotice: true,
          group: 'v1#stable',
          channel: ReleaseChannel.stable,
        ),
        for (var i = 0; i < 5; i++)
          ParseChoice(
            resourceKind: UrlKind.release,
            label: 'stable-$i.zip',
            subtitle: '1 MB',
            url: 'https://x/stable-$i.zip',
            group: 'v1#stable',
            channel: ReleaseChannel.stable,
          ),
        ParseChoice(
          resourceKind: UrlKind.release,
          label: '预览版 · v2.0.0-rc.1',
          subtitle: '5 个文件',
          url: '',
          isNotice: true,
          group: 'v2#preview',
          channel: ReleaseChannel.preview,
        ),
        for (var i = 0; i < 5; i++)
          ParseChoice(
            resourceKind: UrlKind.release,
            label: 'rc-$i.zip',
            subtitle: '1 MB',
            url: 'https://x/rc-$i.zip',
            group: 'v2#preview',
            channel: ReleaseChannel.preview,
          ),
      ];

      await tester.pumpWidget(
        host(
          ChoicePicker(
            parsed: parsed,
            loader: (_) async => RemoteChoices(choices: choices),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(TextField), findsOneWidget);

      // 按组名搜：整组（稳定版那 5 个）留下，预览版整组收起。
      await tester.enterText(find.byType(TextField), 'stable');
      await tester.pumpAndSettle();
      expect(find.text('stable-0.zip'), findsOneWidget);
      expect(find.text('stable-1.zip'), findsOneWidget);
      // 组标题也还在：没了它，用户不知道这些文件属于哪一版。
      expect(find.text('稳定版 · v1.0.0'), findsOneWidget);
      expect(find.text('rc-0.zip'), findsNothing);

      // 按中文通道名搜：标题命中即整组带出来（文件名里没有「稳定版」）。
      await tester.enterText(find.byType(TextField), '稳定版');
      await tester.pumpAndSettle();
      expect(find.text('stable-0.zip'), findsOneWidget);
      expect(find.text('稳定版 · v1.0.0'), findsOneWidget);
      expect(find.text('rc-0.zip'), findsNothing);

      // 按版本号搜：同样靠标题命中带出整组。
      await tester.enterText(find.byType(TextField), 'v2.0.0-rc.1');
      await tester.pumpAndSettle();
      expect(find.text('rc-0.zip'), findsOneWidget);
      expect(find.text('预览版 · v2.0.0-rc.1'), findsOneWidget);
      expect(find.text('stable-0.zip'), findsNothing);
    });

    testWidgets('用户页的加载文案不是「Release 文件列表」', (tester) async {
      // 用户页拉的是仓库列表，文案写死 Release 会让人以为走错地方了。
      final parsed = ParsedUrl(
        original: 'https://github.com/o',
        normalized: 'https://github.com/o',
        kind: UrlKind.githubUser,
        owner: 'o',
        filename: 'o.json',
        choice: const [],
        choiceReason: '这是 GitHub 账号主页',
      );
      final completer = Completer<RemoteChoices>();
      await tester.pumpWidget(
        host(ChoicePicker(parsed: parsed, loader: (_) => completer.future)),
      );
      await tester.pump();

      expect(find.textContaining('仓库列表'), findsOneWidget);
      expect(find.textContaining('Release 文件列表'), findsNothing);

      completer.complete(const RemoteChoices(choices: []));
      await tester.pumpAndSettle();
    });

    testWidgets('用户页选中仓库后按钮是「查看这个」，不是「下载这个」', (tester) async {
      // 用户页这一轮选的是「仓库」，点确认是再弹一层面板去挑版本/资产，
      // 不是立刻下载。按钮写「下载这个」会让用户以为点下去就开始下 HEAD.zip。
      final parsed = ParsedUrl(
        original: 'https://github.com/o',
        normalized: 'https://github.com/o',
        kind: UrlKind.githubUser,
        owner: 'o',
        filename: 'o.json',
        choice: const [
          ParseChoice(
            resourceKind: UrlKind.archive,
            label: 'repo-one',
            subtitle: '默认分支 main',
            url: 'https://github.com/o/repo-one',
          ),
        ],
        choiceReason: '这是 GitHub 账号主页',
      );
      await tester.pumpWidget(
        host(
          ChoicePicker(
            parsed: parsed,
            loader: (_) async => const RemoteChoices(choices: []),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 未选中时仍是「请选择」。
      expect(find.text('请选择'), findsOneWidget);

      await tester.tap(find.text('repo-one'));
      await tester.pumpAndSettle();

      expect(find.text('查看这个'), findsOneWidget);
      expect(find.text('下载这个'), findsNothing);
      // 类型标签也不能说成「仓库压缩包」——此刻选的是仓库本身。
      expect(find.text('仓库'), findsOneWidget);
      expect(find.text('仓库压缩包'), findsNothing);
    });

    testWidgets('普通仓库面板选中文件后按钮仍是「下载这个」', (tester) async {
      // 对照组：这条链路的终点是可下载文件，文案必须保持「下载这个」。
      final parsed = parseSiteUrl('https://github.com/o/r');
      await tester.pumpWidget(
        host(
          ChoicePicker(
            parsed: parsed,
            loader: (_) async => const RemoteChoices(choices: []),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('r 快照（默认分支）'));
      await tester.pumpAndSettle();

      expect(find.text('下载这个'), findsOneWidget);
      expect(find.text('查看这个'), findsNothing);
    });
  });

  group('ChoiceChain：用户页必须选到底', () {
    /// 构造一个「用户页」解析结果。
    ParsedUrl userPage() => ParsedUrl(
      original: 'https://github.com/o',
      normalized: 'https://github.com/o',
      kind: UrlKind.githubUser,
      owner: 'o',
      filename: 'o.json',
      choice: const [],
      choiceReason: '这是 GitHub 账号主页，需要先选仓库',
    );

    /// 构造一个「仓库」解析结果（用户页选完仓库得到的就是它）。
    ParsedUrl repoPage({required List<ParseChoice> choices}) => ParsedUrl(
      original: 'https://github.com/o/r',
      normalized: 'https://github.com/o/r/archive/HEAD.zip',
      kind: UrlKind.archive,
      owner: 'o',
      repo: 'r',
      gitRef: 'HEAD',
      filename: 'r-HEAD.zip',
      archiveFormat: 'zip',
      choice: choices,
      choiceReason: '这是一个仓库',
    );

    ParseChoice assetChoice() => const ParseChoice(
      resourceKind: UrlKind.release,
      label: 'win.zip',
      subtitle: '12 MB',
      url: 'https://github.com/o/r/releases/download/v1.2.3/win.zip',
      detail: 'v1.2.3',
    );

    test('用户页 → 仓库 → 资产：两轮都弹，最终落成资产', () async {
      final asked = <UrlKind>[];
      final chain = ChoiceChain();

      // 全程走真实的 parseSiteUrl / selectChoice：用户页选中的是
      // 「https://github.com/o/r」这样的仓库链接，selectChoice 会把它
      // 重新解析成带 choice 的仓库结果（见 site_parser 的 githubUser 分支）。
      final result = await chain.run(
        initial: parseSiteUrl('https://github.com/o'),
        pick: (parsed) async {
          asked.add(parsed.kind);
          if (parsed.kind == UrlKind.githubUser) {
            return const ParseChoice(
              resourceKind: UrlKind.archive,
              label: 'r',
              subtitle: '有 Release',
              url: 'https://github.com/o/r',
            );
          }
          return assetChoice();
        },
        select: selectChoice,
      );

      expect(result.status, ChoiceChainStatus.resolved);
      expect(result.rounds, 2);
      // 这就是核心：第一轮用户页、第二轮仓库，一轮都没省。
      expect(asked, [UrlKind.githubUser, UrlKind.archive]);
      expect(result.resolved!.kind, UrlKind.release);
      expect(result.resolved!.normalized, contains('win.zip'));
      expect(result.resolved!.filename, 'win.zip');
      expect(result.resolved!.gitRef, 'v1.2.3');
      // 落定的结果不再需要选择，否则上层还会再弹。
      expect(result.resolved!.needsUserChoice, isFalse);
      expect(result.resolved!.chainSelection, isFalse);
    });

    test('用户页选完就停 = 下 HEAD.zip（回归防线）', () async {
      // 反向断言：如果只选一轮，得到的就是仓库那一层的 archive 结果，
      // 它的 chainSelection/remoteChoicesPending 仍为 true——调用方
      // 必须据此继续选。这条测试把「为什么必须循环」写成可执行的说明。
      final oneRound = selectChoice(
        parseSiteUrl('https://github.com/o'),
        const ParseChoice(
          resourceKind: UrlKind.archive,
          label: 'r',
          subtitle: '',
          url: 'https://github.com/o/r',
        ),
      );
      expect(oneRound.kind, UrlKind.archive);
      expect(oneRound.normalized, endsWith('HEAD.zip'));
      expect(
        oneRound.chainSelection || oneRound.remoteChoicesPending,
        isTrue,
        reason: '选完仓库还不是终点，必须继续选版本/资产',
      );
      // 一轮之后直接 setResolvedUrl 的下场：输入框里是 HEAD.zip。
      // 这正是循环要来防的那个 bug。
      expect(oneRound.filename, endsWith('-HEAD.zip'));
    });

    test('普通仓库只弹一轮', () async {
      var rounds = 0;
      final result = await ChoiceChain().run(
        initial: repoPage(choices: [assetChoice()]),
        pick: (_) async {
          rounds++;
          return assetChoice();
        },
        select: selectChoice,
      );
      expect(rounds, 1);
      expect(result.status, ChoiceChainStatus.resolved);
      expect(result.resolved!.kind, UrlKind.release);
    });

    test('用户取消时停下，且不产出结果', () async {
      final result = await ChoiceChain().run(
        initial: userPage(),
        pick: (_) async => null,
        select: selectChoice,
      );
      expect(result.status, ChoiceChainStatus.cancelled);
      expect(result.resolved, isNull);
      expect(result.rounds, 0);
    });

    test('不需要选择的链接一次面板都不弹', () async {
      var rounds = 0;
      final result = await ChoiceChain().run(
        initial: parseSiteUrl(
          'https://github.com/o/r/releases/download/v1/a.zip',
        ),
        pick: (_) async {
          rounds++;
          return null;
        },
        select: selectChoice,
      );
      expect(rounds, 0);
      expect(result.status, ChoiceChainStatus.notNeeded);
      expect(result.resolved, isNull);
    });

    test('上限保护：永远选不完时停下而不是死循环', () async {
      // 构造一个「每次 select 都还是用户页」的恶意链路。
      var rounds = 0;
      final result = await ChoiceChain(maxRounds: 4).run(
        initial: userPage(),
        pick: (_) async {
          rounds++;
          return ParseChoice(
            resourceKind: UrlKind.githubUser,
            label: '还是用户页',
            subtitle: '',
            url: 'https://github.com/o',
          );
        },
        select: (parsed, choice) => userPage(),
      );
      expect(result.status, ChoiceChainStatus.overflow);
      expect(result.resolved, isNull);
      // 弹了 maxRounds 次就收手，不是无限。
      expect(rounds, 4);
    });
  });

  group('CLI --list 用户页', () {
    /// 记录输出的假 IO，可指向本地假 API。
    CliIo recorderIo(
      void Function(String text) out,
      void Function(String text) err, {
      required String apiOrigin,
    }) => CliIo(
      writeOut: out,
      writeErr: err,
      cwd: '/tmp/work',
      gitHubApiOrigin: apiOrigin,
    );

    Future<HttpServer> serveUser({int repoCount = 2}) => _serve((request) {
      final path = request.uri.path;
      if (path.endsWith('/users/o/repos')) {
        final buffer = StringBuffer('[');
        for (var i = 0; i < repoCount; i++) {
          if (i > 0) buffer.write(',');
          buffer.write('''
{"name":"r$i","full_name":"o/r$i","archived":false,"fork":false,
 "private":false,"size":100,"default_branch":"main",
 "html_url":"https://github.com/o/r$i"}''');
        }
        buffer.write(']');
        request.response.write(buffer.toString());
        return;
      }
      // /repos/o/rN/releases：偶数仓库同时有稳定版与预览版，
      // 奇数仓库只有预览版。
      final match = RegExp(r'/repos/o/r(\d+)/releases').firstMatch(path);
      if (match != null) {
        final n = int.parse(match.group(1)!);
        if (n.isOdd) {
          request.response.write('''
[{"tag_name":"v$n.0.0-canary.1","prerelease":true,"draft":false,"assets":[]}]
''');
        } else {
          request.response.write('''
[
 {"tag_name":"v$n.0.0-rc.1","prerelease":true,"draft":false,"assets":[]},
 {"tag_name":"v$n.0.0","prerelease":false,"draft":false,"assets":[]}
]
''');
        }
        return;
      }
      request.response.statusCode = 404;
    });

    test('文本输出：每个仓库带稳定版 / 预览版 tag', () async {
      final server = await serveUser(repoCount: 2);
      addTearDown(() => server.close(force: true));
      final out = StringBuffer();
      final err = StringBuffer();
      final origin = 'http://127.0.0.1:${server.port}';

      final code = await runCli([
        '--list',
        'https://github.com/o',
      ], io: recorderIo(out.write, err.write, apiOrigin: origin));

      expect(code, CliExit.ok);
      final text = out.toString();
      // 两个仓库都列出来了。
      expect(text, contains('r0'));
      expect(text, contains('r1'));
      // r0 两个通道都有。
      expect(text, contains('v0.0.0'));
      expect(text, contains('v0.0.0-rc.1'));
      // r1 只有预览版，不该凭空出现一个稳定版行。
      expect(text, contains('v1.0.0-canary.1'));
      // 中文标签可读。
      expect(text, contains('稳定版'));
      expect(text, contains('预览版'));
      // 进度只走 stderr，不污染 stdout 的表格。
      expect(err.toString(), contains('正在读取'));
    });

    test('--json：单行 JSON，字段齐全', () async {
      final server = await serveUser(repoCount: 2);
      addTearDown(() => server.close(force: true));
      final out = StringBuffer();
      final err = StringBuffer();
      final origin = 'http://127.0.0.1:${server.port}';

      final code = await runCli([
        '--list',
        'https://github.com/o',
        '--json',
      ], io: recorderIo(out.write, err.write, apiOrigin: origin));

      expect(code, CliExit.ok);
      final lines = out.toString().split('\n').where((l) => l.isNotEmpty);
      expect(lines, hasLength(1), reason: 'stdout 必须只有一行 JSON');
      final json = jsonDecode(lines.single) as Map<String, dynamic>;
      expect(json['ok'], isTrue);
      expect(json['kind'], 'githubUser');
      expect(json['owner'], 'o');
      expect(json['count'], 2);
      final repos = (json['repos'] as List<dynamic>)
          .cast<Map<String, dynamic>>();
      final r0 = repos.firstWhere((r) => r['name'] == 'r0');
      final r1 = repos.firstWhere((r) => r['name'] == 'r1');
      expect(r0['stable'], 'v0.0.0');
      expect(r0['preview'], 'v0.0.0-rc.1');
      expect(r1['stable'], isNull);
      expect(r1['preview'], 'v1.0.0-canary.1');
      // --json 时 stderr 也保持干净（进度不输出）。
      expect(err.toString(), isEmpty);
    });

    test('默认过滤 archived / fork，--all-repos 全列', () async {
      final server = await _serve((request) {
        final path = request.uri.path;
        if (path.endsWith('/users/o/repos')) {
          request.response.write('''
[
 {"name":"live","full_name":"o/live","archived":false,"fork":false,
  "private":false,"size":100,"default_branch":"main","html_url":"h"},
 {"name":"old","full_name":"o/old","archived":true,"fork":false,
  "private":false,"size":100,"default_branch":"main","html_url":"h"},
 {"name":"copy","full_name":"o/copy","archived":false,"fork":true,
  "private":false,"size":100,"default_branch":"main","html_url":"h"}
]
''');
          return;
        }
        if (path.contains('/releases')) {
          request.response.write('[]');
          return;
        }
        request.response.statusCode = 404;
      });
      addTearDown(() => server.close(force: true));
      final origin = 'http://127.0.0.1:${server.port}';

      // 默认：只查 live 的 Release。
      final out = StringBuffer();
      final code = await runCli([
        '--list',
        'https://github.com/o',
        '--json',
      ], io: recorderIo(out.write, StringBuffer().write, apiOrigin: origin));
      expect(code, CliExit.ok);
      final json = jsonDecode(out.toString().trim()) as Map<String, dynamic>;
      expect(json['count'], 1);
      expect(json['hidden'], 2);
      expect(
        (json['repos'] as List<dynamic>).cast<Map<String, dynamic>>().map(
          (r) => r['name'],
        ),
        ['live'],
      );

      // --all-repos：三个全在。
      final outAll = StringBuffer();
      final codeAll = await runCli([
        '--list',
        'https://github.com/o',
        '--json',
        '--all-repos',
      ], io: recorderIo(outAll.write, StringBuffer().write, apiOrigin: origin));
      expect(codeAll, CliExit.ok);
      final jsonAll =
          jsonDecode(outAll.toString().trim()) as Map<String, dynamic>;
      expect(jsonAll['count'], 3);
      expect(jsonAll['hidden'], 0);
      final names = (jsonAll['repos'] as List<dynamic>)
          .cast<Map<String, dynamic>>()
          .map((r) => r['name'])
          .toList();
      expect(names, containsAll(['live', 'old', 'copy']));
    });

    test('普通仓库链接的 --list 行为不变', () async {
      final server = await _serve((request) {
        if (request.uri.path.endsWith('/releases')) {
          request.response.write('''
[{"tag_name":"v1.2.3","prerelease":false,"draft":false,
  "assets":[{"name":"a.zip","size":10,
   "browser_download_url":"https://github.com/o/r/releases/download/v1.2.3/a.zip"}]}]
''');
          return;
        }
        if (request.uri.path.endsWith('/releases/latest')) {
          request.response.write('''
{"tag_name":"v1.2.3","assets":[{"name":"a.zip","size":10,
 "browser_download_url":"https://github.com/o/r/releases/download/v1.2.3/a.zip"}]}
''');
          return;
        }
        request.response.statusCode = 404;
      });
      addTearDown(() => server.close(force: true));
      final out = StringBuffer();

      final code = await runCli(
        ['--list', 'https://github.com/o/r', '--json'],
        io: recorderIo(
          out.write,
          StringBuffer().write,
          apiOrigin: 'http://127.0.0.1:${server.port}',
        ),
      );

      expect(code, CliExit.ok);
      final json = jsonDecode(out.toString().trim()) as Map<String, dynamic>;
      expect(json['ok'], isTrue);
      expect(json['kind'], 'archive');
      // 仍然是「仓库快照 + Release 资产」那套 choices 输出。
      expect(json['choices'], isA<List<dynamic>>());
      expect(
        (json['choices'] as List<dynamic>).cast<Map<String, dynamic>>().map(
          (c) => c['label'],
        ),
        contains('a.zip'),
      );
    });

    test('--all-repos 不能和其他命令组合', () {
      expect(
        () => parseCliArgs(['--url', 'https://github.com/o/r', '--all-repos']),
        throwsA(
          isA<CliUsageException>().having(
            (e) => e.message,
            'message',
            contains('--all-repos'),
          ),
        ),
      );
      expect(
        () => parseCliArgs(['--list', 'https://github.com/o', '--all-repos']),
        returnsNormally,
      );
    });
  });
}

/// 起一个本地 HTTP 服务，用真实 HttpClient 测联网逻辑。
Future<HttpServer> _serve(void Function(HttpRequest request) handler) async {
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
