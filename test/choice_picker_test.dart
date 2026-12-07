import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/models.dart';
import 'package:inkfetch/core/remote_choices.dart';
import 'package:inkfetch/core/site_parser.dart';
import 'package:inkfetch/ui/choice_picker.dart';

/// 选择面板本身的行为：它正是「看不到 Release 文件」这个 bug 的现场。
///
/// 之前的实现只渲染 `parsed.choice` 里的静态候选，不联网、也就永远
/// 只有一条不可选的提示行。这里锁住三件事：
/// 1. 打开就自动去拉文件清单；
/// 2. 拉回来的资产可以选中并返回；
/// 3. 提示行点了不会被选中（否则确认后会抛「只是提示」）。
void main() {
  /// 一个立刻返回固定候选的假加载器，避免测试真的联网。
  Future<RemoteChoices> Function(ParsedUrl) stub(
    RemoteChoices Function() build,
  ) => (_) async => build();

  Widget host(Widget child) => MaterialApp(
    home: Scaffold(body: child),
  );

  testWidgets('打开仓库链接时自动拉取并显示 Release 里的文件', (tester) async {
    final parsed = parseSiteUrl('https://github.com/o/r');
    // 解析层只给快照 + 一条占位提示，没有任何 Release 资产。
    expect(
      parsed.downloadableChoices.where((c) => c.resourceKind == UrlKind.release),
      isEmpty,
    );

    await tester.pumpWidget(
      host(
        ChoicePicker(
          parsed: parsed,
          loader: stub(
            () => const RemoteChoices(
              choices: [
                ParseChoice(
                  resourceKind: UrlKind.release,
                  label: 'app-win.zip',
                  subtitle: '12 MB',
                  url: 'https://github.com/o/r/releases/download/v1/app-win.zip',
                  detail: 'v1',
                ),
                ParseChoice(
                  resourceKind: UrlKind.release,
                  label: 'app-linux.tar.gz',
                  subtitle: '11 MB',
                  url:
                      'https://github.com/o/r/releases/download/v1/app-linux.tar.gz',
                  detail: 'v1',
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 这就是修复的核心：Release 里的文件真的出现了。
    expect(find.text('app-win.zip'), findsOneWidget);
    expect(find.text('app-linux.tar.gz'), findsOneWidget);
    // 占位提示已被真清单取代。
    expect(find.textContaining('从最新 Release 选择文件'), findsNothing);
    // 仓库快照仍在，本地候选没有被联网结果挤掉。
    expect(find.text('r 快照（默认分支）'), findsOneWidget);
  });

  testWidgets('加载中显示进度而不是空白', (tester) async {
    final parsed = parseSiteUrl('https://github.com/o/r');
    final completer = Completer<RemoteChoices>();

    await tester.pumpWidget(
      host(ChoicePicker(parsed: parsed, loader: (_) => completer.future)),
    );
    await tester.pump();

    expect(find.textContaining('正在读取 Release 文件列表'), findsOneWidget);

    completer.complete(
      const RemoteChoices(
        choices: [
          ParseChoice(
            resourceKind: UrlKind.release,
            label: 'a.bin',
            subtitle: '1 MB',
            url: 'https://github.com/o/r/releases/download/v1/a.bin',
            detail: 'v1',
          ),
        ],
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('a.bin'), findsOneWidget);
    expect(find.textContaining('正在读取 Release 文件列表'), findsNothing);
  });

  testWidgets('拉取失败时给出原因并保留可用的快照', (tester) async {
    final parsed = parseSiteUrl('https://github.com/o/r');

    await tester.pumpWidget(
      host(
        ChoicePicker(
          parsed: parsed,
          loader: stub(
            () => const RemoteChoices(
              choices: [],
              error: 'GitHub API 调用次数已用完（未登录每小时 60 次），约 12 分钟后恢复',
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('调用次数已用完'), findsOneWidget);
    // 失败不该把本地快照一起废掉。
    expect(find.text('r 快照（默认分支）'), findsOneWidget);
    // 有重试按钮，用户不必关掉面板重来。
    expect(find.text('重试'), findsOneWidget);
    // 占位提示不能留着骗人。
    expect(find.textContaining('从最新 Release 选择文件'), findsNothing);
  });

  testWidgets('点提示行不会选中它', (tester) async {
    final parsed = parseSiteUrl('https://github.com/o/r');
    // 有快照 + 一条联网失败提示：提示行是不可选的。
    await tester.pumpWidget(
      host(
        ChoicePicker(
          parsed: parsed,
          loader: stub(
            () => const RemoteChoices(
              choices: [
                ParseChoice(
                  resourceKind: UrlKind.release,
                  label: '无法获取 Release 资产',
                  subtitle: '该仓库没有发布 Release',
                  url: '',
                  isNotice: true,
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 点提示行：不该被选中，确认按钮应保持不可用。
    await tester.tap(find.text('无法获取 Release 资产'));
    await tester.pumpAndSettle();
    final button = tester.widget<FilledButton>(
      find.widgetWithText(FilledButton, '请选择'),
    );
    expect(button.onPressed, isNull);

    // 点真正可下载的快照后，确认按钮才可用。
    await tester.tap(find.text('r 快照（默认分支）'));
    await tester.pumpAndSettle();
    expect(find.text('下载这个'), findsOneWidget);
  });

  testWidgets('选中 Release 资产后返回该项', (tester) async {
    final parsed = parseSiteUrl('https://github.com/o/r');
    ParseChoice? picked;

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () async {
                picked = await pickChoice(
                  context,
                  parsed,
                  loader: stub(
                    () => const RemoteChoices(
                      choices: [
                        ParseChoice(
                          resourceKind: UrlKind.release,
                          label: 'tool.zip',
                          subtitle: '1 MB',
                          url:
                              'https://github.com/o/r/releases/download/v2/tool.zip',
                          detail: 'v2',
                        ),
                      ],
                    ),
                  ),
                );
              },
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('tool.zip'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('下载这个'));
    await tester.pumpAndSettle();

    expect(picked, isNotNull);
    expect(picked!.label, 'tool.zip');
    // 选中后能落成可下载的链接——这一步以前在真机上会抛异常。
    final resolved = selectChoice(parsed, picked!);
    expect(resolved.kind, UrlKind.release);
    expect(resolved.gitRef, 'v2');
    expect(resolved.needsUserChoice, isFalse);
  });
}
