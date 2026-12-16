import 'dart:convert';
import 'dart:io';

/// 任务在持久化日志中的阶段。
enum DownloadTaskStatus {
  queued,
  preparing,
  downloading,
  paused,
  failed,
  completed,
  copyPending,
  cancelled,
}

/// 启动校验后的处置类别。具体网络、空间和授权策略由调用方继续执行。
enum TaskRecoveryKind {
  completed,
  cancelled,
  needsRestart,
  needsUserAction,
  retrySaveOnly,
  paused,
  failed,
  waiting,
  needsResume,
}

/// 独立于下载器和历史记录的任务快照。
///
/// [parsedJson] 可保存 `ParsedUrl.toJson()` 或 `ProbeReport.toJson()` 的结果；
/// 本类不依赖解析模型，避免为了持久化而改动 models.dart。
class DownloadTaskRecord {
  final String taskId;
  final String url;
  final String filename;
  final String destPath;
  final String? savedUri;
  final String? folderUri;
  final int totalBytes;
  final int downloadedBytes;
  final DownloadTaskStatus status;
  final int queueIndex;
  final DateTime createdAt;
  final DateTime updatedAt;
  final String? errorCategory;
  final String? errorStage;
  final String? error;
  final bool allowMetered;
  final Map<String, dynamic>? parsedJson;

  DownloadTaskRecord({
    required this.taskId,
    required this.url,
    required this.filename,
    required this.destPath,
    this.savedUri,
    this.folderUri,
    this.totalBytes = 0,
    this.downloadedBytes = 0,
    this.status = DownloadTaskStatus.queued,
    this.queueIndex = 0,
    DateTime? createdAt,
    DateTime? updatedAt,
    this.errorCategory,
    this.errorStage,
    this.error,
    this.allowMetered = false,
    this.parsedJson,
  }) : createdAt = createdAt ?? DateTime.fromMillisecondsSinceEpoch(0),
       updatedAt =
           updatedAt ?? createdAt ?? DateTime.fromMillisecondsSinceEpoch(0);

  static const Object _unset = Object();

  DownloadTaskRecord copyWith({
    String? taskId,
    String? url,
    String? filename,
    String? destPath,
    Object? savedUri = _unset,
    Object? folderUri = _unset,
    int? totalBytes,
    int? downloadedBytes,
    DownloadTaskStatus? status,
    int? queueIndex,
    DateTime? createdAt,
    DateTime? updatedAt,
    Object? errorCategory = _unset,
    Object? errorStage = _unset,
    Object? error = _unset,
    bool? allowMetered,
    Object? parsedJson = _unset,
  }) {
    return DownloadTaskRecord(
      taskId: taskId ?? this.taskId,
      url: url ?? this.url,
      filename: filename ?? this.filename,
      destPath: destPath ?? this.destPath,
      savedUri: identical(savedUri, _unset)
          ? this.savedUri
          : savedUri as String?,
      folderUri: identical(folderUri, _unset)
          ? this.folderUri
          : folderUri as String?,
      totalBytes: totalBytes ?? this.totalBytes,
      downloadedBytes: downloadedBytes ?? this.downloadedBytes,
      status: status ?? this.status,
      queueIndex: queueIndex ?? this.queueIndex,
      createdAt: createdAt ?? this.createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
      errorCategory: identical(errorCategory, _unset)
          ? this.errorCategory
          : errorCategory as String?,
      errorStage: identical(errorStage, _unset)
          ? this.errorStage
          : errorStage as String?,
      error: identical(error, _unset) ? this.error : error as String?,
      allowMetered: allowMetered ?? this.allowMetered,
      parsedJson: identical(parsedJson, _unset)
          ? this.parsedJson
          : _jsonMap(parsedJson),
    );
  }

  Map<String, dynamic> toJson() => {
    'taskId': taskId,
    'url': url,
    'filename': filename,
    'destPath': destPath,
    'savedUri': savedUri,
    'folderUri': folderUri,
    'totalBytes': totalBytes,
    'downloadedBytes': downloadedBytes,
    'status': status.name,
    'queueIndex': queueIndex,
    'createdAt': createdAt.toIso8601String(),
    'updatedAt': updatedAt.toIso8601String(),
    'errorCategory': errorCategory,
    'errorStage': errorStage,
    'error': error,
    'allowMetered': allowMetered,
    'parsedJson': parsedJson,
  };

  factory DownloadTaskRecord.fromJson(Map<String, dynamic> json) {
    final createdAt =
        _date(json['createdAt']) ??
        _date(json['updatedAt']) ??
        DateTime.fromMillisecondsSinceEpoch(0);
    return DownloadTaskRecord(
      taskId: _string(json['taskId'] ?? json['id']),
      url: _string(json['url']),
      filename: _string(json['filename'], 'download.bin'),
      destPath: _string(json['destPath']),
      savedUri: _nullableString(json['savedUri']),
      folderUri: _nullableString(json['folderUri']),
      totalBytes: _int(json['totalBytes'] ?? json['total']),
      downloadedBytes: _int(json['downloadedBytes'] ?? json['downloaded']),
      status: _status(json['status']),
      queueIndex: _int(json['queueIndex']),
      createdAt: createdAt,
      updatedAt: _date(json['updatedAt']) ?? createdAt,
      errorCategory: _nullableString(json['errorCategory']),
      errorStage: _nullableString(json['errorStage']),
      error: _nullableString(json['error']),
      allowMetered: _bool(json['allowMetered']),
      parsedJson: _jsonMap(json['parsedJson'] ?? json['parsed']),
    );
  }

  /// 不执行文件 IO 的恢复分类。[fileExists] 由启动校验传入；
  /// [directoryAuthorized] 同时表示桌面目录可写或 SAF 授权仍有效。
  TaskRecoveryKind classifyRecovery({
    bool fileExists = true,
    bool directoryAuthorized = true,
  }) {
    if (status == DownloadTaskStatus.completed) {
      return TaskRecoveryKind.completed;
    }
    if (status == DownloadTaskStatus.cancelled) {
      return TaskRecoveryKind.cancelled;
    }
    if (destPath.trim().isEmpty ||
        !directoryAuthorized ||
        const {
          'authorizationLost',
          'permission',
          'permissionDenied',
          'readOnly',
          'insufficientSpace',
          'diskFull',
          'fileLocked',
          'fileTooLarge',
        }.contains(errorCategory)) {
      return TaskRecoveryKind.needsUserAction;
    }
    if (!fileExists && downloadedBytes > 0) {
      return TaskRecoveryKind.needsRestart;
    }
    if (const {
      'rangeMismatch',
      'rangeNotSatisfiable',
      'remoteChanged',
      'versionChanged',
      'etagChanged',
    }.contains(errorCategory)) {
      return TaskRecoveryKind.needsRestart;
    }
    return switch (status) {
      DownloadTaskStatus.completed => TaskRecoveryKind.completed,
      DownloadTaskStatus.cancelled => TaskRecoveryKind.cancelled,
      DownloadTaskStatus.copyPending => TaskRecoveryKind.retrySaveOnly,
      DownloadTaskStatus.paused => TaskRecoveryKind.paused,
      DownloadTaskStatus.failed => TaskRecoveryKind.failed,
      DownloadTaskStatus.queued => TaskRecoveryKind.waiting,
      DownloadTaskStatus.preparing ||
      DownloadTaskStatus.downloading => TaskRecoveryKind.needsResume,
    };
  }
}

TaskRecoveryKind classifyTaskRecovery(
  DownloadTaskRecord task, {
  bool fileExists = true,
  bool directoryAuthorized = true,
}) => task.classifyRecovery(
  fileExists: fileExists,
  directoryAuthorized: directoryAuthorized,
);

/// JSON 文件任务日志。损坏文件会改名为固定的 `.bak`，因此最多保留一份。
class TaskJournalStore {
  static const int schemaVersion = 1;
  static const String defaultFileName = 'task_journal.json';

  final File _file;
  final List<DownloadTaskRecord> _tasks = [];
  Future<void> _writeQueue = Future<void>.value();

  /// 可传入日志路径或 [File]；命名构造函数用于明确指定路径。
  TaskJournalStore(Object pathOrFile)
    : _file = pathOrFile is File ? pathOrFile : File(pathOrFile as String);

  TaskJournalStore.path(String path) : this(File(path));

  TaskJournalStore.fromFile(File file) : this(file);

  File get file => _file;

  String get backupPath => '${_file.path}.bak';

  String get temporaryPath => '${_file.path}.tmp';

  /// 当前按 queueIndex、createdAt 稳定排序的只读快照。
  List<DownloadTaskRecord> get tasks => List.unmodifiable(_tasks);

  /// 读取日志并替换内存列表。文件不存在返回空列表；JSON 损坏不抛出。
  Future<List<DownloadTaskRecord>> load() async {
    await _writeQueue;
    if (!await _file.exists()) {
      _tasks.clear();
      return tasks;
    }

    Object? decoded;
    try {
      decoded = jsonDecode(await _file.readAsString());
    } catch (_) {
      await _preserveCorruptFile();
      _tasks.clear();
      return tasks;
    }

    final rawTasks = _rawTaskList(decoded);
    if (rawTasks == null) {
      await _preserveCorruptFile();
      _tasks.clear();
      return tasks;
    }

    final loaded = <DownloadTaskRecord>[];
    for (final raw in rawTasks) {
      if (raw is! Map) continue;
      final json = Map<String, dynamic>.from(raw);
      if (_string(json['taskId'] ?? json['id']).isEmpty) continue;
      try {
        loaded.add(DownloadTaskRecord.fromJson(json));
      } catch (_) {
        // 单条异常不应让整个恢复中心不可用；其余记录仍可恢复。
      }
    }
    if (loaded.isEmpty && rawTasks.isNotEmpty) {
      await _preserveCorruptFile();
      _tasks.clear();
      return tasks;
    }
    _replaceTasks(loaded);
    return tasks;
  }

  /// 全量替换并立即持久化；重复 taskId 只保留最后一条。
  Future<void> saveAll(Iterable<DownloadTaskRecord> records) async {
    _replaceTasks(records);
    await save();
  }

  /// 新增或按 taskId 替换，不会产生重复任务。
  /// [persist] 为 false 时只更新内存，可稍后调用 [save] 批量落盘。
  Future<void> upsert(DownloadTaskRecord record, {bool persist = true}) async {
    final index = _tasks.indexWhere((task) => task.taskId == record.taskId);
    if (index < 0) {
      _tasks.add(record);
    } else {
      _tasks[index] = record;
    }
    _sortInPlace();
    if (persist) await save();
  }

  Future<void> remove(String taskId) async {
    final before = _tasks.length;
    _tasks.removeWhere((task) => task.taskId == taskId);
    if (_tasks.length == before) return;
    await save();
  }

  /// 按 [orderedTaskIds] 重排队列；未列出的现有任务按原顺序追加。
  Future<void> reorder(Iterable<String> orderedTaskIds) async {
    final byId = {for (final task in _tasks) task.taskId: task};
    final seen = <String>{};
    final ordered = <DownloadTaskRecord>[];
    for (final id in orderedTaskIds) {
      final task = byId[id];
      if (task != null && seen.add(id)) ordered.add(task);
    }
    for (final task in _tasks) {
      if (seen.add(task.taskId)) ordered.add(task);
    }
    _tasks
      ..clear()
      ..addAll([
        for (var i = 0; i < ordered.length; i++)
          ordered[i].copyWith(queueIndex: i),
      ]);
    await save();
  }

  /// 将当前内存快照原子写入同目录临时文件，flush 后再替换目标。
  Future<void> save() {
    final payload = jsonEncode({
      'schemaVersion': schemaVersion,
      'tasks': [for (final task in _tasks) task.toJson()],
    });
    final write = _writeQueue.then((_) => _writeAtomically(payload));
    // 单次失败不应永久阻塞后续更新；错误仍返回给本次调用方。
    _writeQueue = write.catchError((_) {});
    return write;
  }

  void _replaceTasks(Iterable<DownloadTaskRecord> records) {
    final byId = <String, int>{};
    final normalized = <DownloadTaskRecord>[];
    for (final record in records) {
      final index = byId[record.taskId];
      if (index == null) {
        byId[record.taskId] = normalized.length;
        normalized.add(record);
      } else {
        normalized[index] = record;
      }
    }
    _tasks
      ..clear()
      ..addAll(normalized);
    _sortInPlace();
  }

  void _sortInPlace() {
    // Decorated index makes the sort stable even when queueIndex/createdAt tie.
    final indexed = _tasks.indexed.toList();
    indexed.sort((a, b) {
      final left = a.$2;
      final right = b.$2;
      final byQueue = left.queueIndex.compareTo(right.queueIndex);
      if (byQueue != 0) return byQueue;
      final byCreated = left.createdAt.compareTo(right.createdAt);
      if (byCreated != 0) return byCreated;
      return a.$1.compareTo(b.$1);
    });
    _tasks
      ..clear()
      ..addAll([for (final entry in indexed) entry.$2]);
  }

  List<dynamic>? _rawTaskList(Object? decoded) {
    if (decoded is List) return decoded;
    if (decoded is Map && decoded['tasks'] is List) {
      return decoded['tasks'] as List;
    }
    return null;
  }

  Future<void> _preserveCorruptFile() async {
    final backup = File(backupPath);
    try {
      if (await backup.exists()) await backup.delete();
      await _file.rename(backupPath);
    } catch (_) {
      // 改名失败时尽量复制一份；诊断备份失败不能阻止应用启动。
      try {
        await _file.copy(backupPath);
      } catch (_) {}
    }
  }

  Future<void> _writeAtomically(String payload) async {
    await _file.parent.create(recursive: true);
    final temporary = File(temporaryPath);
    try {
      await temporary.writeAsString(payload, flush: true);
      try {
        await temporary.rename(_file.path);
      } on FileSystemException {
        // Windows 不保证 rename 覆盖已存在文件：先把旧目标移到唯一 .bak，
        // 再替换；第二步失败时恢复旧目标，避免日志直接丢失。
        await _renameUsingBackup(temporary);
      }
    } finally {
      try {
        if (await temporary.exists()) await temporary.delete();
      } catch (_) {}
    }
  }

  Future<void> _renameUsingBackup(File temporary) async {
    final target = File(_file.path);
    final backup = File(backupPath);
    final hadTarget = await target.exists();
    if (hadTarget) {
      try {
        if (await backup.exists()) await backup.delete();
        await target.rename(backupPath);
      } catch (_) {
        // 若只是无法维护备份，仍可尝试系统直接替换；最终错误向上报告。
      }
    }
    try {
      await temporary.rename(_file.path);
    } catch (_) {
      if (hadTarget && !await target.exists()) {
        try {
          await backup.rename(_file.path);
        } catch (_) {}
      }
      rethrow;
    }
  }
}

String _string(Object? value, [String fallback = '']) =>
    value is String ? value : fallback;

String? _nullableString(Object? value) => value is String ? value : null;

int _int(Object? value) => value is num
    ? value.toInt()
    : value is String
    ? int.tryParse(value) ?? 0
    : 0;

bool _bool(Object? value) =>
    value == true || value == 1 || value?.toString() == 'true';

DateTime? _date(Object? value) =>
    value is String ? DateTime.tryParse(value) : null;

Map<String, dynamic>? _jsonMap(Object? value) {
  if (value is! Map) return null;
  return value.map((key, item) => MapEntry(key.toString(), item));
}

DownloadTaskStatus _status(Object? value) {
  if (value == null) return DownloadTaskStatus.queued;
  return DownloadTaskStatus.values.firstWhere(
    (status) => status.name == value.toString(),
    orElse: () => DownloadTaskStatus.failed,
  );
}
