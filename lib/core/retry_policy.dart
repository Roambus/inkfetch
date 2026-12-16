import 'dart:io';
import 'dart:math' as math;

enum DownloadFailureKind {
  transientNetwork,
  timeout,
  rateLimited,
  unavailableHttp,
  forbidden,
  notFound,
  rangeNotSatisfiable,
  rangeMismatch,
  contentMismatch,
  diskFull,
  permission,
  readOnly,
  fileLocked,
  fileTooLarge,
  cancelled,
  unknown,
}

class RetryDecision {
  final DownloadFailureKind kind;
  final bool retry;
  final bool switchSource;
  final Duration delay;
  final Duration? sourceCooldown;
  final String? userAction;

  const RetryDecision({
    required this.kind,
    required this.retry,
    required this.switchSource,
    required this.delay,
    this.sourceCooldown,
    this.userAction,
  });
}

class RetryPolicy {
  final math.Random _random;
  final int maxAttempts;

  RetryPolicy({math.Random? random, this.maxAttempts = 9})
    : _random = random ?? math.Random();

  static DownloadFailureKind classifyHttp(int status) {
    if (status == 429) return DownloadFailureKind.rateLimited;
    if (status == 416) return DownloadFailureKind.rangeNotSatisfiable;
    if (status == 404 || status == 410) {
      return DownloadFailureKind.notFound;
    }
    if (status == 401 || status == 403) {
      return DownloadFailureKind.forbidden;
    }
    if (status >= 500 || status == 408 || status == 425) {
      return DownloadFailureKind.unavailableHttp;
    }
    return DownloadFailureKind.unknown;
  }

  static Duration? retryAfter(String? raw, {DateTime? now}) {
    if (raw == null || raw.trim().isEmpty) return null;
    final seconds = int.tryParse(raw.trim());
    if (seconds != null && seconds >= 0) {
      return Duration(seconds: seconds.clamp(1, 120));
    }
    final date = HttpDateParse.tryParse(raw);
    if (date != null) {
      final delta = date.difference((now ?? DateTime.now()).toUtc());
      if (delta > Duration.zero) {
        return Duration(seconds: math.min(120, math.max(1, delta.inSeconds)));
      }
    }
    return null;
  }

  RetryDecision decide({
    required DownloadFailureKind kind,
    required int attempt,
    Duration? retryAfterDelay,
    Duration base = const Duration(milliseconds: 250),
  }) {
    final permanent = switch (kind) {
      DownloadFailureKind.notFound ||
      DownloadFailureKind.rangeNotSatisfiable ||
      DownloadFailureKind.diskFull ||
      DownloadFailureKind.permission ||
      DownloadFailureKind.readOnly ||
      DownloadFailureKind.fileLocked ||
      DownloadFailureKind.fileTooLarge ||
      DownloadFailureKind.cancelled => true,
      _ => false,
    };
    if (permanent || attempt >= maxAttempts) {
      return RetryDecision(
        kind: kind,
        retry: false,
        switchSource:
            kind != DownloadFailureKind.diskFull &&
            kind != DownloadFailureKind.permission &&
            kind != DownloadFailureKind.readOnly &&
            kind != DownloadFailureKind.fileLocked &&
            kind != DownloadFailureKind.fileTooLarge,
        delay: Duration.zero,
        userAction: _action(kind),
      );
    }

    final rateLimit = kind == DownloadFailureKind.rateLimited;
    final exponent = math.min(5, math.max(0, attempt - 1));
    final exponentialMs = base.inMilliseconds * math.pow(2, exponent);
    final jitterMs = _random.nextInt(180);
    final delay = rateLimit && retryAfterDelay != null
        ? retryAfterDelay
        : Duration(
            milliseconds: math.min(15000, exponentialMs.round() + jitterMs),
          );
    return RetryDecision(
      kind: kind,
      retry: true,
      switchSource:
          kind == DownloadFailureKind.rateLimited ||
          kind == DownloadFailureKind.forbidden ||
          kind == DownloadFailureKind.rangeMismatch ||
          kind == DownloadFailureKind.contentMismatch,
      delay: delay,
      sourceCooldown: rateLimit
          ? (retryAfterDelay ?? const Duration(seconds: 30))
          : null,
      userAction: _action(kind),
    );
  }

  String? _action(DownloadFailureKind kind) {
    return switch (kind) {
      DownloadFailureKind.diskFull => '清理空间或更换保存目录',
      DownloadFailureKind.permission ||
      DownloadFailureKind.readOnly => '重新选择可写的保存目录',
      DownloadFailureKind.fileLocked => '关闭正在占用文件的程序后重试',
      DownloadFailureKind.fileTooLarge => '更换支持大文件的磁盘',
      DownloadFailureKind.notFound => '检查链接或改用浏览器下载',
      DownloadFailureKind.forbidden => '检查访问权限或更换来源',
      DownloadFailureKind.rangeNotSatisfiable => '重新开始以校准文件范围',
      _ => null,
    };
  }
}

/// 仅解析 Retry-After 可能出现的 HTTP 日期，避免为一个响应头引入依赖。
class HttpDateParse {
  static DateTime? tryParse(String raw) {
    try {
      return HttpDate.parse(raw).toUtc();
    } catch (_) {
      // 兼容少数服务器返回 ISO-8601 而非标准 HTTP-date 的情况。
      return DateTime.tryParse(raw)?.toUtc();
    }
  }
}
