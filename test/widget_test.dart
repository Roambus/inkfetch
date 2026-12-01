import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/main.dart';
import 'package:inkfetch/state/accel_controller.dart';
import 'package:inkfetch/state/app_controller.dart';

void main() {
  testWidgets('首页与底部导航', (tester) async {
    final controller = AppController();
    await tester.pumpWidget(InkFetchApp(controller: controller, accel: AccelController()));
    await tester.pumpAndSettle();

    expect(find.text('开始下载'), findsOneWidget);
    // 下载 / 进行中 / 历史 现在合并成一个下载区，用标签切换。
    expect(find.text('下载'), findsWidgets);
    expect(find.text('进行中'), findsWidgets);
    expect(find.text('历史'), findsWidgets);
    // 顶级导航只剩三项。
    expect(find.text('加速'), findsWidgets);
    expect(find.text('设置'), findsWidgets);
  });

  testWidgets('桌面宽屏显示品牌名', (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final controller = AppController();
    await tester.pumpWidget(InkFetchApp(controller: controller, accel: AccelController()));
    await tester.pumpAndSettle();

    expect(find.text('墨取'), findsOneWidget);
    expect(find.text('INKFETCH'), findsOneWidget);
  });

  testWidgets('下载区内切换历史与设置页', (tester) async {
    final controller = AppController();
    await tester.pumpWidget(InkFetchApp(controller: controller, accel: AccelController()));
    await tester.pumpAndSettle();

    // 「历史」现在是下载区里的标签，不再占顶级导航位。
    await tester.tap(find.text('历史').last);
    await tester.pumpAndSettle();
    expect(find.text('还没有下载记录'), findsOneWidget);

    await tester.tap(find.text('设置').last);
    await tester.pumpAndSettle();
    expect(find.text('保存位置'), findsOneWidget);
    expect(find.text('最大并发连接'), findsOneWidget);
    expect(find.text('镜像管理'), findsOneWidget);
  });

  testWidgets('示例链接会填入输入框', (tester) async {
    final controller = AppController();
    await tester.pumpWidget(InkFetchApp(controller: controller, accel: AccelController()));
    await tester.pumpAndSettle();

    // 示例行显示的是「仓库/文件」这样的可读标签，不再直接铺 URL。
    // 用的是本项目自己的仓库（Roambus/inkfetch）作为示例。
    final example = find.textContaining('inkfetch').first;
    await tester.ensureVisible(example);
    await tester.pumpAndSettle();
    await tester.tap(example);
    await tester.pumpAndSettle();
    expect(controller.urlInput, contains('Roambus/inkfetch'));
    expect(controller.urlInput, startsWith('https://github.com/'));
  });

  testWidgets('示例链接覆盖仓库、快照、Release 与 Hugging Face 四类', (tester) async {
    final controller = AppController();
    await tester.pumpWidget(InkFetchApp(controller: controller, accel: AccelController()));
    await tester.pumpAndSettle();

    // 示例是用户理解「这工具能干什么」的主要途径。
    // 四类各给一条：少了哪一类，那项能力就等于被藏起来了。
    // 用标签本身来锚定，不依赖具体文件名。
    expect(find.text('仓库'), findsOneWidget);
    expect(find.text('仓库快照'), findsOneWidget);
    expect(find.text('Release 资产'), findsOneWidget);
    expect(find.text('HF 模型'), findsOneWidget);

    // 全部指向自有资源，不混入第三方项目。
    expect(find.textContaining('photocraft'), findsOneWidget);
    expect(find.textContaining('scrcpy-LiteUI'), findsOneWidget);
    expect(find.textContaining('gpt2'), findsOneWidget);
    expect(find.textContaining('rust-lang'), findsNothing);
  });
}
