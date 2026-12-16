import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/desktop_window.dart';
import 'package:inkfetch/main.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('app.inkfetch/window_close');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  tearDown(() async {
    messenger.setMockMethodCallHandler(channel, null);
    DesktopWindow.closeRequest = null;
  });

  test('关闭决策映射到原生协议，后台和完成后退出均取消本次关闭', () async {
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return null;
    });
    DesktopWindow.listen();

    for (final entry in {
      DesktopCloseDecision.cancel: 'cancel',
      DesktopCloseDecision.continueClose: 'continue',
      DesktopCloseDecision.exit: 'exit',
    }.entries) {
      DesktopWindow.closeRequest = () async => entry.key;
      final result = await messenger.handlePlatformMessage(
        channel.name,
        channel.codec.encodeMethodCall(
          const MethodCall('closeRequested', {'activeTaskCount': 1}),
        ),
        (_) {},
      );
      expect(result, isNotNull);
      final decoded = channel.codec.decodeEnvelope(result!);
      expect(decoded, entry.value);
    }
    expect(
      calls.where((call) => call.method == 'acknowledgeClose'),
      hasLength(3),
    );
  });

  for (final entry in {
    '继续下载': 'cancel',
    '最小化到任务栏': 'background',
    '完成后退出': 'when-idle',
    '仍要退出': 'exit',
  }.entries) {
    testWidgets('关闭对话框 ${entry.key} 返回 ${entry.value}', (tester) async {
      String? decision;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () async {
                  decision = await showDialog<String>(
                    context: context,
                    barrierDismissible: false,
                    builder: (dialogContext) =>
                        buildActiveTaskCloseDialog(dialogContext, count: 2),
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
      expect(
        find.text('当前有 2 个任务正在下载、校验或保存。\n直接退出会中断网络连接；已写入并保存的分片可在下次启动后恢复。'),
        findsOneWidget,
      );
      await tester.tap(find.text(entry.key));
      await tester.pumpAndSettle();
      expect(decision, entry.value);
    });
  }
}
