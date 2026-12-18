# Hy-MT3 定制原生运行时（llamadart-stq）

本目录存放带 **STQ1_0（Hy-MT3-1.8B 1.25-bit 三值量化）** 内核的 `llamadart` 原生动态库，供应用离线翻译功能加载 `Hy-MT3-1.8B-1.25bit.gguf`。

## 来源与版本

- 外层封装：[`leehack/llamadart-native`](https://github.com/leehack/llamadart-native) `v1.1.1-6`（commit `d243330354245b4f6e9742554ccb59126b4c26a3`）
- 推理内核：llama.cpp `v1.1.1`（commit `1579b02545274244eb159d204218d8dfab37baf0`）
- 合入补丁：[llama.cpp PR #22836](https://github.com/ggml-org/llama.cpp/pull/22836)（STQ1_0 量化类型、CPU/ARM NEON 内核、模型加载与量化工具支持）
- 冲突处理：`ggml.h` 中 `GGML_TYPE_F8_E4M3 = 43`、`GGML_TYPE_STQ1_0 = 44`、`GGML_TYPE_COUNT = 45`；`llama.h` 中 `LLAMA_FTYPE_MOSTLY_STQ1_0 = 43`，与模型 `general.file_type = 43` 一致。补丁只扩展枚举值与量化内核，不改变 `llamadart` 绑定依赖的结构体布局。

## 目录说明

| 目录 | 目标 | 说明 |
| --- | --- | --- |
| `windows-x64/` | Windows x64 | 含 STQ1_0 CPU 内核的 `ggml-cpu.dll` / `llamadart.dll` 等，以及同源 llama.cpp 提交构建的官方 `ggml-vulkan.dll` 与 VC 运行库 |
| `android-arm64/` | Android arm64-v8a | 含 STQ1_0 内核的多 CPU 变体（armv8.0/8.2/8.6/9.0/9.2）与 `libllamadart.so`，以及官方 Vulkan/OpenCL 后端模块 |
| `android-x64/` | Android x86_64 | 含 STQ1_0 内核的 `libggml-cpu.so` / `libllamadart.so`，以及官方 Vulkan/OpenCL 后端模块 |

> 当前 STQ1_0 仅有 CPU 后端内核，Android 的 Hy-MT3 1.25-bit 固定以 CPU 方式加载模型；Vulkan/OpenCL 模块随包保留，供标准量化模型（如 Windows 默认的 Hy-MT3-1.8B Q4_K_M）使用，同时满足 `llamadart` hook 的后端清单校验。Windows 上 Q4_K_M 实测可由 `ggml-vulkan.dll` 在 RTX 4070 SUPER 上加速，设备不可用时自动回退 CPU。

## 构建说明

- 本地构建时 `llamadart-native` 的 `tools/build_identity.py` 会把 llama.cpp 的未提交改动记为 `+dirty.<digest>`，而 `llamadart 0.31.0` 的运行时准入只接受 `llama.cpp=1579b02545274244eb159d204218d8dfab37baf0`（完整提交号、不接受 `+dirty` 后缀）。因此本地定制构建通过环境变量 `LLAMADART_STQ_STRIP_DIRTY=1` 让身份字段上报上游提交号；上游 `patches/llama.cpp` 的摘要仍按实际内容计算。对外分发前如需严格区分定制构建，应在 `llamadart` 侧增加对 STQ 补丁的准入标识。
- Android arm64 构建需要 KleidiAI `v1.32.0` 源码；本机构建通过 `-DFETCHCONTENT_SOURCE_DIR_KLEIDIAI=...` 指向已拉取的源码，避免访问 GitHub Release 失败。
- 完整模型与校验信息见 `lib/core/translate/offline_model.dart` 中的 `hyMt3Model`。