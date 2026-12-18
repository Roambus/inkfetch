/// InkFetch 命令行模式：参数解析 + 运行逻辑。
///
/// 入口在 `lib/main.dart`：桌面端只要启动参数非空就先走这里，跑完直接
/// `exit(code)`，不创建窗口、也不构建任何界面树。Flutter 引擎本身仍会被
/// 桌面嵌入层初始化（`--version` 实测 ~20ms、峰值内存 120MB 左右），
/// 这部分开销要真正省掉得另出一个 `dart compile exe` 的纯命令行产物。
///
/// 设计上刻意做成「自带 IO 的纯逻辑」：所有输出都经过 [CliIo]，因此
/// `--help` / `--version` / `--list-mirrors` 以及参数错误路径都能在
/// `flutter test` 里离线验证，不需要真的起一个进程。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import 'downloader.dart';
import 'format.dart';
import 'github_api.dart' show kGitHubApiOrigin;
import 'github_user.dart';
import 'mirrors.dart';
import 'models.dart';
import 'probe.dart';
import 'remote_choices.dart';
import 'resume_store.dart';
import 'site_parser.dart';

/// 显示名与版本号。
///
/// 这里手写版本而不是读 `PackageInfo`：那条路要 MethodChannel，而 CLI
/// 分支在引擎启动之前就退出了，拿不到。改版本时与 `pubspec.yaml` 同步。
const String kCliAppName = 'InkFetch';
const String kCliAppVersion = '3.4.0-beta.11';

/// CLI 用的最大连接数，与 `AppSettings.maxConnections` 的默认值保持一致。
///
/// 不读用户设置：设置在注册表 / shared_preferences 里，两边都要平台通道，
/// CLI 阶段拿不到。命令行要可预测，用固定的默认值比读一半状态更好。
const int kCliMaxConnections = 32;

/// 退出码。0 成功、1 参数错误、2 下载失败、3 校验失败。
abstract final class CliExit {
  static const int ok = 0;
  static const int badArgs = 1;
  static const int downloadFailed = 2;
  static const int verifyFailed = 3;
}

const String kCliUsage =
    '''
墨取 InkFetch $kCliAppVersion — 命令行

用法
  InkFetch.exe --url <链接> [--out <目录>] [--no-verify] [--json]
  InkFetch.exe --probe <链接> [--json]
  InkFetch.exe --list <链接> [--json] [--all-repos]
  InkFetch.exe --list-mirrors [--json]
  InkFetch.exe --version [--json]
  InkFetch.exe --help [--json]

参数
  --url <链接>      下载 GitHub 文件 / Release 资产 / 仓库压缩包 / Gist
  --list <链接>     列出这个链接下可以下载的内容（仓库快照 / Release 资产）；
                    给用户页链接（https://github.com/<账号>）时列出该账号的仓库
                    与每个仓库的最新稳定版 / 预览版
  --all-repos       --list 用户页时连归档 / fork 仓库一起列出（默认隐藏）
  --probe <链接>    只探测可用镜像与线程分配，不下载
  --out <目录>      保存目录；相对路径按当前工作目录解析，默认系统下载目录
  --no-verify       跳过 SHA-256 校验（默认开启；跳过时 sha256 字段为 null）
  --json            stdout 只输出一行 JSON，日志与进度一律走 stderr
  --list-mirrors    列出内置镜像源
  --version         打印版本
  --help            打印本帮助

退出码
  0 成功   1 参数错误   2 下载失败（含被中断）   3 SHA-256 校验失败
''';

enum CliCommand { download, probe, list, listMirrors, version, help }

const Map<CliCommand, String> _commandFlags = {
  CliCommand.download: '--url',
  CliCommand.probe: '--probe',
  CliCommand.list: '--list',
  CliCommand.listMirrors: '--list-mirrors',
  CliCommand.version: '--version',
  CliCommand.help: '--help',
};

/// 参数错误。[message] 会原样写给用户。
class CliUsageException implements Exception {
  final String message;
  CliUsageException(this.message);

  @override
  String toString() => message;
}

/// 解析后的命令行参数。
class CliArgs {
  final CliCommand command;

  /// 下载或探测的目标链接（`--url` / `--probe`）。
  final String? url;

  /// `--out` 的原始值，尚未解析成绝对路径（解析在运行时做，见
  /// [resolveCliPath]）。null 表示用系统下载目录。
  final String? out;

  final bool json;

  /// 是否校验 SHA-256。默认 true，`--no-verify` 置 false。
  final bool verifySha;

  /// `--list` 用户页时是否连归档 / fork 仓库一起列出。
  ///
  /// 默认 false：归档仓库不会再发新版，fork 是别人的代码复制，
  /// 把它们列出来既占屏幕也白花每个仓库一次 API 请求。
  final bool allRepos;

  const CliArgs({
    required this.command,
    this.url,
    this.out,
    this.json = false,
    this.verifySha = true,
    this.allRepos = false,
  });

  @override
  String toString() =>
      'CliArgs(${command.name}, url: $url, out: $out, json: $json, '
      'verifySha: $verifySha, allRepos: $allRepos)';
}

/// 桌面端才有命令行。
bool get cliSupportedPlatform =>
    Platform.isWindows || Platform.isLinux || Platform.isMacOS;

/// 是否应该走命令行分支：桌面端且带了参数。
///
/// Android 上即使有参数也继续走 UI，行为与以前完全一致。
bool shouldRunCli(List<String> args) => args.isNotEmpty && cliSupportedPlatform;

/// 解析命令行参数。
///
/// 空参数返回 null，表示「没有命令行操作，走 UI」。其余情况要么返回
/// 完整结果，要么抛 [CliUsageException]——绝不静默忽略未知参数。
CliArgs? parseCliArgs(List<String> argv) {
  if (argv.isEmpty) return null;

  String? url;
  String? probeUrl;
  String? listUrl;
  String? out;
  var json = false;
  var noVerify = false;
  var help = false;
  var version = false;
  var listMirrors = false;
  var allRepos = false;

  var index = 0;
  while (index < argv.length) {
    final arg = argv[index];
    switch (arg) {
      case '--url':
        if (url != null) throw CliUsageException('--url 重复指定，只能给一个链接');
        final (value, next) = _valueOf(argv, index, '--url');
        url = value;
        index = next;
      case '--probe':
        if (probeUrl != null) throw CliUsageException('--probe 重复指定，只能给一个链接');
        final (value, next) = _valueOf(argv, index, '--probe');
        probeUrl = value;
        index = next;
      case '--out':
        if (out != null) throw CliUsageException('--out 重复指定，只能给一个目录');
        final (value, next) = _valueOf(argv, index, '--out');
        out = value;
        index = next;
      case '--json':
        json = true;
        index++;
      case '--no-verify':
        noVerify = true;
        index++;
      case '--list-mirrors':
        listMirrors = true;
        index++;
      case '--all-repos':
        allRepos = true;
        index++;
      case '--list':
        if (listUrl != null) {
          throw CliUsageException('--list 重复指定，只能给一个链接');
        }
        final (value, next) = _valueOf(argv, index, '--list');
        listUrl = value;
        index = next;
      case '--version':
        version = true;
        index++;
      case '--help' || '-h':
        help = true;
        index++;
      default:
        if (arg.startsWith('-')) {
          throw CliUsageException('未知参数：$arg');
        }
        throw CliUsageException('无法识别的参数：$arg（链接请写在 --url 之后）');
    }
  }

  // --help 优先：用户只想知道怎么用，不必再校验别的组合。
  if (help) {
    return CliArgs(
      command: CliCommand.help,
      out: out,
      json: json,
      verifySha: !noVerify,
      allRepos: allRepos,
    );
  }

  final commands = <CliCommand>[
    if (url != null) CliCommand.download,
    if (probeUrl != null) CliCommand.probe,
    if (listUrl != null) CliCommand.list,
    if (listMirrors) CliCommand.listMirrors,
    if (version) CliCommand.version,
  ];
  if (commands.isEmpty) {
    throw CliUsageException(
      '缺少操作：需要 --url / --probe / --list / --list-mirrors / --version / --help 之一',
    );
  }
  if (commands.length > 1) {
    final flags = commands.map((c) => _commandFlags[c]).join(' 与 ');
    throw CliUsageException('不能同时使用 $flags');
  }

  final command = commands.single;
  // --all-repos 只在「列用户页仓库」时有意义。静默忽略会让用户以为
  // 过滤器生效了，实际没有——参数错误比无声行为差异好。
  if (allRepos && command != CliCommand.list) {
    throw CliUsageException('--all-repos 只能和 --list 一起用');
  }
  final target = switch (command) {
    CliCommand.download => url,
    CliCommand.probe => probeUrl,
    CliCommand.list => listUrl,
    _ => null,
  };
  if (target != null) {
    if (target.trim().isEmpty) {
      throw CliUsageException('${_commandFlags[command]} 的链接不能为空');
    }
  }

  return CliArgs(
    command: command,
    url: target?.trim(),
    out: out,
    json: json,
    verifySha: !noVerify,
    allRepos: allRepos,
  );
}

/// 取 `--flag value` 里的 value，返回 (值, 下一个待处理下标)。
(String, int) _valueOf(List<String> argv, int index, String flag) {
  final next = index + 1;
  if (next >= argv.length) {
    throw CliUsageException('$flag 缺少取值');
  }
  final value = argv[next];
  if (value.isEmpty) {
    throw CliUsageException('$flag 缺少取值');
  }
  // 下一个 token 又是个长参数，说明这个 flag 根本没拿到值。
  if (value.startsWith('--')) {
    throw CliUsageException('$flag 缺少取值（后面紧跟的是 $value）');
  }
  return (value, next + 1);
}

// ─────────────────────────── 路径解析 ───────────────────────────

/// 把 `--out` 的值解析成绝对路径。
///
/// 纯函数，不碰磁盘，因此可以在测试里用任意 cwd 验证：相对路径按 [cwd]
/// 解析、`.` / `..` 归一化、盘符与 UNC 前缀原样保留。
String resolveCliPath(
  String raw, {
  required String cwd,
  required bool isWindows,
}) {
  final value = raw.trim();
  if (value.isEmpty) throw CliUsageException('路径不能为空');
  final sep = isWindows ? r'\' : '/';
  final splitter = isWindows ? RegExp(r'[\\/]+') : RegExp(r'/+');

  final String root;
  final String rest;
  if (!isWindows) {
    if (value.startsWith('/')) {
      root = '/';
      rest = value;
    } else {
      return resolveCliPath('$cwd/$value', cwd: cwd, isWindows: false);
    }
  } else {
    final drive = RegExp(r'^([A-Za-z]):(.*)$').firstMatch(value);
    if (drive != null) {
      root = '${drive.group(1)!.toUpperCase()}:';
      rest = drive.group(2)!;
    } else if (value.startsWith(r'\\') || value.startsWith('//')) {
      // UNC 路径：\\server\share\sub。注意先去掉前导空串——
      // `\\server\share`.split(RegExp(r'[\\/]+')) 会产出 ['', 'server', 'share']，
      // 直接按下标取会把 server 当成 share。
      final parts = value
          .split(splitter)
          .where((part) => part.isNotEmpty)
          .toList();
      if (parts.length < 2) {
        throw CliUsageException('UNC 路径不完整：$value');
      }
      root = '$sep$sep${parts[0]}$sep${parts[1]}';
      rest = parts.skip(2).join(sep);
    } else if (value.startsWith(r'\') || value.startsWith('/')) {
      // 只有根、没有盘符：按当前盘解析。
      root = _windowsDriveOf(cwd);
      rest = value;
    } else {
      return resolveCliPath('$cwd$sep$value', cwd: cwd, isWindows: true);
    }
  }

  final segments = <String>[];
  for (final part in rest.split(splitter)) {
    if (part.isEmpty || part == '.') continue;
    if (part == '..') {
      if (segments.isNotEmpty) segments.removeLast();
      continue;
    }
    segments.add(part);
  }
  if (segments.isEmpty) {
    if (isWindows && RegExp(r'^[A-Za-z]:$').hasMatch(root)) return '$root$sep';
    return root.isEmpty ? sep : root;
  }
  if (root.isEmpty) return segments.join(sep);
  if (root.endsWith(sep)) return '$root${segments.join(sep)}';
  return '$root$sep${segments.join(sep)}';
}

String _windowsDriveOf(String path) {
  final match = RegExp(r'^([A-Za-z]):').firstMatch(path);
  return match == null ? 'C:' : '${match.group(1)!.toUpperCase()}:';
}

// ─────────────────────────── IO 抽象 ───────────────────────────

/// CLI 的输出通道。
///
/// 生产环境接真正的 stdout / stderr；测试里接 StringBuffer，这样
/// 「stdout 只有一行 JSON」这种约定可以被直接断言。
class CliIo {
  final void Function(String text) writeOut;
  final void Function(String text) writeErr;

  /// 解析 `--out` 相对路径时用的工作目录。
  final String cwd;

  /// 默认下载目录（测试可注入）；null 表示运行时自己找。
  final String? downloadDir;

  /// GitHub API 起点（测试指向本地假服务器用）；null 表示官方地址。
  ///
  /// 只有 `--list` 会用到。命令行在启动时连 Flutter 引擎都没有，
  /// 读不到用户设置，所以这个口子纯粹是为了让「列 Release / 列用户仓库」
  /// 这条链路能在 `flutter test` 里离线跑通，不引入新的行为分支。
  final String? gitHubApiOrigin;

  /// HF 站点起点，同上。
  final String? hfOrigin;

  const CliIo({
    required this.writeOut,
    required this.writeErr,
    required this.cwd,
    this.downloadDir,
    this.gitHubApiOrigin,
    this.hfOrigin,
  });

  factory CliIo.system() {
    // 管道随时可能被对面关掉（`... | head`、PowerShell 的
    // `$v = & InkFetch.exe ...` 提前结束读取）。Dart 的 stdout 是同步写，
    // 断管会抛 FileSystemException，未捕获时整场下载已经完成却打印一段
    // 堆栈并以非零码退出——脚本会以为下载失败。这里一次性吞掉写失败，
    // 后面所有输出都变成空操作。
    var outBroken = false;
    var errBroken = false;
    return CliIo(
      writeOut: (text) {
        if (outBroken) return;
        try {
          stdout.write(text);
        } catch (_) {
          outBroken = true;
        }
      },
      writeErr: (text) {
        if (errBroken) return;
        try {
          stderr.write(text);
        } catch (_) {
          errBroken = true;
        }
      },
      cwd: Directory.current.path,
    );
  }

  /// 把注入的站点起点包装成 [RemoteChoiceOptions]；没注入就用默认值。
  ///
  /// `hfOrigin` 只在测试注入时才给：给 null 才能落到内置的镜像回退链，
  /// 硬写成 `kHfOrigin` 会把「官方挂了换镜像」这条路径关掉。
  RemoteChoiceOptions get remoteChoiceOptions => RemoteChoiceOptions(
    gitHubApiOrigin: gitHubApiOrigin ?? kGitHubApiOrigin,
    hfOrigin: hfOrigin,
  );
}

// ─────────────────────────── 运行入口 ───────────────────────────

/// 跑一条命令行，返回进程退出码。
Future<int> runCli(List<String> argv, {CliIo? io}) async {
  final channel = io ?? CliIo.system();

  CliArgs? args;
  try {
    args = parseCliArgs(argv);
  } on CliUsageException catch (error) {
    // 参数错了也要照顾 --json：脚本只看 stdout 的那一行。
    final wantsJson = argv.contains('--json');
    if (wantsJson) {
      _emitJson(channel, {
        'ok': false,
        'error': error.message,
        'code': CliExit.badArgs,
      });
    }
    channel.writeErr('${error.message}\n\n$kCliUsage');
    return CliExit.badArgs;
  }
  if (args == null) {
    // main() 已经用 shouldRunCli 挡过空参数，这里只是兜底。
    return CliExit.ok;
  }

  switch (args.command) {
    case CliCommand.help:
      return _runHelp(args, channel);
    case CliCommand.version:
      return _runVersion(args, channel);
    case CliCommand.listMirrors:
      return _runListMirrors(args, channel);
    case CliCommand.probe:
      return _runProbe(args, channel);
    case CliCommand.list:
      return _runList(args, channel);
    case CliCommand.download:
      return _runDownload(args, channel);
  }
}

int _runHelp(CliArgs args, CliIo io) {
  if (args.json) {
    _emitJson(io, {
      'ok': true,
      'name': kCliAppName,
      'version': kCliAppVersion,
      'usage': kCliUsage,
      'commands': [
        for (final entry in _commandFlags.entries)
          {'command': entry.key.name, 'flag': entry.value},
      ],
      'exitCodes': {
        'ok': CliExit.ok,
        'badArgs': CliExit.badArgs,
        'downloadFailed': CliExit.downloadFailed,
        'verifyFailed': CliExit.verifyFailed,
      },
    });
    return CliExit.ok;
  }
  io.writeOut(kCliUsage);
  return CliExit.ok;
}

int _runVersion(CliArgs args, CliIo io) {
  if (args.json) {
    _emitJson(io, {
      'ok': true,
      'name': kCliAppName,
      'version': kCliAppVersion,
      'platform': Platform.operatingSystem,
    });
    return CliExit.ok;
  }
  io.writeOut('$kCliAppName $kCliAppVersion (${Platform.operatingSystem})\n');
  return CliExit.ok;
}

int _runListMirrors(CliArgs args, CliIo io) {
  final mirrors = mirrorCatalog.toList()
    ..sort((a, b) => a.priority.compareTo(b.priority));
  if (args.json) {
    _emitJson(io, {
      'ok': true,
      'count': mirrors.length,
      'mirrors': [
        for (final mirror in mirrors)
          {
            'id': mirror.id,
            'name': mirror.name,
            'kind': mirror.kind.name,
            'lane': mirror.lane,
            'priority': mirror.priority,
            'maxConns': mirror.maxConns,
            'experimental': mirror.experimental,
            'supports': [for (final kind in mirror.supports) kind.name],
          },
      ],
    });
    return CliExit.ok;
  }
  final builder = StringBuffer()
    ..writeln('$kCliAppName $kCliAppVersion — 内置镜像 ${mirrors.length} 个')
    ..writeln();
  for (final mirror in mirrors) {
    final lane = laneLabel(mirror.lane);
    final flag = mirror.experimental ? ' *' : '';
    builder.writeln(
      '${mirror.id.padRight(22)} ${lane.padRight(8)} '
      '${mirror.name}$flag',
    );
  }
  builder.writeln();
  builder.writeln('* 表示实验源');
  io.writeOut(builder.toString());
  return CliExit.ok;
}

Future<int> _runProbe(CliArgs args, CliIo io) async {
  final url = args.url!;
  void note(String message) {
    if (!args.json) io.writeErr('$message\n');
  }

  ParsedUrl parsed;
  try {
    parsed = parseSiteUrl(url);
  } on UrlParseException catch (error) {
    return _fail(
      io,
      json: args.json,
      code: CliExit.badArgs,
      message: error.message,
      extra: {'url': url},
    );
  }

  note('链接：${parsed.normalized}');
  note('正在测试镜像…');
  final ProbeReport report;
  try {
    report = await probeSources(
      parsed,
      const ProbeOptions(maxTotalConnections: kCliMaxConnections),
      onProgress: note,
    );
  } catch (error) {
    return _fail(
      io,
      json: args.json,
      code: CliExit.downloadFailed,
      message: _probeFailureText(error),
      extra: {'url': parsed.normalized},
    );
  }

  final plan = report.plan;
  if (args.json) {
    _emitJson(io, {
      'ok': true,
      'url': parsed.normalized,
      'filename': parsed.filename,
      'kind': parsed.kind.name,
      'totalSize': report.totalSize,
      'usableCount': report.usableCount,
      'rangeCount': report.rangeCount,
      'testedCount': report.testedCount,
      'expectedSha256': report.expectedSha256,
      'probedMs': report.probedMs,
      'plan': plan.toJson(),
      'sources': [
        for (final source in report.sources)
          {
            'id': source.id,
            'name': source.name,
            'lane': source.lane,
            'status': source.status.name,
            'httpStatus': source.httpStatus,
            'supportsRange': source.supportsRange,
            'totalSize': source.totalSize,
            'speedBps': source.speedBps,
            'latencyMs': source.latencyMs,
            'score': source.score,
            'maxConns': source.maxConns,
            'experimental': source.experimental,
            'error': source.error,
          },
      ],
    });
    return CliExit.ok;
  }

  final builder = StringBuffer()
    ..writeln('文件：${parsed.filename}')
    ..writeln(
      '大小：${report.totalSize == null ? '未知' : humanBytes(report.totalSize!)}',
    )
    ..writeln(
      '镜像：可用 ${report.usableCount} / 测试 ${report.testedCount}，'
      '支持分片 ${report.rangeCount}',
    )
    ..writeln(plan.reason)
    ..writeln();
  for (final source in report.sources.take(12)) {
    builder.writeln(
      '${source.status.name.padRight(8)} ${source.name.padRight(18)} '
      '${humanSpeed(source.speedBps).padLeft(12)} '
      '${source.supportsRange ? 'RANGE' : '单流 '}'
      '${source.error ?? ''}',
    );
  }
  io.writeOut(builder.toString());
  return CliExit.ok;
}

/// `--list`：列出某个链接底下可以下载的东西。
///
/// 存在的理由：仓库链接在界面上会弹选择面板，但命令行没法弹窗。
/// 没有这个命令，AI 拿到一个仓库链接就只能盲下一个 HEAD.zip，
/// 拿不到「这个仓库还发布了哪些 Release 资产」这种信息。
Future<int> _runList(CliArgs args, CliIo io) async {
  final url = args.url!;
  void note(String message) {
    if (!args.json) io.writeErr('$message\n');
  }

  ParsedUrl parsed;
  try {
    parsed = parseSiteUrl(url);
  } on UrlParseException catch (error) {
    return _fail(
      io,
      json: args.json,
      code: CliExit.badArgs,
      message: error.message,
      extra: {'url': url},
    );
  }

  // 用户 / 组织主页走另一条路：它的清单不是「这一个仓库有哪些文件」，
  // 而是「这个账号有哪些仓库、各自最新稳定版/预览版是什么」。
  if (parsed.kind == UrlKind.githubUser) {
    return _runListUser(parsed, args, io, note);
  }

  List<ParseChoice> choices;
  try {
    // 仓库 / Release 页面 / HF 仓库：解析层只给了「意图」，
    // 真正的文件清单要联网拉（Release 资产、HF 文件树）。
    // 其它链接：解析层已经给出的可选项（HF 单文件、已带 choice 的归档）。
    if (parsed.remoteChoicesPending) {
      note(
        parsed.site == SiteKind.huggingFace
            ? '正在读取仓库文件树…'
            : '正在读取仓库与最新 release…',
      );
      final remote = await loadRemoteChoices(
        parsed,
        options: io.remoteChoiceOptions,
      );
      if (remote.error != null) note(remote.error!);
      choices = _mergeListChoices(parsed, remote);
    } else {
      choices = parsed.downloadableChoices;
    }
  } catch (error) {
    return _fail(
      io,
      json: args.json,
      code: CliExit.downloadFailed,
      message: '读取可下载内容失败：$error',
      extra: {'url': parsed.normalized},
    );
  }

  // 同一项可能出现两次（解析层的快照 + 重新拉取的快照），去重。
  // 纯提示项（例如「这个仓库没有 Release」）也保留在输出里——
  // 对调用方来说「为什么没有别的选项」和「有什么选项」同样重要，
  // 但用 selectable 字段标出来，不要让它看起来可以下载。
  final seen = <String>{};
  final unique = <ParseChoice>[];
  for (final choice in choices) {
    final key = choice.url.isNotEmpty ? choice.url : choice.label;
    if (seen.add(key)) unique.add(choice);
  }
  final selectableCount = unique.where((c) => c.selectable).length;

  if (args.json) {
    _emitJson(io, {
      'ok': true,
      'url': parsed.normalized,
      'kind': parsed.kind.name,
      'count': selectableCount,
      'choices': [for (final choice in unique) _choiceJson(choice)],
    });
    return CliExit.ok;
  }

  if (selectableCount == 0) {
    io.writeOut('这个链接里没有可选内容，可以直接下载：${parsed.normalized}\n');
    return CliExit.ok;
  }
  io.writeOut('共 $selectableCount 项可下载：\n');
  for (final choice in unique) {
    if (choice.isGroupHeader) {
      // 分组标题不是「选项」，用缩进与不同前缀区分开，
      // 免得脚本作者把它当成一个可下的条目。
      io.writeOut('  ${choice.label}\n');
      continue;
    }
    io.writeOut(
      choice.selectable ? '  ${choice.label}' : '  （${choice.label}）',
    );
    if (choice.subtitle.isNotEmpty) io.writeOut('  —  ${choice.subtitle}');
    io.writeOut('\n');
    if (choice.url.isNotEmpty) io.writeOut('    ${choice.url}\n');
  }
  return CliExit.ok;
}

/// 一行候选的 JSON 形态（`--list` 的两种场景共用）。
Map<String, Object?> _choiceJson(ParseChoice choice) => {
  'label': choice.label,
  'subtitle': choice.subtitle,
  'url': choice.url,
  'kind': choice.resourceKind.name,
  'size': choice.size,
  'detail': choice.detail,
  'selectable': choice.selectable,
  if (choice.group != null) 'group': choice.group,
  if (choice.channel != null) 'channel': choice.channel!.name,
  if (choice.isGroupHeader) 'groupHeader': true,
};

/// 把本地候选与联网候选拼成一份 CLI 清单。
///
/// 与 `remote_choices.dart` 的 `withRemoteChoices` 的区别只有一条：
/// **分组标题行要留着**。那边按「非可选项且 url 为空」清理占位提示，
/// 而分组标题（`isGroupHeader`）恰好也满足这个条件，于是会被一并删掉，
/// 剩下的子项就成了一堆看不出属于哪一版的散行。CLI 不负责改那个
/// 函数（它同时被 UI 与别处使用），在这里做一份等价的本地合并。
List<ParseChoice> _mergeListChoices(ParsedUrl parsed, RemoteChoices remote) {
  final merged = <ParseChoice>[];
  final seen = <String>{};
  final local = (parsed.choice ?? const <ParseChoice>[]).where(
    (c) => c.selectable || c.url.isNotEmpty || c.isGroupHeader,
  );
  for (final choice in [...local, ...remote.choices]) {
    final key = choice.url.isNotEmpty ? choice.url : choice.label;
    if (seen.add(key)) merged.add(choice);
  }
  return merged;
}

/// `--list` 的用户页分支：仓库清单 + 每个仓库的最新稳定版 / 预览版。
///
/// 额度约束决定了输出形态：只列「仓库 + 版本 tag」，**不**拉每个仓库的
/// 完整资产清单。N 个仓库就是 N 次 `/releases?per_page=30` 请求，
/// 未认证额度每小时只有 60 次；再展开资产就是 2N~3N 次，几个用户页
/// 就能把额度打光。要具体资产，拿仓库链接再跑一次 `--list` 即可。
Future<int> _runListUser(
  ParsedUrl parsed,
  CliArgs args,
  CliIo io,
  void Function(String message) note,
) async {
  final owner = parsed.owner;
  if (owner == null || owner.isEmpty) {
    return _fail(
      io,
      json: args.json,
      code: CliExit.badArgs,
      message: '用户页链接缺少账号名',
      extra: {'url': parsed.normalized},
    );
  }

  note('正在读取 $owner 的仓库列表…');
  final apiOrigin = io.gitHubApiOrigin ?? kGitHubApiOrigin;
  GitHubUserRepos repos;
  try {
    repos = await fetchUserRepos(owner: owner, apiOrigin: apiOrigin);
  } catch (error) {
    return _fail(
      io,
      json: args.json,
      code: CliExit.downloadFailed,
      message: '读取用户仓库列表失败：$error',
      extra: {'url': parsed.normalized},
    );
  }
  if (!repos.ok) {
    return _fail(
      io,
      json: args.json,
      code: CliExit.downloadFailed,
      message: repos.error ?? '读取用户仓库列表失败',
      extra: {'url': parsed.normalized},
    );
  }

  // --all-repos：不过滤 archived / fork。默认过滤的理由是那些仓库
  // 基本没在维护，查它们的 Release 只会白花额度。
  final selected = args.allRepos ? repos.repos : repos.candidates;
  final hidden = repos.repos.length - selected.length;

  note('共 ${repos.repos.length} 个仓库，正在查各自的最新版本…');
  final entries = <_UserRepoEntry>[];
  for (var i = 0; i < selected.length; i++) {
    final repo = selected[i];
    note('[${i + 1}/${selected.length}] ${repo.fullName}');
    ReleaseChannels channels;
    try {
      channels = await fetchReleaseChannels(
        owner: owner,
        repo: repo.name,
        apiOrigin: apiOrigin,
      );
    } catch (error) {
      channels = ReleaseChannels(error: '$error');
    }
    entries.add(_UserRepoEntry(repo: repo, channels: channels));
  }

  final okEntries = entries.where((e) => e.channels.hasAny).length;

  if (args.json) {
    _emitJson(io, {
      'ok': true,
      'url': parsed.normalized,
      'kind': parsed.kind.name,
      'owner': owner,
      'count': entries.length,
      'withReleases': okEntries,
      'hidden': hidden,
      'hasMore': repos.hasMore,
      'repos': [for (final entry in entries) entry.toJson()],
    });
    return CliExit.ok;
  }

  final builder = StringBuffer()
    ..writeln(
      '$owner 的仓库（${entries.length} 个'
      '${hidden > 0 ? '，已隐藏 $hidden 个归档 / fork 仓库' : ''}）',
    );
  builder.writeln();
  for (final entry in entries) {
    final repo = entry.repo;
    final flags = [if (repo.archived) '归档', if (repo.fork) 'fork'];
    builder.writeln(
      '${repo.name}${flags.isEmpty ? '' : '  [${flags.join(' · ')}]'}',
    );
    final stable = entry.channels.stable;
    final preview = entry.channels.preview;
    if (entry.channels.error != null) {
      builder.writeln('  ！${entry.channels.error}');
    } else if (stable == null && preview == null) {
      builder.writeln('  没有 Release（可下仓库快照）');
    }
    if (stable != null) {
      builder.writeln(
        '  ${ReleaseChannel.stable.label.padRight(4)} ${stable.tag}'
        '${stable.assets.isEmpty ? '' : ' · ${stable.assets.length} 个资产'}'
        '  https://github.com/${repo.fullName}/releases/tag/${stable.tag}',
      );
    }
    if (preview != null) {
      builder.writeln(
        '  ${ReleaseChannel.preview.label.padRight(4)} ${preview.tag}'
        '${preview.assets.isEmpty ? '' : ' · ${preview.assets.length} 个资产'}'
        '  https://github.com/${repo.fullName}/releases/tag/${preview.tag}',
      );
    }
    builder.writeln(
      '  快照  https://github.com/${repo.fullName}/archive/HEAD.zip',
    );
    builder.writeln();
  }
  if (repos.hasMore) {
    builder.writeln('（还有更多仓库，GitHub 单页最多返回 100 个）');
  }
  if (hidden > 0) {
    builder.writeln('加 --all-repos 可连归档 / fork 仓库一起列出。');
  }
  io.writeOut(builder.toString());
  return CliExit.ok;
}

/// 用户页清单里的一行。
class _UserRepoEntry {
  final GitHubUserRepo repo;
  final ReleaseChannels channels;

  const _UserRepoEntry({required this.repo, required this.channels});

  Map<String, Object?> toJson() => {
    'name': repo.name,
    'fullName': repo.fullName,
    'archived': repo.archived,
    'fork': repo.fork,
    'defaultBranch': repo.defaultBranch,
    'stable': channels.stable?.tag,
    'preview': channels.preview?.tag,
    'error': channels.error,
  };
}

Future<int> _runDownload(CliArgs args, CliIo io) async {
  final url = args.url!;
  void note(String message) {
    if (!args.json) io.writeErr('$message\n');
  }

  ParsedUrl parsed;
  try {
    parsed = parseSiteUrl(url);
  } on UrlParseException catch (error) {
    return _fail(
      io,
      json: args.json,
      code: CliExit.badArgs,
      message: error.message,
      extra: {'url': url},
    );
  }
  note('链接：${parsed.normalized}');

  // 1) 目录：--out 优先，否则系统下载目录。
  final String rootPath;
  try {
    final raw = args.out;
    if (raw != null) {
      rootPath = resolveCliPath(
        raw,
        cwd: io.cwd,
        isWindows: Platform.isWindows,
      );
    } else {
      rootPath = io.downloadDir ?? await _defaultDownloadDir();
    }
  } on CliUsageException catch (error) {
    return _fail(
      io,
      json: args.json,
      code: CliExit.badArgs,
      message: error.message,
      extra: {'url': parsed.normalized},
    );
  }
  if (FileSystemEntity.isFileSync(rootPath)) {
    return _fail(
      io,
      json: args.json,
      code: CliExit.badArgs,
      message: '--out 指向的是文件，需要一个目录：$rootPath',
      extra: {'url': parsed.normalized},
    );
  }
  try {
    await Directory(rootPath).create(recursive: true);
  } catch (error) {
    return _fail(
      io,
      json: args.json,
      code: CliExit.badArgs,
      message: '无法创建保存目录 $rootPath：$error',
      extra: {'url': parsed.normalized},
    );
  }

  // 2) 探测镜像，决定分片与连接数。
  note('正在测试镜像…');
  final ProbeReport report;
  try {
    report = await probeSources(
      parsed,
      const ProbeOptions(maxTotalConnections: kCliMaxConnections),
      onProgress: note,
    );
  } catch (error) {
    return _fail(
      io,
      json: args.json,
      code: CliExit.downloadFailed,
      message: _probeFailureText(error),
      extra: {'url': parsed.normalized},
    );
  }
  if (report.plan.sites.isEmpty || report.plan.totalConnections == 0) {
    // plan.reason 本身就是「没有可用下载源」这类句子，别再套一层前缀。
    final reason = report.plan.reason;
    return _fail(
      io,
      json: args.json,
      code: CliExit.downloadFailed,
      message: reason.isEmpty ? '没有可用下载源' : reason,
      extra: {'url': parsed.normalized},
    );
  }

  // 3) 目标文件名。有断点状态就沿用原路径，否则避开同名文件。
  //
  // CLI 固定用 `.octopart` 旁挂文件保存断点（FileResumeStore）：Windows
  // 上的默认实现走注册表，而注册表要靠 Flutter 引擎的 MethodChannel，
  // CLI 分支根本没启动引擎。两者的 payload 格式完全一致，只是落点不同。
  const resumeStore = FileResumeStore();
  final destPath = await _reservePath(rootPath, parsed.filename, resumeStore);
  note('保存到：$destPath');

  // 4) 下载。进度只写 stderr，按 10% 一档节流，避免刷成几千行。
  final progress = _ProgressReporter(io, args.json);
  final job = DownloadJob(
    taskId: 'cli-${DateTime.now().millisecondsSinceEpoch}',
    parsed: parsed,
    report: report,
    destPath: destPath,
    maxConnections: kCliMaxConnections,
    verifySha: args.verifySha,
    resumeStore: resumeStore,
    onUpdate: progress.report,
  );

  final signals = <StreamSubscription<ProcessSignal>>[];
  var interrupted = false;
  void handleSignal(ProcessSignal signal) {
    if (interrupted) return;
    interrupted = true;
    note('收到中断信号，正在保存断点…');
    job.cancel();
  }

  for (final signal in [
    ProcessSignal.sigint,
    if (!Platform.isWindows) ProcessSignal.sigterm,
  ]) {
    try {
      signals.add(signal.watch().listen(handleSignal));
    } catch (_) {
      // 某些平台不支持某个信号，忽略即可，Ctrl+C 仍由系统默认处理。
    }
  }

  DownloadResult result;
  try {
    result = await job.run();
  } catch (error) {
    result = DownloadResult(
      success: false,
      cancelled: interrupted,
      error: '下载失败：$error',
      destPath: destPath,
      filename: parsed.filename,
      total: report.totalSize ?? 0,
      elapsedMs: 0,
      averageSpeedBps: 0,
      sites: const [],
    );
  } finally {
    for (final subscription in signals) {
      try {
        await subscription.cancel();
      } catch (_) {}
    }
  }

  // 5) 结果。
  final sha = result.sha256?.toUpperCase();
  if (result.shaMismatch) {
    return _fail(
      io,
      json: args.json,
      code: CliExit.verifyFailed,
      message: result.error ?? 'SHA-256 校验失败',
      extra: {
        'url': parsed.normalized,
        'file': result.destPath,
        'sha256': sha,
        'expectedSha256': result.expectedSha256?.toUpperCase(),
      },
    );
  }
  if (result.cancelled) {
    return _fail(
      io,
      json: args.json,
      code: CliExit.downloadFailed,
      message: '下载已中断，断点已保存；重新执行同一命令可续传',
      extra: {
        'url': parsed.normalized,
        'file': result.destPath,
        'cancelled': true,
      },
    );
  }
  if (!result.success) {
    return _fail(
      io,
      json: args.json,
      code: CliExit.downloadFailed,
      message: result.error ?? '下载失败',
      extra: {'url': parsed.normalized, 'file': result.destPath},
    );
  }

  var bytes = result.total;
  if (bytes <= 0) {
    try {
      bytes = await File(result.destPath).length();
    } catch (_) {}
  }
  if (args.json) {
    _emitJson(io, {
      'ok': true,
      'file': result.destPath,
      'bytes': bytes,
      'sha256': sha,
      'elapsedMs': result.elapsedMs,
      'verified': result.shaVerified,
      'averageSpeedBps': result.averageSpeedBps,
      'url': parsed.normalized,
    });
    return CliExit.ok;
  }

  final builder = StringBuffer()
    ..writeln('下载完成：${result.destPath}')
    ..writeln(
      '  大小：${humanBytes(bytes)}    '
      '用时：${(result.elapsedMs / 1000).toStringAsFixed(1)}s    '
      '平均：${humanSpeed(result.averageSpeedBps)}',
    );
  if (sha != null) {
    builder.writeln('  SHA-256：$sha');
  }
  if (!args.verifySha) {
    builder.writeln('  已按 --no-verify 跳过 SHA-256 校验');
  } else if (result.shaVerified) {
    builder.writeln('  已与 GitHub 官方 digest 比对通过');
  } else if (sha != null) {
    builder.writeln('  已计算 SHA-256（该文件没有官方 digest 可比对）');
  }
  io.writeOut(builder.toString());
  return CliExit.ok;
}

/// 探测失败时给脚本看的那句话。
///
/// [ProbeFailure] 是「文件不存在」「没有权限」这类已经说清楚的结论；
/// [StateError] 只会从一个地方抛出来——链接根本没有可下载文件（仓库主页、
/// 目录页），`toString()` 会多带一个没用的 `Bad state: ` 前缀。
String _probeFailureText(Object error) => switch (error) {
  ProbeFailure(:final message) => message,
  StateError(:final message) => '$message：请在仓库页里选择具体文件，或用 --list 查看可下载项',
  _ => '镜像探测失败：$error',
};

int _emitJsonFail(
  CliIo io, {
  required int code,
  required String message,
  Map<String, Object?> extra = const {},
}) {
  _emitJson(io, {'ok': false, 'error': message, 'code': code, ...extra});
  return code;
}

int _fail(
  CliIo io, {
  required bool json,
  required int code,
  required String message,
  Map<String, Object?> extra = const {},
}) {
  if (json) {
    return _emitJsonFail(io, code: code, message: message, extra: extra);
  }
  io.writeErr('错误：$message\n');
  return code;
}

void _emitJson(CliIo io, Map<String, Object?> payload) {
  // 单行 JSON：脚本按行读，不会因为换行把一条结果拆成两半。
  io.writeOut('${jsonEncode(payload)}\n');
}

/// 目标路径：有断点就原样续传，没有就挑一个不覆盖已有文件的名字。
Future<String> _reservePath(
  String root,
  String filename,
  ResumeStore store,
) async {
  final sep = Platform.pathSeparator;
  final base =
      '${root.endsWith(sep) ? root.substring(0, root.length - 1) : root}'
      '$sep$filename';
  if (await store.load(base) != null) return base;
  var candidate = base;
  var counter = 1;
  final dot = filename.lastIndexOf('.');
  while (await File(candidate).exists()) {
    final name = dot > 0
        ? '${filename.substring(0, dot)} ($counter)${filename.substring(dot)}'
        : '$filename ($counter)';
    candidate =
        '${root.endsWith(sep) ? root.substring(0, root.length - 1) : root}'
        '$sep$name';
    counter++;
  }
  return candidate;
}

/// 进度输出：只写 stderr，并且按 10% 一档节流，避免刷成几千行。
///
/// `--json` 时完全静默，保证脚本只需要读最后那一行 JSON。
class _ProgressReporter {
  _ProgressReporter(this.io, this.json);

  final CliIo io;
  final bool json;

  int _bucket = -1;
  DownloadPhase? _phase;

  void report(DownloadSnapshot snapshot) {
    if (json) return;
    final phaseChanged = _phase != snapshot.phase;
    _phase = snapshot.phase;
    switch (snapshot.phase) {
      case DownloadPhase.preparing:
        if (phaseChanged) io.writeErr('  正在准备下载…\n');
      case DownloadPhase.downloading:
        final total = snapshot.total;
        final percent = total > 0
            ? (snapshot.downloaded * 100 ~/ total).clamp(0, 100)
            : 0;
        final bucket = percent ~/ 10;
        if (!phaseChanged && bucket == _bucket) return;
        _bucket = bucket;
        io.writeErr(
          '  ${percent.toString().padLeft(3)}%  '
          '${humanBytes(snapshot.downloaded)} / ${humanBytes(total)}  '
          '${humanSpeed(snapshot.speedBps)}\n',
        );
      case DownloadPhase.verifying:
        io.writeErr('  正在校验 SHA-256…\n');
      case DownloadPhase.paused:
        io.writeErr('  已暂停\n');
      case DownloadPhase.failed:
        io.writeErr('  失败：${snapshot.error ?? '未知错误'}\n');
      case DownloadPhase.cancelled:
        io.writeErr('  已取消\n');
      case DownloadPhase.completed:
        break;
    }
  }
}

/// 系统下载目录。
///
/// 优先 path_provider（它在桌面上是 Dart 侧 FFI 实现，能拿到真实的
/// 「下载」已知文件夹，包括被用户改到别的盘的情况）；拿不到就退回
/// 环境变量，最后兜底临时目录——命令行不该因为找不到目录就失败。
Future<String> _defaultDownloadDir() async {
  try {
    final downloads = await getDownloadsDirectory();
    if (downloads != null && downloads.path.isNotEmpty) {
      return downloads.path;
    }
  } catch (_) {}
  final home =
      Platform.environment['USERPROFILE'] ?? Platform.environment['HOME'];
  if (home != null && home.isNotEmpty) {
    final guess = '$home${Platform.pathSeparator}Downloads';
    if (Directory(guess).existsSync()) return guess;
    return guess;
  }
  return Directory.systemTemp.path;
}
