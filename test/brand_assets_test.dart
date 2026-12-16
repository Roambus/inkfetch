import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// 品牌资产与图标的回归检查。
///
/// 这几项都在过去真实出过问题，而且都是「打包之后才发现」的类型：
///   · 界面里的品牌标记用了图标字体之外的图形 → 要保证资源真的存在；
///   · 图标被 tree-shake 掉 → 界面上变成方块；
///   · 首页示例链接指向已删除的文件 → 用户点了下载不到。
void main() {
  group('品牌资产', () {
    test('品牌符号使用应用图标上的水墨猫', () {
      final widgets = File('lib/ui/widgets.dart').readAsStringSync();
      expect(widgets.contains('class BrandMark'), isTrue);
      // 界面标记与应用图标必须是同一张水墨猫，不能换成另画的几何图形。
      expect(widgets.contains("'assets/icon/inkfetch_mark_320.png'"), isTrue);
      expect(widgets.contains('_GlyphPainter'), isFalse);
    });

    test('应用图标源文件仍保留供 Windows/Android 打包使用', () {
      expect(File('assets/icon/inkfetch_mark_320.png').existsSync(), isTrue);
    });
  });

  group('首页示例链接', () {
    test('指向本仓库的示例，其路径真实存在', () {
      final home = File('lib/ui/home_page.dart').readAsStringSync();
      // 抓出仓库内路径的示例（blob/main/... 这种具体文件）
      final matches = RegExp(
        r'github\.com/Roambus/inkfetch/blob/main/([^'
        "'"
        ']+)',
      ).allMatches(home);

      for (final m in matches) {
        final path = m.group(1)!;
        expect(
          File(path).existsSync(),
          isTrue,
          reason: '示例指向 $path，但文件不存在——用户点了会下载失败',
        );
      }
    });

    test('统一搜索覆盖项目、用户、仓库和直链', () {
      final home = File('lib/ui/home_page.dart').readAsStringSync();
      expect(home.contains("'搜索应用'"), isTrue);
      expect(home.contains("'作者仓库'"), isTrue);
      expect(home.contains("'本应用'"), isTrue);
      expect(home.contains("'源码 ZIP'"), isTrue);
      expect(home.contains('AppInfo.exampleRepository'), isTrue);
      expect(home.contains('_RepositoryDetail'), isTrue);
      expect(home.contains('DiscoveryKind.userRepositories'), isTrue);
      expect(home.contains('DiscoveryKind.repositories'), isTrue);
      // HF 与通用直链仍由统一文件结果兼容，不能在重构中删掉。
      expect(home.contains('选择仓库文件'), isTrue);
    });
  });

  group('版本一致性', () {
    test('pubspec 版本与产品主页一致', () {
      final pubspec = File('pubspec.yaml').readAsStringSync();
      final m = RegExp(
        r'^version:\s*([^\s+]+)\+(\d+)',
        multiLine: true,
      ).firstMatch(pubspec);
      expect(m, isNotNull, reason: 'pubspec 里应当有 version');
      final version = m!.group(1)!;

      final page = File('README.md').readAsStringSync();
      expect(
        page.contains('v$version') || page.contains('InkFetch-$version'),
        isTrue,
        reason: 'README 还写着旧版本号，发布时要一起改',
      );
    });

    test('主页下载链接与 version.json 指向同一版本', () {
      final versionJson = File('dist/version.json');
      if (!versionJson.existsSync()) {
        // dist 还没生成时跳过，不算失败
        return;
      }
      final text = versionJson.readAsStringSync();
      final pubspec = File('pubspec.yaml').readAsStringSync();
      final version = RegExp(
        r'^version:\s*([^\s+]+)',
        multiLine: true,
      ).firstMatch(pubspec)!.group(1)!;
      expect(text.contains('"version": "$version"'), isTrue);
    });
  });
}
