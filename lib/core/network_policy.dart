import 'network_status.dart';

class NetworkGateDecision {
  final bool allowed;
  final bool needsConfirmation;
  final String? reason;

  const NetworkGateDecision({
    required this.allowed,
    this.needsConfirmation = false,
    this.reason,
  });
}

class NetworkPolicy {
  const NetworkPolicy();

  NetworkGateDecision evaluateStart({
    required NetworkStatus status,
    required int? totalBytes,
    required bool confirmMobileData,
    required int thresholdMb,
    required bool userAllowedThisSession,
  }) {
    if (!status.online) {
      return const NetworkGateDecision(
        allowed: false,
        reason: '当前没有可用网络；任务会保留，联网后可继续。',
      );
    }
    if (status.isMetered &&
        confirmMobileData &&
        !userAllowedThisSession &&
        (thresholdMb <= 0 ||
            totalBytes == null ||
            totalBytes >= thresholdMb * 1024 * 1024)) {
      return const NetworkGateDecision(
        allowed: false,
        needsConfirmation: true,
        reason: '当前使用移动数据或计费网络，继续下载可能产生流量费用。',
      );
    }
    return const NetworkGateDecision(allowed: true);
  }

  bool canAutoResume({
    required NetworkStatus status,
    required bool autoResumeUnmeteredOnly,
    required bool userAllowedMetered,
  }) {
    if (!status.online) return false;
    if (userAllowedMetered) return true;
    return !autoResumeUnmeteredOnly || status.allowsUnmeteredAutoResume;
  }
}
