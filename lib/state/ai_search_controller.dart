import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../core/ai_search/ai_intent_engine.dart';
import '../core/ai_search/ai_intent_planner.dart';
import '../core/translate/offline_model.dart';
import '../core/translate/translation_engine.dart';

/// 阿里通义 Qwen3.5-0.8B（unsloth 动态 4-bit UD-Q4_K_XL）GGUF，用于
/// 中文自然语言搜索的意图分析。体积分半、CPU 也能跑到秒级，GPU 上
/// 单次分析不到 150ms；Apache-2.0 许可。
const OfflineModelSpec qwenSearchModel = OfflineModelSpec(
  id: 'qwen3.5-0.8b-ud-q4-k-xl',
  displayName: 'Qwen3.5-0.8B 意图分析模型（4-bit）',
  fileName: 'Qwen3.5-0.8B-UD-Q4_K_XL.gguf',
  downloadUrl:
      'https://github.com/Roambus/inkfetch/releases/download/'
      'ai-search-model-qwen35-08b-v1/Qwen3.5-0.8B-UD-Q4_K_XL.gguf',
  sha256: '3177ebd67afe4438374da19e690bc1b98756f7e0fea9240e1be404336156a7b5',
  sizeBytes: 558772480,
  requiredFiles: ['Qwen3.5-0.8B-UD-Q4_K_XL.gguf'],
);

/// AI 搜索：模型状态、下载管理与意图分析入口。
///
/// 没有模型时走 [heuristicPlan] 规则规划（零延迟）；模型就绪后自动加载，
/// [analyze] 返回更准的查询计划，失败仍回退规则结果。
class AiSearchController extends ChangeNotifier {
  final OfflineModelManager _modelManager;
  final AiIntentEngine _engine = AiIntentEngine();
  OfflineModelStatus modelStatus = const OfflineModelStatus(
    OfflineModelState.missing,
  );
  bool loaded = false;
  bool _downloading = false;
  Future<void>? _loadFuture;
  Future<void>? _downloadFuture;
  OfflineDownloadCancelToken? _modelCancelToken;
  bool _engineStarting = false;

  AiSearchController({OfflineModelManager? modelManager})
    : _modelManager = modelManager ?? OfflineModelManager(spec: qwenSearchModel, category: 'ai-search');

  bool get isDownloading => _downloading;

  /// 意图分析引擎的推理设备描述；未加载时为 null。
  String? get engineLabel => _engine.deviceLabel;

  /// 模型是否已下载就绪。
  Future<bool> modelReady() => _modelManager.isReady();

  Future<void> ensureLoaded() {
    if (loaded) return Future.value();
    if (_loadFuture != null) return _loadFuture!;
    final future = () async {
      try {
        final ready = await _modelManager.isReady();
        modelStatus = OfflineModelStatus(
          ready ? OfflineModelState.ready : OfflineModelState.missing,
          progress: ready ? 1 : null,
          message: ready ? 'AI 搜索模型已就绪' : null,
        );
      } finally {
        loaded = true;
        notifyListeners();
      }
    }();
    _loadFuture = future;
    return future;
  }

  /// 后台预热：模型就绪时提前加载引擎，首次 AI 搜索即可全速。
  Future<void> warmUp() async {
    await ensureLoaded();
    try {
      if (!await _modelManager.isReady()) return;
      if (_engine.deviceLabel != null || _engineStarting) return;
      _engineStarting = true;
      try {
        _engine.attach(await _modelManager.modelDirectoryPath() + _modelFileSuffix());
        await _engine.warmUp();
        notifyListeners();
      } finally {
        _engineStarting = false;
      }
    } catch (_) {
      // 预热失败不影响功能；analyze 时会再尝试并回退规则规划。
    }
  }

  String _modelFileSuffix() =>
      Platform.pathSeparator + qwenSearchModel.fileName;

  /// 分析意图：模型可用时返回模型计划，否则返回启发式计划（永远非空）。
  Future<AiSearchPlan> analyze(String query) async {
    await ensureLoaded();
    try {
      if (await _modelManager.isReady()) {
        if (_engine.deviceLabel == null && !_engineStarting) {
          _engineStarting = true;
          try {
            _engine.attach(
              await _modelManager.modelDirectoryPath() + _modelFileSuffix(),
            );
            await _engine.warmUp();
          } finally {
            _engineStarting = false;
          }
        }
        final plan = await _engine.analyze(query);
        if (plan != null) return plan;
      }
    } catch (_) {
      // 任何模型侧失败都退回规则规划，保证搜索不被阻塞。
    }
    return heuristicPlan(query);
  }

  Future<void> downloadModel() async {
    await ensureLoaded();
    await _downloadModelOnce();
  }

  Future<void> _downloadModelOnce() {
    final existing = _downloadFuture;
    if (existing != null) return existing;
    final token = OfflineDownloadCancelToken();
    _modelCancelToken = token;
    final future = _runDownload(token);
    _downloadFuture = future;
    return future.whenComplete(() {
      if (identical(_downloadFuture, future)) _downloadFuture = null;
      if (identical(_modelCancelToken, token)) _modelCancelToken = null;
    });
  }

  void cancelModelDownload() {
    _modelCancelToken?.cancel();
  }

  Future<void> _runDownload(OfflineDownloadCancelToken cancelToken) async {
    _downloading = true;
    modelStatus = const OfflineModelStatus(
      OfflineModelState.downloading,
      progress: 0,
      message: '准备下载模型',
    );
    notifyListeners();
    try {
      await _modelManager.download(cancelToken: cancelToken);
      modelStatus = const OfflineModelStatus(
        OfflineModelState.ready,
        progress: 1,
        message: 'AI 搜索模型已就绪',
      );
      notifyListeners();
      unawaited(warmUp());
    } on TranslationException catch (error) {
      modelStatus = OfflineModelStatus(
        error.message.contains('已取消')
            ? OfflineModelState.paused
            : OfflineModelState.failed,
        message: error.message,
      );
      notifyListeners();
      rethrow;
    } catch (error) {
      modelStatus = OfflineModelStatus(
        OfflineModelState.failed,
        message: 'AI 搜索模型下载失败：$error',
      );
      notifyListeners();
      rethrow;
    } finally {
      _downloading = false;
      notifyListeners();
    }
  }

  Future<void> deleteModel() async {
    await _engine.dispose();
    _engineStarting = false;
    await _modelManager.delete();
    modelStatus = const OfflineModelStatus(OfflineModelState.missing);
    notifyListeners();
  }

  @override
  void dispose() {
    _engine.dispose();
    _modelManager.dispose();
    super.dispose();
  }
}
