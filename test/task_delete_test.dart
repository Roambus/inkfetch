import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/models.dart';
import 'package:inkfetch/core/resume_store.dart';
import 'package:inkfetch/state/app_controller.dart';

/// 「暂停后删除任务」的行为。
///
/// 症状：下载暂停之后把任务删掉，下载界面还是显示原来的下载进度——
/// 半成品文件删了、续传状态删了，界面却像什么都没发生过。
///
/// 根因是删除入口在「正在下载」时直接返回：暂停只是把传输停住，
/// 任务其实还在跑、文件句柄还开着，所以旧实现选择一不做。
/// 结果是用户点了删除，界面毫无反应，旧进度一直挂着。
void main() {
  test('删除未完成文件会清掉进度，暂停中的任务同样能删', () async {
    // 注入文件版续传存储：测试里不碰平台通道。
    final controller = AppController(resume: const FileResumeStore());
    final dir = await Directory.systemTemp.createTemp('inkfetch_del_');
    addTearDown(() => dir.delete(recursive: true));
    final dest = '${dir.path}${Platform.pathSeparator}part.bin';
    await File(dest).writeAsBytes(List<int>.filled(2048, 7));

    controller.snapshot = DownloadSnapshot(
      taskId: 'task-1',
      phase: DownloadPhase.paused,
      filename: 'part.bin',
      destPath: dest,
      downloaded: 2048,
      total: 8192,
      speedBps: 0,
      etaSecs: null,
      elapsedMs: 1000,
      sites: const [],
      chunkMap: const [],
      chunkSize: 0,
      sha256: null,
      error: null,
      savedUri: null,
      progress: 0.25,
    );
    // 暂停中的任务仍然算「在下载」——这正是旧实现把删除挡在门外的原因。
    controller.downloading = true;

    await controller.deleteCurrentPartial();

    expect(
      controller.snapshot,
      isNull,
      reason: '任务删掉后，界面不该再显示原来的下载进度',
    );
    expect(
      File(dest).existsSync(),
      isFalse,
      reason: '半成品文件必须一起删掉',
    );
    expect(controller.downloading, isFalse, reason: '任务不该还占着「在下载」');
  });
}
