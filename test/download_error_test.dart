import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/download_error.dart';
import 'package:inkfetch/core/retry_policy.dart';
import 'package:inkfetch/core/storage_guard.dart';

void main() {
  group('TR15.1 十类错误映射与动作', () {
    test('网络断开提供网络检查、重试和换源', () {
      final error = classifyDownloadError(
        const SocketException('Connection reset by peer'),
      );

      expect(error.stage, DownloadErrorStage.network);
      expect(error.category, DownloadErrorCategory.network);
      expect(error.title, '网络连接失败');
      expect(error.description, contains('检查网络'));
      expect(error.actions, contains(DownloadErrorAction.checkNetwork));
      expect(error.actions, contains(DownloadErrorAction.retry));
      expect(error.actions, contains(DownloadErrorAction.switchSource));
      expect(error.actions, contains(DownloadErrorAction.copyDiagnostics));
    });

    test('DNS 失败与普通网络失败区分', () {
      final error = classifyDownloadError(
        const SocketException('Failed host lookup: api.example.com'),
        stage: 'probe',
      );

      expect(error.stage, DownloadErrorStage.probe);
      expect(error.category, DownloadErrorCategory.dns);
      expect(error.actions, contains(DownloadErrorAction.checkNetwork));
      expect(error.actions, contains(DownloadErrorAction.switchSource));
    });

    test('超时提供重试、网络检查和换源', () {
      final error = classifyDownloadError(
        TimeoutException('读取响应超时'),
        stage: 'download',
      );

      expect(error.stage, DownloadErrorStage.network);
      expect(error.category, DownloadErrorCategory.timeout);
      expect(error.actions, contains(DownloadErrorAction.retry));
      expect(error.actions, contains(DownloadErrorAction.checkNetwork));
    });

    test('429 限流提供换源和稍后重试', () {
      final error = classifyDownloadError(
        Exception('HTTP 429 Too Many Requests'),
      );

      expect(error.stage, DownloadErrorStage.http);
      expect(error.category, DownloadErrorCategory.rateLimited);
      expect(error.httpStatus, 429);
      expect(error.actions, contains(DownloadErrorAction.switchSource));
      expect(error.actions, contains(DownloadErrorAction.retry));
      expect(
        error.actions,
        isNot(contains(DownloadErrorAction.chooseDirectory)),
      );
    });

    test('旧 journal 的本地准备中文错误可恢复为存储，不泛化网络拒绝访问', () {
      for (final message in [
        '无法创建下载目录：FileSystemException: Creation failed',
        '原文件已不存在，无法沿用旧断点；点击重试可重新下载',
      ]) {
        final error = classifyDownloadError(message);
        expect(error.stage, DownloadErrorStage.storage, reason: message);
        expect(error.actions, contains(DownloadErrorAction.chooseDirectory));
      }

      final forbidden = classifyDownloadError('HTTP 403 Forbidden：拒绝访问该资源');
      expect(forbidden.stage, DownloadErrorStage.http);
      expect(
        forbidden.actions,
        isNot(contains(DownloadErrorAction.chooseDirectory)),
      );
    });

    test('阶段和用户影响与错误类别一致，可直接展示在主卡片', () {
      final notFound = classifyDownloadError(
        'HTTP 404 Not Found',
        stage: 'http',
      );
      final sha = classifyDownloadError(
        'SHA-256 mismatch',
        stage: 'hash',
        shaMismatch: true,
      );
      final saf = classifyDownloadError(
        'SAF copy failed',
        stage: 'saf',
        copyFailed: true,
      );
      final probe = classifyDownloadError('no usable source', stage: 'probe');

      expect(notFound.stage.label, '服务器响应');
      expect(notFound.userImpact, contains('任务未完成'));
      expect(sha.stage.label, '文件校验');
      expect(sha.userImpact, contains('不会被标记为校验通过或正式完成'));
      expect(saf.stage.label, '保存到所选文件夹');
      expect(saf.userImpact, contains('尚未完成到所选文件夹的保存'));
      expect(probe.stage.label, '链接探测');
      expect(probe.userImpact, contains('尚未确认可用下载源'));
    });

    test('404 提供换源和浏览器确认', () {
      final error = classifyDownloadError(
        HttpException('Not Found', uri: Uri.parse('https://example.com/a')),
        httpStatus: 404,
      );

      expect(error.stage, DownloadErrorStage.http);
      expect(error.category, DownloadErrorCategory.notFound);
      expect(error.httpStatus, 404);
      expect(error.actions, contains(DownloadErrorAction.switchSource));
      expect(error.actions, contains(DownloadErrorAction.browser));
      expect(error.actions, isNot(contains(DownloadErrorAction.retrySave)));
    });

    test('内容不一致优先换源，不建议盲目重试同一来源', () {
      final error = classifyDownloadError(
        Exception('首段内容与基准源不一致，已隔离'),
        stage: 'probe',
      );

      expect(error.stage, DownloadErrorStage.probe);
      expect(error.category, DownloadErrorCategory.contentMismatch);
      expect(error.actions.first, DownloadErrorAction.switchSource);
      expect(error.actions, contains(DownloadErrorAction.browser));
    });

    test('空间不足归入本地存储并提供目录选择', () {
      final error = classifyDownloadError(
        const FileSystemException(
          'writeFrom failed',
          r'C:\Downloads\file.bin',
          OSError('No space left on device', 112),
        ),
      );

      expect(error.stage, DownloadErrorStage.storage);
      expect(error.category, DownloadErrorCategory.insufficientSpace);
      expect(error.title, '保存空间不足');
      expect(error.actions, contains(DownloadErrorAction.chooseDirectory));
      expect(error.actions, contains(DownloadErrorAction.retry));
      expect(error.actions, isNot(contains(DownloadErrorAction.switchSource)));
    });

    test('权限不足不会被误报为镜像失败', () {
      final error = classifyDownloadError(
        const FileSystemException(
          'writeFrom failed',
          '/tmp/file.bin',
          OSError('Permission denied', 5),
        ),
      );

      expect(error.stage, DownloadErrorStage.storage);
      expect(error.category, DownloadErrorCategory.permissionDenied);
      expect(error.actions, contains(DownloadErrorAction.chooseDirectory));
      expect(error.actions, isNot(contains(DownloadErrorAction.switchSource)));
    });

    test('文件占用提供关闭文件后的重试和打开目录', () {
      final error = classifyDownloadError(
        const FileSystemException(
          'writeFrom failed',
          r'C:\Downloads\file.bin',
          OSError('Sharing violation', 32),
        ),
      );

      expect(error.category, DownloadErrorCategory.fileLocked);
      expect(error.description, contains('关闭正在使用目标文件的程序'));
      expect(error.actions, contains(DownloadErrorAction.retry));
      expect(error.actions, contains(DownloadErrorAction.openFolder));
      expect(error.actions, isNot(contains(DownloadErrorAction.switchSource)));
    });

    test('SHA 不匹配进入校验阶段并提供换源', () {
      final error = classifyDownloadError(
        const FormatException('unexpected digest'),
        stage: 'verify',
        shaMismatch: true,
        raw: 'expected=aa actual=bb',
      );

      expect(error.stage, DownloadErrorStage.hash);
      expect(error.category, DownloadErrorCategory.shaMismatch);
      expect(error.title, contains('校验'));
      expect(error.actions, contains(DownloadErrorAction.switchSource));
      expect(error.actions, contains(DownloadErrorAction.retry));
      expect(error.technicalDetails, contains('expected=aa'));
    });

    test('普通 SAF 复制失败只重试保存，不重新下载', () {
      final error = classifyDownloadError(
        Exception('Platform channel disconnected'),
        copyFailed: true,
      );

      expect(error.stage, DownloadErrorStage.saf);
      expect(error.category, DownloadErrorCategory.copyFailed);
      expect(error.actions.first, DownloadErrorAction.retrySave);
      expect(error.actions, contains(DownloadErrorAction.chooseDirectory));
      expect(error.actions, contains(DownloadErrorAction.openFile));
      expect(error.actions, isNot(contains(DownloadErrorAction.switchSource)));
    });
  });

  group('HTTP、存储与现有策略分类', () {
    test('401、403、416 和 5xx 均有匹配类别与动作', () {
      final cases = <int, DownloadErrorCategory>{
        401: DownloadErrorCategory.unauthorized,
        403: DownloadErrorCategory.forbidden,
        404: DownloadErrorCategory.notFound,
        416: DownloadErrorCategory.rangeNotSatisfiable,
        429: DownloadErrorCategory.rateLimited,
        500: DownloadErrorCategory.serverError,
        503: DownloadErrorCategory.serverError,
      };

      for (final entry in cases.entries) {
        final error = classifyDownloadError(
          Exception('request failed'),
          httpStatus: entry.key,
        );
        expect(error.category, entry.value, reason: 'HTTP ${entry.key}');
        expect(error.httpStatus, entry.key);
        expect(error.title, isNotEmpty);
        expect(error.description, isNotEmpty);
        expect(error.actions, isNotEmpty);
        expect(error.technicalDetails, contains('${entry.key}'));
      }
    });

    test('探测阶段的 HTTP 错误保留 probe 阶段', () {
      final error = classifyDownloadError(
        'HTTP 403',
        stage: 'probe',
        httpStatus: 403,
      );

      expect(error.stage, DownloadErrorStage.probe);
      expect(error.category, DownloadErrorCategory.forbidden);
    });

    test('RetryPolicy kind 可直接映射且无需重复解析原始异常', () {
      final limited = classifyDownloadError(
        const RetryDecision(
          kind: DownloadFailureKind.rateLimited,
          retry: false,
          switchSource: true,
          delay: Duration.zero,
        ),
      );
      final locked = classifyDownloadError(DownloadFailureKind.fileLocked);
      final mismatch = classifyDownloadError(
        DownloadFailureKind.contentMismatch,
      );

      expect(limited.category, DownloadErrorCategory.rateLimited);
      expect(limited.stage, DownloadErrorStage.http);
      expect(locked.category, DownloadErrorCategory.fileLocked);
      expect(locked.stage, DownloadErrorStage.storage);
      expect(mismatch.category, DownloadErrorCategory.contentMismatch);
      expect(mismatch.actions, contains(DownloadErrorAction.switchSource));
    });

    test('StorageCheck 保留空间数据和用户说明', () {
      const check = StorageCheck(
        issue: StorageIssue.insufficientSpace,
        requiredBytes: 1200,
        availableBytes: 1000,
      );
      final error = classifyDownloadError(check);

      expect(error.category, DownloadErrorCategory.insufficientSpace);
      expect(error.description, contains('还差 200 B'));
      expect(error.actions, contains(DownloadErrorAction.chooseDirectory));
    });

    test('SAF 授权失效优先映射为重新授权', () {
      final error = classifyDownloadError(
        PlatformExceptionStub('SecurityException: URI permission denied'),
        copyFailed: true,
      );

      expect(error.stage, DownloadErrorStage.saf);
      expect(error.category, DownloadErrorCategory.authorizationLost);
      expect(error.actions, contains(DownloadErrorAction.reauthorize));
      expect(error.actions, contains(DownloadErrorAction.retrySave));
      expect(error.actions, isNot(contains(DownloadErrorAction.switchSource)));
    });

    test('SAF 空间不足支持清理后仅重试保存或换目录', () {
      final error = classifyDownloadError(
        '复制到所选文件夹失败：ENOSPC: No space left on device',
      );

      expect(error.stage, DownloadErrorStage.saf);
      expect(error.category, DownloadErrorCategory.insufficientSpace);
      expect(error.actions, contains(DownloadErrorAction.retrySave));
      expect(error.actions, contains(DownloadErrorAction.chooseDirectory));
      expect(error.actions, isNot(contains(DownloadErrorAction.retry)));
    });

    test('SAF 取消与临时文件丢失不会误导为重新下载成功路径', () {
      final cancelled = classifyDownloadError('用户取消复制');
      final missing = classifyDownloadError(
        '已下载的临时文件不存在，请重新下载',
        copyFailed: true,
      );

      expect(cancelled.category, DownloadErrorCategory.cancelled);
      expect(cancelled.actions, contains(DownloadErrorAction.retrySave));
      expect(missing.category, DownloadErrorCategory.storageUnavailable);
      expect(missing.actions, contains(DownloadErrorAction.retry));
      expect(missing.actions, isNot(contains(DownloadErrorAction.retrySave)));
    });

    test('校验读取失败、打开失败和无可用源均有独立分类', () {
      final verification = classifyDownloadError(
        '校验文件失败：FileSystemException',
        stage: 'verify',
      );
      final launch = classifyDownloadError('openFile failed', stage: 'open');
      final noSource = classifyDownloadError('没有可用下载源');

      expect(verification.category, DownloadErrorCategory.verificationFailed);
      expect(verification.stage, DownloadErrorStage.hash);
      expect(launch.category, DownloadErrorCategory.launchFailed);
      expect(launch.actions, contains(DownloadErrorAction.openFolder));
      expect(noSource.category, DownloadErrorCategory.noSource);
      expect(noSource.stage, DownloadErrorStage.probe);
    });
  });

  group('诊断脱敏与限长', () {
    test('移除 URL userInfo、全部查询参数、令牌、Cookie 和认证头', () {
      const secretValues = [
        'user-password',
        'query-token-secret',
        'signature-secret',
        'header-token-secret',
        'cookie-secret',
        'quoted-cookie-secret',
        'standalone-access-secret',
        'auth-secret',
        'standalone-signature-secret',
      ];
      final error = classifyDownloadError(
        SocketException(
          'GET https://alice:user-password@dl.example.com/assets/app.bin'
          '?access_token=query-token-secret&X-Amz-Signature=signature-secret'
          '&email=alice@example.com failed\n'
          'Authorization: Bearer header-token-secret\n'
          'Cookie: session=cookie-secret; theme=dark\n'
          '{"Cookie": "session=quoted-cookie-secret"}\n'
          'x-access-token: standalone-access-secret\n'
          'auth=auth-secret signature=standalone-signature-secret',
        ),
        httpStatus: 503,
      );
      final details = error.technicalDetails!;
      final diagnostic = error.diagnosticText;

      for (final secret in secretValues) {
        expect(details, isNot(contains(secret)), reason: secret);
        expect(diagnostic, isNot(contains(secret)), reason: secret);
      }
      expect(details, contains('dl.example.com/assets/app.bin'));
      expect(details, contains('503'));
      expect(details, isNot(contains('access_token=')));
      expect(details, isNot(contains('X-Amz-Signature=')));
      expect(details, isNot(contains('alice@example.com')));
      expect(details, contains('[已隐藏]'));
      expect(diagnostic, contains('阶段：服务器响应'));
      expect(diagnostic, contains('类别：serverError'));
    });

    test('敏感键值和本地用户目录被清理，技术详情限制长度', () {
      final longRaw =
          'C:\\Users\\Just\\AppData\\Local\\Temp\\secret.bin '
          'access_token=very-long-token-secret '
          '${'x' * (maxTechnicalDetailsLength * 3)}';
      final error = classifyDownloadError(Exception(longRaw), raw: longRaw);

      expect(error.technicalDetails, isNot(contains('Just')));
      expect(error.technicalDetails, isNot(contains('very-long-token-secret')));
      expect(
        error.technicalDetails!.length,
        lessThanOrEqualTo(maxTechnicalDetailsLength),
      );
      expect(error.technicalDetails, contains('…(已截断)'));
    });

    test('所有动作均有现有控制器绑定，展示字段完整', () {
      for (final action in DownloadErrorAction.values) {
        expect(action.label, isNotEmpty, reason: action.name);
        expect(action.controllerBinding, isNotEmpty, reason: action.name);
      }

      final error = classifyDownloadError(
        '未知异常',
        stage: 'unknown',
        raw: 'plain diagnostic',
      );
      expect(error.userTitle, error.title);
      expect(error.userDescription, error.description);
      expect(error.userMessage, error.description);
      expect(error.details, error.technicalDetails);
      expect(error.recommendedActions, error.actions);
      expect(error.actions.toSet(), hasLength(error.actions.length));
      expect(error.diagnosticText, contains('plain diagnostic'));
    });
  });
}

class PlatformExceptionStub implements Exception {
  final String message;

  const PlatformExceptionStub(this.message);

  @override
  String toString() => message;
}
