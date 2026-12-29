import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/state/accel_controller.dart';
import 'package:inkfetch/state/app_controller.dart';
import 'package:inkfetch/ui/github_accel_page.dart';
import 'package:inkfetch/ui/settings_page.dart';
import 'package:inkfetch/ui/theme.dart';

/// 设置页的「加速服务器」区块，以及加速页在未配置时的样子。
///
/// 用户拿到的应该是一个**空**输入框：应用不预设任何服务器地址。
void main() {
  Future<void> pump(WidgetTester tester, Widget child) async {
    tester.view.physicalSize = const Size(1000, 1400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(Brightness.light),
        home: Scaffold(body: child),
      ),
    );
    await tester.pumpAndSettle();
  }

  /// 按 AppShell 的真实接线方式来搭页面：设置页外面套一层
  /// ListenableBuilder，这样 controller 变化时页面会重建。
  /// 不套的话「保存后是否还显示未配置」根本测不出来。
  Future<void> pumpSettings(
    WidgetTester tester,
    AppController controller,
  ) async {
    await pump(
      tester,
      ListenableBuilder(
        listenable: controller,
        builder: (context, _) => SettingsPage(controller: controller),
      ),
    );
  }

  testWidgets('设置页有加速服务器区块，默认是空输入框、显示未配置', (tester) async {
    final controller = AppController();
    await pumpSettings(tester, controller);

    expect(find.text('加速服务器'), findsOneWidget);
    // 未配置状态明确写出来，而不是靠空白让用户猜。
    expect(find.text('未配置'), findsOneWidget);

    // 输入框初始为空——没有任何预置地址。
    final relayField = find.descendant(
      of: find.byKey(const ValueKey('relay-url-field')),
      matching: find.byType(TextField),
    );
    final field = tester.widget<TextField>(relayField);
    expect(field.controller?.text ?? '', isEmpty);

    // 两个动作都在。
    expect(find.text('保存'), findsOneWidget);
    expect(find.text('测试连接'), findsOneWidget);
  });

  testWidgets('输入合法地址后能保存到设置里', (tester) async {
    final controller = AppController();
    await pumpSettings(tester, controller);

    await tester.enterText(
      find.descendant(
        of: find.byKey(const ValueKey('relay-url-field')),
        matching: find.byType(TextField),
      ),
      'https://relay.example.com/',
    );
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('保存'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    // 尾部斜杠被去掉后存下。
    expect(controller.settings.relayBaseUrl, 'https://relay.example.com');
    // 保存后不再是「未配置」。
    expect(find.text('未配置'), findsNothing);
  });

  testWidgets('格式不对时给出提示，且不允许当成可用地址', (tester) async {
    final controller = AppController();
    await pumpSettings(tester, controller);

    await tester.enterText(
      find.descendant(
        of: find.byKey(const ValueKey('relay-url-field')),
        matching: find.byType(TextField),
      ),
      'relay.example.com',
    );
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('保存'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    // 报错文案要说明该以什么开头。
    expect(find.textContaining('http'), findsWidgets);
    // 存下来的原文是不合法的形式，规整结果是 null → 仍算未配置。
    expect(controller.settings.relayBaseUrl, 'relay.example.com');
  });

  testWidgets('空值时测试连接不发请求，直接说明未配置', (tester) async {
    final controller = AppController();
    await pumpSettings(tester, controller);

    await tester.ensureVisible(find.text('测试连接'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('测试连接'));
    await tester.pumpAndSettle();

    expect(controller.relayTestResult, isNotNull);
    expect(controller.relayTestResult!.ok, isFalse);
    expect(controller.relayTestResult!.error, contains('未配置'));
    // 没有卡在「测试中」。
    expect(controller.testingRelay, isFalse);
  });

  testWidgets('设置页「翻译」分区确实挂载翻译源设置卡片', (tester) async {
    final controller = AppController();
    await pumpSettings(tester, controller);

    final nav = find.byKey(const ValueKey('settings-nav-2'));
    await tester.tap(nav.evaluate().isNotEmpty ? nav : find.byKey(const ValueKey('settings-chip-2')));
    await tester.pumpAndSettle();

    expect(find.text('翻译源'), findsOneWidget);
    expect(find.text('内置公共翻译（免密钥）'), findsOneWidget);
    expect(find.text('保存并测试'), findsOneWidget);
  });

  testWidgets('加速页未配置中转时给出明确状态，不显示不可达', (tester) async {
    final accel = AccelController();
    await pump(tester, GithubAccelPage(accel: accel));

    expect(accel.relayConfigured, isFalse);
    if (!accel.supported) {
      expect(find.text('当前平台不支持'), findsOneWidget);
      expect(find.text('未配置服务器'), findsNothing);
      return;
    }
    await tester.scrollUntilVisible(
      find.text('未配置服务器'),
      240,
      scrollable: find.descendant(
        of: find.byType(GithubAccelPage),
        matching: find.byType(Scrollable),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('未配置服务器'), findsOneWidget);
    // 未配置不该被描述成线路故障。
    expect(find.text('不可达'), findsNothing);
    expect(find.textContaining('hosts 方案不受影响'), findsOneWidget);
  });
}
