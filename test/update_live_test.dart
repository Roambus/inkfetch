import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/update_check.dart';

void main() {
  test(
    '真实 GitHub latest release 可读取',
    () async {
      final result = await checkForUpdate(currentVersion: '0.0.0');
      expect(result, isNotNull);
      expect(result!.latest, isNotEmpty);
      expect(result.hasUpdate, isTrue);
    },
    skip: Platform.environment['INKFETCH_LIVE_UPDATE'] != '1'
        ? '设置 INKFETCH_LIVE_UPDATE=1 后运行真实网络检查'
        : false,
    timeout: const Timeout(Duration(seconds: 30)),
  );
}
