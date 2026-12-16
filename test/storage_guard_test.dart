import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/storage_guard.dart';

void main() {
  const guard = StorageGuard();

  test('空间足够时通过，查询失败时不误阻', () {
    expect(
      guard
          .evaluateSpace(
            requiredBytes: 100,
            availableBytes: 200,
            safetyMarginBytes: 10,
          )
          .ok,
      isTrue,
    );
    expect(
      guard.evaluateSpace(requiredBytes: 100, availableBytes: null).ok,
      isTrue,
    );
  });

  test('空间不足时给出需求、可用量和缺口', () {
    final check = guard.evaluateSpace(
      requiredBytes: 1000,
      availableBytes: 1000,
      safetyMarginBytes: 200,
    );
    expect(check.issue, StorageIssue.insufficientSpace);
    expect(check.requiredBytes, 1200);
    expect(check.missingBytes, 200);
    expect(check.userMessage, contains('还差 200 B'));
  });

  test('按平台错误码分类磁盘、权限、占用和只读错误', () {
    expect(
      guard.classifyFileSystemError('write failed', osError: 112),
      StorageIssue.insufficientSpace,
    );
    expect(
      guard.classifyFileSystemError('write failed', osError: 5),
      StorageIssue.permissionDenied,
    );
    expect(
      guard.classifyFileSystemError('write failed', osError: 32),
      StorageIssue.fileLocked,
    );
    expect(
      guard.classifyFileSystemError('write failed', osError: 19),
      StorageIssue.readOnly,
    );
    expect(
      guard.classifyFileSystemError('No space left on device'),
      StorageIssue.insufficientSpace,
    );
    expect(guard.classifyFileSystemError('connection reset'), isNull);
  });

  test('存储大小格式化使用可读单位', () {
    expect(formatStorageBytes(0), '0 B');
    expect(formatStorageBytes(1024), '1.0 KB');
    expect(formatStorageBytes(5 * 1024 * 1024), '5.0 MB');
    expect(formatStorageBytes(1024 * 1024 * 1024), '1.0 GB');
  });
}
