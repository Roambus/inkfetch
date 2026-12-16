import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/models.dart';

void main() {
  test('旧设置 JSON 使用安全的新增默认值', () {
    final settings = AppSettings.fromJson(<String, dynamic>{
      'maxConnections': 24,
      'verifySha': false,
    });
    expect(settings.maxConnections, 24);
    expect(settings.verifySha, isFalse);
    expect(settings.autoResumeUnmeteredOnly, isTrue);
    expect(settings.confirmMobileDataDownload, isTrue);
    expect(settings.mobileDataConfirmThresholdMb, 100);
    expect(settings.maxConcurrentTasks, 2);
    expect(settings.openTransferAfterAdd, isFalse);
    expect(settings.confirmCloseWithActiveTasks, isTrue);
  });

  test('新增设置往返并约束异常并发值', () {
    final settings = AppSettings(
      maxConcurrentTasks: 99,
      mobileDataConfirmThresholdMb: 0,
      reduceMotion: true,
    );
    final restored = AppSettings.fromJson(settings.toJson());
    // fromJson 对越界值进行钳制；toJson 本身不意外改写内存对象。
    expect(restored.maxConcurrentTasks, 3);
    expect(restored.mobileDataConfirmThresholdMb, 0);
    expect(restored.reduceMotion, isTrue);
  });

  test('历史 copyPending 与错误清除可往返', () {
    final entry = HistoryEntry(
      taskId: 't1',
      filename: 'a.bin',
      url: 'https://example.com/a',
      destPath: '/data/a.bin',
      total: 10,
      downloaded: 10,
      speedBps: 1,
      status: 'completed',
      createdAt: DateTime.utc(2026, 12, 10),
      error: 'SAF 空间不足',
      copyPending: true,
      isolatedPath: '/data/a.bin.invalid-1-abcdef123456',
      metrics: const {'rangeRequests': 4, 'networkBytes': 10},
    );
    final json = entry.toJson();
    final restored = HistoryEntry.fromJson(json);
    expect(restored.copyPending, isTrue);
    final saved = restored.copyWith(
      destPath: 'Download/a.bin',
      savedUri: 'content://a',
      copyPending: false,
      clearError: true,
    );
    expect(saved.error, isNull);
    expect(saved.copyPending, isFalse);
    expect(saved.savedUri, 'content://a');
    expect(saved.destPath, 'Download/a.bin');
    expect(saved.url, entry.url);
    expect(saved.isolatedPath, entry.isolatedPath);
    expect(saved.metrics['rangeRequests'], 4);
    expect(saved.metrics['networkBytes'], 10);
  });

  test('历史指标只接受白名单字段，过滤敏感或未知内容', () {
    final entry = HistoryEntry.fromJson(<String, dynamic>{
      'taskId': 'metrics',
      'filename': 'a.bin',
      'url': 'https://example.test/private?token=secret',
      'destPath': '/data/a.bin',
      'createdAt': '2026-01-01T00:00:00.000Z',
      'metrics': <String, dynamic>{
        'rangeRequests': 3,
        'url': 'https://example.test/private?token=secret',
        'headers': <String, String>{'cookie': 'secret'},
      },
    });
    expect(entry.metrics['rangeRequests'], 3);
    expect(entry.metrics.containsKey('url'), isFalse);
    expect(entry.metrics.containsKey('headers'), isFalse);
  });

  test('旧历史 JSON 默认不是 copyPending', () {
    final entry = HistoryEntry.fromJson(<String, dynamic>{
      'taskId': 'old',
      'filename': 'old.bin',
      'url': 'u',
      'destPath': 'd',
      'createdAt': '2026-01-01T00:00:00.000Z',
    });
    expect(entry.copyPending, isFalse);
    expect(HistoryEntry.fromJson(entry.toJson()).copyPending, isFalse);
  });
}
