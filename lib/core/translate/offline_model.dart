import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import '../mirrors.dart';
import '../models.dart';
import 'translation_engine.dart';

/// 离线模型包的元信息。模型包作为 GitHub Release 附件发布，摘要固定在校验逻辑中。
class OfflineModelSpec {
  final String id;
  final String displayName;
  final String fileName;
  final String downloadUrl;
  final String sha256;
  final int sizeBytes;
  final List<String> requiredFiles;

  const OfflineModelSpec({
    required this.id,
    required this.displayName,
    required this.fileName,
    required this.downloadUrl,
    required this.sha256,
    required this.sizeBytes,
    required this.requiredFiles,
  });

  String get sizeLabel {
    final mb = sizeBytes / (1024 * 1024);
    return '约 ${mb.toStringAsFixed(0)} MB';
  }
}

/// OPUS-MT 英译中 int8 量化模型包（encoder 52.9MB + 裁剪解码器 59.8MB + tokenizer）。
///
/// 解码器只输出最后一步 logits，推理时不再把整段序列的 logits 与缓存张量
/// 搬回 Dart 侧，首次点击即可明显更快完成翻译。
const OfflineModelSpec opusMtEnZhModel = OfflineModelSpec(
  id: 'opus-mt-en-zh-q8',
  displayName: '英译中离线模型（OPUS-MT int8）',
  fileName: 'InkFetch-translate-opus-mt-en-zh-q8-v2.zip',
  downloadUrl:
      'https://github.com/Roambus/inkfetch/releases/download/'
      'translation-model-v2/InkFetch-translate-opus-mt-en-zh-q8-v2.zip',
  sha256: '6fbc05b677c16251560d245b7d664dbed426e1810dbc3711cc93160bd70785ef',
  sizeBytes: 80691477,
  requiredFiles: [
    'encoder_model_quantized.onnx',
    'decoder_last_logits_quantized.onnx',
    'tokenizer.json',
  ],
);

enum OfflineModelState { missing, downloading, verifying, extracting, ready, failed }

class OfflineModelStatus {
  final OfflineModelState state;
  final double? progress;
  final String? message;

  const OfflineModelStatus(this.state, {this.progress, this.message});

  bool get isReady => state == OfflineModelState.ready;
}

class OfflineModelManager {
  final OfflineModelSpec spec;
  final http.Client? _injectedClient;
  final Future<Directory> Function() _supportDirectory;
  http.Client? _ownedClient;

  OfflineModelManager({
    this.spec = opusMtEnZhModel,
    http.Client? client,
    Future<Directory> Function()? supportDirectory,
  }) : _injectedClient = client,
       _supportDirectory = supportDirectory ?? getApplicationSupportDirectory;

  http.Client get _client => _injectedClient ?? (_ownedClient ??= http.Client());

  Future<Directory> _baseDir() async {
    final root = await _supportDirectory();
    return Directory(
      '${root.path}${Platform.pathSeparator}models'
      '${Platform.pathSeparator}translate'
      '${Platform.pathSeparator}${spec.id}',
    );
  }

  Future<bool> isReady() async {
    try {
      final dir = await _baseDir();
      final marker = File('${dir.path}${Platform.pathSeparator}.ready');
      if (!await marker.exists()) return false;
      for (final name in spec.requiredFiles) {
        final file = File('${dir.path}${Platform.pathSeparator}$name');
        if (!await file.exists() || await file.length() == 0) return false;
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<String> modelDirectoryPath() async =>
      (await _baseDir()).path;

  void dispose() {
    _ownedClient?.close();
    _ownedClient = null;
  }

  /// 下载并解压模型包。支持断点续传（同一候选源）、SHA-256 校验与失败清理。
  Future<void> download({
    void Function(OfflineModelStatus status)? onStatus,
  }) async {
    final dir = await _baseDir();
    await dir.create(recursive: true);
    final zipFile = File('${dir.path}${Platform.pathSeparator}${spec.fileName}');
    final partFile = File('${zipFile.path}.part');

    void report(OfflineModelState state, {double? progress, String? message}) {
      onStatus?.call(
        OfflineModelStatus(state, progress: progress, message: message),
      );
    }

    final urls = _candidateUrls();
    Object? lastError;
    TranslationException? fatalError;
    for (final url in urls) {
      try {
        report(OfflineModelState.downloading, progress: 0, message: '正在连接下载源');
        await _downloadFrom(url, partFile, onProgress: (received, total) {
          final ratio = total > 0 ? (received / total).clamp(0.0, 1.0) : null;
          report(
            OfflineModelState.downloading,
            progress: ratio,
            message: total > 0
                ? '正在下载模型 ${_formatBytes(received)} / ${_formatBytes(total)}'
                : '正在下载模型 ${_formatBytes(received)}',
          );
        });
        report(
          OfflineModelState.verifying,
          progress: 1,
          message: '正在校验模型完整性',
        );
        final digest = await _sha256OfFile(partFile);
        if (spec.sha256.isNotEmpty && digest != spec.sha256.toLowerCase()) {
          await _deleteIfExists(partFile);
          throw const TranslationException('模型包 SHA-256 校验失败，已删除损坏文件');
        }
        await _deleteIfExists(zipFile);
        await partFile.rename(zipFile.path);
        report(
          OfflineModelState.extracting,
          message: '正在解压离线模型',
        );
        await _extract(zipFile, dir);
        await _deleteIfExists(zipFile);
        for (final name in spec.requiredFiles) {
          final file = File('${dir.path}${Platform.pathSeparator}$name');
          if (!await file.exists() || await file.length() == 0) {
            throw TranslationException('模型包缺少文件：$name');
          }
        }
        // 清理旧版模型包留下的、当前版本不再需要的模型文件。
        await for (final entity in dir.list()) {
          if (entity is! File) continue;
          final name = entity.uri.pathSegments.isEmpty
              ? ''
              : entity.uri.pathSegments.last;
          if (name.endsWith('.onnx') && !spec.requiredFiles.contains(name)) {
            await _deleteIfExists(entity);
          }
        }
        final marker = File('${dir.path}${Platform.pathSeparator}.ready');
        await marker.writeAsString(
          jsonEncode({
            'id': spec.id,
            'sha256': spec.sha256,
            'installedAt': DateTime.now().toIso8601String(),
          }),
          flush: true,
        );
        report(OfflineModelState.ready, progress: 1, message: '离线模型已就绪');
        return;
      } catch (error) {
        lastError = error;
        // 校验失败说明拿到的文件内容不可信，换镜像也无意义，直接终止并清理。
        if (error is TranslationException && error.message.contains('SHA-256')) {
          await _deleteIfExists(partFile);
          fatalError = error;
          break;
        }
        // 下载中断但已写入的部分保留给下一次续传。
      }
    }
    final message = fatalError?.message ??
        (lastError is TranslationException
            ? lastError.message
            : '离线模型下载失败：${lastError ?? '没有可用下载源'}');
    if (fatalError == null) await _deleteIfExists(partFile);
    report(OfflineModelState.failed, message: message);
    throw TranslationException(message);
  }

  List<String> _candidateUrls() {
    final direct = spec.downloadUrl;
    final urls = <String>[direct];
    for (final mirror in builtinMirrors) {
      if (mirror.kind != MirrorKind.prefix) continue;
      if (!mirror.supports.contains(UrlKind.release)) continue;
      if (mirror.experimental) continue;
      final base = mirror.base.replaceAll(RegExp(r'/+$'), '');
      if (base.isEmpty) continue;
      final candidate = '$base/$direct';
      if (!urls.contains(candidate)) urls.add(candidate);
      if (urls.length >= 4) break;
    }
    return urls;
  }

  Future<void> _downloadFrom(
    String url,
    File partFile, {
    required void Function(int received, int total) onProgress,
  }) async {
    var existing = await partFile.exists() ? await partFile.length() : 0;
    if (existing > spec.sizeBytes && spec.sizeBytes > 0) {
      await _deleteIfExists(partFile);
      existing = 0;
    }
    final request = http.Request('GET', Uri.parse(url));
    request.headers['User-Agent'] = 'InkFetch';
    if (existing > 0) {
      request.headers['Range'] = 'bytes=$existing-';
    }
    final response = await _client
        .send(request)
        .timeout(const Duration(seconds: 30));
    if (response.statusCode != 200 && response.statusCode != 206) {
      if (response.statusCode == 416 && existing > 0) {
        return;
      }
      await response.stream.drain<void>();
      throw TranslationException(
        response.statusCode == 404
            ? '模型资源尚未发布（HTTP 404），请稍后重试'
            : '模型下载失败（HTTP ${response.statusCode}）',
      );
    }
    final append = response.statusCode == 206 && existing > 0;
    if (!append && existing > 0) existing = 0;
    final contentLength = response.contentLength;
    final total = contentLength != null
        ? (append ? existing + contentLength : contentLength)
        : spec.sizeBytes;
    final sink = partFile.openWrite(mode: append ? FileMode.append : FileMode.write);
    var received = existing;
    try {
      await for (final chunk in response.stream.timeout(
        const Duration(seconds: 60),
      )) {
        sink.add(chunk);
        received += chunk.length;
        onProgress(received, total);
      }
      await sink.flush();
      await sink.close();
    } catch (error) {
      try {
        await sink.close();
      } catch (_) {}
      throw TranslationException('模型下载中断：$error');
    }
    if (total > 0 && received < total) {
      throw const TranslationException('模型下载不完整，请重试续传');
    }
  }

  Future<void> _extract(File zipFile, Directory target) async {
    // 模型包已经过 SHA-256 校验；extractFileToDisk 以流式方式解压并拒绝
    // 路径穿越条目。
    await extractFileToDisk(zipFile.path, target.path, verify: true);
  }

  Future<void> delete() async {
    final dir = await _baseDir();
    final target = dir.path;
    if (await dir.exists()) {
      await Directory(target).delete(recursive: true);
    }
  }

  static Future<String> _sha256OfFile(File file) async {
    final digest = await sha256.bind(file.openRead()).first;
    return digest.toString();
  }

  static Future<void> _deleteIfExists(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  static String _formatBytes(int bytes) {
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(0)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
}
