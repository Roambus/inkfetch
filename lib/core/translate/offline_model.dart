import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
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

/// 腾讯混元 Hy-MT3-1.8B 1.25-bit（STQ1_0 三值量化）GGUF 离线翻译模型。
///
/// 模型包直接以单个 `.gguf` 文件发布，下载校验后无需解压；由带 STQ1_0
/// 内核的 llama.cpp（llamadart）在本机推理，支持 100 余种语言互译。
/// 该量化当前只有 CPU 内核，主要用于手机等端侧设备。
const OfflineModelSpec hyMt3Model = OfflineModelSpec(
  id: 'hy-mt3-1.8b-1.25bit',
  displayName: 'Hy-MT3-1.8B 离线翻译模型（1.25-bit）',
  fileName: 'Hy-MT3-1.8B-1.25bit.gguf',
  downloadUrl:
      'https://www.modelscope.cn/models/AngelSlim/Hy-MT3-1.8B-1.25bit-GGUF/'
      'resolve/master/Hy-MT3-1.8B-1.25bit.gguf',
  sha256: 'ee49647762285b7febad4cfa91b00ad0dcce08de7adc4e4645acb2740cf326cf',
  sizeBytes: 461860960,
  requiredFiles: ['Hy-MT3-1.8B-1.25bit.gguf'],
);

/// 腾讯混元官方 Hy-MT3-1.8B Q4_K_M GGUF 离线翻译模型。
///
/// K-quants 有完整的 Vulkan/OpenCL GPU 内核，桌面端可用显卡加速；
/// 与 1.25-bit 相比质量更高（FLORES-200 81.10 vs 80.06），但文件约 1.3 GB。
const OfflineModelSpec hyMt3GpuModel = OfflineModelSpec(
  id: 'hy-mt3-1.8b-q4-km',
  displayName: 'Hy-MT3-1.8B 离线翻译模型（Q4_K_M · GPU 加速）',
  fileName: 'Hy-MT3-1.8B-Q4_K_M.gguf',
  downloadUrl:
      'https://www.modelscope.cn/models/Tencent-Hunyuan/Hy-MT3-1.8B-GGUF/'
      'resolve/master/Hy-MT3-1.8B-Q4_K_M.gguf',
  sha256: 'bae6e591103654ff43ef0de7d1492f6e6df1f955505f6bb2cc52e86fc399a942',
  sizeBytes: 1348432160,
  requiredFiles: ['Hy-MT3-1.8B-Q4_K_M.gguf'],
);

/// 当前平台默认使用的离线模型：Windows 桌面优先 GPU 加速的 Q4_K_M，
/// Android 等移动端使用 1.25-bit（440 MB）省空间并走 STQ1_0 CPU 内核。
OfflineModelSpec get defaultOfflineModelSpec =>
    Platform.isWindows ? hyMt3GpuModel : hyMt3Model;

enum OfflineModelState {
  missing,
  downloading,
  verifying,
  extracting,
  ready,
  failed,
  paused,
}

/// 模型下载的取消令牌；取消后保留 `.part` 与分片完成记录，下次可续传。
class OfflineDownloadCancelToken {
  bool _cancelled = false;
  bool get isCancelled => _cancelled;
  void cancel() => _cancelled = true;
  void throwIfCancelled() {
    if (_cancelled) throw const OfflineModelCancelledException();
  }
}

class OfflineModelCancelledException implements Exception {
  const OfflineModelCancelledException();
  @override
  String toString() => '已取消下载离线模型';
}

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

  /// 模型在应用支持目录下的分类子目录（如 `translate`、`ai-search`）。
  final String category;
  final http.Client? _injectedClient;
  final Future<Directory> Function() _supportDirectory;
  http.Client? _ownedClient;

  OfflineModelManager({
    OfflineModelSpec? spec,
    this.category = 'translate',
    http.Client? client,
    Future<Directory> Function()? supportDirectory,
  }) : spec = spec ?? defaultOfflineModelSpec,
       _injectedClient = client,
       _supportDirectory = supportDirectory ?? getApplicationSupportDirectory;

  http.Client get _client => _injectedClient ?? (_ownedClient ??= http.Client());

  Future<Directory> _baseDir() async {
    final root = await _supportDirectory();
    return Directory(
      '${root.path}${Platform.pathSeparator}models'
      '${Platform.pathSeparator}$category'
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

  /// 下载模型包（zip 压缩包会解压，GGUF 文件直接落盘）。
  ///
  /// 同时探测直连与内置镜像，按吞吐挑选支持 Range 的下载源进行多连接分片
  /// 下载；没有可用分片源时退回单连接（支持断点续传）。完成后做 SHA-256
  /// 校验，失败清理损坏文件。
  Future<void> download({
    void Function(OfflineModelStatus status)? onStatus,
    OfflineDownloadCancelToken? cancelToken,
  }) async {
    final dir = await _baseDir();
    await dir.create(recursive: true);
    final zipFile = File('${dir.path}${Platform.pathSeparator}${spec.fileName}');
    final partFile = File('${zipFile.path}.part');
    final sidecarFile = File('${partFile.path}.json');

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
          cancelToken?.throwIfCancelled();
          report(
            OfflineModelState.downloading,
            progress: 0,
            message: activeUrls.length > 1
                ? '正在从 ${activeUrls.length} 个下载源并行下载模型'
                : '正在分片下载模型',
          );
          await _downloadSegmented(
            activeUrls: activeUrls,
            retryUrls: retryUrls,
            partFile: partFile,
            sidecarFile: sidecarFile,
            total: totalBytes,
            cancelToken: cancelToken,
            onProgress: (received) => reportDownload(received, totalBytes),
          );
          hasFile = true;
        } on OfflineModelCancelledException {
          rethrow;
        } catch (error) {
          lastError = error;
          // 已经写入一部分分片时保留 .part 与 sidecar，下次点击可续传；
          // 完全没进度才清理后尝试单流源（单流不能复用乱序分片文件）。
          final hasProgress =
              await partFile.exists() &&
              await partFile.length() > 0 &&
              await sidecarFile.exists();
          if (hasProgress) {
            throw TranslationException('模型下载中断，已保留进度，可重试继续：$error');
          }
          await _deleteIfExists(partFile);
          await _deleteIfExists(sidecarFile);
        }
      }

      if (!hasFile) {
        final ordered = <String>[
          ...probes.map((probe) => probe.url),
          ...urls.where((url) => !probes.any((probe) => probe.url == url)),
        ];
        for (final url in ordered) {
          try {
            cancelToken?.throwIfCancelled();
            report(
              OfflineModelState.downloading,
              progress: 0,
              message: '正在连接下载源',
            );
            await _downloadFrom(
              url,
              partFile,
              cancelToken: cancelToken,
              onProgress: (received, total) {
                if (cancelToken?.isCancelled ?? false) {
                  throw const OfflineModelCancelledException();
                }
                reportDownload(received, total);
              },
            );
            hasFile = true;
            break;
          } on OfflineModelCancelledException {
            rethrow;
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

      cancelToken?.throwIfCancelled();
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
      await _deleteIfExists(sidecarFile);
      await _deleteIfExists(zipFile);
      await partFile.rename(zipFile.path);
      final isArchive = spec.fileName.toLowerCase().endsWith('.zip');
      if (isArchive) {
        report(
          OfflineModelState.extracting,
          message: '正在解压离线模型',
        );
        await _extract(zipFile, dir);
        await _deleteIfExists(zipFile);
      }
      for (final name in spec.requiredFiles) {
        final file = File('${dir.path}${Platform.pathSeparator}$name');
        if (!await file.exists() || await file.length() == 0) {
          throw TranslationException('模型包缺少文件：$name');
        }
      }
      // 清理当前模型目录里不再需要的残留文件（旧压缩包解压产物等）。
      await for (final entity in dir.list()) {
        if (entity is! File) continue;
        final name = entity.uri.pathSegments.isEmpty
            ? ''
            : entity.uri.pathSegments.last;
        if (name == '.ready') continue;
        if (!spec.requiredFiles.contains(name)) {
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
      // 清理旧版模型目录，避免升级后残留已弃用的模型文件占用空间。
      await _removeOtherModelDirectories(dir);
      report(OfflineModelState.ready, progress: 1, message: '离线模型已就绪');
    } on OfflineModelCancelledException {
      report(
        OfflineModelState.paused,
        message: '已取消下载离线模型，进度已保存，可继续下载',
      );
      throw const TranslationException('已取消下载离线模型');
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
    required File sidecarFile,
    required int total,
    required void Function(int received) onProgress,
    OfflineDownloadCancelToken? cancelToken,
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

    int chunkLength(int index) {
      final start = index * chunkSize;
      return math.min(total, start + chunkSize) - start;
    }

    // 读取上次未完成的分片记录；只有 total/chunkSize 完全一致才复用，
    // 避免模型包版本变化后把旧分片拼进新文件。
    final completed = <int>{};
    var resume = false;
    if (await partFile.exists() && await sidecarFile.exists()) {
      try {
        final raw = jsonDecode(await sidecarFile.readAsString());
        if (raw is Map &&
            raw['total'] == total &&
            raw['chunkSize'] == chunkSize &&
            raw['completed'] is List) {
          for (final item in (raw['completed'] as List)) {
            if (item is num) {
              final index = item.toInt();
              if (index >= 0 && index < chunkCount) completed.add(index);
            }
          }
          resume = true;
        }
      } catch (_) {
        resume = false;
      }
    }
    if (!resume) {
      completed.clear();
      await _deleteIfExists(partFile);
      await _deleteIfExists(sidecarFile);
    } else if (completed.length == chunkCount) {
      cancelToken?.throwIfCancelled();
      onProgress(total);
      return;
    }
    final raf = await partFile.open(
      mode: resume ? FileMode.append : FileMode.write,
    );
    try {
      if (await raf.length() != total) {
        await raf.truncate(total);
      }
    } catch (_) {
      // 某些平台 truncate 扩展失败时，最后一块写完后仍会达到完整长度。
    }

    var writeQueue = Future<void>.value();
    var sidecarQueue = Future<void>.value();
    Future<void> writeAt(int offset, List<int> data) {
      final next = writeQueue.then((_) async {
        await raf.setPosition(offset);
        await raf.writeFrom(data);
      });
      writeQueue = next.catchError((Object _) {});
      return next;
    }

    // 记录每个分片「写到过的最远偏移」。重试同一条分片时从 0 重新接收，
    // 已写过的字节不会重复累计，保证 received 单调、不超过 total。
    final chunkWritten = <int, int>{
      for (final index in completed) index: chunkLength(index),
    };
    int receivedNow() {
      var totalWritten = 0;
      for (final value in chunkWritten.values) {
        totalWritten += value;
      }
      return totalWritten > total ? total : totalWritten;
    }

    void persistSidecar() {
      final snapshot = completed.toList()..sort();
      sidecarQueue = sidecarQueue
          .then((_) async {
            await sidecarFile.writeAsString(
              jsonEncode({
                'total': total,
                'chunkSize': chunkSize,
                'completed': snapshot,
              }),
              flush: true,
            );
          })
          .catchError((_) {});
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
      cancelToken?.throwIfCancelled();
      try {
        final request = http.Request('GET', Uri.parse(url));
        request.headers['User-Agent'] = 'InkFetch';
        request.headers['Accept-Encoding'] = 'identity';
        request.headers['Range'] = 'bytes=$start-$end';
        // 复用长连接 client：同一 host 的多个分片不必反复 TCP/TLS 建连。
        final response = await _client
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
          cancelToken?.throwIfCancelled();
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
      } on OfflineModelCancelledException {
        rethrow;
      } on TranslationException {
        rethrow;
      } catch (error) {
        throw TranslationException('分片下载中断：$error');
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
        cancelToken?.throwIfCancelled();
        final index = nextChunk++;
        if (index >= chunkCount) break;
        if (completed.contains(index)) continue;
        final start = index * chunkSize;
        final end = math.min(total, start + chunkSize) - 1;
        Object? lastError;
        for (var round = 0; round < 2; round++) {
          for (final url in tryUrls) {
            try {
              await fetchRange(index, url, start, end);
              lastError = null;
              break;
            } on OfflineModelCancelledException {
              rethrow;
            } catch (error) {
              lastError = error;
            }
          }
          if (lastError == null) break;
        }
        if (lastError != null) {
          throw TranslationException('模型分片下载失败：$lastError');
        }
        completed.add(index);
        persistSidecar();
      }
    }

    try {
      await Future.wait([
        for (var i = 0; i < workerCount; i++) worker(i),
      ]);
      await writeQueue;
      await sidecarQueue;
      cancelToken?.throwIfCancelled();
      onProgress(total);
    } finally {
      try {
        await writeQueue;
      } catch (_) {}
      try {
        await sidecarQueue;
      } catch (_) {}
      await raf.close();
    }
  }

  Future<void> _downloadFrom(
    String url,
    File partFile, {
    OfflineDownloadCancelToken? cancelToken,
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
        cancelToken?.throwIfCancelled();
        sink.add(chunk);
        received += chunk.length;
        onProgress(received, total);
      }
      await sink.flush();
      await sink.close();
    } on OfflineModelCancelledException {
      try {
        await sink.flush();
        await sink.close();
      } catch (_) {}
      rethrow;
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
    // 模型包已经过 SHA-256 校验；放到后台 isolate 解压，避免主 isolate
    // 在解压 80MB 模型时卡住界面动画/输入。extractFileToDisk 会拒绝路径穿越。
    final zipPath = zipFile.path;
    final targetPath = target.path;
    await Isolate.run(() => extractFileToDisk(zipPath, targetPath, verify: true));
  }

  Future<void> delete() async {
    final dir = await _baseDir();
    final target = dir.path;
    if (await dir.exists()) {
      await Directory(target).delete(recursive: true);
    }
    await _removeOtherModelDirectories(dir);
  }

  /// 清理当前模型目录以外的旧版离线模型文件，例如已下线的 Hy-MT1.5。
  Future<void> purgeLegacyModels() async {
    try {
      final dir = await _baseDir();
      await _removeOtherModelDirectories(dir);
    } catch (_) {
      // 目录不可用或清理失败时保持静默，不阻塞应用启动与翻译。
    }
  }

  /// 删除 `models/translate` 下除当前模型目录外的旧模型版本目录。
  Future<void> _removeOtherModelDirectories(Directory current) async {
    try {
      final parent = current.parent;
      if (!await parent.exists()) return;
      await for (final entity in parent.list(followLinks: false)) {
        if (entity is! Directory) continue;
        if (entity.path == current.path) continue;
        try {
          await entity.delete(recursive: true);
        } catch (_) {
          // 清理失败不影响当前模型使用。
        }
      }
    } catch (_) {
      // 忽略清理异常。
    }
  }

  static Future<String> _sha256OfFile(File file) async {
    final path = file.path;
    // 模型文件哈希放到后台 isolate，主线程不卡顿。
    return Isolate.run(() async {
      final digest = await sha256.bind(File(path).openRead()).first;
      return digest.toString();
    });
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
