import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/cli.dart';
import 'package:inkfetch/core/models.dart';
import 'package:inkfetch/core/site_parser.dart';

/// 收集输出的假 IO，用来断言「stdout 只有一行 JSON」这类约定。
class _Recorder {
  final StringBuffer out = StringBuffer();
  final StringBuffer err = StringBuffer();

  CliIo io({String cwd = '/tmp/work', String? downloadDir}) => CliIo(
    writeOut: out.write,
    writeErr: err.write,
    cwd: cwd,
    downloadDir: downloadDir,
  );

  List<String> get outLines =>
      out.toString().split('\n').where((line) => line.isNotEmpty).toList();

  List<String> get errLines =>
      err.toString().split('\n').where((line) => line.isNotEmpty).toList();
}

void main() {
  group('参数解析：基本命令', () {
    test('空参数返回 null，表示走 UI', () {
      expect(parseCliArgs(const []), isNull);
      // 空白参数不算「没有参数」，会撞上未知参数报错。
      expect(() => parseCliArgs(const ['']), throwsA(isA<CliUsageException>()));
    });

    test('--url 解析出下载命令', () {
      final args = parseCliArgs([
        '--url',
        'https://github.com/o/r/releases/download/v1/a.zip',
      ])!;
      expect(args.command, CliCommand.download);
      expect(args.url, contains('github.com'));
      expect(args.out, isNull);
      expect(args.json, isFalse);
      expect(args.verifySha, isTrue, reason: '默认必须校验 SHA-256');
    });

    test('--probe / --list-mirrors / --version / --help 各自成命令', () {
      expect(
        parseCliArgs(['--probe', 'https://github.com/o/r'])!.command,
        CliCommand.probe,
      );
      expect(parseCliArgs(['--list-mirrors'])!.command, CliCommand.listMirrors);
      expect(parseCliArgs(['--version'])!.command, CliCommand.version);
      expect(parseCliArgs(['--help'])!.command, CliCommand.help);
      expect(parseCliArgs(['-h'])!.command, CliCommand.help);
    });

    test('--no-verify 关闭校验，--json 打开机器可读输出', () {
      final args = parseCliArgs([
        '--url',
        'https://github.com/o/r/archive/main.zip',
        '--no-verify',
        '--json',
      ])!;
      expect(args.verifySha, isFalse);
      expect(args.json, isTrue);
    });

    test('链接两侧空白会被去掉', () {
      final args = parseCliArgs([
        '--url',
        '  https://github.com/o/r/archive/main.zip  ',
      ])!;
      expect(args.url, 'https://github.com/o/r/archive/main.zip');
    });
  });

  group('参数解析：错误路径', () {
    test('--url 缺值', () {
      expect(
        () => parseCliArgs(['--url']),
        throwsA(
          isA<CliUsageException>().having(
            (e) => e.message,
            'message',
            contains('缺少取值'),
          ),
        ),
      );
    });

    test('--out / --probe 缺值', () {
      expect(() => parseCliArgs(['--out']), throwsA(isA<CliUsageException>()));
      expect(
        () => parseCliArgs(['--probe']),
        throwsA(isA<CliUsageException>()),
      );
    });

    test('--url 后面紧跟另一个参数 = 缺值', () {
      expect(
        () => parseCliArgs(['--url', '--json']),
        throwsA(
          isA<CliUsageException>().having(
            (e) => e.message,
            'message',
            allOf(contains('--url'), contains('缺少取值')),
          ),
        ),
      );
    });

    test('--url 取了空字符串也算缺值', () {
      expect(
        () => parseCliArgs(['--url', '']),
        throwsA(isA<CliUsageException>()),
      );
      // --out 的空值同样拒绝。
      expect(
        () => parseCliArgs(['--url', 'https://github.com/o/r', '--out', '']),
        throwsA(isA<CliUsageException>()),
      );
    });

    test('重复参数报错', () {
      expect(
        () => parseCliArgs([
          '--url',
          'https://github.com/a/b',
          '--url',
          'https://github.com/c/d',
        ]),
        throwsA(
          isA<CliUsageException>().having(
            (e) => e.message,
            'message',
            contains('重复'),
          ),
        ),
      );
      expect(
        () => parseCliArgs(['--list-mirrors', '--out', '/a', '--out', '/b']),
        throwsA(isA<CliUsageException>()),
      );
    });

    test('未知参数报错，不静默忽略', () {
      expect(
        () => parseCliArgs(['--url', 'https://github.com/o/r', '--wat']),
        throwsA(
          isA<CliUsageException>().having(
            (e) => e.message,
            'message',
            contains('未知参数'),
          ),
        ),
      );
      expect(
        () => parseCliArgs(['--list-mirrors', '--jsn']),
        throwsA(isA<CliUsageException>()),
      );
    });

    test('位置参数（裸链接）报错并提示写在 --url 之后', () {
      expect(
        () => parseCliArgs(['https://github.com/o/r']),
        throwsA(
          isA<CliUsageException>().having(
            (e) => e.message,
            'message',
            contains('--url'),
          ),
        ),
      );
    });

    test('只有 --json 没有操作', () {
      expect(
        () => parseCliArgs(['--json']),
        throwsA(
          isA<CliUsageException>().having(
            (e) => e.message,
            'message',
            contains('缺少操作'),
          ),
        ),
      );
    });

    test('互斥命令不能组合', () {
      expect(
        () => parseCliArgs([
          '--url',
          'https://github.com/o/r',
          '--probe',
          'https://github.com/o/r',
        ]),
        throwsA(
          isA<CliUsageException>().having(
            (e) => e.message,
            'message',
            contains('不能同时使用'),
          ),
        ),
      );
      expect(
        () => parseCliArgs(['--version', '--list-mirrors']),
        throwsA(isA<CliUsageException>()),
      );
    });
  });

  group('--json 与 --help 组合', () {
    test('--help --json 只输出一行 JSON，且带用法', () {
      final args = parseCliArgs(['--help', '--json'])!;
      expect(args.command, CliCommand.help);
      expect(args.json, isTrue);
    });

    test('--help 优先于其他命令，不因组合报错', () {
      final args = parseCliArgs([
        '--help',
        '--url',
        'https://github.com/o/r',
        '--json',
      ])!;
      expect(args.command, CliCommand.help);
      expect(args.json, isTrue);
      // 只写 --help 而不给 --url 的值，仍然是「缺值」错误：
      // 参数解析阶段不猜用户意图。
      expect(
        () => parseCliArgs(['--help', '--url']),
        throwsA(isA<CliUsageException>()),
      );
    });

    test('--help 之后的多余参数仍要报错（不被 --help 吞掉）', () {
      expect(
        () => parseCliArgs(['--help', '--wat']),
        throwsA(isA<CliUsageException>()),
      );
    });
  });

  group('--out 相对路径 vs 绝对路径', () {
    test('Windows 绝对路径原样保留（盘符大写化）', () {
      expect(
        resolveCliPath(r'd:\downloads', cwd: r'C:\work', isWindows: true),
        r'D:\downloads',
      );
      expect(
        resolveCliPath(r'C:\a\b', cwd: r'D:\work', isWindows: true),
        r'C:\a\b',
      );
    });

    test('Windows 相对路径按 cwd 解析', () {
      expect(
        resolveCliPath(r'out', cwd: r'C:\work', isWindows: true),
        r'C:\work\out',
      );
      expect(
        resolveCliPath(r'..\up\x', cwd: r'C:\work\sub', isWindows: true),
        r'C:\work\up\x',
      );
      // `..` 不会把盘符吃穿。
      expect(
        resolveCliPath(r'..\..\..\a', cwd: r'C:\work', isWindows: true),
        r'C:\a',
      );
      // 正斜杠在 Windows 上也接受。
      expect(
        resolveCliPath('out/sub', cwd: r'C:\work', isWindows: true),
        r'C:\work\out\sub',
      );
    });

    test('Windows 无盘符根路径按当前盘解析', () {
      expect(
        resolveCliPath(r'\rooted\dir', cwd: r'C:\work', isWindows: true),
        r'C:\rooted\dir',
      );
    });

    test('Windows 盘符根目录补分隔符', () {
      expect(resolveCliPath(r'C:\', cwd: r'D:\w', isWindows: true), r'C:\');
      expect(resolveCliPath(r'C:', cwd: r'D:\w', isWindows: true), r'C:\');
    });

    test('UNC 路径保留服务器与共享名前缀', () {
      // 回归：`\\server\share\x`.split(RegExp('[\\\\/]+')) 会产出开头的空串，
      // 早期版本按下标取，把 server 当成了 share（`\\share\x`）。
      expect(
        resolveCliPath(r'\\server\share\tmp', cwd: r'C:\work', isWindows: true),
        r'\\server\share\tmp',
      );
      expect(
        resolveCliPath(r'\\server\share', cwd: r'C:\work', isWindows: true),
        r'\\server\share',
      );
      expect(
        resolveCliPath('//server/share/t', cwd: r'C:\work', isWindows: true),
        r'\\server\share\t',
      );
      expect(
        () => resolveCliPath(r'\\server', cwd: r'C:\work', isWindows: true),
        throwsA(isA<CliUsageException>()),
      );
      expect(
        () => resolveCliPath(r'\\', cwd: r'C:\work', isWindows: true),
        throwsA(isA<CliUsageException>()),
      );
    });

    test('POSIX 绝对路径与相对路径', () {
      expect(
        resolveCliPath('/tmp/a', cwd: '/home/u', isWindows: false),
        '/tmp/a',
      );
      expect(
        resolveCliPath('a/b', cwd: '/home/u', isWindows: false),
        '/home/u/a/b',
      );
      expect(
        resolveCliPath('../x', cwd: '/home/u/p', isWindows: false),
        '/home/u/x',
      );
    });

    test('空路径被拒绝', () {
      expect(
        () => resolveCliPath('   ', cwd: '/home/u', isWindows: false),
        throwsA(isA<CliUsageException>()),
      );
    });
  });

  group('CLI 输出约定', () {
    test('--version --json 的 stdout 只有一行合法 JSON', () async {
      final recorder = _Recorder();
      final code = await runCli(['--version', '--json'], io: recorder.io());

      expect(code, CliExit.ok);
      expect(recorder.err.toString(), isEmpty);
      expect(recorder.outLines, hasLength(1), reason: 'stdout 必须只有一行');
      final json = jsonDecode(recorder.outLines.single) as Map<String, dynamic>;
      expect(json['ok'], isTrue);
      expect(json['version'], kCliAppVersion);
      expect(json['name'], 'InkFetch');
    });

    test('--version（非 json）走 stdout，是给人看的', () async {
      final recorder = _Recorder();
      final code = await runCli(['--version'], io: recorder.io());
      expect(code, CliExit.ok);
      expect(recorder.out.toString(), contains('InkFetch'));
      expect(recorder.out.toString(), contains(kCliAppVersion));
    });

    test('--help --json 是单行 JSON，且带 usage 与退出码表', () async {
      final recorder = _Recorder();
      final code = await runCli(['--help', '--json'], io: recorder.io());

      expect(code, CliExit.ok);
      expect(recorder.err.toString(), isEmpty);
      expect(recorder.outLines, hasLength(1));
      final json = jsonDecode(recorder.outLines.single) as Map<String, dynamic>;
      expect(json['ok'], isTrue);
      expect(json['usage'], contains('--url'));
      expect(json['exitCodes'], {
        'ok': 0,
        'badArgs': 1,
        'downloadFailed': 2,
        'verifyFailed': 3,
      });
    });

    test('--help（非 json）打印用法到 stdout', () async {
      final recorder = _Recorder();
      final code = await runCli(['--help'], io: recorder.io());
      expect(code, CliExit.ok);
      expect(recorder.out.toString(), contains('用法'));
      expect(recorder.out.toString(), contains('--no-verify'));
    });

    test('--list-mirrors --json 是单行 JSON，含全部镜像', () async {
      final recorder = _Recorder();
      final code = await runCli([
        '--list-mirrors',
        '--json',
      ], io: recorder.io());

      expect(code, CliExit.ok);
      expect(recorder.outLines, hasLength(1));
      final json = jsonDecode(recorder.outLines.single) as Map<String, dynamic>;
      expect(json['ok'], isTrue);
      final mirrors = json['mirrors'] as List<dynamic>;
      expect(mirrors.length, json['count']);
      expect(mirrors.length, greaterThan(100));
      final official = mirrors.cast<Map<String, dynamic>>().firstWhere(
        (m) => m['id'] == 'official',
      );
      expect(official['lane'], 'official');
      expect(official['supports'], contains('release'));
    });

    test('--list-mirrors（非 json）打印表格', () async {
      final recorder = _Recorder();
      final code = await runCli(['--list-mirrors'], io: recorder.io());
      expect(code, CliExit.ok);
      expect(recorder.out.toString(), contains('official'));
      expect(recorder.out.toString(), contains('GhProxy'));
    });

    test('参数错误：退出码 1、用法进 stderr、stdout 保持干净', () async {
      final recorder = _Recorder();
      final code = await runCli(['--nope'], io: recorder.io());

      expect(code, CliExit.badArgs);
      expect(recorder.out.toString(), isEmpty);
      expect(recorder.err.toString(), contains('未知参数'));
      expect(recorder.err.toString(), contains('用法'));
    });

    test('参数错误 + --json：stdout 仍是一行失败 JSON', () async {
      final recorder = _Recorder();
      final code = await runCli(['--url', '--json'], io: recorder.io());

      expect(code, CliExit.badArgs);
      expect(recorder.outLines, hasLength(1));
      final json = jsonDecode(recorder.outLines.single) as Map<String, dynamic>;
      expect(json['ok'], isFalse);
      expect(json['code'], CliExit.badArgs);
      expect(json['error'], contains('--url'));
    });
  });

  group('下载参数的边界（不联网）', () {
    test('--out 指向文件时报参数错误', () async {
      final dir = await Directory.systemTemp.createTemp('inkfetch_cli_');
      addTearDown(() {
        try {
          dir.deleteSync(recursive: true);
        } catch (_) {}
      });
      final file = File('${dir.path}${Platform.pathSeparator}not-a-dir');
      await file.writeAsString('x');

      final recorder = _Recorder();
      final code = await runCli([
        '--url',
        'https://github.com/o/r/archive/main.zip',
        '--out',
        file.path,
        '--json',
      ], io: recorder.io(downloadDir: dir.path));

      expect(code, CliExit.badArgs);
      final json = jsonDecode(recorder.outLines.single) as Map<String, dynamic>;
      expect(json['ok'], isFalse);
      expect(json['code'], CliExit.badArgs);
      expect(json['error'], contains('需要一个目录'));
    });

    test('非法链接报参数错误而不是崩栈', () async {
      // 注意：这里**必须**用「压根无法解析」的输入，不能用未知域名。
      // 未知域名现在走通用直链（任意 http(s) 都支持），CLI 会真的去
      // 联网探测，既慢又不稳，语义也不再是「参数错误」。
      final recorder = _Recorder();
      final code = await runCli([
        '--url',
        'https://',
        '--json',
      ], io: recorder.io());

      expect(code, CliExit.badArgs);
      final json = jsonDecode(recorder.outLines.single) as Map<String, dynamic>;
      expect(json['ok'], isFalse);
      expect(json['error'], contains('链接'));
    });

    test('未知域名的直链不再是参数错误（通用直链）', () async {
      // 行为变更的边界说明：未知域名能过解析这一关。
      // 这里只断言「解析不抛 UrlParseException」这一层，不去跑真正的
      // 联网下载 —— 否则测试会变成一次真实的互联网请求。
      expect(
        () => parseSiteUrl('https://example.com/not-github.zip'),
        returnsNormally,
      );
      final parsed = parseSiteUrl('https://example.com/not-github.zip');
      expect(parsed.kind, UrlKind.generic);
      expect(parsed.site, SiteKind.other);
    });
  });

  group('shouldRunCli', () {
    test('没有参数一律走 UI', () {
      expect(shouldRunCli(const []), isFalse);
    });

    test('桌面端有参数才走 CLI', () {
      final expected =
          Platform.isWindows || Platform.isLinux || Platform.isMacOS;
      expect(shouldRunCli(const ['--version']), expected);
    });
  });
}
