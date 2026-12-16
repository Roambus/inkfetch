import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/models.dart';
import 'package:inkfetch/ui/widgets.dart';

/// 速度文案的回归测试。
///
/// 实测（GUI，弱网）：进度条在动，右边却显示 `0 B/s`，看起来像卡死。
/// 原因是限速/换源/校验期间实时速率确实会瞬间归零，而旧代码只会把
/// 0 格式化成 `0 B/s`。现在按阶段给出不同文案。
void main() {
  DownloadSnapshot snapshot({
    required DownloadPhase phase,
    int downloaded = 0,
    int total = 100,
    int speedBps = 0,
    int? verifySpeedBps,
  }) => DownloadSnapshot(
    taskId: 't',
    phase: phase,
    filename: 'a.bin',
    destPath: '/tmp/a.bin',
    downloaded: downloaded,
    total: total,
    speedBps: speedBps,
    etaSecs: null,
    elapsedMs: 0,
    sites: const [],
    chunkMap: const [],
    chunkSize: 1024,
    sha256: null,
    error: null,
    savedUri: null,
    progress: total == 0 ? 0 : downloaded / total,
    verifySpeedBps: verifySpeedBps,
  );

  test('下载中还没有数据时显示等待响应，而不是 0 B/s', () {
    expect(
      transferSpeedText(
        snapshot(phase: DownloadPhase.downloading, downloaded: 30),
      ),
      '等待响应',
    );
  });

  test('字节已经收满但阶段仍是下载中时显示收尾中', () {
    expect(
      transferSpeedText(
        snapshot(phase: DownloadPhase.downloading, downloaded: 100, total: 100),
      ),
      '收尾中',
    );
  });

  test('有速度时照常显示速率', () {
    final text = transferSpeedText(
      snapshot(
        phase: DownloadPhase.downloading,
        downloaded: 30,
        speedBps: 2 * 1024 * 1024,
      ),
    );
    expect(text, contains('MB/s'));
  });

  test('校验阶段没有校验速度时显示校验中', () {
    expect(
      transferSpeedText(
        snapshot(phase: DownloadPhase.verifying, downloaded: 100, total: 100),
      ),
      '校验中',
    );
  });

  test('暂停等其它阶段仍回落成 0 B/s，不伪造进行中', () {
    expect(
      transferSpeedText(snapshot(phase: DownloadPhase.paused, downloaded: 40)),
      '0 B/s',
    );
  });
}
