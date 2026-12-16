import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/cli.dart';

/// 版本号在三个地方各有一份，必须同步：
///   1. pubspec.yaml（Flutter 构建用）
///   2. lib/core/cli.dart 的 kCliAppVersion（CLI 在引擎启动前就退出，
///      拿不到 PackageInfo，只能硬编码）
///   3. 产品主页与 dist/version.json（发版脚本生成）
///
/// 第 2 处最容易被忘：改了 pubspec 忘了改 cli，`--version` 就会报旧版本。
/// 这个测试把它变成编译期就发现的错误。
void main() {
  group('版本号一致性', () {
    test('CLI 硬编码版本与 pubspec 一致', () {
      final pubspec = File('pubspec.yaml').readAsStringSync();
      final match = RegExp(
        r'^version:\s*([^\s+]+)\+(\d+)',
        multiLine: true,
      ).firstMatch(pubspec);
      expect(match, isNotNull, reason: 'pubspec.yaml 应当有 version');
      final pubspecVersion = match!.group(1)!;

      expect(
        kCliAppVersion,
        pubspecVersion,
        reason:
            'lib/core/cli.dart 的 kCliAppVersion（$kCliAppVersion）'
            '与 pubspec.yaml（$pubspecVersion）不一致。'
            '改版本号时两个地方都要改——CLI 在引擎启动前退出，拿不到 PackageInfo。',
      );
    });

    test('CLI 版本号是合法的语义版本', () {
      expect(
        RegExp(r'^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?$').hasMatch(kCliAppVersion),
        isTrue,
        reason: 'kCliAppVersion 应当是 x.y.z 或 x.y.z-预发布 形式，实际是 $kCliAppVersion',
      );
    });

    test('用法文本里出现的版本与常量一致', () {
      // 防止改了常量却忘了改 usage 字符串里的那一处
      expect(kCliUsage.contains(kCliAppVersion), isTrue);
    });
  });

  group('CLI 常量', () {
    test('应用名不为空且无空白', () {
      expect(kCliAppName.trim(), kCliAppName);
      expect(kCliAppName, isNotEmpty);
    });

    test('默认最大连接数与 AppSettings 默认值同量级', () {
      // 不直接 import AppSettings 是为了让这条测试只盯 CLI 自身；
      // 32 是历史默认值，改它要同时改设置默认值。
      expect(kCliMaxConnections, greaterThan(0));
      expect(kCliMaxConnections, lessThanOrEqualTo(64));
    });
  });
}
