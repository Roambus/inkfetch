import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/huggingface.dart';
import 'package:inkfetch/core/mirror_strip.dart';
import 'package:inkfetch/core/mirrors.dart';
import 'package:inkfetch/core/models.dart';
import 'package:inkfetch/core/remote_choices.dart';
import 'package:inkfetch/core/site_parser.dart';

/// HF 文件树 origin 回退 + 规范 host 归一。
///
/// 背景（实测，2026-12）：本机到 huggingface.co 直接超时，而
/// hf-mirror.net / aifasthub.com 的 `/api/{type}/{owner}/{repo}/tree/{rev}`
/// 返回的 JSON 与官方完全一致。只认官方 origin 的直接后果就是
/// 「文件明明在仓库里，面板却拉不到文件」——即「选不了文件」故障。
///
/// 另一个容易忽略的点：候选 URL 的 host 必须归一成官方域名，因为多源
/// 候选是从 `ParsedUrl.normalized` 的 host 派生的（mirrors.dart 的
/// domainReplace 分支）。留着镜像 host，官方源就会指向镜像本身，
/// 多源退化成单源。
void main() {
  group('kHfOrigins 候选表', () {
    test('官方排第一，镜像按实测质量排在后面', () {
      expect(kHfOrigins.first, kHfOrigin);
      expect(kHfOrigins, contains('https://hf-mirror.net'));
      expect(kHfOrigins, contains('https://aifasthub.com'));
      // hf-mirror.com 实测经常 429，必须排在那两个之后。
      expect(
        kHfOrigins.indexOf('https://hf-mirror.com'),
        greaterThan(kHfOrigins.indexOf('https://hf-mirror.net')),
      );
      expect(
        kHfOrigins.indexOf('https://hf-mirror.com'),
        greaterThan(kHfOrigins.indexOf('https://aifasthub.com')),
      );
    });

    test('kHfOrigin 常量保留（大量既有代码与测试引用它）', () {
      expect(kHfOrigin, 'https://huggingface.co');
      // 规范 host 与 mirror_strip 里的定义必须一致。
      expect(kHfOrigin, 'https://$kCanonicalHfHost');
    });

    test('默认解析出「官方 + 回退链」，且去重、去尾斜杠', () {
      final chain = resolveHfOrigins();
      expect(chain, kHfOrigins);

      final deduped = resolveHfOrigins(
        origins: ['https://a.com/', 'https://a.com', ' https://b.com '],
      );
      expect(deduped, ['https://a.com', 'https://b.com']);
    });

    test('显式单值 origin 只试它自己，不偷偷接公网镜像', () {
      // 单值语义必须精确：测试注入 / 自建反代失败时不能被真实镜像
      // 成功掩盖，否则测不到想测的路径。
      final chain = resolveHfOrigins(origin: 'http://127.0.0.1:9/');
      expect(chain, ['http://127.0.0.1:9']);
    });
  });

  group('镜像 host → 规范 host', () {
    test('已知 HF 镜像渲染成官方 origin', () {
      for (final mirror in [
        'https://huggingface.co',
        'https://hf.co',
        'https://www.huggingface.co',
        'https://hf-mirror.net',
        'https://aifasthub.com',
        'https://hf-mirror.com',
      ]) {
        expect(
          normalizeHfOrigin(mirror),
          kHfOrigin,
          reason: '$mirror 应归一到官方 host',
        );
      }
    });

    test('未知 host（本地假服务器 / 自建反代）原样保留', () {
      expect(
        normalizeHfOrigin('http://127.0.0.1:8080'),
        'http://127.0.0.1:8080',
      );
      expect(
        normalizeHfOrigin('https://my-hf-proxy.example.com/'),
        'https://my-hf-proxy.example.com',
      );
    });

    test('镜像链接解析进来时 ParsedUrl 的 normalized 落在官方 host', () {
      final parsed = parseSiteUrl(
        'https://hf-mirror.net/openai-community/gpt2/resolve/main/config.json',
      );
      expect(parsed.kind, UrlKind.hfFile);
      expect(parsed.site, SiteKind.huggingFace);
      expect(
        parsed.normalized,
        'https://huggingface.co/openai-community/gpt2/resolve/main/'
        'config.json',
      );
      expect(Uri.parse(parsed.normalized).host, kCanonicalHfHost);
      // 结构字段必须完整，否则镜像表派生不出来。
      expect(parsed.owner, 'openai-community');
      expect(parsed.repo, 'gpt2');
      expect(parsed.gitRef, 'main');
      expect(parsed.path, 'config.json');
    });

    test('从镜像仓库根链接选文件后，normalized 仍是官方 host', () {
      // 用户粘贴的是镜像仓库页：文件树可能就是从镜像拉的，
      // 但下载地址必须是官方 host。
      final base = parseSiteUrl('https://hf-mirror.net/o/r');
      expect(base.kind, UrlKind.hfRepo);
      expect(Uri.parse(base.normalized).host, kCanonicalHfHost);

      final choices = buildHfFileChoices(
        tree: _tree(),
        owner: 'o',
        repo: 'r',
        revision: 'main',
        origin: 'https://hf-mirror.net',
      );
      expect(
        choices.first.url,
        'https://huggingface.co/o/r/resolve/main/model.safetensors',
      );

      final chosen = selectChoice(base, choices.first);
      expect(chosen.kind, UrlKind.hfFile);
      expect(Uri.parse(chosen.normalized).host, kCanonicalHfHost);
      expect(chosen.owner, 'o');
      expect(chosen.repo, 'r');
      expect(chosen.gitRef, 'main');
      expect(chosen.path, 'model.safetensors');
    });

    test('归一到官方 host 后，多源表才展开成「官方 + 镜像」而不是单源', () {
      // 这是归一化的**目的**：mirrors.dart 的 domainReplace 分支拿
      // normalized 的 host 做替换来展开镜像表。若 normalized 停在用户
      // 粘贴的镜像 host 上，官方源会指向该镜像，多源退化成单源。
      final fromMirror = parseSiteUrl(
        'https://hf-mirror.net/o/r/resolve/main/model.safetensors',
      );
      final candidates = buildCandidates(fromMirror, const []);
      final ids = candidates.map((c) => c.id).toList();

      final official = candidates.firstWhere((c) => c.id == 'hf-official');
      expect(official.url, fromMirror.normalized);
      expect(Uri.parse(official.url).host, kCanonicalHfHost);

      final mirror = candidates.firstWhere((c) => c.id == 'hf-mirror');
      expect(
        mirror.url,
        'https://hf-mirror.com/o/r/resolve/main/model.safetensors',
      );
      // 两个源必须是不同地址，否则就是「同一批镜像被算成多个源」。
      expect(official.url, isNot(mirror.url));
      expect(ids.toSet().length, ids.length);
    });
  });

  group('fetchHfTree 多 origin 回退', () {
    test('第一个 origin 失败（连不上）→ 自动换第二个成功', () async {
      final server = await _serve(200, _body);
      addTearDown(() => server.close(force: true));

      final result = await fetchHfTree(
        owner: 'o',
        repo: 'r',
        origins: ['http://127.0.0.1:1', 'http://127.0.0.1:${server.port}'],
        timeout: const Duration(seconds: 3),
      );

      expect(result.ok, isTrue, reason: result.error);
      expect(result.files.length, 2);
      // 记录成功的那一个 origin，便于诊断。
      expect(result.origin, 'http://127.0.0.1:${server.port}');
    });

    test('第一个 origin 5xx → 换下一个；429 同理', () async {
      final bad = await _serve(500, '');
      addTearDown(() => bad.close(force: true));
      final limited = await _serve(429, '');
      addTearDown(() => limited.close(force: true));
      final good = await _serve(200, _body);
      addTearDown(() => good.close(force: true));

      final result = await fetchHfTree(
        owner: 'o',
        repo: 'r',
        origins: [
          'http://127.0.0.1:${bad.port}',
          'http://127.0.0.1:${limited.port}',
          'http://127.0.0.1:${good.port}',
        ],
      );
      expect(result.ok, isTrue, reason: result.error);
      expect(result.origin, 'http://127.0.0.1:${good.port}');
    });

    test('404 视为仓库不存在：立即返回，不再试后面的 origin', () async {
      var firstHits = 0;
      var secondHits = 0;
      final missing = await _serve(
        404,
        '{"error":"not found"}',
        onHit: () {
          firstHits++;
        },
      );
      addTearDown(() => missing.close(force: true));
      final good = await _serve(
        200,
        _body,
        onHit: () {
          secondHits++;
        },
      );
      addTearDown(() => good.close(force: true));

      final result = await fetchHfTree(
        owner: 'o',
        repo: 'r',
        origins: [
          'http://127.0.0.1:${missing.port}',
          'http://127.0.0.1:${good.port}',
        ],
      );

      expect(result.ok, isFalse);
      expect(result.statusCode, HttpStatus.notFound);
      expect(result.error, contains('404'));
      // 关键：404 是确定结论，换 origin 只会把同一个 404 再问一遍。
      expect(firstHits, 1);
      expect(secondHits, 0);
    });

    test('全部 origin 失败时，错误信息写明试过哪些 origin', () async {
      final result = await fetchHfTree(
        owner: 'o',
        repo: 'r',
        origins: ['http://127.0.0.1:1', 'http://127.0.0.1:2'],
        timeout: const Duration(seconds: 2),
      );

      expect(result.ok, isFalse);
      expect(result.error, isNotNull);
      // 必须能看出试过几个站点、分别是哪些。
      expect(result.error, contains('2'));
      expect(result.error, contains('127.0.0.1'));
      expect(result.error, contains('已尝试'));
    });

    test('单个 origin 失败（旧调用方式）也能给出可读原因', () async {
      final result = await fetchHfTree(
        owner: 'o',
        repo: 'r',
        origin: 'http://127.0.0.1:1',
        timeout: const Duration(seconds: 1),
      );
      expect(result.ok, isFalse);
      expect(result.error, isNotNull);
      // 单 origin 时不该谎称「试过很多站点」。
      expect(result.error, contains('127.0.0.1'));
    });

    test('401 / 403 也会回退', () async {
      final forbidden = await _serve(403, '');
      addTearDown(() => forbidden.close(force: true));
      final good = await _serve(200, _body);
      addTearDown(() => good.close(force: true));

      final result = await fetchHfTree(
        owner: 'o',
        repo: 'r',
        origins: [
          'http://127.0.0.1:${forbidden.port}',
          'http://127.0.0.1:${good.port}',
        ],
      );
      expect(result.ok, isTrue, reason: result.error);
    });
  });

  group('loadRemoteChoices 走回退链', () {
    test('第一个 origin 失败，第二个拉到文件树 → 候选结构完整', () async {
      final server = await _serve(200, _body);
      addTearDown(() => server.close(force: true));

      final parsed = parseSiteUrl('https://huggingface.co/o/r');
      final remote = await loadRemoteChoices(
        parsed,
        options: RemoteChoiceOptions(
          hfOrigins: ['http://127.0.0.1:1', 'http://127.0.0.1:${server.port}'],
          timeout: const Duration(seconds: 3),
        ),
      );

      expect(remote.ok, isTrue, reason: remote.error);
      expect(remote.hasSelectable, isTrue);
      // 注：这里注入的是**未知 host**（本地假服务器），它被有意保留，
      // 用于测试可注入性；已知公共镜像（真正的用户场景）会被归一到
      // 官方 host，见上一组「镜像 host → 规范 host」的断言。
      final choice = remote.choices.firstWhere(
        (c) => c.label == 'model.safetensors',
      );
      // 文件树确实来自第二个 origin：路径与 LFS sha 都跟着 tree 走。
      expect(
        choice.url,
        'http://127.0.0.1:${server.port}/o/r/resolve/main/model.safetensors',
      );
      expect(choice.detail, 'model.safetensors');
      expect(choice.sha256, 'a' * 64);
      expect(remote.choices.map((c) => c.label), contains('config.json'));
    });

    test('显式单值 hfOrigin 不被回退链覆盖', () async {
      // 只有两个假服务器；若实现偷偷把公网镜像接在后面，这里会因为
      // 第一个 500 之后去打真实镜像而变得不确定——显式单值语义必须精确。
      final bad = await _serve(500, '');
      addTearDown(() => bad.close(force: true));

      final parsed = parseSiteUrl('https://huggingface.co/o/r');
      final remote = await loadRemoteChoices(
        parsed,
        options: RemoteChoiceOptions(
          hfOrigin: 'http://127.0.0.1:${bad.port}',
          timeout: const Duration(seconds: 3),
        ),
      );
      expect(remote.ok, isFalse);
      expect(remote.error, contains('500'));
    });
  });
}

final String _body =
    '''
[
 {"type":"file","path":"model.safetensors","size":1234,
  "lfs":{"oid":"${'a' * 64}","size":1234}},
 {"type":"file","path":"config.json","size":10}
]
''';

HfTreeResult _tree() => HfTreeResult(
  entries: [
    const HfTreeEntry(
      path: 'model.safetensors',
      type: 'file',
      size: 1234,
      isLfs: true,
      lfsSha256: 'aa',
    ),
    const HfTreeEntry(
      path: 'config.json',
      type: 'file',
      size: 10,
      isLfs: false,
    ),
  ],
  revision: 'main',
);

/// 起一个本地 HTTP 服务固定返回某个状态码，并记录命中次数。
Future<HttpServer> _serve(
  int status,
  String body, {
  void Function()? onHit,
}) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((request) {
    onHit?.call();
    request.response.statusCode = status;
    if (status == HttpStatus.ok) {
      request.response.headers.contentType = ContentType.json;
    }
    request.response.write(body);
    unawaited(request.response.close().catchError((_) {}));
  });
  return server;
}
