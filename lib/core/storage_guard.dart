import 'dart:ffi';
import 'dart:io';

import 'package:flutter/services.dart';

/// 本地存储失败的统一类别，避免把磁盘满、只读和权限问题误报为镜像失败。
enum StorageIssue {
  insufficientSpace,
  permissionDenied,
  readOnly,
  fileLocked,
  authorizationLost,
  fileTooLarge,
  unavailable,
}

class StorageCheck {
  final StorageIssue? issue;
  final int requiredBytes;
  final int? availableBytes;
  final String? path;

  const StorageCheck({
    this.issue,
    this.requiredBytes = 0,
    this.availableBytes,
    this.path,
  });

  bool get ok => issue == null;

  int get missingBytes {
    if (issue != StorageIssue.insufficientSpace) return 0;
    final available = availableBytes ?? 0;
    return (requiredBytes - available).clamp(0, requiredBytes);
  }

  String get userMessage {
    switch (issue) {
      case StorageIssue.insufficientSpace:
        return '存储空间不足：需要约 ${formatStorageBytes(requiredBytes)}，'
            '当前可用 ${formatStorageBytes(availableBytes ?? 0)}，'
            '还差 ${formatStorageBytes(missingBytes)}。';
      case StorageIssue.permissionDenied:
        return '没有写入权限，请重新选择可写的保存文件夹。';
      case StorageIssue.readOnly:
        return '保存位置是只读磁盘，请更换文件夹或检查磁盘写保护。';
      case StorageIssue.fileLocked:
        return '文件正被其他程序占用，请关闭该文件后重试。';
      case StorageIssue.authorizationLost:
        return '所选文件夹的访问授权已失效，请重新选择保存位置。';
      case StorageIssue.fileTooLarge:
        return '当前文件系统无法保存这么大的文件，请更换支持大文件的磁盘。';
      case StorageIssue.unavailable:
        return '保存位置当前不可用，请检查磁盘、移动存储或文件夹授权。';
      case null:
        return '';
    }
  }
}

String formatStorageBytes(int bytes) {
  if (bytes <= 0) return '0 B';
  const units = ['B', 'KB', 'MB', 'GB', 'TB'];
  var value = bytes.toDouble();
  var unit = 0;
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit++;
  }
  final digits = value >= 100 || unit == 0 ? 0 : 1;
  return '${value.toStringAsFixed(digits)} ${units[unit]}';
}

typedef AvailableSpaceQuery = Future<int?> Function(String path);

/// 空间预检的纯决策逻辑。平台层只负责取得可用字节和能力信息。
class StorageGuard {
  /// Android 可由原生侧实现该通道；未实现时返回 null，绝不阻断下载。
  static const MethodChannel _androidStorageChannel = MethodChannel(
    'app.inkfetch/native',
  );

  const StorageGuard();

  StorageCheck evaluateSpace({
    required int requiredBytes,
    required int? availableBytes,
    String? path,
    int safetyMarginBytes = 8 * 1024 * 1024,
  }) {
    if (requiredBytes <= 0 || availableBytes == null) {
      // 查询失败不应误阻下载；真正写入错误仍会被分类并停止。
      return StorageCheck(requiredBytes: requiredBytes, path: path);
    }
    final needed = requiredBytes + safetyMarginBytes;
    if (availableBytes < needed) {
      return StorageCheck(
        issue: StorageIssue.insufficientSpace,
        requiredBytes: needed,
        availableBytes: availableBytes,
        path: path,
      );
    }
    return StorageCheck(
      requiredBytes: needed,
      availableBytes: availableBytes,
      path: path,
    );
  }

  /// 在发起任何下载请求前检查目标文件所在目录。
  ///
  /// [query] 仅用于测试或平台注入。SAF content URI 不是本地目录，调用方
  /// 不应把它传到这里；此方法检查的是应用内部临时文件所在文件系统。
  Future<StorageCheck> preflightDownload({
    required String destinationPath,
    required int requiredBytes,
    int safetyMarginBytes = 8 * 1024 * 1024,
    AvailableSpaceQuery? query,
  }) async {
    final directory = File(destinationPath).parent.path;
    int? available;
    try {
      available = query == null
          ? await queryAvailableSpace(directory)
          : await query(directory);
    } catch (_) {
      available = null;
    }
    return evaluateSpace(
      requiredBytes: requiredBytes,
      availableBytes: available,
      path: directory,
      safetyMarginBytes: safetyMarginBytes,
    );
  }

  /// 查询 [directory] 所在文件系统当前用户可用的字节数。
  ///
  /// Windows 直接调用 kernel32；Android 优先使用现有原生通道的 StatFs
  /// 实现（若已接入），通道不存在时安全返回 null。其他平台暂不猜测。
  Future<int?> queryAvailableSpace(String directory) async {
    if (Platform.isWindows) return _windowsAvailableBytes(directory);
    if (Platform.isAndroid) {
      try {
        final value = await _androidStorageChannel
            .invokeMethod<Object?>('getAvailableSpace', {'path': directory})
            .timeout(const Duration(seconds: 2));
        if (value is num && value >= 0) return value.toInt();
      } catch (_) {
        // MissingPluginException / 超时都按“无法查询”处理。
      }
    }
    return null;
  }

  StorageIssue? classifyFileSystemError(
    Object error, {
    int? osError,
    String? message,
  }) {
    final text = '${error.toString()} ${message ?? ''}'.toLowerCase();
    final code = osError;
    // Windows: ERROR_DISK_FULL=112, ERROR_HANDLE_DISK_FULL=39,
    // ERROR_ACCESS_DENIED=5, ERROR_SHARING_VIOLATION=32,
    // ERROR_LOCK_VIOLATION=33, ERROR_WRITE_PROTECT=19.
    if (code == 112 ||
        code == 39 ||
        text.contains('no space left') ||
        text.contains('enospc') ||
        text.contains('disk full')) {
      return StorageIssue.insufficientSpace;
    }
    if (code == 19 || text.contains('read-only') || text.contains('erofs')) {
      return StorageIssue.readOnly;
    }
    if (code == 32 ||
        code == 33 ||
        text.contains('being used by another process') ||
        text.contains('file locked') ||
        text.contains('sharing violation')) {
      return StorageIssue.fileLocked;
    }
    if (code == 5 ||
        code == 13 ||
        text.contains('access denied') ||
        text.contains('permission denied') ||
        text.contains('eacces') ||
        text.contains('eperm')) {
      return StorageIssue.permissionDenied;
    }
    if (text.contains('file too large') || text.contains('efbig')) {
      return StorageIssue.fileTooLarge;
    }
    return null;
  }
}

// ── Windows FFI（不新增依赖） ─────────────────────────────────────────────

typedef _GetDiskFreeSpaceExCNative = Int32 Function(
  Pointer<Uint16> directoryName,
  Pointer<Uint64> freeBytesAvailable,
  Pointer<Uint64> totalBytes,
  Pointer<Uint64> totalFreeBytes,
);
typedef _GetDiskFreeSpaceExCDart = int Function(
  Pointer<Uint16> directoryName,
  Pointer<Uint64> freeBytesAvailable,
  Pointer<Uint64> totalBytes,
  Pointer<Uint64> totalFreeBytes,
);

typedef _MallocCNative = Pointer<Void> Function(IntPtr size);
typedef _MallocCDart = Pointer<Void> Function(int size);
typedef _FreeCNative = Void Function(Pointer<Void> pointer);
typedef _FreeCDart = void Function(Pointer<Void> pointer);

final DynamicLibrary _ucrt = DynamicLibrary.open('ucrtbase.dll');
final _MallocCDart _malloc = _ucrt
    .lookup<NativeFunction<_MallocCNative>>('malloc')
    .asFunction();
final _FreeCDart _free = _ucrt
    .lookup<NativeFunction<_FreeCNative>>('free')
    .asFunction();
final _GetDiskFreeSpaceExCDart _getDiskFreeSpaceEx =
    DynamicLibrary.open('kernel32.dll')
        .lookup<NativeFunction<_GetDiskFreeSpaceExCNative>>(
          'GetDiskFreeSpaceExW',
        )
        .asFunction();

int? _windowsAvailableBytes(String directory) {
  Pointer<Uint16>? pathPointer;
  Pointer<Uint64>? availablePointer;
  Pointer<Uint64>? totalPointer;
  Pointer<Uint64>? freePointer;
  try {
    final units = directory.codeUnits;
    pathPointer = _malloc((units.length + 1) * 2).cast<Uint16>();
    for (var i = 0; i < units.length; i++) {
      pathPointer[i] = units[i];
    }
    pathPointer[units.length] = 0;
    availablePointer = _malloc(8).cast<Uint64>();
    totalPointer = _malloc(8).cast<Uint64>();
    freePointer = _malloc(8).cast<Uint64>();
    final ok = _getDiskFreeSpaceEx(
      pathPointer,
      availablePointer,
      totalPointer,
      freePointer,
    );
    if (ok == 0) return null;
    return availablePointer.value;
  } catch (_) {
    return null;
  } finally {
    if (pathPointer != null) _free(pathPointer.cast<Void>());
    if (availablePointer != null) _free(availablePointer.cast<Void>());
    if (totalPointer != null) _free(totalPointer.cast<Void>());
    if (freePointer != null) _free(freePointer.cast<Void>());
  }
}
