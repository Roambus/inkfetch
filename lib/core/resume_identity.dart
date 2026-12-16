/// 断点状态与当前远端对象是否仍可匹配。
enum ResumeIdentityDecision { reusable, changed, unverifiable }

class ResumeIdentityResult {
  final ResumeIdentityDecision decision;
  final String? reason;

  const ResumeIdentityResult(this.decision, [this.reason]);

  const ResumeIdentityResult.changed(this.reason)
    : decision = ResumeIdentityDecision.changed;

  bool get reusable => decision == ResumeIdentityDecision.reusable;
  bool get changed => decision == ResumeIdentityDecision.changed;
}

/// 比较保存的远端身份与本次探测到的身份。
///
/// 镜像之间的 ETag 不一定可横向比较，因此调用方应优先传入同一来源的值。
/// 只有“明确不同”才判定 changed；缺少信息或弱校验器无法证明变化时返回
/// unverifiable，由调用方保留断点并提示，而不是在临时网络异常时删除进度。
class ResumeIdentity {
  const ResumeIdentity._();

  static bool _strongEtag(String? value) {
    final trimmed = value?.trim() ?? '';
    return trimmed.isNotEmpty && !trimmed.startsWith('W/');
  }

  static String? _nonEmpty(String? value) {
    final trimmed = value?.trim() ?? '';
    return trimmed.isEmpty ? null : trimmed;
  }

  static ResumeIdentityResult compare({
    required Map<String, dynamic> saved,
    String? currentEtag,
    String? currentLastModified,
    String? currentExpectedSha256,
    String? currentReleaseIdentity,
  }) {
    final savedSha = _nonEmpty(saved['expectedSha256'] as String?);
    final currentSha = _nonEmpty(currentExpectedSha256);
    if (savedSha != null &&
        currentSha != null &&
        savedSha.toLowerCase() != currentSha.toLowerCase()) {
      return const ResumeIdentityResult.changed('官方摘要已变化');
    }

    final savedRelease = _nonEmpty(saved['releaseIdentity'] as String?);
    if (savedRelease != null &&
        currentReleaseIdentity != null &&
        savedRelease != currentReleaseIdentity) {
      return const ResumeIdentityResult.changed('Release 资产版本已变化');
    }

    final savedLength = saved['total'];
    if (savedLength is num && savedLength.toInt() < 0) {
      return const ResumeIdentityResult.changed('记录的文件长度无效');
    }

    final savedEtag = _nonEmpty(saved['etag'] as String?);
    // 旧 sidecar 只存一个 etag。只有双方都是强 ETag 时才据此判定，
    // 且比较前去除镜像可能附加的 gzip 后缀差异。
    if (_strongEtag(savedEtag) && _strongEtag(currentEtag)) {
      final a = savedEtag!.replaceFirst(RegExp(r'-gzip"?$'), '');
      final b = currentEtag!.replaceFirst(RegExp(r'-gzip"?$'), '');
      if (a != b) {
        return const ResumeIdentityResult.changed('远端 ETag 已变化');
      }
    }

    final savedModified = _nonEmpty(saved['lastModified'] as String?);
    final currentModified = _nonEmpty(currentLastModified);
    if (savedModified != null &&
        currentModified != null &&
        savedModified != currentModified) {
      return const ResumeIdentityResult.changed('远端修改时间已变化');
    }

    final hasStrongProof =
        (savedSha != null && currentSha != null) ||
        (savedRelease != null && currentReleaseIdentity != null) ||
        (_strongEtag(savedEtag) && _strongEtag(currentEtag)) ||
        (savedModified != null && currentModified != null);
    return ResumeIdentityResult(
      hasStrongProof
          ? ResumeIdentityDecision.reusable
          : ResumeIdentityDecision.unverifiable,
      hasStrongProof ? null : '缺少可比较的远端版本信息',
    );
  }
}
