import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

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

class _SourceProbe {
  final String url;
  final bool supportsRange;
  final int? totalSize;
  final int speedBytesPerSecond;

  const _SourceProbe({
    required this.url,
    required this.supportsRange,
    required this.totalSize,
    required this.speedBytesPerSecond,
  });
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

  Future<String> modelDirectoryPath() async => (await _baseDir()).path;

  void dispose() {
    _ownedClient?.close();
    _ownedClient = null;
  }

  /// 下载并解压模型包。
  ///
  /// 同时探测直连与内置镜像，按吞吐挑选支持 Range 的下载源进行多连接分片
  /// 下载；没有可用分片源时退回单连接（支持断点续传）。完成后做 SHA-256
  /// 校验与解压，失败清理损坏文件。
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

    void reportDownload(int received, int total) {
      // 进度条与展示的字节数必须来自同一个值，避免一个封顶 100%、
      // 另一个还显示未完成的字节数。
      final safeReceived = total > 0
          ? received.clamp(0, total).toInt()
          : math.max(0, received);
      final ratio = total > 0 ? safeReceived / total : null;
      report(
        OfflineModelState.downloading,
        progress: ratio,
        message: total > 0
            ? '正在下载模型 ${_formatBytes(safeReceived)} / ${_formatBytes(total)}'
            : '正在下载模型 ${_formatBytes(safeReceived)}',
      );
    }

    try {
      final urls = _candidateUrls();
      final probes = await _probeSources(urls);
      final rangeProbes = probes.where((probe) => probe.supportsRange).toList()
        ..sort((a, b) => b.speedBytesPerSecond.compareTo(a.speedBytesPerSecond));
      final totalBytes = spec.sizeBytes > 0
          ? spec.sizeBytes
          : (rangeProbes.isNotEmpty ? rangeProbes.first.totalSize ?? 0 : 0);

      Object? lastError;
      var hasFile = false;

      if (rangeProbes.isNotEmpty && totalBytes > 0) {
        final fastest = rangeProbes.first.speedBytesPerSecond;
        final activeUrls = <String>[];
        for (final probe in rangeProbes) {
          if (activeUrls.length >= 3) break;
          if (probe.speedBytesPerSecond >= fastest * 0.45) {
            activeUrls.add(probe.url);
          }
        }
        if (activeUrls.isEmpty) activeUrls.add(rangeProbes.first.url);
        final retryUrls = rangeProbes.map((probe) => probe.url).toList();
        try {
          report(
            OfflineModelState.downloading,
            progress: 0,
            message: activeUrls.length > 1
                ? '正在从 ${activeUrls.length} 个下载源并行下载模型'
                : '正在分片下载模型',
          );
          await _deleteIfExists(partFile);
          await _downloadSegmented(
            activeUrls: activeUrls,
            retryUrls: retryUrls,
            partFile: partFile,
            total: totalBytes,
            onProgress: (received) => reportDownload(received, totalBytes),
          );
          hasFile = true;
        } catch (error) {
          lastError = error;
          await _deleteIfExists(partFile);
        }
      }

      if (!hasFile) {
        final ordered = <String>[
          ...probes.map((probe) => probe.url),
          ...urls.where((url) => !probes.any((probe) => probe.url == url)),
        ];
        for (final url in ordered) {
          try {
            report(
              OfflineModelState.downloading,
              progress: 0,
              message: '正在连接下载源',
            );
            await _downloadFrom(url, partFile, onProgress: reportDownload);
            hasFile = true;
            break;
          } catch (error) {
            lastError = error;
          }
        }
      }

      if (!hasFile) {
        throw TranslationException(
          lastError is TranslationException
              ? lastError.message
              : '离线模型下载失败：${lastError ?? '没有可用下载源'}',
        );
      }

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
    } on TranslationException catch (error) {
      if (error.message.contains('SHA-256')) {
        await _deleteIfExists(partFile);
      }
      report(OfflineModelState.failed, message: error.message);
      rethrow;
    } catch (error) {
      final message = '离线模型下载失败：$error';
      report(OfflineModelState.failed, message: message);
      throw TranslationException(message);
    }
  }

  List<String> _candidateUrls() {
    final direct = spec.downloadUrl;
    final uri = Uri.tryParse(direct);
    // 内置镜像只适用于 GitHub Release 直链，本地或第三方地址不拼接。
    if (uri == null || uri.host != 'github.com') return <String>[direct];
    final urls = <String>[direct];
    for (final mirror in builtinMirrors) {
      if (mirror.kind != MirrorKind.prefix) continue;
      if (!mirror.supports.contains(UrlKind.release)) continue;
      if (mirror.experimental) continue;
      final base = mirror.base.replaceAll(RegExp(r'/+$'), '');
      if (base.isEmpty) continue;
      final candidate = '$base/$direct';
      if (!urls.contains(candidate)) urls.add(candidate);
      if (urls.length >= 10) break;
    }
    return urls;
  }

  /// 并发探测候选源是否可用、是否支持 Range 以及近似下载速度。
  Future<List<_SourceProbe>> _probeSources(List<String> urls) async {
    final results = <_SourceProbe>[];
    final probes = <Future<void>>[];
    for (final url in urls) {
      probes.add(
        _probeOne(url).then((probe) {
          if (probe != null) results.add(probe);
        }, onError: (Object _) {}),
      );
    }
    try {
      await Future.wait(probes).timeout(const Duration(milliseconds: 3200));
    } catch (_) {
      // 超时的探测不再阻塞整体下载。
    }
    results.sort((a, b) {
      if (a.supportsRange != b.supportsRange) return a.supportsRange ? -1 : 1;
      return b.speedBytesPerSecond.compareTo(a.speedBytesPerSecond);
    });
    return List<_SourceProbe>.of(results);
  }

  Future<_SourceProbe?> _probeOne(String url) async {
    final client = http.Client();
    try {
      final request = http.Request('GET', Uri.parse(url));
      request.headers['User-Agent'] = 'InkFetch';
      request.headers['Accept-Encoding'] = 'identity';
      request.headers['Range'] = 'bytes=0-65535';
      final watch = Stopwatch()..start();
      final response = await client
          .send(request)
          .timeout(const Duration(seconds: 3));
      final contentType = response.headers['content-type']?.toLowerCase() ?? '';
      if ((response.statusCode != 200 && response.statusCode != 206) ||
          contentType.contains('text/html')) {
        try {
          await response.stream.listen((_) {}).cancel();
        } catch (_) {}
        return null;
      }
      final supportsRange = response.statusCode == 206;
      int? totalSize;
      final contentRange = response.headers['content-range'];
      if (contentRange != null) {
        final match = RegExp(r'/(\d+)\s*$').firstMatch(contentRange);
        if (match != null) totalSize = int.tryParse(match.group(1)!);
      }
      var bytes = 0;
      if (!supportsRange &&
          (response.contentLength == null ||
              response.contentLength! > 512 * 1024)) {
        // 不支持 Range 的大文件不能为了测速整包拉一遍，直接取消。
        try {
          await response.stream.listen((_) {}).cancel();
        } catch (_) {}
        final elapsedMs = watch.elapsedMilliseconds.clamp(1, 3000);
        return _SourceProbe(
          url: url,
          supportsRange: false,
          totalSize: totalSize,
          speedBytesPerSecond: (1024 * 1024 * 1000) ~/ elapsedMs,
        );
      }
      try {
        await for (final chunk in response.stream.timeout(
          const Duration(seconds: 3),
        )) {
          bytes += chunk.length;
          if (supportsRange && bytes >= 65536) break;
        }
      } catch (_) {
        if (bytes == 0) return null;
      }
      final elapsedMs = watch.elapsedMilliseconds <= 0
          ? 1
          : watch.elapsedMilliseconds;
      final speed = (bytes * 1000 / elapsedMs).round();
      return _SourceProbe(
        url: url,
        supportsRange: supportsRange,
        totalSize: totalSize,
        speedBytesPerSecond: speed,
      );
    } catch (_) {
      return null;
    } finally {
      client.close();
    }
  }

  Future<void> _downloadSegmented({
    required List<String> activeUrls,
    required List<String> retryUrls,
    required File partFile,
    required int total,
    required void Function(int received) onProgress,
  }) async {
    final sources = <String>[
      ...activeUrls,
      ...retryUrls.where((url) => !activeUrls.contains(url)),
    ];
    final chunkSize = math
        .min(2 * 1024 * 1024, math.max(512 * 1024, (total / 12).ceil()))
        .toInt();
    final chunkCount = (total / chunkSize).ceil();
    final workerCount = math.min(6, chunkCount);
    final raf = await partFile.open(mode: FileMode.write);
    var writeQueue = Future<void>.value();
    Future<void> writeAt(int offset, List<int> data) {
      final next = writeQueue.then((_) async {
        await raf.setPosition(offset);
        await raf.writeFrom(data);
      });
      writeQueue = next.catchError((Object _) {});
      return next;
    }

    // 记录每个分片「写到过的最远偏移」。重试同一条分片时从 0 重新接收，
    // 已写过的字节不会重复累计，保证 received 单调、不超过 total，也与
    // 已经落盘的有效数据量一致。
    final chunkWritten = <int, int>{};
    int receivedNow() {
      var totalWritten = 0;
      for (final value in chunkWritten.values) {
        totalWritten += value;
      }
      return totalWritten > total ? total : totalWritten;
    }

    final progressWatch = Stopwatch()..start();
    var lastReportMs = 0;
    void reportReceived() {
      final received = receivedNow();
      final now = progressWatch.elapsedMilliseconds;
      if (received >= total || now - lastReportMs >= 150) {
        lastReportMs = now;
        onProgress(received);
      }
    }

    Future<void> fetchRange(
      int index,
      String url,
      int start,
      int end,
    ) async {
      final client = http.Client();
      try {
        final request = http.Request('GET', Uri.parse(url));
        request.headers['User-Agent'] = 'InkFetch';
        request.headers['Accept-Encoding'] = 'identity';
        request.headers['Range'] = 'bytes=$start-$end';
        final response = await client
            .send(request)
            .timeout(const Duration(seconds: 12));
        if (response.statusCode != 206) {
          try {
            await response.stream.listen((_) {}).cancel();
          } catch (_) {}
          throw TranslationException(
            '下载源不支持分片（HTTP ${response.statusCode}）',
          );
        }
        var offset = start;
        await for (final chunk in response.stream.timeout(
          const Duration(seconds: 15),
        )) {
          if (offset + chunk.length > end + 1) {
            throw const TranslationException('下载源返回的数据超出分片范围');
          }
          await writeAt(offset, chunk);
          offset += chunk.length;
          final written = offset - start;
          final previous = chunkWritten[index] ?? 0;
          if (written > previous) {
            chunkWritten[index] = written;
            reportReceived();
          }
        }
        if (offset != end + 1) {
          throw TranslationException(
            '分片下载不完整（${offset - start}/${end - start + 1}）',
          );
        }
      } on TranslationException {
        rethrow;
      } catch (error) {
        throw TranslationException('分片下载中断：$error');
      } finally {
        client.close();
      }
    }

    var nextChunk = 0;
    Future<void> worker(int workerId) async {
      final preferred = activeUrls[workerId % activeUrls.length];
      final tryUrls = <String>[
        preferred,
        ...sources.where((url) => url != preferred),
      ];
      while (true) {
        final index = nextChunk++;
        if (index >= chunkCount) break;
        final start = index * chunkSize;
        final end = math.min(total, start + chunkSize) - 1;
        Object? lastError;
        for (var round = 0; round < 2; round++) {
          for (final url in tryUrls) {
            try {
              await fetchRange(index, url, start, end);
              lastError = null;
              break;
            } catch (error) {
              lastError = error;
            }
          }
          if (lastError == null) break;
        }
        if (lastError != null) {
          throw TranslationException('模型分片下载失败：$lastError');
        }
      }
    }

    try {
      await Future.wait([
        for (var i = 0; i < workerCount; i++) worker(i),
      ]);
      await writeQueue;
      onProgress(total);
    } finally {
      try {
        await writeQueue;
      } catch (_) {}
      await raf.close();
    }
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
    request.headers['Accept-Encoding'] = 'identity';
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
