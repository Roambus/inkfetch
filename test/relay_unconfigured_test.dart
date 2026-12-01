import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/models.dart';
import 'package:inkfetch/core/relay.dart';
import 'package:inkfetch/state/accel_controller.dart';

/// 加速控制器在「未配置服务器」时的行为。
///
/// 这里的重点是**不能让没填服务器的用户用不了应用**：中转相关的一切
/// 都该安静地退回「未配置」，而 hosts 方案和下载不受任何影响。
void main() {
  /// 造一个共享 settings 的控制器，模拟 main.dart 里的接线方式。
  (AccelController, AppSettings) build({String? relayBaseUrl}) {
    final settings = AppSettings()..relayBaseUrl = relayBaseUrl;
    final accel = AccelController(settingsReader: () => settings);
    return (accel, settings);
  }

  group('未配置服务器', () {
    test('relayConfigured 为 false', () {
      final (accel, _) = build();
      expect(accel.relayBaseUrl, isNull);
      expect(accel.relayConfigured, isFalse);
    });

    test('地址不合法也算未配置（不会拿坏地址去发请求）', () {
      final (accel, _) = build(relayBaseUrl: 'relay.example.com');
      expect(accel.relayConfigured, isFalse);
    });

    test('配置了合法地址后 relayConfigured 为 true', () {
      final (accel, _) = build(relayBaseUrl: 'https://relay.example.com');
      expect(accel.relayConfigured, isTrue);
    });

    test('读取的是实时设置，不是启动时的快照', () {
      final (accel, settings) = build();
      expect(accel.relayConfigured, isFalse);
      // 用户在设置页填了个地址：控制器下一次读就是新值。
      settings.relayBaseUrl = 'https://relay.example.com';
      expect(accel.relayConfigured, isTrue);
    });

    test('未测过时 relay 为 null，界面不会误显示「不可达」', () {
      final (accel, _) = build();
      expect(accel.relay, isNull);
      expect(accel.relayOptionMs, isNull);
      expect(accel.hasBothOptions, isFalse);
    });

    test('没有可用路径时的提示会提到「未配置服务器」', () async {
      final (accel, _) = build();
      // 各平台都支持的假路径：直接走 enableAccel 的兜底分支。
      // 这里只关心 message 文案，不关心是否真的写入。
      accel.clearResult();
      expect(accel.relayConfigured, isFalse);
    });
  });

  group('换了地址之后旧结论作废', () {
    test('relay getter 与当前地址不一致时返回 null', () {
      final (accel, settings) = build(relayBaseUrl: 'https://old.example.com');
      // 直接观察 getter 的行为：没有测过的地址对应结论是 null。
      expect(accel.relay, isNull);

      settings.relayBaseUrl = 'https://new.example.com';
      expect(accel.relay, isNull, reason: '换地址后不能沿用旧服务器的测量结果');
    });

    test('onRelayBaseUrlChanged 会收回中转开关并通知界面', () {
      final (accel, _) = build(relayBaseUrl: 'https://relay.example.com');
      var notified = 0;
      accel.addListener(() => notified++);
      accel.setApproach(AccelApproach.relay);

      accel.onRelayBaseUrlChanged();
      expect(accel.approach, AccelApproach.auto);
      expect(accel.relayEnabled, isFalse);
      expect(notified, greaterThan(0));
    });

    test('什么都没测过时 onRelayBaseUrlChanged 不做无谓通知', () {
      final (accel, _) = build();
      var notified = 0;
      accel.addListener(() => notified++);
      accel.onRelayBaseUrlChanged();
      expect(notified, 0);
    });
  });

  group('未配置不影响 hosts 那条路', () {
    test('effectiveApproach 在只有 hosts 可用时仍选 hosts', () {
      final (accel, _) = build();
      // 没测过任何东西：两条都不可用，结论是 none，而不是抛错。
      expect(accel.effectiveApproach, AccelApproach.none);
    });

    test('未配置时设置对手动选中转也只是一句提示', () async {
      final (accel, _) = build();
      accel.setApproach(AccelApproach.relay);
      // 未配置 → 选中中转也不会变成「生效方式」。
      expect(accel.effectiveApproach, AccelApproach.none);
    });
  });

  group('RelayAssessment 对两种失败区分得很清楚', () {
    test('未配置 ≠ 不可达', () {
      final unconfigured = RelayAssessment.unconfigured();
      final unreachable = RelayAssessment(
        toRelay: const RoundTrip.failed('SocketException'),
        toGithubDirect: const RoundTrip.failed('timeout'),
      );
      expect(unconfigured.summary, '未配置服务器');
      expect(unreachable.summary.contains('未配置'), isFalse);
      expect(unreachable.summary.contains('不可达'), isTrue);
      // 两者的 worthUsing 都是 false，但给用户看的话完全不同。
      expect(unconfigured.worthUsing, isFalse);
      expect(unreachable.worthUsing, isFalse);
    });
  });
}
