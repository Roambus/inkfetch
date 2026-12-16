import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/kv_store.dart';
import 'package:inkfetch/core/models.dart';
import 'package:inkfetch/core/resume_store.dart';
import 'package:inkfetch/core/storage.dart';

class _FakeLegacyStore implements KeyValueStore {
  final Map<String, String> values;
  int readAllCalls = 0;
  final List<String> removed = [];

  _FakeLegacyStore(Map<String, String> initial) : values = Map.of(initial);

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<void> write(String key, String value) async {
    values[key] = value;
  }

  @override
  Future<void> remove(String key) async {
    values.remove(key);
    removed.add(key);
  }

  @override
  Future<void> clear() async => values.clear();

  @override
  Future<Map<String, String>> readAll({String? prefix}) async {
    readAllCalls++;
    return {
      for (final entry in values.entries)
        if (prefix == null || entry.key.startsWith(prefix))
          entry.key: entry.value,
    };
  }
}

String joinPath(String parent, String child) =>
    '$parent${Platform.pathSeparator}$child';

Future<void> copyDirectory(Directory source, Directory destination) async {
  await destination.create(recursive: true);
  await for (final entity in source.list(followLinks: false)) {
    final name = entity.uri.pathSegments.where((part) => part.isNotEmpty).last;
    if (entity is File) {
      await entity.copy(joinPath(destination.path, name));
    } else if (entity is Directory) {
      await copyDirectory(entity, Directory(joinPath(destination.path, name)));
    }
  }
}

void main() {
  final tempDirs = <Directory>[];

  Future<Directory> tempDir() async {
    final dir = await Directory.systemTemp.createTemp('inkfetch_portable_');
    tempDirs.add(dir);
    return dir;
  }

  setUp(resetDefaultWindowsKeyValueStoreForTesting);

  tearDown(() async {
    for (final dir in tempDirs) {
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    }
    tempDirs.clear();
  });

  group('WindowsStorePaths', () {
    test('portable.txt 和 portable 标记优先于安装资源目录', () async {
      final root = await tempDir();
      final appData = Directory(
        joinPath(joinPath(root.path, 'AppData'), 'Roaming'),
      );
      final exeDir = Directory('${root.path}/app')..createSync(recursive: true);
      Directory('${exeDir.path}/data/flutter_assets')
          .createSync(recursive: true);
      File('${exeDir.path}/portable.txt').writeAsStringSync('');

      final paths = WindowsStorePaths.resolve(
        executableDirectory: exeDir.path,
        appDataDirectory: appData.path,
        directoryWritable: false,
      );

      expect(paths.portable, isTrue);
      expect(
        paths.dataDirectory,
        joinPath(joinPath(exeDir.path, 'data'), 'inkfetch'),
      );

      File('${exeDir.path}/portable.txt').deleteSync();
      File('${exeDir.path}/portable').writeAsStringSync('');
      final legacyMarker = WindowsStorePaths.resolve(
        executableDirectory: exeDir.path,
        appDataDirectory: appData.path,
        directoryWritable: false,
      );
      expect(legacyMarker.portable, isTrue);
    });

    test('目录版安装程序即使可写也使用 APPDATA', () async {
      final root = await tempDir();
      final exeDir = Directory('${root.path}/Programs/InkFetch')
        ..createSync(recursive: true);
      Directory('${exeDir.path}/data/flutter_assets')
          .createSync(recursive: true);

      final paths = WindowsStorePaths.resolve(
        executableDirectory: exeDir.path,
        appDataDirectory: joinPath(joinPath(root.path, 'AppData'), 'Roaming'),
        directoryWritable: true,
      );

      expect(paths.portable, isFalse);
      expect(
        paths.dataDirectory,
        joinPath(
          joinPath(joinPath(root.path, 'AppData'), 'Roaming'),
          'InkFetch',
        ),
      );
    });

    test('无 Flutter 资源目录的可写单文件 EXE 使用程序旁数据', () async {
      final root = await tempDir();
      final exeDir = Directory('${root.path}/Downloads')..createSync();

      final paths = WindowsStorePaths.resolve(
        executableDirectory: exeDir.path,
        appDataDirectory: joinPath(joinPath(root.path, 'AppData'), 'Roaming'),
        directoryWritable: true,
      );

      expect(paths.portable, isTrue);
      expect(
        paths.dataDirectory,
        joinPath(joinPath(exeDir.path, 'data'), 'inkfetch'),
      );
    });

    test('不可写且无标记的程序目录降级到 APPDATA', () async {
      final root = await tempDir();
      final exeDir = Directory('${root.path}/Program Files/InkFetch')
        ..createSync(recursive: true);

      final paths = WindowsStorePaths.resolve(
        executableDirectory: exeDir.path,
        appDataDirectory: joinPath(joinPath(root.path, 'AppData'), 'Roaming'),
        directoryWritable: false,
      );

      expect(paths.portable, isFalse);
      expect(
        paths.dataDirectory,
        joinPath(
          joinPath(joinPath(root.path, 'AppData'), 'Roaming'),
          'InkFetch',
        ),
      );
    });

    test('已有 inkfetch 状态目录可延续便携模式', () async {
      final root = await tempDir();
      final exeDir = Directory('${root.path}/app')..createSync();
      Directory('${exeDir.path}/data/flutter_assets')
          .createSync(recursive: true);
      Directory('${exeDir.path}/data/inkfetch').createSync(recursive: true);

      final paths = WindowsStorePaths.resolve(
        executableDirectory: exeDir.path,
        appDataDirectory: joinPath(joinPath(root.path, 'AppData'), 'Roaming'),
        directoryWritable: false,
      );
      expect(paths.portable, isTrue);
    });
  });

  group('旧注册表迁移', () {
    test('设置、历史、队列和续传全部落盘；完成标志后才删除旧值', () async {
      final root = await tempDir();
      final data = '${root.path}/data/inkfetch';
      final settings = AppSettings()
        ..theme = 'dark'
        ..maxConnections = 9;
      final legacy = _FakeLegacyStore({
        'inkfetch.settings.v1': jsonEncode(settings.toJson()),
        'inkfetch.history.v1': '[]',
        'inkfetch.queue.v1': '["https://example.com/a"]',
        'resume.abc': jsonEncode({
          'url': 'https://example.com/a.bin',
          'total': 100,
          'destPath': '${root.path}/a.bin',
        }),
      });
      final store = WindowsFileKeyValueStore(
        directory: data,
        legacyStore: legacy,
      );

      expect(await store.read('inkfetch.settings.v1'), isNotNull);
      expect(legacy.values, isEmpty);
      expect(legacy.removed, hasLength(4));
      final marker = jsonDecode(
        await File('$data/${WindowsStorePaths.migrationFileName}')
            .readAsString(),
      );
      expect(marker['completedAt'], isNotEmpty);
      expect(marker['migratedKeys'], 4);

      final reopened = WindowsFileKeyValueStore(
        directory: data,
        legacyStore: legacy,
      );
      expect(await reopened.read('inkfetch.queue.v1'), contains('example.com'));
      expect(legacy.readAllCalls, 1, reason: '完成标志存在后不再枚举旧注册表');

      final appStore = AppStore(store: reopened);
      final (loaded, history, queue) = await appStore.load();
      expect(loaded.theme, 'dark');
      expect(loaded.maxConnections, 9);
      expect(history, isEmpty);
      expect(queue.single, contains('example.com'));
    });

    test('完成标志写入失败时不删除旧值，解除阻塞后可重试', () async {
      final root = await tempDir();
      final data = '${root.path}/data/inkfetch';
      final legacy = _FakeLegacyStore({
        'inkfetch.settings.v1': '{"theme":"dark"}',
        'resume.bad': '{}',
      });
      final markerAsDirectory = Directory(
        '$data/${WindowsStorePaths.migrationFileName}',
      );
      await markerAsDirectory.create(recursive: true);
      final store = WindowsFileKeyValueStore(
        directory: data,
        legacyStore: legacy,
      );

      await expectLater(store.read('inkfetch.settings.v1'), throwsStateError);
      expect(legacy.values, hasLength(2));
      expect(legacy.removed, isEmpty);

      await markerAsDirectory.delete();
      expect(await store.read('inkfetch.settings.v1'), contains('dark'));
      expect(legacy.values, isEmpty);
      expect(legacy.removed, hasLength(2));
    });

    test('已有新值不被旧注册表覆盖，迁移完成后只执行一次', () async {
      final root = await tempDir();
      final data = '${root.path}/data/inkfetch';
      await Directory(data).create(recursive: true);
      const settingsKey = 'inkfetch.settings.v1';
      final settingsHash = sha256.convert(utf8.encode(settingsKey));
      final settingsFile = File('$data/$settingsHash.json');
      await settingsFile.writeAsString(
        jsonEncode({'schema': 1, 'key': settingsKey, 'value': 'new'}),
        flush: true,
      );
      final legacy = _FakeLegacyStore({settingsKey: 'old'});

      final result = await migrateLegacyRegistry(
        directory: data,
        legacy: legacy,
      );
      expect(result.completed, isTrue);
      expect(result.migratedKeys, 0);
      final store = WindowsFileKeyValueStore(
        directory: data,
        legacyStore: legacy,
      );
      expect(await store.read(settingsKey), 'new');
      expect(legacy.values, isEmpty);

      final secondLegacy = _FakeLegacyStore({'resume.late': '{}'});
      final again = await migrateLegacyRegistry(
        directory: data,
        legacy: secondLegacy,
      );
      expect(again.completed, isTrue);
      expect(secondLegacy.readAllCalls, 0);
      expect(secondLegacy.values, hasLength(1));
    });

    test('两个并发迁移由文件锁串行化，只枚举一次旧数据', () async {
      final root = await tempDir();
      final data = '${root.path}/data/inkfetch';
      final legacy = _FakeLegacyStore({
        'inkfetch.settings.v1': '{"theme":"dark"}',
      });

      final results = await Future.wait([
        migrateLegacyRegistry(directory: data, legacy: legacy),
        migrateLegacyRegistry(directory: data, legacy: legacy),
      ]);

      expect(results.every((result) => result.completed), isTrue);
      expect(legacy.readAllCalls, 1);
      expect(legacy.removed, ['inkfetch.settings.v1']);
    }, timeout: const Timeout(Duration(seconds: 15)));
  });

  group('JSON 可靠性', () {
    test('损坏键文件改留 .bak，读取返回 null 且后续可重写', () async {
      final root = await tempDir();
      final data = '${root.path}/data/inkfetch';
      final legacy = _FakeLegacyStore({});
      final store = WindowsFileKeyValueStore(
        directory: data,
        legacyStore: legacy,
      );
      await store.write('broken', 'saved');
      final files = await Directory(data)
          .list()
          .where((e) => e is File && e.path.endsWith('.json'))
          .cast<File>()
          .toList();
      final target = files.singleWhere(
        (file) => !file.path.endsWith(WindowsStorePaths.migrationFileName),
      );
      await target.writeAsString('{half-written', flush: true);

      expect(await store.read('broken'), isNull);
      expect(await File('${target.path}.bak').exists(), isTrue);
      expect(await target.exists(), isFalse);

      await store.write('broken', 'recovered');
      expect(await store.read('broken'), 'recovered');
      expect(
        await File('${target.path}.bak').readAsString(),
        contains('half-written'),
      );
    });

    test('外层有效但设置 JSON 损坏时也保留 .bak 并安全回退', () async {
      final root = await tempDir();
      final data = '${root.path}/data/inkfetch';
      const key = 'inkfetch.settings.v1';
      final store = WindowsFileKeyValueStore(
        directory: data,
        legacyStore: _FakeLegacyStore({}),
      );
      await store.write(key, '{broken-settings');

      final (settings, _, _) = await AppStore(store: store).load();

      expect(settings.maxConnections, 32);
      final backups = await Directory(data)
          .list()
          .where((entity) => entity is File && entity.path.endsWith('.bak'))
          .toList();
      expect(backups, hasLength(1));
    });

    test('临时文件不参与枚举；原子写入后无 .tmp 残留', () async {
      final root = await tempDir();
      final data = '${root.path}/data/inkfetch';
      final store = WindowsFileKeyValueStore(
        directory: data,
        legacyStore: _FakeLegacyStore({}),
      );
      await store.write('a', '1');
      File('$data/interrupted.tmp').writeAsStringSync('{"key":"a"}');

      expect(await store.readAll(), {'a': '1'});
      final entries = await Directory(data).list().toList();
      expect(
        entries.whereType<File>().where((f) => f.path.endsWith('.tmp')),
        hasLength(1),
      );
      expect(
        entries.whereType<File>().where((f) => f.path.contains('.tmp.')),
        isEmpty,
      );
    });

    test('并发写同一键保持串行，最终值为最后一次提交', () async {
      final root = await tempDir();
      final store = WindowsFileKeyValueStore(
        directory: '${root.path}/data',
        legacyStore: _FakeLegacyStore({}),
      );
      await Future.wait([
        for (var i = 0; i < 12; i++) store.write('same', '$i'),
      ]);
      expect(int.parse((await store.read('same'))!), inInclusiveRange(0, 11));
      final files = await Directory('${root.path}/data').list().toList();
      expect(
        files.whereType<File>().where((f) => f.path.contains('.tmp.')),
        isEmpty,
      );
    });
  });

  group('迁移损坏恢复', () {
    test('半迁移的坏键先备份并从旧注册表恢复', () async {
      final root = await tempDir();
      final data = '${root.path}/data/inkfetch';
      await Directory(data).create(recursive: true);
      const key = 'inkfetch.settings.v1';
      final target = File('$data/${sha256.convert(utf8.encode(key))}.json');
      await target.writeAsString('broken-half-write', flush: true);
      final legacy = _FakeLegacyStore({key: '{"theme":"light"}'});

      final result = await migrateLegacyRegistry(
        directory: data,
        legacy: legacy,
      );

      expect(result.completed, isTrue);
      final store = WindowsFileKeyValueStore(
        directory: data,
        legacyStore: legacy,
      );
      expect(await store.read(key), contains('light'));
      expect(await File('${target.path}.bak').exists(), isTrue);
      expect(legacy.removed, [key]);
    });

    test('损坏的迁移完成标志会备份并重新迁移', () async {
      final root = await tempDir();
      final data = '${root.path}/data/inkfetch';
      final legacy = _FakeLegacyStore({'a': '1'});
      await migrateLegacyRegistry(directory: data, legacy: legacy);
      final marker = File('$data/${WindowsStorePaths.migrationFileName}');
      await marker.writeAsString('not-json', flush: true);
      final lateLegacy = _FakeLegacyStore({'b': '2'});

      final result = await migrateLegacyRegistry(
        directory: data,
        legacy: lateLegacy,
      );

      expect(result.completed, isTrue);
      expect(await File('${marker.path}.bak').exists(), isTrue);
      final reopened = WindowsFileKeyValueStore(
        directory: data,
        legacyStore: lateLegacy,
      );
      expect(await reopened.read('a'), '1');
      expect(await reopened.read('b'), '2');
    });
  });

  group('便携目录复制', () {
    test('复制整个程序目录后设置、历史、队列和续传仍可读', () async {
      final root = await tempDir();
      final sourceExe = Directory('${root.path}/source-app')..createSync();
      File('${sourceExe.path}/portable.txt').writeAsStringSync('');
      final sourcePaths = WindowsStorePaths.resolve(
        executableDirectory: sourceExe.path,
        appDataDirectory: '${root.path}/appdata',
        directoryWritable: false,
      );
      final sourceKv = WindowsFileKeyValueStore(
        directory: sourcePaths.dataDirectory,
        legacyStore: _FakeLegacyStore({}),
      );
      final sourceApp = AppStore(store: sourceKv);
      final settings = AppSettings()..theme = 'dark';
      final history = [
        HistoryEntry(
          taskId: 'task-copy',
          filename: 'a.zip',
          url: 'https://example.com/a.zip',
          destPath: '${root.path}/a.zip',
          total: 10,
          downloaded: 10,
          speedBps: 0,
          status: 'completed',
          createdAt: DateTime(2026, 1, 2),
          finishedAt: DateTime(2026, 1, 2),
        ),
      ];
      await sourceApp.saveSettings(settings);
      await sourceApp.saveHistory(history);
      await sourceApp.saveQueue(['https://example.com/queued']);
      final download = File('${root.path}/a.zip')..writeAsBytesSync([1, 2]);
      final sourceResume = RegistryResumeStore(store: sourceKv);
      await sourceResume.save(download.path, {
        'url': 'https://example.com/a.zip',
        'total': 10,
        'completed': [0],
      });

      final copiedExe = Directory('${root.path}/copied-app')..createSync();
      await File('${sourceExe.path}/portable.txt')
          .copy('${copiedExe.path}/portable.txt');
      await copyDirectory(
        Directory(sourcePaths.dataDirectory),
        Directory(joinPath(copiedExe.path, 'data/inkfetch')),
      );
      final copiedPaths = WindowsStorePaths.resolve(
        executableDirectory: copiedExe.path,
        appDataDirectory: '${root.path}/appdata',
        directoryWritable: false,
      );
      expect(copiedPaths.portable, isTrue);
      expect(copiedPaths.dataDirectory, isNot(sourcePaths.dataDirectory));

      final copiedKv = WindowsFileKeyValueStore(
        directory: copiedPaths.dataDirectory,
        legacyStore: _FakeLegacyStore({}),
      );
      final (loadedSettings, loadedHistory, loadedQueue) = await AppStore(
        store: copiedKv,
      ).load();
      final records = await RegistryResumeStore(store: copiedKv)
          .listIncomplete();
      expect(loadedSettings.theme, 'dark');
      expect(loadedHistory.single.taskId, 'task-copy');
      expect(loadedQueue.single, 'https://example.com/queued');
      expect(records.single.destPath, download.path);
    });
  });

  test('Windows 默认键值实现枚举全部记录，不依赖下载根目录', () async {
    final root = await tempDir();
    final data = '${root.path}/data';
    final kept = '${root.path}/kept.bin';
    await File(kept).writeAsBytes([1, 2, 3]);
    final store = RegistryResumeStore(
      store: WindowsFileKeyValueStore(
        directory: data,
        legacyStore: _FakeLegacyStore({}),
      ),
    );
    await store.save(kept, {
      'url': 'https://example.com/kept.bin',
      'total': 100,
      'completed': [0],
    });

    final records = await store.listIncomplete();
    expect(records, hasLength(1));
    expect(records.single.destPath, kept);
    expect(records.single.payload['destPath'], kept);
    expect(await File('$kept.octopart').exists(), isFalse);

    await store.remove(kept);
    expect(await store.listIncomplete(), isEmpty);
  });
}
