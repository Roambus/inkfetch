import 'dart:convert';

import '../kv_store.dart';
import '../secret_codec.dart';

/// 翻译源。设置页固定选择其中一个，不做自动切换。
enum TranslationProvider {
  publicWeb,
  offline,
  deepl,
  google,
  azure,
  baidu,
  tencent,
  aliyun,
  youdao,
  openai,
  libretranslate,
}

extension TranslationProviderLabel on TranslationProvider {
  String get label => switch (this) {
    TranslationProvider.publicWeb => '内置公共翻译（免密钥）',
    TranslationProvider.offline => '离线翻译（Hy-MT3-1.8B）',
    TranslationProvider.deepl => 'DeepL',
    TranslationProvider.google => 'Google Cloud Translation',
    TranslationProvider.azure => 'Azure Translator',
    TranslationProvider.baidu => '百度翻译',
    TranslationProvider.tencent => '腾讯云机器翻译',
    TranslationProvider.aliyun => '阿里云机器翻译',
    TranslationProvider.youdao => '有道智云',
    TranslationProvider.openai => 'OpenAI 兼容接口',
    TranslationProvider.libretranslate => 'LibreTranslate',
  };

  String get shortLabel => switch (this) {
    TranslationProvider.publicWeb => '内置公共',
    TranslationProvider.offline => '离线翻译',
    TranslationProvider.deepl => 'DeepL',
    TranslationProvider.google => 'Google 翻译',
    TranslationProvider.azure => 'Azure 翻译',
    TranslationProvider.baidu => '百度翻译',
    TranslationProvider.tencent => '腾讯云翻译',
    TranslationProvider.aliyun => '阿里云翻译',
    TranslationProvider.youdao => '有道翻译',
    TranslationProvider.openai => 'OpenAI 兼容',
    TranslationProvider.libretranslate => 'LibreTranslate',
  };

  bool get isOnline => this != TranslationProvider.offline;

  /// 内置免密钥渠道，开箱即用。
  bool get isBuiltIn => this == TranslationProvider.publicWeb;

  /// 离线模型只保留在桌面端；移动端完全移除本地翻译入口。
  bool get isDesktopOnly => this == TranslationProvider.offline;
}

/// 翻译配置。API Key/Secret 与现有下载设置一样保存在本机 KeyValueStore，
/// 不上传到任何除所选翻译服务之外的第三方。
class TranslationSettings {
  TranslationProvider provider;

  // DeepL
  String deeplKey;
  bool deeplFree;

  // Google Cloud Translation v2
  String googleKey;

  // Azure Translator
  String azureKey;
  String azureRegion;
  String azureEndpoint;

  // 百度翻译
  String baiduAppId;
  String baiduSecret;

  // 腾讯云 TMT
  String tencentSecretId;
  String tencentSecretKey;
  String tencentRegion;

  // 阿里云机器翻译
  String aliyunAccessKeyId;
  String aliyunAccessKeySecret;
  String aliyunRegion;

  // 有道智云
  String youdaoAppKey;
  String youdaoAppSecret;

  // OpenAI 兼容接口
  String openaiBaseUrl;
  String openaiApiKey;
  String openaiModel;

  // LibreTranslate
  String libreUrl;
  String libreApiKey;

  /// 用户术语表：每行 `原文=译文`。译文输出后把仍保留的原文词替换成指定译法。
  String glossary;

  TranslationSettings({
    this.provider = TranslationProvider.publicWeb,
    this.deeplKey = '',
    this.deeplFree = false,
    this.googleKey = '',
    this.azureKey = '',
    this.azureRegion = '',
    this.azureEndpoint = 'https://api.cognitive.microsofttranslator.com',
    this.baiduAppId = '',
    this.baiduSecret = '',
    this.tencentSecretId = '',
    this.tencentSecretKey = '',
    this.tencentRegion = 'ap-guangzhou',
    this.aliyunAccessKeyId = '',
    this.aliyunAccessKeySecret = '',
    this.aliyunRegion = 'cn-hangzhou',
    this.youdaoAppKey = '',
    this.youdaoAppSecret = '',
    this.openaiBaseUrl = 'https://api.openai.com/v1',
    this.openaiApiKey = '',
    this.openaiModel = 'gpt-4o-mini',
    this.libreUrl = '',
    this.libreApiKey = '',
    this.glossary = '',
  });

  TranslationSettings clone() =>
      TranslationSettings.fromJson(jsonDecode(jsonEncode(toJson())));

  /// 当前固定翻译源是否已填写必要字段。离线模型是否已下载由模型管理器判断。
  String? validationError([TranslationProvider? source]) {
    final target = source ?? provider;
    switch (target) {
      case TranslationProvider.publicWeb:
        return null;
      case TranslationProvider.offline:
        return null;
      case TranslationProvider.deepl:
        return deeplKey.trim().isEmpty ? '请填写 DeepL Auth Key' : null;
      case TranslationProvider.google:
        return googleKey.trim().isEmpty ? '请填写 Google API Key' : null;
      case TranslationProvider.azure:
        if (azureKey.trim().isEmpty) return '请填写 Azure Subscription Key';
        return null;
      case TranslationProvider.baidu:
        if (baiduAppId.trim().isEmpty || baiduSecret.trim().isEmpty) {
          return '请填写百度翻译 AppID 和密钥';
        }
        return null;
      case TranslationProvider.tencent:
        if (tencentSecretId.trim().isEmpty || tencentSecretKey.trim().isEmpty) {
          return '请填写腾讯云 SecretId 和 SecretKey';
        }
        return null;
      case TranslationProvider.aliyun:
        if (aliyunAccessKeyId.trim().isEmpty ||
            aliyunAccessKeySecret.trim().isEmpty) {
          return '请填写阿里云 AccessKey ID 和 AccessKey Secret';
        }
        return null;
      case TranslationProvider.youdao:
        if (youdaoAppKey.trim().isEmpty || youdaoAppSecret.trim().isEmpty) {
          return '请填写有道 App Key 和 App Secret';
        }
        return null;
      case TranslationProvider.openai:
        if (openaiBaseUrl.trim().isEmpty || openaiApiKey.trim().isEmpty) {
          return '请填写接口地址和 API Key';
        }
        if (openaiModel.trim().isEmpty) return '请填写模型名称';
        return null;
      case TranslationProvider.libretranslate:
        return libreUrl.trim().isEmpty ? '请填写 LibreTranslate 服务地址' : null;
    }
  }

  Map<String, dynamic> toJson() => {
    'provider': provider.name,
    'deeplKey': deeplKey,
    'deeplFree': deeplFree,
    'googleKey': googleKey,
    'azureKey': azureKey,
    'azureRegion': azureRegion,
    'azureEndpoint': azureEndpoint,
    'baiduAppId': baiduAppId,
    'baiduSecret': baiduSecret,
    'tencentSecretId': tencentSecretId,
    'tencentSecretKey': tencentSecretKey,
    'tencentRegion': tencentRegion,
    'aliyunAccessKeyId': aliyunAccessKeyId,
    'aliyunAccessKeySecret': aliyunAccessKeySecret,
    'aliyunRegion': aliyunRegion,
    'youdaoAppKey': youdaoAppKey,
    'youdaoAppSecret': youdaoAppSecret,
    'openaiBaseUrl': openaiBaseUrl,
    'openaiApiKey': openaiApiKey,
    'openaiModel': openaiModel,
    'libreUrl': libreUrl,
    'libreApiKey': libreApiKey,
    'glossary': glossary,
  };

  factory TranslationSettings.fromJson(Map<String, dynamic> json) {
    TranslationProvider provider;
    try {
      provider = TranslationProvider.values.firstWhere(
        (p) => p.name == json['provider'],
      );
    } catch (_) {
      provider = TranslationProvider.publicWeb;
    }
    String text(String key, [String fallback = '']) {
      final value = json[key];
      return value is String ? value : fallback;
    }

    return TranslationSettings(
      provider: provider,
      deeplKey: text('deeplKey'),
      deeplFree: json['deeplFree'] as bool? ?? false,
      googleKey: text('googleKey'),
      azureKey: text('azureKey'),
      azureRegion: text('azureRegion'),
      azureEndpoint: text(
        'azureEndpoint',
        'https://api.cognitive.microsofttranslator.com',
      ),
      baiduAppId: text('baiduAppId'),
      baiduSecret: text('baiduSecret'),
      tencentSecretId: text('tencentSecretId'),
      tencentSecretKey: text('tencentSecretKey'),
      tencentRegion: text('tencentRegion', 'ap-guangzhou'),
      aliyunAccessKeyId: text('aliyunAccessKeyId'),
      aliyunAccessKeySecret: text('aliyunAccessKeySecret'),
      aliyunRegion: text('aliyunRegion', 'cn-hangzhou'),
      youdaoAppKey: text('youdaoAppKey'),
      youdaoAppSecret: text('youdaoAppSecret'),
      openaiBaseUrl: text('openaiBaseUrl', 'https://api.openai.com/v1'),
      openaiApiKey: text('openaiApiKey'),
      openaiModel: text('openaiModel', 'gpt-4o-mini'),
      libreUrl: text('libreUrl'),
      libreApiKey: text('libreApiKey'),
      glossary: text('glossary'),
    );
  }
}

class TranslationSettingsStore {
  static const storageKey = 'inkfetch.translate.settings.v1';
  final KeyValueStore _store;

  TranslationSettingsStore({KeyValueStore? store})
    : _store = store ?? defaultKeyValueStore();

  Future<TranslationSettings> load() async {
    try {
      var raw = await _store.read(storageKey);
      if (raw == null || raw.isEmpty) return TranslationSettings();
      if (raw.startsWith(SecretCodec.prefix)) {
        final decrypted = await SecretCodec.unprotect(
          raw.substring(SecretCodec.prefix.length),
        );
        if (decrypted == null) return TranslationSettings();
        raw = decrypted;
      }
      final json = jsonDecode(raw);
      if (json is! Map<String, dynamic>) return TranslationSettings();
      return TranslationSettings.fromJson(json);
    } catch (_) {
      return TranslationSettings();
    }
  }

  Future<void> save(TranslationSettings settings) async {
    var raw = jsonEncode(settings.toJson());
    final encrypted = await SecretCodec.protect(raw);
    if (encrypted != null) {
      raw = '${SecretCodec.prefix}$encrypted';
    }
    await _store.write(storageKey, raw);
  }
}
