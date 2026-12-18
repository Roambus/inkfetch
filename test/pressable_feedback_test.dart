import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/ui/theme.dart';
import 'package:inkfetch/ui/widgets.dart';

Widget _app({required Widget child}) => MaterialApp(
  theme: buildAppTheme(Brightness.light),
  home: Scaffold(body: Center(child: child)),
);

BoxDecoration _layer(WidgetTester tester) {
  return tester
          .widget<AnimatedContainer>(
            find.byKey(const ValueKey('pressable-state-layer')),
          )
          .decoration!
      as BoxDecoration;
}

void main() {
  testWidgets('Pressable 在悬停、按下、键盘聚焦时都有可见前景反馈', (tester) async {
    var taps = 0;
    await tester.pumpWidget(
      _app(
        child: Pressable(
          onTap: () => taps++,
          semanticLabel: '测试卡片',
          child: Container(
            width: 180,
            height: 56,
            color: Colors.white,
            alignment: Alignment.center,
            child: const Text('卡片'),
          ),
        ),
      ),
    );
    expect(_layer(tester).color!.a, 0);

    // 鼠标悬停
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    await mouse.moveTo(tester.getCenter(find.byType(Pressable)));
    await tester.pump(const Duration(milliseconds: 200));
    expect(_layer(tester).color!.a, greaterThan(0));

    // 按下：缩放 + 前景墨色遮罩
    final press = await tester.startGesture(
      tester.getCenter(find.byType(Pressable)),
    );
    await tester.pump(const Duration(milliseconds: 120));
    final scale = tester.widget<AnimatedScale>(find.byType(AnimatedScale));
    expect(scale.scale, lessThan(1));
    expect(_layer(tester).color!.a, greaterThan(0.05));
    await press.up();
    await mouse.removePointer();
    await tester.pumpAndSettle();
    expect(taps, 1);

    // 键盘 Tab 聚焦：出现 2px 强调色焦点环
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump(const Duration(milliseconds: 200));
    final focusedLayer = _layer(tester);
    expect(focusedLayer.border, isNotNull);
    expect(focusedLayer.border!.top.width, 2);
  });
}
