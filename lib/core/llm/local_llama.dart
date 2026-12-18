import 'dart:io';
import 'dart:math' as math;

import 'package:llamadart/llamadart.dart';

/// 已加载的本地 GGUF 引擎及其实际推理设备描述。
class LocalLlamaLoad {
  final LlamaEngine engine;
  final String deviceLabel;
  final bool usingGpu;

  const LocalLlamaLoad({
    required this.engine,
    required this.deviceLabel,
    required this.usingGpu,
  });
}

class _GpuPlan {
  final GpuBackend backend;
  final GpuDeviceInfo device;

  const _GpuPlan(this.backend, this.device);
}

/// 加载本地 GGUF 模型，优先使用可用的 GPU 后端，失败时自动回退 CPU。
///
/// llama.cpp 在 Windows 上会按顺序把集成显卡排在独立显卡前面，直接使用默认
/// 设备会把独显机器跑在核显上，速度反而慢于 CPU。这里先枚举设备的类型与
/// 显存，挑选真正的独立显卡；Android 上优先尝试 OpenCL（高通 Adreno 等
/// 专有 Vulkan 驱动会被 llama.cpp 拒绝），再尝试 Vulkan，最后回退 CPU。
Future<LocalLlamaLoad> loadLocalLlama({
  required String modelPath,
  required int contextSize,
  int batchSize = 512,
  int microBatchSize = 256,
  bool preferGpu = true,
}) async {
  final cores = Platform.numberOfProcessors;
  // 安卓/iOS 的八核多为大小核；线程数超过性能核（通常 4 个）时每个 token
  // 都要等小核同步，反而变慢，因此保持 4 线程上限。
  final maxThreads = Platform.isAndroid || Platform.isIOS ? 4 : 12;
  final threads = math.max(1, math.min(maxThreads, cores));

  final plans = preferGpu
      ? await _discoverGpuPlans()
      : const <_GpuPlan>[];
  for (final plan in plans) {
    try {
      final engine = await _loadWithParams(
        modelPath,
        ModelParams(
          contextSize: contextSize,
          device: ComputeDevice.gpu,
          gpuLayers: -1,
          preferredBackend: plan.backend,
          mainGpu: plan.device.mainGpu,
          splitMode: ModelSplitMode.none,
          numberOfThreads: threads,
          numberOfThreadsBatch: threads,
          batchSize: batchSize,
          microBatchSize: microBatchSize,
        ),
      );
      final report = await engine.getLoadReport();
      if (report != null && report.device != ComputeDevice.gpu) {
        await engine.dispose();
        continue;
      }
      final backendLabel = report?.backendName.isNotEmpty == true
          ? report!.backendName
          : plan.backend.name;
      final description = plan.device.description.trim();
      return LocalLlamaLoad(
        engine: engine,
        deviceLabel: description.isEmpty
            ? backendLabel
            : '$backendLabel · $description',
        usingGpu: true,
      );
    } catch (_) {
      // 该 GPU 后端或设备不可用，继续尝试下一个设备，最终回退 CPU。
    }
  }

  final engine = await _loadWithParams(
    modelPath,
    ModelParams(
      contextSize: contextSize,
      device: ComputeDevice.cpu,
      gpuLayers: 0,
      preferredBackend: GpuBackend.cpu,
      numberOfThreads: threads,
      numberOfThreadsBatch: threads,
      batchSize: batchSize,
      microBatchSize: microBatchSize,
    ),
  );
  return LocalLlamaLoad(
    engine: engine,
    deviceLabel: 'CPU · $threads 线程',
    usingGpu: false,
  );
}

Future<LlamaEngine> _loadWithParams(String modelPath, ModelParams params) {
  return LlamaEngine.load(
    LlamaModel(ModelSource.path(modelPath)),
    params: params,
  );
}

/// 枚举当前进程可用的 GPU 设备并排序。
///
/// 只使用已随应用打包的后端：Windows 为 Vulkan，Android 为 OpenCL 与 Vulkan。
Future<List<_GpuPlan>> _discoverGpuPlans() async {
  if (!Platform.isWindows && !Platform.isAndroid && !Platform.isLinux) {
    return const [];
  }
  final backends = Platform.isAndroid
      ? const [GpuBackend.opencl, GpuBackend.vulkan]
      : const [GpuBackend.vulkan];
  final plans = <_GpuPlan>[];
  final probe = LlamaEngine(LlamaBackend());
  try {
    for (final backend in backends) {
      try {
        final devices = await probe.listGpuDevices(probeBackends: [backend]);
        for (final device in devices) {
          if (device.type == GpuDeviceType.cpu) continue;
          if (_isSoftwareRenderer(device)) continue;
          plans.add(_GpuPlan(backend, device));
        }
      } catch (_) {
        // 该后端模块未打包或驱动不可用，跳过。
      }
    }
  } finally {
    try {
      await probe.dispose();
    } catch (_) {}
  }
  // 同一后端内独显优先、空闲显存大的优先；跨后端保持尝试顺序
  // （Android 上 OpenCL 在前，Windows 只有 Vulkan）。
  final order = <GpuBackend, int>{
    for (var i = 0; i < backends.length; i++) backends[i]: i,
  };
  plans.sort((a, b) {
    final byBackend = (order[a.backend] ?? 0).compareTo(order[b.backend] ?? 0);
    if (byBackend != 0) return byBackend;
    final aDiscrete = a.device.type == GpuDeviceType.discreteGpu;
    final bDiscrete = b.device.type == GpuDeviceType.discreteGpu;
    if (aDiscrete != bDiscrete) return aDiscrete ? -1 : 1;
    return b.device.memoryFreeBytes.compareTo(a.device.memoryFreeBytes);
  });
  return plans;
}

bool _isSoftwareRenderer(GpuDeviceInfo device) {
  final text =
      '${device.name} ${device.description} ${device.deviceId}'.toLowerCase();
  return text.contains('swiftshader') ||
      text.contains('llvmpipe') ||
      text.contains('softpipe') ||
      text.contains('lavapipe') ||
      text.contains('software') ||
      text.contains('basic render');
}
