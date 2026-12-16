import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/models.dart';
import 'package:inkfetch/core/task_journal.dart';

void main() {
  final tempDirs = <Directory>[];

  Future<(Directory, String)> journalPath() async {
    final dir = await Directory.systemTemp.createTemp('inkfetch_journal_');
    tempDirs.add(dir);
    return (dir, '${dir.path}${Platform.pathSeparator}task_journal.json');
  }

  DownloadTaskRecord task(
    String id, {
    int queueIndex = 0,
    DateTime? createdAt,
    DownloadTaskStatus status = DownloadTaskStatus.queued,
    int downloadedBytes = 0,
    String destPath = '/downloads/file.bin',
    bool allowMetered = false,
    String? errorCategory,
  }) {
    final created = createdAt ?? DateTime.utc(2026, 12, 10, 8, 0, 0);
    return DownloadTaskRecord(
      taskId: id,
      url: 'https://example.com/$id.bin',
      filename: '$id.bin',
      destPath: destPath,
      totalBytes: 1024,
      downloadedBytes: downloadedBytes,
      status: status,
      queueIndex: queueIndex,
      createdAt: created,
      updatedAt: created.add(const Duration(minutes: 1)),
      errorCategory: errorCategory,
      allowMetered: allowMetered,
    );
  }

  tearDown(() async {
    for (final dir in tempDirs) {
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    }
    tempDirs.clear();
  });

  test('完整记录及所有状态可 JSON 往返，parsedJson 原样保留', () {
    final parsed = const ParsedUrl(
      original: 'https://example.com/release',
      normalized: 'https://example.com/file.bin',
      kind: UrlKind.generic,
      filename: 'file.bin',
      expectedSha256: 'abc123',
    ).toJson();
    final original = DownloadTaskRecord(
      taskId: 'task-1',
      url: 'https://example.com/file.bin',
      filename: 'file.bin',
      destPath: '/tmp/file.bin.part',
      savedUri: 'content://saved',
      folderUri: 'content://folder',
      totalBytes: 4096,
      downloadedBytes: 1024,
      status: DownloadTaskStatus.copyPending,
      queueIndex: 7,
      createdAt: DateTime.utc(2026, 12, 10, 1),
      updatedAt: DateTime.utc(2026, 12, 10, 2),
      errorCategory: 'permission',
      errorStage: 'storage',
      error: 'denied',
      allowMetered: true,
      parsedJson: parsed,
    );

    final json = original.toJson();
    final restored = DownloadTaskRecord.fromJson(json);

    expect(restored.toJson(), json);
    expect(restored.parsedJson!['expectedSha256'], 'abc123');
    expect(restored.allowMetered, isTrue);
    expect(restored.savedUri, 'content://saved');
  });

  test('全部任务状态均可往返', () {
    for (final status in DownloadTaskStatus.values) {
      final restored = DownloadTaskRecord.fromJson(
        task('status-${status.name}', status: status).toJson(),
      );
      expect(restored.status, status);
    }
  });

  test('按 queueIndex、createdAt 稳定排序，重复 upsert 不新增', () async {
    final (_, path) = await journalPath();
    final store = TaskJournalStore.path(path);
    final early = DateTime.utc(2026, 12, 10, 8);
    final late = early.add(const Duration(minutes: 5));

    await store.saveAll([
      task('late', createdAt: late),
      task('q2', queueIndex: 2),
      task('early', createdAt: early),
      task('q1', queueIndex: 1),
    ]);
    expect(store.tasks.map((t) => t.taskId), ['early', 'late', 'q1', 'q2']);

    await store.upsert(task('q1', queueIndex: 1, downloadedBytes: 512));
    expect(store.tasks.where((t) => t.taskId == 'q1'), hasLength(1));
    expect(
      store.tasks.singleWhere((t) => t.taskId == 'q1').downloadedBytes,
      512,
    );
    expect(store.tasks, hasLength(4));

    await store.reorder(['q2', 'early']);
    expect(store.tasks.map((t) => t.taskId), ['q2', 'early', 'late', 'q1']);
    final reloaded = TaskJournalStore.path(path);
    await reloaded.load();
    expect(reloaded.tasks.map((t) => t.taskId), ['q2', 'early', 'late', 'q1']);
    expect(reloaded.tasks.map((t) => t.queueIndex), [0, 1, 2, 3]);

    await reloaded.remove('late');
    expect(reloaded.tasks.map((t) => t.taskId), ['q2', 'early', 'q1']);
  });

  test('损坏 JSON 回退空列表，且只保留一个诊断备份', () async {
    final (_, path) = await journalPath();
    final file = File(path);
    await file.writeAsString('{not json');
    final store = TaskJournalStore.path(path);

    expect(await store.load(), isEmpty);
    final backup = File(store.backupPath);
    expect(await backup.exists(), isTrue);
    expect(await backup.readAsString(), '{not json');
    expect(await file.exists(), isFalse);

    await file.writeAsString('[1, 2, 3]');
    expect(await store.load(), isEmpty);
    expect(await backup.readAsString(), '[1, 2, 3]');
    final backups = await file.parent
        .list()
        .where((entry) => entry.path.endsWith('.bak'))
        .toList();
    expect(backups, hasLength(1));
  });

  test('旧格式和缺字段记录使用安全默认值', () async {
    final (_, path) = await journalPath();
    await File(path).writeAsString(
      jsonEncode([
        {
          'taskId': 'old',
          'url': 'https://example.com/old.bin',
          'filename': 'old.bin',
          'destPath': '/tmp/old.bin',
          'total': 100,
          'downloaded': 25,
          'createdAt': '2026-12-09T00:00:00.000Z',
        },
        {'id': 'minimal'},
      ]),
    );

    final store = TaskJournalStore.path(path);
    final records = await store.load();
    expect(records, hasLength(2));
    final old = records.singleWhere((record) => record.taskId == 'old');
    expect(old.totalBytes, 100);
    expect(old.downloadedBytes, 25);
    expect(old.status, DownloadTaskStatus.queued);
    expect(old.queueIndex, 0);
    expect(old.allowMetered, isFalse);
    expect(old.updatedAt, old.createdAt);
    expect(
      records.singleWhere((record) => record.taskId == 'minimal').filename,
      'download.bin',
    );
  });

  test('原子保存后可重新加载，不遗留临时文件；连续 upsert 不丢更新', () async {
    final (_, path) = await journalPath();
    final store = TaskJournalStore.path(path);
    await Future.wait([
      for (var i = 0; i < 12; i++) store.upsert(task('task-$i', queueIndex: i)),
    ]);

    expect(await File(store.temporaryPath).exists(), isFalse);
    final raw = jsonDecode(await File(path).readAsString()) as Map;
    expect(raw['schemaVersion'], TaskJournalStore.schemaVersion);
    expect(raw['tasks'], hasLength(12));

    final reopened = TaskJournalStore.fromFile(File(path));
    final loaded = await reopened.load();
    expect(loaded, hasLength(12));
    expect(loaded.first.taskId, 'task-0');
    expect(loaded.last.taskId, 'task-11');
  });

  test('启动恢复分类区分重下、用户处理、仅保存和不自动开始', () {
    TaskRecoveryKind classify(
      DownloadTaskStatus status, {
      bool fileExists = true,
      bool directoryAuthorized = true,
      int downloaded = 10,
      String destPath = '/tmp/file',
      String? errorCategory,
    }) {
      return task(
        't',
        status: status,
        downloadedBytes: downloaded,
        destPath: destPath,
        errorCategory: errorCategory,
      ).classifyRecovery(
        fileExists: fileExists,
        directoryAuthorized: directoryAuthorized,
      );
    }

    expect(
      classify(DownloadTaskStatus.downloading, fileExists: false),
      TaskRecoveryKind.needsRestart,
    );
    expect(
      classify(DownloadTaskStatus.preparing, destPath: ''),
      TaskRecoveryKind.needsUserAction,
    );
    expect(
      classify(DownloadTaskStatus.downloading, directoryAuthorized: false),
      TaskRecoveryKind.needsUserAction,
    );
    expect(
      classify(DownloadTaskStatus.failed, errorCategory: 'authorizationLost'),
      TaskRecoveryKind.needsUserAction,
    );
    expect(
      classify(DownloadTaskStatus.copyPending),
      TaskRecoveryKind.retrySaveOnly,
    );
    expect(classify(DownloadTaskStatus.paused), TaskRecoveryKind.paused);
    expect(classify(DownloadTaskStatus.failed), TaskRecoveryKind.failed);
    expect(classify(DownloadTaskStatus.queued), TaskRecoveryKind.waiting);
    expect(
      classify(DownloadTaskStatus.preparing),
      TaskRecoveryKind.needsResume,
    );
    expect(
      classify(DownloadTaskStatus.downloading),
      TaskRecoveryKind.needsResume,
    );
    expect(
      classify(DownloadTaskStatus.completed, destPath: ''),
      TaskRecoveryKind.completed,
    );
    expect(classify(DownloadTaskStatus.cancelled), TaskRecoveryKind.cancelled);
  });
}
