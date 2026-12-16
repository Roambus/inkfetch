import 'dart:async';
import 'dart:io';

import 'retry_policy.dart';
import 'storage_guard.dart';

/// 错误发生的阶段。[probe] 与 [network] 分别表示准备探测和正式传输；
/// [http] 表示服务器响应，[storage] 表示本地文件写入，[saf] 表示
/// Android 下载完成后的目录复制，[launch] 表示打开文件或所在目录。
enum DownloadErrorStage {
  probe('链接探测'),
  network('下载传输'),
  http('服务器响应'),
  storage('文件写入'),
  hash('文件校验'),
  saf('保存到所选文件夹'),
  launch('打开文件'),
  unknown('下载任务');

  const DownloadErrorStage(this.label);

  final String label;
}

/// 统一错误类别。名称优先复用 RetryPolicy / StorageGuard 的语义，
/// 避免把 ENOSPC、EACCES 等本地错误归到镜像或网络失败。
enum DownloadErrorCategory {
  network,
  dns,
  timeout,
  unauthorized,
  forbidden,
  notFound,
  rateLimited,
  rangeNotSatisfiable,
  serverError,
  http,
  noSource,
  contentMismatch,
  insufficientSpace,
  permissionDenied,
  readOnly,
  fileLocked,
  fileTooLarge,
  authorizationLost,
  storageUnavailable,
  storage,
  shaMismatch,
  verificationFailed,
  copyFailed,
  cancelled,
  launchFailed,
  invalidUrl,
  unknown;

  // 与现有核心类型常用名称保持同义，便于调用方按熟悉的类别判断。
  static const DownloadErrorCategory diskFull =
      DownloadErrorCategory.insufficientSpace;
  static const DownloadErrorCategory permission =
      DownloadErrorCategory.permissionDenied;
  static const DownloadErrorCategory unavailableHttp =
      DownloadErrorCategory.serverError;
  static const DownloadErrorCategory rangeMismatch =
      DownloadErrorCategory.contentMismatch;
  static const DownloadErrorCategory hashMismatch =
      DownloadErrorCategory.shaMismatch;
}

/// 可展示、可执行的恢复动作。
///
/// UI 接线映射（本层不直接调用控制器，也不提供尚未实现的能力）：
/// - [retry]：当前失败任务调用 `AppController.startDownload()`，或对可恢复的
///   未完成任务调用 `resumeIncomplete(task)`。
/// - [switchSource]：先调用 `AppController.probe(force: true)` 重新筛选源，
///   再重试；必要时通过 `toggleMirror` / `resetMirrors` 恢复被禁用的源。
/// - [checkNetwork]：调用 `AppController.probe(force: true)` 做真实连通性和
///   源可用性复查，随后按新探测结果重试；不声称跳转系统网络设置。
/// - [chooseDirectory]：调用 `AppController.pickDownloadDirectory()`；若同时
///   处于 SAF 待保存状态，调用 `retryHistorySave(entry, chooseDirectory: true)`。
/// - [reauthorize]：同样通过 `pickDownloadDirectory()` 请求新的目录授权；
///   已有历史条目时可由 `retryHistorySave(entry, chooseDirectory: true)` 串联。
/// - [retrySave]：仅在 `entry.copyPending == true` 且内部源文件仍存在时，
///   调用 `AppController.retryHistorySave(entry)`，不重新下载。
/// - [openFile]：仅在已有完成文件或仍保留的内部临时文件时，调用
///   `openCurrentFile()` 或 `openHistoryFile(entry)`。
/// - [openFolder]：仅在目标文件或其父目录仍存在时，调用
///   `openCurrentFolder()` 或 `openHistoryFolder(entry)`。
/// - [browser]：仅在任务保有可公开打开的 HTTP(S) 来源 URL 时，使用现有
///   `NativeBridge.openUrl(entry.url)` / `openExternalLink`；打开失败时沿用
///   复制链接对话框。
/// - [copyDiagnostics]：将 [DownloadError.diagnosticText] 写入剪贴板，并用
///   `AppController.notify` 提示；文本已经脱敏和限长。
/// - [dismiss]：关闭当前错误对话框、SnackBar 或提示卡片。
enum DownloadErrorAction {
  retry('重试', 'AppController.startDownload / resumeIncomplete'),
  switchSource('换源重试', 'AppController.probe(force: true) 后重试'),
  checkNetwork('检查网络', 'AppController.probe(force: true) 复查连通性'),
  chooseDirectory('选择目录', 'AppController.pickDownloadDirectory'),
  reauthorize('重新授权', 'AppController.pickDownloadDirectory 请求目录授权'),
  retrySave('仅重试保存', 'AppController.retryHistorySave(entry)'),
  openFile('打开文件', 'AppController.openCurrentFile / openHistoryFile'),
  openFolder('打开所在文件夹', 'AppController.openCurrentFolder / openHistoryFolder'),
  browser('浏览器打开', 'NativeBridge.openUrl / 现有复制链接对话框'),
  copyDiagnostics('复制诊断', 'Clipboard 复制 diagnosticText 后 notify'),
  dismiss('关闭', '关闭错误提示');

  const DownloadErrorAction(this.label, this.controllerBinding);

  final String label;

  /// 已存在的调用路径，供后续 UI 接线和测试核对；不是新的控制器 API。
  final String controllerBinding;
}

class DownloadError {
  final DownloadErrorStage stage;
  final DownloadErrorCategory category;
  final String title;
  final String description;
  final String? technicalDetails;
  final int? httpStatus;
  final List<DownloadErrorAction> actions;

  const DownloadError({
    required this.stage,
    required this.category,
    required this.title,
    required this.description,
    this.technicalDetails,
    this.httpStatus,
    this.actions = const [],
  });

  String get userTitle => title;

  String get userDescription => description;

  /// 用非技术语言说明对当前任务/文件的实际影响。
  ///
  /// 只描述当前错误类别能够确定的事实，不承诺断点一定可恢复、文件一定
  /// 已隔离或重试保存一定无需重新下载；这些状态由具体任务结果另行确认。
  String get userImpact {
    if (category == DownloadErrorCategory.cancelled) {
      return '本次操作已停止，不会作为成功结果。';
    }
    if (stage == DownloadErrorStage.saf ||
        category == DownloadErrorCategory.copyFailed) {
      return '下载结果尚未完成到所选文件夹的保存；可先重试保存或重新授权。';
    }
    if (stage == DownloadErrorStage.launch) {
      return '文件的下载结果不受影响，只是无法在这里打开。';
    }
    if (category == DownloadErrorCategory.shaMismatch ||
        category == DownloadErrorCategory.verificationFailed) {
      return '文件不会被标记为校验通过或正式完成；请保留诊断并选择后续处理。';
    }
    if (stage == DownloadErrorStage.probe ||
        category == DownloadErrorCategory.noSource) {
      return '尚未确认可用下载源，正式传输未完成。';
    }
    if (stage == DownloadErrorStage.storage ||
        category == DownloadErrorCategory.insufficientSpace ||
        category == DownloadErrorCategory.permissionDenied ||
        category == DownloadErrorCategory.readOnly ||
        category == DownloadErrorCategory.fileLocked ||
        category == DownloadErrorCategory.storageUnavailable) {
      return '写入或保存已停止，任务尚未完成；处理目录、空间或占用后可重试。';
    }
    return '当前任务未完成，不会被当作成功结果；网络恢复或更换来源后可重试。';
  }

  /// 兼容将“说明”称为用户消息的调用方。
  String get userMessage => description;

  String? get details => technicalDetails;

  List<DownloadErrorAction> get recommendedActions => actions;

  /// 可直接复制的诊断文本；不会包含原始 URL userInfo 或敏感请求头值。
  String get diagnosticText {
    final details = technicalDetails;
    return [
      title,
      description,
      '阶段：${stage.label}',
      '类别：${category.name}',
      if (httpStatus != null) 'HTTP：$httpStatus',
      if (details != null && details.isNotEmpty) details,
    ].join('\n');
  }

  /// 追加白名单运行指标。指标可能来自当前结果或历史记录；不接受
  /// URL、路径、请求头、查询参数等任意键值。
  DownloadError withMetrics(Map<String, Object?>? metrics) {
    if (metrics == null || metrics.isEmpty) return this;
    const labels = <String, String>{
      'networkBytes': '网络接收字节',
      'duplicateBytes': '重复请求字节',
      'writeWaitMs': '写入等待毫秒',
      'writeDepth': '写入队列深度',
      'retryCount': '分片重试次数',
      'sourceSwitchCount': '源切换次数',
      'rangeRequests': 'Range 请求数',
      'hashVerifyMs': 'SHA 耗时毫秒',
      'storageIssue': '存储预检',
      'sourceIds': '来源 ID',
      'prepareMs': '准备耗时毫秒',
      'firstSourceMs': '首个可用源毫秒',
      'planReadyMs': '计划就绪毫秒',
      'firstFileRequestMs': '首文件请求毫秒',
      'resumedBytes': '恢复字节',
      'tailMs': '尾段耗时毫秒',
      'tailReached': '进入成本化尾段',
      'adaptiveDecisions': '配额调整次数',
    };
    final lines = <String>[];
    for (final entry in labels.entries) {
      final value = metrics[entry.key];
      if (value == null || value == '' || value == 0) continue;
      if (entry.key == 'sourceIds' && value is List) {
        final ids = value.whereType<String>().take(8).join(',');
        if (ids.isEmpty) continue;
        lines.add('${entry.value}：$ids');
      } else if (value is num || value is String || value is bool) {
        lines.add('${entry.value}：$value');
      }
    }
    if (lines.isEmpty) return this;
    final metricText = lines.join('\n');
    final base = technicalDetails;
    return DownloadError(
      stage: stage,
      category: category,
      title: title,
      description: description,
      httpStatus: httpStatus,
      actions: actions,
      technicalDetails: base == null || base.isEmpty
          ? metricText
          : '$base\n$metricText',
    );
  }
}

const int maxTechnicalDetailsLength = 800;

const StorageGuard _storageGuard = StorageGuard();

RegExp _re(String pattern) => RegExp(pattern, caseSensitive: false);

final RegExp _statusPattern = _re(
  r'(?:http(?:/\d(?:\.\d)?)?|status(?:\s*code)?|响应|状态码)'
  r'[^\d]{0,12}(\d{3})',
);
final RegExp _knownStatusPattern = _re(
  r'\b(401|403|404|408|410|416|425|429|500|502|503|504)\b',
);
final RegExp _bearerPattern = _re(r'\b(bearer|basic)\s+[a-z0-9._~+/=-]+');
final RegExp _authorizationLinePattern = _re(
  r'\b(proxy-authorization|authorization)["\x27]?\s*:\s*[^\r\n]*',
);
final RegExp _cookieLinePattern = _re(
  r'\b(set-cookie|cookie)["\x27]?\s*:\s*[^\r\n]*',
);
final RegExp _urlPattern = _re(r'\bhttps?://[^\s"<>\x27]+');
final RegExp _userInfoPattern = _re(r'\b(https?://)[^/\s@]+@');
final RegExp _keyValuePattern = _re(
  r'(["\x27]?)([a-z0-9_.-]{2,64})'
  r'(["\x27]?\s*[:=]\s*["\x27]?)'
  r'([^"\x27\s&,;}?=#]+)',
);
final RegExp _windowsHomePattern = _re(r'\b[a-z]:\\users\\[^\\\s"\x27]+');
final RegExp _unixHomePattern = _re(r'(?<!\w)/(?:home|users)/[^/\s"\x27]+');

/// 将下载、探测、存储、SAF 和启动异常映射为可展示、可恢复的统一错误。
///
/// [stage] 可传 [DownloadErrorStage.name]，也兼容 `download`、`verify`、
/// `copy`、`save`、`open` 等现有调用语义；无法识别时根据异常推断。
/// [httpStatus]、[shaMismatch]、[copyFailed] 是比异常文本更可靠的显式信号。
/// [raw] 用于补充原始错误文本；无论来自异常还是 [raw]，详情都会脱敏和限长。
DownloadError classifyDownloadError(
  Object error, {
  String? stage,
  int? httpStatus,
  bool? shaMismatch,
  bool? copyFailed,
  String? raw,
}) {
  final errorText = error.toString();
  final rawText = raw?.trim() ?? '';
  final text = rawText.isEmpty ? errorText : '$errorText\n$rawText';
  final lower = text.toLowerCase();
  final explicitStage = _parseStage(stage);
  final saveContext =
      copyFailed == true ||
      explicitStage == DownloadErrorStage.saf ||
      _looksLikeSafContext(lower);
  final inferredStage = saveContext
      ? DownloadErrorStage.saf
      : _inferStage(lower);
  final resolvedStage = explicitStage ?? inferredStage;
  final status = _extractHttpStatus(httpStatus, text);
  final fileSystemError = error is FileSystemException ? error : null;
  final hasExplicitLocalStage =
      explicitStage == DownloadErrorStage.storage ||
      explicitStage == DownloadErrorStage.saf;
  final httpStatusOverridesInferredStorage =
      (status == 401 || status == 403) &&
      !hasExplicitLocalStage &&
      fileSystemError == null;
  final effectiveStage = httpStatusOverridesInferredStorage
      ? DownloadErrorStage.http
      : resolvedStage;
  final kind = _failureKind(error);
  final storageCheck = error is StorageCheck ? error : null;
  var storageIssue = storageCheck?.issue;
  if (error is StorageIssue) storageIssue = error;

  if (shaMismatch == true || _looksLikeShaMismatch(lower)) {
    return _build(
      stage: DownloadErrorStage.hash,
      category: DownloadErrorCategory.shaMismatch,
      status: status,
      raw: rawText.isEmpty ? errorText : rawText,
      actions: const [
        DownloadErrorAction.switchSource,
        DownloadErrorAction.retry,
        DownloadErrorAction.copyDiagnostics,
      ],
    );
  }

  if (saveContext && _looksLikeCancelled(lower)) {
    return _build(
      stage: DownloadErrorStage.saf,
      category: DownloadErrorCategory.cancelled,
      status: status,
      raw: rawText.isEmpty ? errorText : rawText,
      actions: const [
        DownloadErrorAction.retrySave,
        DownloadErrorAction.chooseDirectory,
        DownloadErrorAction.dismiss,
      ],
    );
  }

  if (saveContext &&
      (lower.contains('临时文件不存在') ||
          lower.contains('已下载的临时文件不存在') ||
          (lower.contains('temporary file') && lower.contains('not exist')))) {
    return _build(
      stage: DownloadErrorStage.saf,
      category: DownloadErrorCategory.storageUnavailable,
      status: status,
      raw: rawText.isEmpty ? errorText : rawText,
      actions: const [
        DownloadErrorAction.retry,
        DownloadErrorAction.switchSource,
        DownloadErrorAction.copyDiagnostics,
      ],
    );
  }

  if (saveContext &&
      (_looksLikeAuthorizationLoss(lower) ||
          lower.contains('permission denied') ||
          lower.contains('access denied'))) {
    return _storageError(
      StorageIssue.authorizationLost,
      stage: DownloadErrorStage.saf,
      status: status,
      raw: text,
      saveContext: true,
    );
  }

  if (storageIssue == null &&
      (fileSystemError != null ||
          effectiveStage == DownloadErrorStage.storage ||
          _looksLikeLocalPreparationError(lower) ||
          (saveContext && _looksLikeStorageText(lower)))) {
    storageIssue = _classifyStorage(error, fileSystemError, lower);
  }

  if (storageIssue != null ||
      ((fileSystemError != null ||
              effectiveStage == DownloadErrorStage.storage) &&
          !saveContext)) {
    final issue =
        storageIssue ??
        (fileSystemError is PathNotFoundException
            ? StorageIssue.unavailable
            : null);
    if (issue == null) {
      return _build(
        stage: DownloadErrorStage.storage,
        category: DownloadErrorCategory.storage,
        title: '本地文件读写失败',
        description: '文件未能正确写入或读取。请检查保存目录、磁盘连接和文件占用后重试，这不是镜像内容错误。',
        status: status,
        raw: rawText.isEmpty ? errorText : rawText,
        actions: const [
          DownloadErrorAction.retry,
          DownloadErrorAction.chooseDirectory,
          DownloadErrorAction.openFolder,
          DownloadErrorAction.copyDiagnostics,
        ],
      );
    }
    return _storageError(
      issue,
      stage: resolvedStage,
      status: status,
      raw: rawText.isEmpty ? errorText : rawText,
      saveContext: saveContext,
      storageCheck: storageCheck,
    );
  }

  if (saveContext) {
    return _build(
      stage: DownloadErrorStage.saf,
      category: DownloadErrorCategory.copyFailed,
      status: status,
      raw: rawText.isEmpty ? errorText : rawText,
      actions: const [
        DownloadErrorAction.retrySave,
        DownloadErrorAction.chooseDirectory,
        DownloadErrorAction.openFile,
        DownloadErrorAction.openFolder,
        DownloadErrorAction.copyDiagnostics,
      ],
    );
  }

  if (resolvedStage == DownloadErrorStage.launch) {
    return _build(
      stage: DownloadErrorStage.launch,
      category: DownloadErrorCategory.launchFailed,
      status: status,
      raw: rawText.isEmpty ? errorText : rawText,
      actions: const [
        DownloadErrorAction.openFolder,
        DownloadErrorAction.copyDiagnostics,
        DownloadErrorAction.dismiss,
      ],
    );
  }

  if (resolvedStage == DownloadErrorStage.hash) {
    return _build(
      stage: DownloadErrorStage.hash,
      category: DownloadErrorCategory.verificationFailed,
      status: status,
      raw: rawText.isEmpty ? errorText : rawText,
      actions: const [
        DownloadErrorAction.retry,
        DownloadErrorAction.openFolder,
        DownloadErrorAction.copyDiagnostics,
      ],
    );
  }

  if (status != null) {
    return _httpError(
      status,
      resolvedStage,
      rawText.isEmpty ? errorText : rawText,
    );
  }

  if (kind != null && kind != DownloadFailureKind.unknown) {
    final mapped = _categoryForKind(kind);
    if (mapped != null) {
      if (_isStorageCategory(mapped)) {
        return _storageError(
          _storageIssueForKind(kind) ?? StorageIssue.unavailable,
          stage: DownloadErrorStage.storage,
          status: status,
          raw: rawText.isEmpty ? errorText : rawText,
          saveContext: false,
        );
      }
      return _categoryError(
        mapped,
        stage: _stageForCategory(mapped, resolvedStage),
        status: status,
        raw: rawText.isEmpty ? errorText : rawText,
      );
    }
  }

  if (_looksLikeCancelled(lower)) {
    return _build(
      stage: resolvedStage,
      category: DownloadErrorCategory.cancelled,
      status: status,
      raw: rawText.isEmpty ? errorText : rawText,
      actions: const [DownloadErrorAction.retry, DownloadErrorAction.dismiss],
    );
  }

  if (_looksLikeShaVerificationFailure(lower)) {
    return _build(
      stage: DownloadErrorStage.hash,
      category: DownloadErrorCategory.verificationFailed,
      status: status,
      raw: rawText.isEmpty ? errorText : rawText,
      actions: const [
        DownloadErrorAction.retry,
        DownloadErrorAction.copyDiagnostics,
      ],
    );
  }

  if (_looksLikeContentMismatch(lower)) {
    return _categoryError(
      DownloadErrorCategory.contentMismatch,
      stage: resolvedStage == DownloadErrorStage.probe
          ? DownloadErrorStage.probe
          : DownloadErrorStage.http,
      status: status,
      raw: rawText.isEmpty ? errorText : rawText,
    );
  }

  if (_looksLikeStorageText(lower)) {
    final issue = _classifyStorage(error, fileSystemError, lower);
    if (issue != null) {
      return _storageError(
        issue,
        stage: DownloadErrorStage.storage,
        status: status,
        raw: rawText.isEmpty ? errorText : rawText,
        saveContext: false,
      );
    }
  }

  if (error is TimeoutException || _looksLikeTimeout(lower)) {
    return _categoryError(
      DownloadErrorCategory.timeout,
      stage: resolvedStage,
      status: status,
      raw: rawText.isEmpty ? errorText : rawText,
    );
  }

  if (error is SocketException || _looksLikeNetwork(lower)) {
    final dns = _looksLikeDnsFailure(lower);
    return _categoryError(
      dns ? DownloadErrorCategory.dns : DownloadErrorCategory.network,
      stage: resolvedStage,
      status: status,
      raw: rawText.isEmpty ? errorText : rawText,
    );
  }

  if (error is HttpException) {
    return _categoryError(
      DownloadErrorCategory.http,
      stage: DownloadErrorStage.http,
      status: status,
      raw: rawText.isEmpty ? errorText : rawText,
    );
  }

  if (_looksLikeInvalidUrl(lower)) {
    return _build(
      stage: DownloadErrorStage.probe,
      category: DownloadErrorCategory.invalidUrl,
      title: '无法识别下载链接',
      description: '请检查链接是否完整，或改用支持的仓库、Release 资产和直链。',
      status: status,
      raw: rawText.isEmpty ? errorText : rawText,
      actions: const [
        DownloadErrorAction.copyDiagnostics,
        DownloadErrorAction.dismiss,
      ],
    );
  }

  if (_looksLikeNoSource(lower)) {
    return _categoryError(
      DownloadErrorCategory.noSource,
      stage: DownloadErrorStage.probe,
      status: status,
      raw: rawText.isEmpty ? errorText : rawText,
    );
  }

  return _categoryError(
    DownloadErrorCategory.unknown,
    stage: resolvedStage,
    status: status,
    raw: rawText.isEmpty ? errorText : rawText,
  );
}

DownloadErrorStage? _parseStage(String? value) {
  if (value == null) return null;
  final normalized = value.trim().toLowerCase().replaceFirst(
    RegExp(r'^downloaderrorstage\.'),
    '',
  );
  return switch (normalized) {
    'probe' ||
    'prepare' ||
    'preparation' ||
    'parsing' => DownloadErrorStage.probe,
    'network' ||
    'download' ||
    'transfer' ||
    'downloading' => DownloadErrorStage.network,
    'http' || 'response' || 'server' => DownloadErrorStage.http,
    'storage' || 'file' || 'write' || 'disk' => DownloadErrorStage.storage,
    'hash' || 'sha' || 'verify' || 'verification' => DownloadErrorStage.hash,
    'saf' || 'copy' || 'save' || 'copying' => DownloadErrorStage.saf,
    'launch' || 'open' || 'opening' => DownloadErrorStage.launch,
    'unknown' => DownloadErrorStage.unknown,
    _ => null,
  };
}

DownloadErrorStage _inferStage(String lower) {
  if (_looksLikeShaMismatch(lower) ||
      lower.contains('sha-256') ||
      lower.contains('checksum')) {
    return DownloadErrorStage.hash;
  }
  if (_looksLikeSafContext(lower)) {
    return DownloadErrorStage.saf;
  }
  if (lower.contains('openfile') || lower.contains('openfolder')) {
    return DownloadErrorStage.launch;
  }
  if (_looksLikeStorageText(lower) || _looksLikeLocalPreparationError(lower)) {
    return DownloadErrorStage.storage;
  }
  if (_statusPattern.hasMatch(lower) || lower.contains('httpexception')) {
    return DownloadErrorStage.http;
  }
  return DownloadErrorStage.network;
}

int? _extractHttpStatus(int? explicit, String text) {
  if (explicit != null && explicit >= 100 && explicit <= 599) return explicit;
  final match = _statusPattern.firstMatch(text);
  if (match != null) return int.tryParse(match.group(1)!);
  final known = _knownStatusPattern.firstMatch(text);
  if (known != null) return int.tryParse(known.group(1)!);
  return null;
}

DownloadFailureKind? _failureKind(Object error) {
  if (error is RetryDecision) return error.kind;
  if (error is DownloadFailureKind) return error;
  return null;
}

DownloadErrorCategory? _categoryForKind(DownloadFailureKind kind) {
  return switch (kind) {
    DownloadFailureKind.transientNetwork => DownloadErrorCategory.network,
    DownloadFailureKind.timeout => DownloadErrorCategory.timeout,
    DownloadFailureKind.rateLimited => DownloadErrorCategory.rateLimited,
    DownloadFailureKind.unavailableHttp => DownloadErrorCategory.serverError,
    DownloadFailureKind.forbidden => DownloadErrorCategory.forbidden,
    DownloadFailureKind.notFound => DownloadErrorCategory.notFound,
    DownloadFailureKind.rangeNotSatisfiable =>
      DownloadErrorCategory.rangeNotSatisfiable,
    DownloadFailureKind.rangeMismatch || DownloadFailureKind.contentMismatch =>
      DownloadErrorCategory.contentMismatch,
    DownloadFailureKind.diskFull => DownloadErrorCategory.insufficientSpace,
    DownloadFailureKind.permission => DownloadErrorCategory.permissionDenied,
    DownloadFailureKind.readOnly => DownloadErrorCategory.readOnly,
    DownloadFailureKind.fileLocked => DownloadErrorCategory.fileLocked,
    DownloadFailureKind.fileTooLarge => DownloadErrorCategory.fileTooLarge,
    DownloadFailureKind.cancelled => DownloadErrorCategory.cancelled,
    DownloadFailureKind.unknown => null,
  };
}

bool _isStorageCategory(DownloadErrorCategory category) {
  return category == DownloadErrorCategory.insufficientSpace ||
      category == DownloadErrorCategory.permissionDenied ||
      category == DownloadErrorCategory.readOnly ||
      category == DownloadErrorCategory.fileLocked ||
      category == DownloadErrorCategory.fileTooLarge;
}

StorageIssue? _storageIssueForKind(DownloadFailureKind kind) {
  return switch (kind) {
    DownloadFailureKind.diskFull => StorageIssue.insufficientSpace,
    DownloadFailureKind.permission => StorageIssue.permissionDenied,
    DownloadFailureKind.readOnly => StorageIssue.readOnly,
    DownloadFailureKind.fileLocked => StorageIssue.fileLocked,
    DownloadFailureKind.fileTooLarge => StorageIssue.fileTooLarge,
    _ => null,
  };
}

StorageIssue? _classifyStorage(
  Object error,
  FileSystemException? fileSystemError,
  String lower,
) {
  final guardIssue = _storageGuard.classifyFileSystemError(
    error,
    osError: fileSystemError?.osError?.errorCode,
    message: fileSystemError?.message,
  );
  if (guardIssue != null) return guardIssue;
  if (fileSystemError is PathNotFoundException) {
    return StorageIssue.unavailable;
  }
  final code = fileSystemError?.osError?.errorCode;
  if (code == 2 || code == 3) return StorageIssue.unavailable;
  if (lower.contains('磁盘空间不足') ||
      lower.contains('空间不足') ||
      lower.contains('设备没有空间') ||
      lower.contains('disk full') ||
      lower.contains('no space')) {
    return StorageIssue.insufficientSpace;
  }
  if (lower.contains('只读') ||
      lower.contains('写保护') ||
      lower.contains('read-only') ||
      lower.contains('read only')) {
    return StorageIssue.readOnly;
  }
  if (lower.contains('另一个程序') ||
      lower.contains('被占用') ||
      lower.contains('文件占用') ||
      lower.contains('共享冲突') ||
      lower.contains('file locked') ||
      lower.contains('being used by another process')) {
    return StorageIssue.fileLocked;
  }
  if (_looksLikeAuthorizationLoss(lower)) {
    return StorageIssue.authorizationLost;
  }
  if (lower.contains('权限') ||
      lower.contains('拒绝访问') ||
      lower.contains('无法写入') ||
      lower.contains('cannot write') ||
      lower.contains('createfile failed') ||
      lower.contains('access is denied')) {
    return StorageIssue.permissionDenied;
  }
  if (lower.contains('文件过大') ||
      lower.contains('不支持这么大') ||
      lower.contains('file too large')) {
    return StorageIssue.fileTooLarge;
  }
  if (lower.contains('不存在') ||
      lower.contains('不可用') ||
      lower.contains('no such file') ||
      lower.contains('path not found') ||
      lower.contains('unavailable')) {
    return StorageIssue.unavailable;
  }
  return null;
}

bool _looksLikeLocalPreparationError(String lower) {
  // 旧版本 journal 只保存中文文案、不保存 errorStage；仅匹配这两个由
  // 本地准备阶段产生的精确短语，避免把网络/授权“拒绝访问”泛化为磁盘错误。
  return lower.contains('无法创建下载目录') || lower.contains('原文件已不存在，无法沿用旧断点');
}

bool _looksLikeStorageText(String lower) {
  return lower.contains('no space') ||
      lower.contains('enospc') ||
      lower.contains('disk full') ||
      lower.contains('磁盘空间') ||
      lower.contains('空间不足') ||
      lower.contains('设备没有空间') ||
      lower.contains('read-only') ||
      lower.contains('read only') ||
      lower.contains('erofs') ||
      lower.contains('只读') ||
      lower.contains('写保护') ||
      lower.contains('file locked') ||
      lower.contains('sharing violation') ||
      lower.contains('being used by another process') ||
      lower.contains('被占用') ||
      lower.contains('另一个程序') ||
      lower.contains('access denied') ||
      lower.contains('permission denied') ||
      lower.contains('eacces') ||
      lower.contains('eperm') ||
      lower.contains('拒绝访问') ||
      lower.contains('没有写入权限') ||
      lower.contains('权限不足') ||
      lower.contains('没有权限') ||
      lower.contains('无法写入') ||
      lower.contains('efbig') ||
      lower.contains('file too large') ||
      lower.contains('文件过大') ||
      lower.contains('authorization lost') ||
      lower.contains('授权失效') ||
      lower.contains('uri permission') ||
      lower.contains('securityexception');
}

bool _looksLikeSafContext(String lower) {
  return lower.contains('savetotreeexception') ||
      lower.contains('复制到所选文件夹') ||
      lower.contains('保存到所选文件夹') ||
      lower.contains('所选文件夹') ||
      lower.contains('取消复制') ||
      lower.contains('取消保存') ||
      lower.contains('copycancelled') ||
      lower.contains('save_to_directory') ||
      lower.contains('copypending') ||
      lower.contains('uri permission') ||
      lower.contains('persistable uri permission');
}

bool _looksLikeAuthorizationLoss(String lower) {
  return lower.contains('authorization lost') ||
      lower.contains('授权失效') ||
      lower.contains('访问授权') ||
      lower.contains('uri permission') ||
      lower.contains('permission denial') ||
      lower.contains('securityexception') ||
      lower.contains('take persistable') ||
      lower.contains('persistable uri permission');
}

bool _looksLikeDnsFailure(String lower) {
  return lower.contains('failed host lookup') ||
      lower.contains('getaddrinfo') ||
      lower.contains('no such host') ||
      lower.contains('nodename nor servname') ||
      lower.contains('wsaHOST_NOT_FOUND'.toLowerCase()) ||
      lower.contains('dns') ||
      lower.contains('域名解析');
}

bool _looksLikeTimeout(String lower) {
  return lower.contains('timeoutexception') ||
      lower.contains('timeout') ||
      lower.contains('timed out') ||
      lower.contains('超时') ||
      lower.contains('连接停滞');
}

bool _looksLikeNetwork(String lower) {
  return lower.contains('socketexception') ||
      lower.contains('connection refused') ||
      lower.contains('connection reset') ||
      lower.contains('connection closed') ||
      lower.contains('network is unreachable') ||
      lower.contains('network error') ||
      lower.contains('broken pipe') ||
      lower.contains('handshakeexception') ||
      lower.contains('tlsexception') ||
      lower.contains('网络连接') ||
      lower.contains('网络不可用') ||
      lower.contains('连接重置') ||
      lower.contains('连接被拒绝') ||
      lower.contains('连接中断');
}

bool _looksLikeCancelled(String lower) {
  return lower.contains('cancelled') ||
      lower.contains('canceled') ||
      lower.contains('取消复制') ||
      lower.contains('取消保存') ||
      lower.contains('下载已取消') ||
      lower.contains('用户取消');
}

bool _looksLikeShaMismatch(String lower) {
  return lower.contains('sha-256 校验失败') ||
      lower.contains('sha256 mismatch') ||
      lower.contains('sha mismatch') ||
      lower.contains('digest mismatch') ||
      (lower.contains('sha') && lower.contains('不一致')) ||
      (lower.contains('摘要') && lower.contains('不一致'));
}

bool _looksLikeShaVerificationFailure(String lower) {
  return lower.contains('校验文件失败') ||
      lower.contains('哈希校验失败') ||
      lower.contains('sha-256') && lower.contains('失败') ||
      lower.contains('checksum failed');
}

bool _looksLikeContentMismatch(String lower) {
  return lower.contains('contentmismatch') ||
      lower.contains('rangemismatch') ||
      lower.contains('内容不一致') ||
      lower.contains('基准源不一致') ||
      lower.contains('size mismatch') ||
      lower.contains('content mismatch') ||
      lower.contains('范围不匹配') ||
      lower.contains('响应长度') && lower.contains('错误') ||
      lower.contains('错误的响应长度') ||
      lower.contains('分片数据不完整') ||
      lower.contains('压缩响应') ||
      lower.contains('content-range mismatch');
}

bool _looksLikeInvalidUrl(String lower) {
  return lower.contains('urlparseexception') ||
      lower.contains('无法识别') && lower.contains('链接') ||
      lower.contains('无效的下载链接') ||
      lower.contains('请输入有效的下载链接') ||
      lower.contains('unsupported url');
}

bool _looksLikeNoSource(String lower) {
  return lower.contains('没有可用下载源') ||
      lower.contains('没有可用的下载源') ||
      lower.contains('no available source') ||
      lower.contains('all sources failed');
}

DownloadError _httpError(int status, DownloadErrorStage stage, String raw) {
  final (category, title, description, actions) = switch (status) {
    401 => (
      DownloadErrorCategory.unauthorized,
      '下载源要求登录或授权',
      '该链接可能需要登录、签名已失效，或不允许直接下载。可换源或在浏览器中打开原页面。',
      const [
        DownloadErrorAction.switchSource,
        DownloadErrorAction.browser,
        DownloadErrorAction.copyDiagnostics,
      ],
    ),
    403 => (
      DownloadErrorCategory.forbidden,
      '下载源拒绝访问',
      '服务器拒绝了请求，可能是链接失效、访问限制或镜像防盗链。请换源重试，或用浏览器打开。',
      const [
        DownloadErrorAction.switchSource,
        DownloadErrorAction.browser,
        DownloadErrorAction.copyDiagnostics,
      ],
    ),
    404 || 410 => (
      DownloadErrorCategory.notFound,
      '下载文件不存在',
      '文件可能已被删除、 Release 资产已更新，或当前镜像没有同步。请检查链接、换源或用浏览器确认。',
      const [
        DownloadErrorAction.switchSource,
        DownloadErrorAction.browser,
        DownloadErrorAction.copyDiagnostics,
      ],
    ),
    408 => (
      DownloadErrorCategory.timeout,
      '下载源响应超时',
      '服务器长时间没有响应。请检查网络后重试，或切换到其他可用来源。',
      const [
        DownloadErrorAction.retry,
        DownloadErrorAction.checkNetwork,
        DownloadErrorAction.switchSource,
        DownloadErrorAction.copyDiagnostics,
      ],
    ),
    416 => (
      DownloadErrorCategory.rangeNotSatisfiable,
      '断点范围已失效',
      '远端文件可能已变化，或本地断点与文件不匹配。请换源，或用浏览器重新下载；仍失败时请删除旧的未完成任务后重新添加。',
      const [
        DownloadErrorAction.switchSource,
        DownloadErrorAction.browser,
        DownloadErrorAction.copyDiagnostics,
      ],
    ),
    429 => (
      DownloadErrorCategory.rateLimited,
      '下载源请求过于频繁',
      '当前来源正在限流。程序可稍后重试；也可以换用其他来源，避免持续请求同一镜像。',
      const [
        DownloadErrorAction.switchSource,
        DownloadErrorAction.retry,
        DownloadErrorAction.copyDiagnostics,
      ],
    ),
    >= 500 => (
      DownloadErrorCategory.serverError,
      '下载源暂时不可用',
      '服务器或镜像网关出现错误。请稍后重试或换源；也可以用浏览器确认原文件是否可下载。',
      const [
        DownloadErrorAction.retry,
        DownloadErrorAction.switchSource,
        DownloadErrorAction.browser,
        DownloadErrorAction.copyDiagnostics,
      ],
    ),
    _ => (
      DownloadErrorCategory.http,
      '下载源返回 HTTP $status',
      '服务器未接受本次下载请求。可换源、稍后重试，或在浏览器中打开原地址确认。',
      const [
        DownloadErrorAction.switchSource,
        DownloadErrorAction.browser,
        DownloadErrorAction.copyDiagnostics,
      ],
    ),
  };
  return _build(
    stage: stage == DownloadErrorStage.probe
        ? DownloadErrorStage.probe
        : DownloadErrorStage.http,
    category: category,
    title: title,
    description: description,
    status: status,
    raw: raw,
    actions: actions,
  );
}

(String, String, List<DownloadErrorAction>) _httpKindCopy(
  DownloadErrorCategory category,
) {
  const diagnostics = DownloadErrorAction.copyDiagnostics;
  const switchSource = DownloadErrorAction.switchSource;
  const browser = DownloadErrorAction.browser;
  const retry = DownloadErrorAction.retry;
  return switch (category) {
    DownloadErrorCategory.unauthorized => (
      '下载源要求登录或授权',
      '该链接可能需要登录、签名已失效，或不允许直接下载。可换源或在浏览器中打开原页面。',
      const [switchSource, browser, diagnostics],
    ),
    DownloadErrorCategory.forbidden => (
      '下载源拒绝访问',
      '服务器拒绝了请求，可能是链接失效、访问限制或镜像防盗链。请换源重试，或用浏览器打开。',
      const [switchSource, browser, diagnostics],
    ),
    DownloadErrorCategory.notFound => (
      '下载文件不存在',
      '文件可能已被删除、Release 资产已更新，或当前镜像没有同步。请检查链接、换源或用浏览器确认。',
      const [switchSource, browser, diagnostics],
    ),
    DownloadErrorCategory.rateLimited => (
      '下载源请求过于频繁',
      '当前来源正在限流。程序可稍后重试；也可以换用其他来源，避免持续请求同一镜像。',
      const [switchSource, retry, diagnostics],
    ),
    DownloadErrorCategory.rangeNotSatisfiable => (
      '断点范围已失效',
      '远端文件可能已变化，或本地断点与文件不匹配。请换源，或用浏览器重新下载；仍失败时请删除旧的未完成任务后重新添加。',
      const [switchSource, browser, diagnostics],
    ),
    DownloadErrorCategory.serverError => (
      '下载源暂时不可用',
      '服务器或镜像网关出现错误。请稍后重试或换源；也可以用浏览器确认原文件是否可下载。',
      const [retry, switchSource, browser, diagnostics],
    ),
    _ => (
      '下载源响应异常',
      '服务器未接受本次下载请求。可换源、稍后重试，或在浏览器中打开原地址确认。',
      const [switchSource, browser, diagnostics],
    ),
  };
}

DownloadError _categoryError(
  DownloadErrorCategory category, {
  required DownloadErrorStage stage,
  required int? status,
  required String raw,
}) {
  final (title, description, actions) = switch (category) {
    DownloadErrorCategory.dns => (
      '无法解析下载域名',
      '域名解析失败，可能是网络、DNS 或代理设置异常。请检查网络后重试，或换用其他来源。',
      const [
        DownloadErrorAction.checkNetwork,
        DownloadErrorAction.retry,
        DownloadErrorAction.switchSource,
        DownloadErrorAction.copyDiagnostics,
      ],
    ),
    DownloadErrorCategory.network => (
      '网络连接失败',
      '连接被中断或无法到达下载服务器。请检查网络、代理或 VPN 后重试，也可以切换来源。',
      const [
        DownloadErrorAction.checkNetwork,
        DownloadErrorAction.retry,
        DownloadErrorAction.switchSource,
        DownloadErrorAction.copyDiagnostics,
      ],
    ),
    DownloadErrorCategory.timeout => (
      '连接或读取超时',
      '下载源响应过慢或连接已停滞。请检查网络、稍后重试，或切换到更快的来源。',
      const [
        DownloadErrorAction.retry,
        DownloadErrorAction.checkNetwork,
        DownloadErrorAction.switchSource,
        DownloadErrorAction.copyDiagnostics,
      ],
    ),
    DownloadErrorCategory.unauthorized ||
    DownloadErrorCategory.forbidden ||
    DownloadErrorCategory.notFound ||
    DownloadErrorCategory.rateLimited ||
    DownloadErrorCategory.rangeNotSatisfiable ||
    DownloadErrorCategory.serverError ||
    DownloadErrorCategory.http => _httpKindCopy(category),
    DownloadErrorCategory.contentMismatch => (
      '下载内容不一致',
      '不同来源的文件大小、分片范围或首段内容不一致，可疑数据未被采用。请换源重试，避免拼接出损坏文件。',
      const [
        DownloadErrorAction.switchSource,
        DownloadErrorAction.retry,
        DownloadErrorAction.browser,
        DownloadErrorAction.copyDiagnostics,
      ],
    ),
    DownloadErrorCategory.cancelled => (
      '下载已取消',
      '任务已按你的操作停止；已确认落盘的断点可在支持时继续使用。',
      const [DownloadErrorAction.retry, DownloadErrorAction.dismiss],
    ),
    DownloadErrorCategory.noSource => (
      '没有可用下载源',
      '当前链接没有通过探测的可用来源。请检查链接和网络，或恢复被禁用的镜像后换源重试。',
      const [
        DownloadErrorAction.switchSource,
        DownloadErrorAction.retry,
        DownloadErrorAction.browser,
        DownloadErrorAction.copyDiagnostics,
      ],
    ),
    DownloadErrorCategory.unknown => (
      '下载未完成',
      '发生了未预期的错误。可以重试；若持续失败，请复制脱敏诊断信息以便排查。',
      const [DownloadErrorAction.retry, DownloadErrorAction.copyDiagnostics],
    ),
    _ => (
      '下载未完成',
      '当前来源或连接出现异常。请重试或切换来源；持续失败时可复制诊断信息。',
      const [
        DownloadErrorAction.retry,
        DownloadErrorAction.switchSource,
        DownloadErrorAction.copyDiagnostics,
      ],
    ),
  };
  return _build(
    stage: _stageForCategory(category, stage),
    category: category,
    title: title,
    description: description,
    status: status,
    raw: raw,
    actions: actions,
  );
}

DownloadError _storageError(
  StorageIssue issue, {
  required DownloadErrorStage stage,
  required int? status,
  required String raw,
  required bool saveContext,
  StorageCheck? storageCheck,
}) {
  final category = switch (issue) {
    StorageIssue.insufficientSpace => DownloadErrorCategory.insufficientSpace,
    StorageIssue.permissionDenied => DownloadErrorCategory.permissionDenied,
    StorageIssue.readOnly => DownloadErrorCategory.readOnly,
    StorageIssue.fileLocked => DownloadErrorCategory.fileLocked,
    StorageIssue.authorizationLost => DownloadErrorCategory.authorizationLost,
    StorageIssue.fileTooLarge => DownloadErrorCategory.fileTooLarge,
    StorageIssue.unavailable => DownloadErrorCategory.storageUnavailable,
  };
  final (title, description, actions) = switch (issue) {
    StorageIssue.insufficientSpace => (
      '保存空间不足',
      storageCheck?.userMessage.isNotEmpty == true
          ? storageCheck!.userMessage
          : (saveContext
                ? '复制到所选文件夹时空间不足。已下载的临时文件仍保留，请清理空间后仅重试保存，或选择其他目录。'
                : '本地磁盘空间不足，下载已停止。请清理空间或选择其他保存目录，无需把它当作镜像故障。'),
      [
        if (saveContext)
          DownloadErrorAction.retrySave
        else
          DownloadErrorAction.retry,
        DownloadErrorAction.chooseDirectory,
        DownloadErrorAction.copyDiagnostics,
      ],
    ),
    StorageIssue.permissionDenied => (
      saveContext ? '没有写入所选文件夹的权限' : '没有保存目录的写入权限',
      saveContext
          ? '无法写入 Android 所选文件夹，但已下载文件仍保留。请重新授权、另选目录，然后仅重试保存。'
          : '请选择可写的保存目录或检查文件夹权限；这不是下载镜像失败。',
      [
        if (saveContext) ...[
          DownloadErrorAction.reauthorize,
          DownloadErrorAction.retrySave,
        ] else
          DownloadErrorAction.retry,
        DownloadErrorAction.chooseDirectory,
        DownloadErrorAction.copyDiagnostics,
      ],
    ),
    StorageIssue.readOnly => (
      '保存位置为只读',
      '当前磁盘或文件夹禁止写入。请解除写保护或更换保存目录后重试。',
      [
        DownloadErrorAction.chooseDirectory,
        if (saveContext)
          DownloadErrorAction.retrySave
        else
          DownloadErrorAction.retry,
        DownloadErrorAction.copyDiagnostics,
      ],
    ),
    StorageIssue.fileLocked => (
      '文件被其他程序占用',
      '请关闭正在使用目标文件的程序，再重试；也可以更换保存目录。已下载的有效断点会尽量保留。',
      [
        if (saveContext)
          DownloadErrorAction.retrySave
        else
          DownloadErrorAction.retry,
        DownloadErrorAction.chooseDirectory,
        DownloadErrorAction.openFolder,
        DownloadErrorAction.copyDiagnostics,
      ],
    ),
    StorageIssue.authorizationLost => (
      '文件夹访问授权已失效',
      '系统已不再允许写入原所选文件夹。请重新授权或另选目录；下载完成的临时文件仍可仅重试保存。',
      [
        DownloadErrorAction.reauthorize,
        DownloadErrorAction.chooseDirectory,
        if (saveContext) DownloadErrorAction.retrySave,
        DownloadErrorAction.copyDiagnostics,
      ],
    ),
    StorageIssue.fileTooLarge => (
      '文件超过当前磁盘支持范围',
      '当前文件系统无法保存这个大小的文件。请更换为支持大文件的磁盘或目录。',
      const [
        DownloadErrorAction.chooseDirectory,
        DownloadErrorAction.copyDiagnostics,
      ],
    ),
    StorageIssue.unavailable => (
      '保存位置不可用',
      '请检查磁盘是否已连接、目录是否被移动或删除，以及文件夹授权是否有效。',
      [
        DownloadErrorAction.chooseDirectory,
        if (saveContext)
          DownloadErrorAction.retrySave
        else
          DownloadErrorAction.retry,
        DownloadErrorAction.openFolder,
        DownloadErrorAction.copyDiagnostics,
      ],
    ),
  };
  return _build(
    stage: saveContext ? DownloadErrorStage.saf : DownloadErrorStage.storage,
    category: category,
    title: title,
    description: description,
    status: status,
    raw: raw,
    actions: actions,
  );
}

DownloadError _build({
  required DownloadErrorStage stage,
  required DownloadErrorCategory category,
  String? title,
  String? description,
  required int? status,
  required String raw,
  required List<DownloadErrorAction> actions,
}) {
  final (fallbackTitle, fallbackDescription) = _fallbackCopy(category, stage);
  var details = _sanitizeTechnicalDetails(raw);
  if (status != null && !details.contains('$status')) {
    details = 'HTTP $status\n$details';
    if (details.length > maxTechnicalDetailsLength) {
      details = details.substring(0, maxTechnicalDetailsLength);
    }
  }
  return DownloadError(
    stage: stage,
    category: category,
    title: title ?? fallbackTitle,
    description: description ?? fallbackDescription,
    httpStatus: status,
    technicalDetails: details.isEmpty ? null : details,
    actions: List.unmodifiable(actions.toSet()),
  );
}

(String, String) _fallbackCopy(
  DownloadErrorCategory category,
  DownloadErrorStage stage,
) {
  return switch (category) {
    DownloadErrorCategory.shaMismatch => (
      'SHA-256 校验不匹配',
      '下载文件与预期摘要不一致，可能被篡改、损坏或来自不同版本。请换源重新下载，不要将该文件作为可信结果。',
    ),
    DownloadErrorCategory.cancelled when stage == DownloadErrorStage.saf => (
      '已取消保存到所选文件夹',
      '下载完成的临时文件仍保留。你可以稍后仅重试保存，或重新选择目录。',
    ),
    DownloadErrorCategory.cancelled => ('任务已取消', '操作已停止；支持断点续传的任务可稍后继续。'),
    DownloadErrorCategory.storageUnavailable
        when stage == DownloadErrorStage.saf =>
      ('待保存的临时文件不可用', '下载完成的内部临时文件已不存在，无法仅复制到所选文件夹。请重新下载，或换一个来源重试。'),
    DownloadErrorCategory.copyFailed => (
      '保存到所选文件夹失败',
      '下载已完成，但复制到所选文件夹时失败，临时文件已保留。请仅重试保存、重新授权或更换目录，无需重新下载。',
    ),
    DownloadErrorCategory.launchFailed => (
      '无法打开文件或文件夹',
      '文件可能已被移动、删除，或当前设备没有可打开它的应用。请检查文件是否仍存在，或打开所在文件夹手动处理。',
    ),
    DownloadErrorCategory.verificationFailed => (
      '文件校验未完成',
      '读取或计算校验值时发生错误。请重新创建下载任务；若文件已被移动或删除，请打开所在文件夹确认。',
    ),
    _ => ('下载未完成', '发生错误，请根据技术详情或重试后结果进一步处理。'),
  };
}

DownloadErrorStage _stageForCategory(
  DownloadErrorCategory category,
  DownloadErrorStage requested,
) {
  if (category == DownloadErrorCategory.contentMismatch) {
    return requested == DownloadErrorStage.probe
        ? DownloadErrorStage.probe
        : DownloadErrorStage.http;
  }
  if (category == DownloadErrorCategory.unauthorized ||
      category == DownloadErrorCategory.forbidden ||
      category == DownloadErrorCategory.notFound ||
      category == DownloadErrorCategory.rateLimited ||
      category == DownloadErrorCategory.rangeNotSatisfiable ||
      category == DownloadErrorCategory.serverError ||
      category == DownloadErrorCategory.http) {
    return requested == DownloadErrorStage.probe
        ? DownloadErrorStage.probe
        : DownloadErrorStage.http;
  }
  if (category == DownloadErrorCategory.shaMismatch ||
      category == DownloadErrorCategory.verificationFailed) {
    return DownloadErrorStage.hash;
  }
  if (category == DownloadErrorCategory.cancelled &&
      requested == DownloadErrorStage.saf) {
    return DownloadErrorStage.saf;
  }
  return requested == DownloadErrorStage.unknown
      ? DownloadErrorStage.network
      : requested;
}

String _sanitizeTechnicalDetails(String raw) {
  var text = raw.trim();
  if (text.isEmpty) return '';

  // URL 只保留 scheme、host 和 path；查询串与 fragment 可能包含签名、
  // 邮箱、临时凭证或其他隐私参数，诊断定位并不需要它们。
  text = text.replaceAllMapped(_urlPattern, (match) {
    var url = match.group(0)!;
    final queryIndex = url.indexOf('?');
    final fragmentIndex = url.indexOf('#');
    var end = url.length;
    if (queryIndex >= 0) end = queryIndex;
    if (fragmentIndex >= 0 && fragmentIndex < end) end = fragmentIndex;
    url = url.substring(0, end);
    return url.replaceAllMapped(_userInfoPattern, (userInfoMatch) {
      return userInfoMatch.group(1)!;
    });
  });

  // 再处理整行请求头，避免 Cookie 中多个键值只清理第一个。
  text = text.replaceAllMapped(_authorizationLinePattern, (match) {
    return '${match.group(1)}: [已隐藏]';
  });
  text = text.replaceAllMapped(_cookieLinePattern, (match) {
    return '${match.group(1)}: [已隐藏]';
  });
  text = text.replaceAllMapped(_bearerPattern, (match) {
    return '${match.group(1)} [已隐藏]';
  });
  text = text.replaceAllMapped(_userInfoPattern, (match) {
    return match.group(1)!;
  });
  text = text.replaceAllMapped(_keyValuePattern, (match) {
    final key = match.group(2)!;
    if (!_isSensitiveKey(key)) return match.group(0)!;
    return '${match.group(1)}$key${match.group(3)}[已隐藏]';
  });

  // 本地路径也可能包含系统账号名；只保留后续目录结构用于定位问题。
  text = text.replaceAllMapped(_windowsHomePattern, (match) {
    final path = match.group(0)!;
    return '${path.substring(0, 3)}\\Users\\[用户]';
  });
  text = text.replaceAllMapped(_unixHomePattern, (match) {
    final prefix = match.group(0)!.startsWith('/home/') ? '/home' : '/Users';
    return '$prefix/[用户]';
  });

  // 压缩多余空白，但保留可能的多行结构和 HTTP 状态。
  text = text.replaceAll(RegExp(r'[ \t]+'), ' ').trim();
  if (text.length > maxTechnicalDetailsLength) {
    const suffix = '…(已截断)';
    text =
        text.substring(0, maxTechnicalDetailsLength - suffix.length) + suffix;
  }
  return text;
}

bool _isSensitiveKey(String key) {
  final normalized = key.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '');
  if (normalized.isEmpty) return false;
  const exact = {
    'auth',
    'cookie',
    'credentials',
    'credential',
    'key',
    'passwd',
    'password',
    'secret',
    'session',
    'sig',
    'signature',
    'token',
  };
  return exact.contains(normalized) ||
      normalized.contains('token') ||
      normalized.contains('cookie') ||
      normalized.contains('authorization') ||
      normalized.contains('signature') ||
      normalized.contains('secret') ||
      normalized.contains('password') ||
      normalized.contains('credential') ||
      normalized.contains('session') ||
      normalized.endsWith('auth') ||
      normalized.endsWith('apikey') ||
      normalized.endsWith('accesskey') ||
      normalized.endsWith('privatekey');
}
