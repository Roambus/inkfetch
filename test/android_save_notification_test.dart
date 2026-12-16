import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/models.dart';
import 'package:inkfetch/core/platform.dart';
import 'package:inkfetch/core/kv_store.dart';
import 'package:inkfetch/core/resume_store.dart';
import 'package:inkfetch/core/storage.dart';
import 'package:inkfetch/state/app_controller.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('复制失败保留源文件，重试只调用保存并更新同一历史记录', () async {
    final temp = await Directory.systemTemp.createTemp('inkfetch-save-retry-');
    final source = File('${temp.path}${Platform.pathSeparator}complete.bin');
    await source.writeAsBytes(List<int>.filled(4096, 3));
    final store = AppStore(store: _MemoryKeyValueStore());
    final controller =
        AppController(store: store, resume: const FileResumeStore())
          ..platformIsAndroidOverride = true
          ..settings.androidTreeUri = 'content://tree/one'
          ..settings.androidTreeName = 'One';
    addTearDown(() async {
      controller.dispose();
      if (await temp.exists()) await temp.delete(recursive: true);
    });

    final entry = HistoryEntry(
      taskId: 'task-save',
      filename: 'complete.bin',
      url: 'https://example.invalid/complete.bin',
      destPath: source.path,
      folderUri: 'content://tree/one',
      total: 4096,
      downloaded: 4096,
      speedBps: 100,
      status: 'completed',
      createdAt: DateTime(2026, 12, 10),
      copyPending: true,
    );
    controller.history.add(entry);

    var saveCalls = 0;
    var downloadStarts = 0;
    controller.saveToTreeOverride =
        ({
          required String srcPath,
          required String treeUri,
          required String fileName,
        }) async {
          saveCalls++;
          expect(srcPath, source.path);
          if (saveCalls == 1) {
            throw const SaveToTreeException('模拟 SAF 空间不足');
          }
          return const SavedFile(
            uri: 'content://document/saved',
            name: 'complete.bin',
          );
        };
    // 若错误地重新下载，这个探测入口会被调用。
    controller.probeSourcesOverride = (_) async {
      downloadStarts++;
      throw StateError('retry must not probe or download');
    };

    expect(await controller.retryHistorySave(entry), isFalse);
    expect(await source.exists(), isTrue);
    expect(controller.history.single.copyPending, isTrue);
    expect(controller.history.single.error, contains('模拟 SAF 空间不足'));
    expect(controller.copyingToFolder, isFalse);

    final failedEntry = controller.history.single;
    expect(await controller.retryHistorySave(failedEntry), isTrue);
    expect(saveCalls, 2);
    expect(downloadStarts, 0);
    expect(await source.exists(), isFalse, reason: '复制成功后才删除内部源文件');
    expect(controller.history.single.copyPending, isFalse);
    expect(controller.history.single.savedUri, 'content://document/saved');
    expect(controller.history.single.folderUri, 'content://tree/one');
    expect(controller.history.single.error, isNull);
    expect(controller.history.single.taskId, entry.taskId);
  });

  test('SAF 删除失败保留历史，成功后才清除记录', () async {
    final controller = AppController(
      store: AppStore(store: _MemoryKeyValueStore()),
      resume: const FileResumeStore(),
    )..platformIsAndroidOverride = true;
    addTearDown(controller.dispose);
    final entry = HistoryEntry(
      taskId: 'task-delete-saf',
      filename: 'saved.bin',
      url: 'https://example.invalid/saved.bin',
      destPath: 'Download/saved.bin',
      savedUri: 'content://document/saved',
      folderUri: 'content://tree/one',
      total: 3,
      downloaded: 3,
      speedBps: 0,
      status: 'completed',
      createdAt: DateTime(2026, 12, 10),
    );
    controller.history.add(entry);
    var calls = 0;
    controller.savedFileDeleterOverride = (item) async {
      calls++;
      expect(item.savedUri, entry.savedUri);
      return false;
    };

    final failed = await controller.deleteHistoryEntryFile(entry);
    expect(failed.success, isFalse);
    expect(controller.history, hasLength(1));

    controller.savedFileDeleterOverride = (_) async => true;
    final succeeded = await controller.deleteHistoryEntryFile(entry);
    expect(succeeded.success, isTrue);
    expect(calls, 1);
    expect(controller.history, isEmpty);
  });

  test('更换目录重试使用新授权并更新历史 folderUri', () async {
    final temp = await Directory.systemTemp.createTemp('inkfetch-save-tree-');
    final source = File('${temp.path}${Platform.pathSeparator}tree.bin');
    await source.writeAsBytes(const [1, 2, 3]);
    final controller =
        AppController(
            store: AppStore(store: _MemoryKeyValueStore()),
            resume: const FileResumeStore(),
          )
          ..platformIsAndroidOverride = true
          ..settings.androidTreeUri = 'content://tree/new'
          ..settings.androidTreeName = 'New';
    addTearDown(() async {
      controller.dispose();
      if (await temp.exists()) await temp.delete(recursive: true);
    });
    controller.directoryPickerOverride = () async => const PickedDirectory(
      path: 'content://tree/new',
      treeUri: 'content://tree/new',
      name: 'New',
    );
    final entry = HistoryEntry(
      taskId: 'task-tree',
      filename: 'tree.bin',
      url: 'https://example.invalid/tree.bin',
      destPath: source.path,
      folderUri: 'content://tree/old',
      total: 3,
      downloaded: 3,
      speedBps: 3,
      status: 'completed',
      createdAt: DateTime(2026, 12, 10),
      copyPending: true,
    );
    controller.history.add(entry);
    controller.saveToTreeOverride =
        ({
          required String srcPath,
          required String treeUri,
          required String fileName,
        }) async {
          expect(treeUri, 'content://tree/new');
          return const SavedFile(
            uri: 'content://document/new',
            name: 'tree.bin',
          );
        };

    expect(
      await controller.retryHistorySave(entry, chooseDirectory: true),
      isTrue,
    );
    expect(controller.history.single.folderUri, 'content://tree/new');
  });
}

class _MemoryKeyValueStore implements KeyValueStore {
  final Map<String, String> values = {};

  @override
  Future<void> clear() async => values.clear();

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<Map<String, String>> readAll({String? prefix}) async => {
    for (final entry in values.entries)
      if (prefix == null || entry.key.startsWith(prefix))
        entry.key: entry.value,
  };

  @override
  Future<void> remove(String key) async => values.remove(key);

  @override
  Future<void> write(String key, String value) async => values[key] = value;
}
