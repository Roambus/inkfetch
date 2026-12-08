import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/models.dart';
import 'package:inkfetch/core/relay.dart';
import 'package:inkfetch/core/windows_proxy.dart';

/// 加速服务器地址的「由用户填写」这件事。
///
/// 这一组测试守的是三条底线：
///   1. 仓库与应用里都没有预置服务器地址；
///   2. 用户填的地址会被正确规整（去尾部斜杠、校验协议）；
///   3. **没填时不报错、不发请求**——没配服务器的用户必须能照常用应用。
void main() {
  group('仓库里不预置任何服务器地址', () {
    test('relay.dart 里没有写死的中转域名', () {
      final source = File('lib/core/relay.dart').readAsStringSync();
      // 中转地址必须来自两个地方之一：编译期注入（endpoints.dart）
      // 或用户手填。源码里不能出现任何**具体域名**。
      //
      // 注意 kRelayBaseUrl 这个名字是可以出现的——它是 endpoints.dart
      // 导出的注入值，本身就可能是 null，不是「写死了某某域名」。
      // 真正该禁的是具体网址字符串。
      expect(source.contains('roambus'), isFalse, reason: '中转地址不该在代码里出现任何具体域名');
      expect(source.contains('relay.example'), isFalse);
      // 允许的唯一硬编码是 GitHub 官方 API（那不是中转，是测速对照基准）
      expect(
        source.contains('api.github.com'),
        isTrue,
        reason: '直连对照基准应当是 GitHub 官方 API',
      );
    });

    test('windows_proxy.dart 里没有写死的 PAC 地址', () {
      final source = File('lib/core/windows_proxy.dart').readAsStringSync();
      expect(source.contains('const String pacUrl'), isFalse);
      expect(source.contains('roambus'), isFalse);
      // PAC 地址必须由 relayBaseUrl 推导。
      expect(source.contains('pacUrlFor'), isTrue);
    });

    test('设置默认值里没有预填服务器', () {
      expect(AppSettings().relayBaseUrl, isNull);
      expect(AppSettings().toJson()['relayBaseUrl'], isNull);
    });
  });

  group('地址校验', () {
    test('留空不算错，只是未配置', () {
      expect(relayBaseUrlError(null), isNull);
      expect(relayBaseUrlError(''), isNull);
      expect(relayBaseUrlError('   '), isNull);
      // 但规整结果必须是 null（= 未配置），不能是空字符串。
      expect(normalizeRelayBaseUrl(null), isNull);
      expect(normalizeRelayBaseUrl('  '), isNull);
    });

    test('http / https 都接受', () {
      expect(relayBaseUrlError('http://1.2.3.4:8080'), isNull);
      expect(relayBaseUrlError('https://relay.example.com'), isNull);
    });

    test('其它协议被拒绝', () {
      for (final bad in ['ftp://x.com', 'relay.example.com', '//x.com']) {
        expect(relayBaseUrlError(bad), isNotNull, reason: bad);
      }
    });

    test('缺主机名、带查询串或井号都拒绝', () {
      expect(relayBaseUrlError('https://'), isNotNull);
      expect(relayBaseUrlError('https://x.com/a?b=1'), isNotNull);
      expect(relayBaseUrlError('https://x.com#frag'), isNotNull);
    });

    test('中间有空格视为不合法', () {
      expect(relayBaseUrlError('https://x .com'), isNotNull);
    });
  });

  group('地址规整', () {
    test('去掉尾部斜杠，多个也一起去掉', () {
      expect(
        normalizeRelayBaseUrl('https://relay.example.com/'),
        'https://relay.example.com',
      );
      expect(
        normalizeRelayBaseUrl('https://relay.example.com///'),
        'https://relay.example.com',
      );
    });

    test('前后空格去掉', () {
      expect(
        normalizeRelayBaseUrl('  https://relay.example.com/  '),
        'https://relay.example.com',
      );
    });

    test('协议名统一成小写，其余原样保留', () {
      expect(
        normalizeRelayBaseUrl('HTTPS://Relay.Example.com/Prefix'),
        'https://Relay.Example.com/Prefix',
      );
    });

    test('端口与路径前缀保留（用户可能放在子路径下）', () {
      expect(
        normalizeRelayBaseUrl('http://1.2.3.4:8080/relay/'),
        'http://1.2.3.4:8080/relay',
      );
    });

    test('非法地址规整后是 null，不抛异常', () {
      expect(normalizeRelayBaseUrl('relay.example.com'), isNull);
      expect(normalizeRelayBaseUrl('ftp://x.com'), isNull);
    });
  });

  group('探针与 PAC 地址都从填写的地址推导', () {
    test('探针地址拼在根路径下，且去掉重复的斜杠', () {
      expect(
        relayProbeUrl('https://relay.example.com/'),
        'https://relay.example.com/relay-probe.txt',
      );
      expect(
        relayProbeUrl('https://relay.example.com'),
        'https://relay.example.com/relay-probe.txt',
      );
    });

    test('未配置时探针地址为 null', () {
      expect(relayProbeUrl(null), isNull);
      expect(relayProbeUrl(''), isNull);
      expect(relayProbeUrl('不是地址'), isNull);
    });

    test('PAC 地址跟着填写的地址走', () {
      expect(
        WindowsProxy.pacUrlFor('https://my-relay.example.com'),
        'https://my-relay.example.com/${WindowsProxy.pacFileName}',
      );
    });

    test('PAC 地址在未配置时为 null', () {
      expect(WindowsProxy.pacUrlFor(null), isNull);
      expect(WindowsProxy.pacUrlFor(''), isNull);
    });
  });

  group('未配置时的行为：不报错、不发请求', () {
    test('未配置的评估结论是「未配置服务器」，不是「不可达」', () {
      final a = RelayAssessment.unconfigured();
      expect(a.isUnconfigured, isTrue);
      expect(a.summary, '未配置服务器');
      expect(a.relayReachable, isFalse);
      expect(a.worthUsing, isFalse);
    });

    test('assessRelay 未配置时立刻返回，不做任何网络请求', () async {
      final stopwatch = Stopwatch()..start();
      final a = await assessRelay(baseUrl: null);
      stopwatch.stop();
      expect(a.isUnconfigured, isTrue);
      // 真发了请求就不可能这么快（最短也是 TCP 握手）。
      expect(stopwatch.elapsedMilliseconds, lessThan(500));
    });

    test('assessRelay 地址不合法时同样立刻返回', () async {
      final a = await assessRelay(baseUrl: 'ftp://bad');
      expect(a.isUnconfigured, isTrue);
      expect(a.summary, '未配置服务器');
    });

    test('未配置时 fetchViaRelay 返回 null，不抛异常', () async {
      expect(await fetchViaRelay('/repos/o/r', baseUrl: null), isNull);
      expect(await fetchViaRelay('/repos/o/r', baseUrl: ''), isNull);
      expect(await fetchViaRelay('/repos/o/r', baseUrl: '垃圾'), isNull);
    });

    test('未配置时 fetchTextViaRelay 返回 null，不抛异常', () async {
      expect(await fetchTextViaRelay('/o/r/main/hosts', baseUrl: null), isNull);
      expect(await fetchTextViaRelay('/o/r/main/hosts', baseUrl: 'x'), isNull);
    });

    test('未配置时打开中转不会写注册表，只回一句提示', () async {
      // 非 Windows 平台直接返回「不支持」；Windows 上也会因为地址为空
      // 在调用原生通道之前就返回。两种都不写系统设置。
      final (ok, text) = await WindowsProxy.enable(null);
      expect(ok, isFalse);
      expect(text, isNotEmpty);
    });
  });

  group('配置项持久化', () {
    test('relayBaseUrl 能 JSON 往返', () {
      final settings = AppSettings()
        ..relayBaseUrl = 'https://relay.example.com';
      final restored = AppSettings.fromJson(
        jsonDecode(jsonEncode(settings.toJson())) as Map<String, dynamic>,
      );
      expect(restored.relayBaseUrl, 'https://relay.example.com');
    });

    test('老版本留下的 JSON 没有这个键，读成未配置', () {
      final restored = AppSettings.fromJson({'theme': 'dark'});
      expect(restored.relayBaseUrl, isNull);
      expect(restored.theme, 'dark');
    });

    test('未配置时也能正常序列化', () {
      final json = AppSettings().toJson();
      expect(json.containsKey('relayBaseUrl'), isTrue);
      expect(json['relayBaseUrl'], isNull);
      final restored = AppSettings.fromJson(json);
      expect(restored.relayBaseUrl, isNull);
    });
  });
}
