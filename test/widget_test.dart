import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:inkfetch/core/app_info.dart';
import 'package:inkfetch/state/accel_controller.dart';
import 'package:inkfetch/state/app_controller.dart';
import 'package:inkfetch/ui/app_shell.dart';

void main() {
  testWidgets('手机首页只有搜索与四个入口', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final controller = AppController()..initialized = true;
    await tester.pumpWidget(
      MaterialApp(
        home: AppShell(controller: controller, accel: AccelController()),
      ),
    );
    await tester.pump();

    expect(find.text('发现好项目，直接拿到文件'), findsOneWidget);
    for (final label in ['搜索', '传输', '加速', '设置']) {
      expect(find.text(label), findsWidgets);
    }
    // 导航里不再有「历史」「任务」这类二级入口。
    expect(find.text('历史'), findsNothing);
    expect(find.text('任务'), findsNothing);
  });

  testWidgets('桌面宽屏侧栏显示品牌与导航', (tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final controller = AppController()..initialized = true;
    await tester.pumpWidget(
      MaterialApp(
        home: AppShell(controller: controller, accel: AccelController()),
      ),
    );
    await tester.pump();

    expect(find.text('墨取'), findsOneWidget);
    expect(find.text('本地运行'), findsOneWidget);
    expect(find.text('传输'), findsOneWidget);
  });

  testWidgets('导航在搜索、传输与设置之间切换', (tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final controller = AppController()..initialized = true;
    await tester.pumpWidget(
      MaterialApp(
        home: AppShell(controller: controller, accel: AccelController()),
      ),
    );
    await tester.pump();
    expect(find.text('发现好项目，直接拿到文件'), findsOneWidget);

    await tester.tap(find.text('传输'));
    await tester.pumpAndSettle();
    expect(find.text('还没有正在进行的下载'), findsOneWidget);
    expect(find.textContaining('还没有下载记录'), findsOneWidget);

    await tester.tap(find.text('设置'));
    await tester.pumpAndSettle();
    expect(find.text('保存位置'), findsWidgets);
    expect(find.text('镜像管理'), findsOneWidget);

    await tester.tap(find.text('搜索'));
    await tester.pumpAndSettle();
    expect(find.text('发现好项目，直接拿到文件'), findsOneWidget);
  });

  testWidgets('点击示例会用统一查询词搜索', (tester) async {
    final controller = AppController()..initialized = true;
    await tester.pumpWidget(
      MaterialApp(
        home: AppShell(controller: controller, accel: AccelController()),
      ),
    );
    await tester.pump();

    await tester.tap(find.text('本应用  ${AppInfo.exampleRepository}'));
    await tester.pump();

    expect(controller.searchQuery, AppInfo.exampleRepository);
    // 搜索归搜索页，不跳到别的入口。
    expect(controller.tabIndex, 0);
    expect(controller.downloadSection, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('统一搜索覆盖项目、用户、仓库和直链', (tester) async {
    final controller = AppController()..initialized = true;
    await tester.pumpWidget(
      MaterialApp(
        home: AppShell(controller: controller, accel: AccelController()),
      ),
    );
    await tester.pump();

    expect(find.text('搜索应用  ${AppInfo.exampleProject}'), findsOneWidget);
    expect(find.text('作者仓库  ${AppInfo.exampleUser}'), findsOneWidget);
    expect(find.text('本应用  ${AppInfo.exampleRepository}'), findsOneWidget);
    expect(find.textContaining('源码 ZIP'), findsOneWidget);
    expect(find.textContaining('分片并发'), findsOneWidget);
    expect(find.textContaining('暂停后可继续'), findsOneWidget);
    expect(find.textContaining('元数据缓存'), findsOneWidget);
    // 没有缓存时不该出现「最近打开」。
    expect(find.text('最近打开'), findsNothing);
    // 旧版的精选资源入口已移除。
    expect(find.text('精选资源'), findsNothing);
  });

  testWidgets('空输入点击搜索只给输入提示，不进入网络错误页', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final controller = AppController()..initialized = true;
    await tester.pumpWidget(
      MaterialApp(
        home: AppShell(controller: controller, accel: AccelController()),
      ),
    );
    await tester.pump();

    await tester.tap(find.widgetWithText(FilledButton, '搜索'));
    await tester.pump();

    expect(find.text('请输入项目名、owner/repo 或文件链接'), findsOneWidget);
    expect(find.text('暂时没有连接上'), findsNothing);
    expect(controller.discoveryError, isNull);
    expect(controller.discoveryResult, isNull);
  });
}
