import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/network_policy.dart';
import 'package:inkfetch/core/network_status.dart';

void main() {
  const policy = NetworkPolicy();
  const mobile = NetworkStatus(transport: NetworkTransport.mobile);
  const wifi = NetworkStatus(transport: NetworkTransport.wifi, metered: false);
  const offline = NetworkStatus(transport: NetworkTransport.none);

  test('离线不自动开始', () {
    expect(
      policy
          .evaluateStart(
            status: offline,
            totalBytes: 10,
            confirmMobileData: true,
            thresholdMb: 100,
            userAllowedThisSession: false,
          )
          .allowed,
      isFalse,
    );
  });

  test('移动数据超过阈值需要确认，用户允许后放行', () {
    final waiting = policy.evaluateStart(
      status: mobile,
      totalBytes: 200 * 1024 * 1024,
      confirmMobileData: true,
      thresholdMb: 100,
      userAllowedThisSession: false,
    );
    final allowed = policy.evaluateStart(
      status: mobile,
      totalBytes: 200 * 1024 * 1024,
      confirmMobileData: true,
      thresholdMb: 100,
      userAllowedThisSession: true,
    );
    expect(waiting.needsConfirmation, isTrue);
    expect(waiting.allowed, isFalse);
    expect(allowed.allowed, isTrue);
  });

  test('Wi-Fi 不触发移动数据确认', () {
    expect(
      policy
          .evaluateStart(
            status: wifi,
            totalBytes: 2 * 1024 * 1024 * 1024,
            confirmMobileData: true,
            thresholdMb: 100,
            userAllowedThisSession: false,
          )
          .allowed,
      isTrue,
    );
  });

  test('自动恢复遵守非计费限制和用户临时允许', () {
    expect(
      policy.canAutoResume(
        status: mobile,
        autoResumeUnmeteredOnly: true,
        userAllowedMetered: false,
      ),
      isFalse,
    );
    expect(
      policy.canAutoResume(
        status: mobile,
        autoResumeUnmeteredOnly: true,
        userAllowedMetered: true,
      ),
      isTrue,
    );
    expect(
      policy.canAutoResume(
        status: wifi,
        autoResumeUnmeteredOnly: true,
        userAllowedMetered: false,
      ),
      isTrue,
    );
  });
}
