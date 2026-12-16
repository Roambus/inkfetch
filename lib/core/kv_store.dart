import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Windows runner 里的原生存储通道，数据落在 HKCU\Software\InkFetch\Store。
const String kStoreChannel = 'app.inkfetch/store';

/// 键值存储抽象：Windows 写注册表，其他平台继续用 shared_preferences。
abstract class KeyValueStore {
  Future<String?> read(String key);

  Future<void> write(String key, String value);

  Future<void> remove(String key);

  Future<void> clear();

  Future<Map<String, String>> readAll({String? prefix});
}

/// shared_preferences 实现，Android / Linux / macOS 行为保持不变。
class PrefsKeyValueStore implements KeyValueStore {
  const PrefsKeyValueStore();

  @override
  Future<String?> read(String key) async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(key);
  }

  @override
  Future<void> write(String key, String value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(key, value);
  }

  @override
  Future<void> remove(String key) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(key);
  }

  @override
  Future<void> clear() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.clear();
  }

  @override
  Future<Map<String, String>> readAll({String? prefix}) async {
    final prefs = await SharedPreferences.getInstance();
    return {
      for (final key in prefs.getKeys())
        if (prefix == null || key.startsWith(prefix))
          key: prefs.getString(key) ?? '',
    };
  }
}

/// 原生注册表实现，只在 Windows 上可用。
class ChannelKeyValueStore implements KeyValueStore {
  const ChannelKeyValueStore();

  static const MethodChannel _channel = MethodChannel(kStoreChannel);

  @override
  Future<String?> read(String key) {
    return _channel.invokeMethod<String>('read', {'key': key});
  }

  @override
  Future<void> write(String key, String value) {
    return _channel.invokeMethod<void>('write', {'key': key, 'value': value});
  }

  @override
  Future<void> remove(String key) {
    return _channel.invokeMethod<void>('remove', {'key': key});
  }

  @override
  Future<void> clear() {
    return _channel.invokeMethod<void>('clear');
  }

  @override
  Future<Map<String, String>> readAll({String? prefix}) async {
    final result = await _channel.invokeMapMethod<String, String>('readAll', {
      'prefix': prefix,
    });
    return result ?? const {};
  }
}

/// 旧注册表迁移的审计信息；不含设置或续传内容。
class WindowsStoreMigration {
  final bool completed;
  final int migratedKeys;
  final String? error;

  const WindowsStoreMigration({
    required this.completed,
    required this.migratedKeys,
    this.error,
  });
}

/// Windows 数据目录与旧注册表迁移的公共入口。
///
/// 正常 UI 无需手动初始化：[WindowsFileKeyValueStore] 和
/// `defaultResumeStore()` 会在首次读写前共享同一个迁移 Future。
/// 如需在 runApp 前显式等待，可调用 [initializeWindowsStore]。
class WindowsStorePaths {
  static const String directoryName = 'inkfetch';
  static const String markerName = 'portable.txt';
  static const String legacyMarkerName = 'portable';
  static const String migrationFileName = 'registry-migration.json';
  static const String migrationLockName = 'registry-migration.lock';

  final String dataDirectory;
  final bool portable;
  final String executableDirectory;
  final String appDataDirectory;

  const WindowsStorePaths({
    required this.dataDirectory,
    required this.portable,
    required this.executableDirectory,
    required this.appDataDirectory,
  });

  /// 数据目录内的状态文件路径；供后续任务日志等存储统一接线。
  String file(String name) => '$dataDirectory${Platform.pathSeparator}$name';

  /// 用注入路径判定模式，供测试和自定义启动器使用，不读取真实注册表。
  ///
  /// 规则（按顺序）：
  /// 1. 程序目录存在 `portable.txt` 或 `portable` 标记：便携；
  /// 2. 已有 `<程序目录>/data/inkfetch`：便携，兼容本实现早期布局；
  /// 3. 程序目录可写，且没有 Flutter 安装目录的
  ///    `data/flutter_assets`：便携（单文件 EXE / 绿色目录）；
  /// 4. 其余情况（包括可写的当前用户安装目录）：安装版，
  ///    使用 `<APPDATA>/InkFetch`，绝不向程序目录写状态。
  ///
  /// [directoryWritable] 可注入 false 来模拟 Program Files；为空时只创建
  /// 并删除一个临时探测文件。探测失败按不可写处理。
  static WindowsStorePaths resolve({
    required String executableDirectory,
    required String appDataDirectory,
    bool? directoryWritable,
  }) {
    final separator = Platform.pathSeparator;
    String join(String parent, String child) => '$parent$separator$child';
    final localData = join(join(executableDirectory, 'data'), directoryName);
    final explicitMarker =
        File(join(executableDirectory, markerName)).existsSync() ||
        File(join(executableDirectory, legacyMarkerName)).existsSync();
    final hasPortableData = Directory(localData).existsSync();
    final hasFlutterAssets = Directory(
      join(join(executableDirectory, 'data'), 'flutter_assets'),
    ).existsSync();
    final writable = directoryWritable ?? _probeWritable(executableDirectory);
    final portable =
        explicitMarker || hasPortableData || (writable && !hasFlutterAssets);
    return WindowsStorePaths(
      dataDirectory: portable ? localData : join(appDataDirectory, 'InkFetch'),
      portable: portable,
      executableDirectory: executableDirectory,
      appDataDirectory: appDataDirectory,
    );
  }

  static bool _probeWritable(String directory) {
    final probe = File(
      '$directory${Platform.pathSeparator}'
      '.inkfetch-write-test-$pid-${DateTime.now().microsecondsSinceEpoch}',
    );
    try {
      probe.writeAsStringSync('', flush: true);
      probe.deleteSync();
      return true;
    } catch (_) {
      try {
        probe.deleteSync();
      } catch (_) {}
      return false;
    }
  }

  static WindowsStorePaths? _current;

  /// 真实 Windows 进程的路径。非 Windows 不调用。
  static WindowsStorePaths current() {
    final cached = _current;
    if (cached != null) return cached;
    final executable = File(Platform.resolvedExecutable).parent.path;
    final appData =
        Platform.environment['APPDATA'] ??
        '${Platform.environment['USERPROFILE'] ?? executable}'
            '${Platform.pathSeparator}AppData${Platform.pathSeparator}Roaming';
    return _current = resolve(
      executableDirectory: executable,
      appDataDirectory: appData,
    );
  }

  /// 测试或特殊启动器可覆盖路径；传 null 恢复自动探测。
  /// 必须在第一次默认存储读写前调用。
  static void overrideForTesting(WindowsStorePaths? paths) {
    _current = paths;
  }
}

/// 每个键一个 JSON 文件。文件名只使用 SHA-256，避免键中的路径或 URL
/// 进入文件名；值仍是原始字符串，因此设置/历史/续传 schema 不变。
class WindowsFileKeyValueStore implements KeyValueStore {
  final String directory;
  final KeyValueStore legacy;

  Future<void>? _migration;
  final Map<String, Future<void>> _writes = {};

  WindowsFileKeyValueStore({String? directory, KeyValueStore? legacyStore})
    : directory = directory ?? WindowsStorePaths.current().dataDirectory,
      legacy = legacyStore ?? const ChannelKeyValueStore();

  static const String _extension = '.json';

  Future<void> ensureMigrated() {
    final pending = _migration;
    if (pending != null) return pending;
    final future = _runMigration();
    _migration = future;
    future.catchError((Object _) {
      if (identical(_migration, future)) _migration = null;
    });
    return future;
  }

  Future<void> _runMigration() async {
    final result = await migrateLegacyRegistry(
      directory: directory,
      legacy: legacy,
    );
    if (!result.completed) {
      throw StateError(result.error ?? '旧注册表数据迁移未完成');
    }
  }

  String _fileFor(String key) =>
      '$directory${Platform.pathSeparator}'
      '${sha256.convert(utf8.encode(key))}$_extension';

  static String decodeEntry(String raw, String key) {
    final decoded = jsonDecode(raw);
    if (decoded is! Map ||
        decoded['schema'] != 1 ||
        decoded['key'] != key ||
        decoded['value'] is! String) {
      throw const FormatException('无效的键值文件');
    }
    return decoded['value'] as String;
  }

  Future<String?> _readLocal(String key) async {
    final file = File(_fileFor(key));
    try {
      if (!await file.exists()) return null;
      return decodeEntry(await file.readAsString(), key);
    } catch (_) {
      await _preserveCorrupt(file);
      return null;
    }
  }

  @override
  Future<String?> read(String key) async {
    await ensureMigrated();
    return _readLocal(key);
  }

  @override
  Future<void> write(String key, String value) {
    final previous = _writes[key] ?? Future<void>.value();
    final next = previous.catchError((_) {}).then((_) async {
      await ensureMigrated();
      await _writeAtomically(
        File(_fileFor(key)),
        jsonEncode({'schema': 1, 'key': key, 'value': value}),
      );
    });
    _writes[key] = next;
    return next.whenComplete(() {
      if (identical(_writes[key], next)) _writes.remove(key);
    });
  }

  @override
  Future<void> remove(String key) async {
    final previous = _writes[key] ?? Future<void>.value();
    final next = previous.catchError((_) {}).then((_) async {
      await ensureMigrated();
      try {
        await File(_fileFor(key)).delete();
      } on FileSystemException catch (error) {
        if (error.osError?.errorCode != 2) rethrow;
      }
    });
    _writes[key] = next;
    return next.whenComplete(() {
      if (identical(_writes[key], next)) _writes.remove(key);
    });
  }

  @override
  Future<void> clear() async {
    await ensureMigrated();
    if (!await Directory(directory).exists()) return;
    final markerPath = File(
      '$directory${Platform.pathSeparator}'
      '${WindowsStorePaths.migrationFileName}',
    ).path;
    await for (final entity in Directory(directory).list(followLinks: false)) {
      if (entity is File &&
          entity.path.endsWith(_extension) &&
          entity.path != markerPath) {
        try {
          await entity.delete();
        } catch (_) {}
      }
    }
  }

  @override
  Future<Map<String, String>> readAll({String? prefix}) async {
    await ensureMigrated();
    final result = <String, String>{};
    final dir = Directory(directory);
    if (!await dir.exists()) return result;
    final markerPath = File(
      '$directory${Platform.pathSeparator}'
      '${WindowsStorePaths.migrationFileName}',
    ).path;
    await for (final entity in dir.list(followLinks: false)) {
      if (entity is! File ||
          !entity.path.endsWith(_extension) ||
          entity.path == markerPath) {
        continue;
      }
      try {
        final decoded = jsonDecode(await entity.readAsString());
        if (decoded is! Map ||
            decoded['schema'] != 1 ||
            decoded['key'] is! String ||
            decoded['value'] is! String) {
          throw const FormatException('无效的键值文件');
        }
        final key = decoded['key'] as String;
        final value = decoded['value'] as String;
        // 同时校验 key 与文件名的对应关系，防止错文件被重复枚举。
        if (entity.uri.pathSegments.where((part) => part.isNotEmpty).last !=
            '${sha256.convert(utf8.encode(key))}.json') {
          throw const FormatException('键名与文件名不匹配');
        }
        if (prefix == null || key.startsWith(prefix)) result[key] = value;
      } catch (_) {
        // 与单键读取一致：损坏文件保留 .bak，不让一个坏键阻断任务枚举。
        await _preserveCorrupt(entity);
      }
    }
    return result;
  }

  static Future<void> _writeAtomically(File target, String contents) async {
    await target.parent.create(recursive: true);
    final temporary = File(
      '${target.path}.$pid.${DateTime.now().microsecondsSinceEpoch}.tmp',
    );
    try {
      final handle = await temporary.open(mode: FileMode.write);
      try {
        await handle.writeString(contents);
        await handle.flush();
      } finally {
        await handle.close();
      }
      try {
        await temporary.rename(target.path);
      } on FileSystemException {
        final backup = File('${target.path}.old');
        var movedOld = false;
        if (await FileSystemEntity.isFile(target.path)) {
          try {
            if (await backup.exists()) await backup.delete();
            await target.rename(backup.path);
            movedOld = true;
          } catch (_) {}
        }
        try {
          await temporary.rename(target.path);
        } catch (_) {
          if (movedOld && !await target.exists()) {
            try {
              await backup.rename(target.path);
            } catch (_) {}
          }
          rethrow;
        }
        if (movedOld) {
          try {
            await backup.delete();
          } catch (_) {}
        }
      }
    } finally {
      try {
        if (await temporary.exists()) await temporary.delete();
      } catch (_) {}
    }
  }

  static Future<void> _preserveCorrupt(File file) async {
    if (!await FileSystemEntity.isFile(file.path)) return;
    final backup = File('${file.path}.bak');
    try {
      if (await backup.exists()) await backup.delete();
      await file.rename(backup.path);
    } catch (_) {
      try {
        await file.copy(backup.path);
      } catch (_) {}
    }
  }

  /// 业务层 JSON 解析失败时隔离对应键，保留一份 `.bak` 供诊断。
  Future<void> quarantine(String key) => _preserveCorrupt(File(_fileFor(key)));
}

/// 不扩展 [KeyValueStore] 接口，避免现有内存 Fake 被迫实现新方法。
/// 非文件实现无需备份，保持原行为。
extension CorruptKeyValueStore on KeyValueStore {
  Future<void> preserveCorruptValue(String key) async {
    final store = this;
    if (store is! WindowsFileKeyValueStore) return;
    try {
      await store.quarantine(key);
    } catch (_) {
      // 备份失败不能阻断其余设置/历史/队列的加载。
    }
  }
}

/// 一次性迁移 HKCU\Software\InkFetch\Store。
///
/// 先把所有旧值原子写入文件，再写完成标记，最后才删除注册表旧值。
/// 标记存在时不再读取/清理注册表；标记写入失败会保留全部旧值并在下次重试。
Future<WindowsStoreMigration> migrateLegacyRegistry({
  required String directory,
  required KeyValueStore legacy,
  DateTime? now,
}) async {
  final marker = File(
    '$directory${Platform.pathSeparator}'
    '${WindowsStorePaths.migrationFileName}',
  );
  try {
    if (await FileSystemEntity.isFile(marker.path)) {
      final raw = jsonDecode(await marker.readAsString());
      if (raw is! Map || raw['schema'] != 1 || raw['completedAt'] is! String) {
        throw const FormatException('无效的迁移完成标志');
      }
      return WindowsStoreMigration(
        completed: true,
        migratedKeys: raw['migratedKeys'] is int
            ? raw['migratedKeys'] as int
            : 0,
      );
    }
  } catch (_) {
    // 损坏的迁移标志不能导致每次启动都删注册表；先隔离后重新迁移。
    await WindowsFileKeyValueStore._preserveCorrupt(marker);
  }

  final lockFile = File(
    '$directory${Platform.pathSeparator}'
    '${WindowsStorePaths.migrationLockName}',
  );
  await lockFile.parent.create(recursive: true);
  RandomAccessFile? lock;
  try {
    lock = await lockFile.open(mode: FileMode.write);
    await lock.lock(FileLock.blockingExclusive);

    // 拿到锁后再次检查，避免等待期间另一个实例已完成迁移。
    if (await FileSystemEntity.isFile(marker.path)) {
      try {
        final raw = jsonDecode(await marker.readAsString());
        if (raw is Map && raw['schema'] == 1 && raw['completedAt'] is String) {
          return const WindowsStoreMigration(completed: true, migratedKeys: 0);
        }
      } catch (_) {}
      await WindowsFileKeyValueStore._preserveCorrupt(marker);
    }
    final values = await legacy.readAll();
    var migrated = 0;
    for (final entry in values.entries) {
      final target = File(
        '$directory${Platform.pathSeparator}'
        '${sha256.convert(utf8.encode(entry.key))}.json',
      );
      var validExistingValue = false;
      if (await FileSystemEntity.isFile(target.path)) {
        try {
          WindowsFileKeyValueStore.decodeEntry(
            await target.readAsString(),
            entry.key,
          );
          // 新版本可能已经产生同名键：不使用旧注册表覆盖它。
          validExistingValue = true;
        } catch (_) {
          // 半迁移或写入中断留下的坏文件不能阻止旧值恢复。
          await WindowsFileKeyValueStore._preserveCorrupt(target);
        }
      }
      if (!validExistingValue) {
        await WindowsFileKeyValueStore._writeAtomically(
          target,
          jsonEncode({'schema': 1, 'key': entry.key, 'value': entry.value}),
        );
        migrated++;
      }
    }
    final timestamp = (now ?? DateTime.now()).toUtc().toIso8601String();
    await WindowsFileKeyValueStore._writeAtomically(
      marker,
      jsonEncode({
        'schema': 1,
        'completedAt': timestamp,
        'migratedKeys': migrated,
      }),
    );

    // 到这里文件和完成标志均已落盘。清理失败不影响“只迁移一次”：
    // 下次看到标志会直接返回，残留旧值只作审计备份。
    for (final key in values.keys) {
      try {
        await legacy.remove(key);
      } catch (_) {}
    }
    return WindowsStoreMigration(completed: true, migratedKeys: migrated);
  } catch (error) {
    return WindowsStoreMigration(
      completed: false,
      migratedKeys: 0,
      error: error.toString(),
    );
  } finally {
    if (lock != null) {
      try {
        await lock.unlock();
      } catch (_) {}
      try {
        await lock.close();
      } catch (_) {}
    }
  }
}

class _MemoryKeyValueStore implements KeyValueStore {
  final Map<String, String> values = {};

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<void> write(String key, String value) async {
    values[key] = value;
  }

  @override
  Future<void> remove(String key) async {
    values.remove(key);
  }

  @override
  Future<void> clear() async => values.clear();

  @override
  Future<Map<String, String>> readAll({String? prefix}) async => {
    for (final entry in values.entries)
      if (prefix == null || entry.key.startsWith(prefix))
        entry.key: entry.value,
  };
}

KeyValueStore? _defaultWindowsStore;

/// 重置默认存储单例；仅供测试隔离使用。
void resetDefaultWindowsKeyValueStoreForTesting() {
  _defaultWindowsStore = null;
}

/// 显式初始化 Windows 存储并完成旧注册表迁移。非 Windows 无操作。
/// 可在 `WidgetsFlutterBinding.ensureInitialized()` 后、创建控制器前等待；
/// 不调用也会在首次读写时自动完成。
Future<void> initializeWindowsStore() async {
  if (!Platform.isWindows) return;
  final store = defaultKeyValueStore();
  if (store is WindowsFileKeyValueStore) await store.ensureMigrated();
}

/// Windows 走可迁移的 JSON 文件并迁移旧注册表，其余平台保持原实现。
KeyValueStore defaultKeyValueStore() {
  if (!Platform.isWindows) return const PrefsKeyValueStore();
  // 既有控制器/组件测试常省略注入。flutter_tester 没有真实 runner 通道，
  // 也不应写真实 APPDATA；仅测试环境使用进程内实现。
  if (Platform.environment['FLUTTER_TEST'] == 'true') {
    return _defaultWindowsStore ??= _MemoryKeyValueStore();
  }
  final existing = _defaultWindowsStore;
  if (existing != null) return existing;
  return _defaultWindowsStore = WindowsFileKeyValueStore(
    directory: WindowsStorePaths.current().dataDirectory,
  );
}
