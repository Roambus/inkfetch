# 墨取 InkFetch

<p align="center">
  <img src="assets/icon/inkfetch_mark_320.png" width="140" alt="墨取 InkFetch" />
</p>

原生 Flutter 实现的 GitHub 多镜像高速下载器，支持 Android 手机 / 平板与 Windows / Linux 桌面端。中文名「墨取」，英文名 InkFetch。

不套 WebView、不启动本地网页服务，桌面端是真正的原生窗口，Android 端使用 SAF 直接写入你选择的文件夹。

## 功能

- **多镜像分片下载**：内置多类下载源（GitHub 官方、codeload、jsDelivr 与各类加速代理），按实测速度加权分配连接
- **分层探测**：先测常用镜像，可用分片源不足时才扩展到长尾与实验源
- **首段哈希隔离**：镜像返回的首段内容哈希不一致时直接排除，避免把错误页 / 篡改文件拼进结果
- **闲置源抢占**：慢源攥着分片不放时，空闲连接会把那段重新拉一遍，谁先完成算谁的；输的一方丢弃缓冲，不影响最终文件
- **IP 池入源**：同一域名的不同 IP 当作独立源，靠连接工厂拨号到指定 IP 而 Host/SNI 不变；池子为空时静默退回系统解析
- **动态配权**：按实测速度重新分配连接，被限流的源不会永久作废
- **动态镜像发现**：探测下载链接时自动读取重定向、`Link` 与常见镜像 / CDN 响应头以及 SourceForge 镜像页，发现源与内置源去重后参与加速
- **断点续传**：状态记在目标文件旁的 `.octopart`（命令行与桌面端一致；桌面端另有一份应用数据目录副本），取消或退出后可继续；预分配完立刻落一次记录，强杀重启也能接着下，不会另存成 `xxx (1)`
- **SHA-256 校验**：完成后计算哈希；Release 资产与 GitHub 官方 digest 比对，Hugging Face 走仓库文件树下载时用 `lfs.oid` 核对（直接给文件直链时拿不到远端摘要，只记录本地 SHA-256）
- **统一搜索式发现**：项目名按 star 搜索；用户/组织页列出公开仓库与简介；仓库页集中显示中文优先 README、源码 ZIP、最新稳定版和预览版资产
- **弱网元数据**：GitHub API 直连与公共转发并发竞速，成功结果短期缓存；API 不可用时仍保留仓库 ZIP、原网页和可识别的文件直链
- **直接下载**：搜索结果中的文件点击即创建下载任务，不必先运行完整镜像测速；特殊仓库/HF 文件树仍可继续选择
- **镜像识别**：粘贴已收录镜像站的链接会自动剥离前缀（支持多层）还原成原始链接
- **Hugging Face**：支持单个模型文件与整个仓库的文件列表；LFS 大文件经 CDN 重定向后仍可 Range 分片
- **命令行**：`--url` / `--probe` / `--list` / `--list-mirrors` / `--version`，`--json` 输出便于脚本与 AI 调用（stdout 只有一行 JSON，进度与日志走 stderr）
- **下载队列与重启恢复**：队列持久化，启动时可一键继续未完成任务
- **实时可视化**：分片热力图、实时速度 / 剩余时间、每个源的线程与流量统计
- **无需全部存储权限**：Android 首次启动选择并授权一个文件夹，之后下载到该目录，也可在设置中更改；持久化授权便于外部应用打开文件
- **Markdown 阅读**：README 按标题、列表、代码、表格、引用和图片排版；常见 HTML 标签、详情折叠、图片与表格会转换为可渲染 Markdown；相对链接可直接打开，图片在 raw 地址不可达时自动回退到代理/CDN
- **版本选择器与版本说明**：仓库页用版本选择器切换 Release（默认最新含预发布，支持加载更多），项目说明与版本说明默认折叠并可展开收起
- **AI 搜索**：在搜索框用中文自然语言描述需求（如「找一个能屏蔽广告的安卓浏览器」），点击立即用内置关键词规则出结果；可选下载 Qwen3.5-0.8B 4-bit 意图分析模型，在本地理解模糊意图后自动生成中英两组关键词补充检索，结果合并去重并按 star 排序，推理优先 GPU、自动回退 CPU
- **离线 / 在线翻译**：离线源使用腾讯混元 Hy-MT3-1.8B，支持 100 余种语言互译：Windows 自动下载官方 Q4_K_M 模型（约 1.3 GB），优先通过 Vulkan GPU 加速，不可用时回退 CPU；Android 使用 1.25-bit 模型（约 440 MB），通过 `native/llamadart-stq` 内置的 STQ1_0 CPU 内核推理。离线翻译首批 1 段、后续每 3 段返回一次分片结果，长文档可边译边看；启动时后台预热模型，首次翻译无需等待模型装载。另支持 DeepL、Google、Azure、百度、腾讯、阿里、有道、OpenAI 兼容、LibreTranslate 等在线 API；翻译时保护代码块与专有名词，仅翻译代码块注释
- **即时下载反馈**：点击下载立即进入准备任务，显示解析、探测和连接阶段，可取消或重试
- **应用内更新**：只与本仓库 GitHub 最新 Release 比较，更新包在应用内加速下载，完成后调起安装

## 命令行

```bash
InkFetch.exe --url <链接> [--out <目录>] [--no-verify] [--json]
InkFetch.exe --list <链接>          # 列出仓库里能下什么
InkFetch.exe --probe <链接>         # 只测速，不下载
InkFetch.exe --list-mirrors
InkFetch.exe --version
```

`--json` 时 stdout 只有一行合法 JSON，进度与日志走 stderr。
退出码：`0` 成功、`1` 参数错误、`2` 下载失败、`3` 校验失败。

Windows 上的 exe 是 GUI 子系统（双击不弹黑框），所以 PowerShell / cmd
**不会等待**它：`$v = & InkFetch.exe --version --json` 会立刻返回空值，
管道被关掉后程序自己也拿不到输出。脚本里请用下面任一方式拿 stdout：

```powershell
# 方式一：重定向到文件（cmd 与 PowerShell 都适用）
cmd /c "InkFetch.exe --list https://github.com/lllyasviel/Fooocus --json > out.json"

# 方式二：显式等待并收集输出
$p = Start-Process InkFetch.exe -ArgumentList '--version','--json' -NoNewWindow -Wait `
     -PassThru -RedirectStandardOutput out.json -RedirectStandardError err.txt
$p.ExitCode
```

管道被对面提前关闭（`... | Select-Object -First 1`）或上面那种“拿不到输出”的
情况都不会打断下载，也不会把退出码改成 255；stderr 首行可能有一句引擎初始化
日志（`Using the Impeller rendering backend`），解析 JSON 时只看 stdout 即可。

## 加速

两条互不依赖的路径，都可以不用：

| 方式 | 平台 | 需要什么 |
| --- | --- | --- |
| hosts 写入 | Windows | 一次 UAC 授权 |
| DNS 分流 VPN | Android | 系统的 VPN 授权；仅路由虚拟 DNS，不代理正文流量 |

「加速服务器」是中转用的，**应用不预置任何地址**，要在设置里自己填。
不填就只是没有这条路径，其它功能照常。

## 下载

在 [Releases](https://github.com/Roambus/inkfetch/releases) 获取最新版本。

应用启动后会通过 GitHub Releases 检查新版本。弹窗中可直接使用应用内多源下载，
完成后 Windows 打开安装包、Android 调起系统安装器；也可以跳过这个版本。

| 产物 | 说明 |
| --- | --- |
| `InkFetch-3.4.0-beta.11-android-universal.apk` | 通用 APK，不确定机型时选这个 |
| `InkFetch-3.4.0-beta.11-android-arm64-v8a.apk` | 现代 Android 设备（体积更小） |
| `InkFetch-3.4.0-beta.11-android-armeabi-v7a.apk` | 较老的 32 位设备 |
| `InkFetch-3.4.0-beta.11-android-x86_64.apk` | 模拟器 / x86 设备 |
| `InkFetch-3.4.0-beta.11-windows-x64-setup.exe` | Windows 安装版，含开始菜单与卸载入口 |
| `InkFetch-3.4.0-beta.11-windows-x64.exe` | Windows 单文件便携版，复制后直接运行，无需旁边的 DLL 或 data 目录 |

每个 Release 附带 `SHA256SUMS.txt`，可用 `sha256sum -c SHA256SUMS.txt` 校验下载结果。

### Windows 单文件版

单文件 EXE 把一个 Flutter 桌面应用所需的引擎 DLL 与 `data/` 全部压进 exe 尾部
（Windows 自带 Compression API，LZMS 算法，约 2.8× 压缩），双击即用。

运行时的落盘范围：

- 引擎 DLL 与 `data/` 解到 `%TEMP%\InkFetch-<pid>-<计数>`（启动前先清理陈旧目录），
  程序退出后由同程序的 `--gc` 子进程删除；清理器持有原进程句柄并等待其真正退出，
  不会在应用仍运行时删除资源。正常退出和崩溃后会清理，强杀后的残留由下次启动清理。
- 单文件版按「便携」处理：设置、下载记录、队列、断点续传状态写在 exe 旁边的
  `data\inkfetch\` 里（拷走 exe 时会一起带走；想彻底清空就删这个目录）。
  安装版和从 `Release\` 目录直接运行的开发构建用 `%APPDATA%\InkFetch`；
  早期版本留下的注册表 `HKCU\Software\InkFetch` 只作兼容读取。
- 断点续传状态不再以下载目录里的 `xxx.octopart` 文件形式存在，因此下载文件夹里
  只有你要下载的文件本身（Android 端仍使用 `.octopart` 文件，行为不变）。
- exe 旁边不会解压出引擎资源：把 exe 单独拷到空目录或桌面运行都可以。

## 构建

需要 Flutter 3.47.0 或更高版本；当前发布使用 Flutter 3.47 / Dart 3.13 验证。

### Android

```bash
flutter pub get
flutter build apk --release --split-per-abi   # 按 ABI 拆分
flutter build apk --release                   # 通用 APK
```

产物位于 `build/app/outputs/flutter-apk/`。

发布签名通过 `android/key.properties` 配置（该文件已被 git 忽略）：

```properties
storeFile=inkfetch-release.jks
storePassword=******
keyAlias=inkfetch
keyPassword=******
```

缺少该文件时会回退到 debug 签名，方便本地 `flutter run --release`；正式分发请务必配置自己的 keystore。

### Windows

安装 Visual Studio 2022（Desktop development with C++）后：

```powershell
# 安装版 + 单文件便携 EXE
powershell -ExecutionPolicy Bypass -File scripts\build_windows.ps1

# 单文件 EXE（含冒烟验证）
powershell -ExecutionPolicy Bypass -File scripts\build_single_exe.ps1
```

目录版产物位于 `build\windows\x64\runner\Release\`，供 Inno Setup 和单文件壳使用；发布便携版只分发 `dist\InkFetch-<版本>-windows-x64.exe`。

单文件版产物是 `dist\InkFetch-<版本>-windows-x64.exe`。打包不需要额外工具：
runner 二进制自己带 `--pack` 参数即可当打包器用（`InkFetch.exe --pack --release <Release 目录> --out <输出 exe>`）。
脚本最后会把 exe 拷进一个空临时目录启动一次，确认窗口能起来、exe 同目录没有新增文件、
退出后 `%TEMP%` 里的解压目录已删除。

Flutter 官方没有单文件 EXE 目标，这个单文件版由 runner 自身实现：把引擎 DLL 声明为
延迟加载（`/DELAYLOAD`），启动时先从自身尾部解压出资源再加载，因此不需要外部
7z/tar 之类的解包器，也不会在磁盘上留下长期驻留的安装目录。

### Linux

```bash
flutter pub get
flutter build linux --release
```

## CI / 发布

`.github/workflows/build.yml` 包含四个任务：

1. `check`：`flutter analyze` + `flutter test`
2. `android`：构建通用与三种 ABI 的 APK（配置了签名 secrets 时使用正式签名）
3. `windows`：构建 Windows release、便携 ZIP 与单文件 EXE
4. `release`：仅在仓库变量 `ENABLE_CI_RELEASE=true` 且推送 `v*` 标签时发布

可选签名 secrets：`KEYSTORE_BASE64`、`KEYSTORE_PASSWORD`、`KEY_ALIAS`、`KEY_PASSWORD`。

正式发布默认使用维护者本地构建的同签名 APK、Windows 安装版与单文件版，再上传到
GitHub Release；未配置签名 secrets 时，请勿开启 CI 自动发布，以免 debug 签名包覆盖
正式包。推送标签仍会执行检查与构建：

```bash
git tag v3.3.1
git push origin v3.3.1
```

## 测试

```bash
flutter analyze
flutter test
```

覆盖 URL 解析、镜像候选生成、连接调度、本地 HTTP Range 分片下载、SHA-256 校验与界面布局。

## 代码结构

```
lib/
├── core/
│   ├── mirrors.dart      # 112 个下载源定义与候选生成
│   ├── probe.dart        # 分层探测、首段哈希校验、单流链接专用参数
│   ├── scheduler.dart    # 按速度加权分配连接
│   ├── downloader.dart   # 分片下载、断点续传、SHA-256
│   ├── discovery.dart    # 统一搜索、仓库 README/Release、缓存与网页兜底
│   ├── site_parser.dart  # GitHub / HF / 通用链接解析与文件名净化
│   ├── platform.dart     # 原生通道（SAF / 前台服务 / 文件夹复制）
│   ├── kv_store.dart     # 键值存储（Windows 注册表 / 其他平台 prefs）
│   ├── resume_store.dart # 断点续传状态（sidecar：目标文件旁 `.octopart`）
│   └── storage.dart      # 设置、历史、队列持久化
├── state/app_controller.dart  # 应用状态与下载编排
└── ui/                   # 页面与组件（transfer_dock.dart 是全局传输坞）

windows/runner/
├── native_store.cpp      # app.inkfetch/store 方法通道（HKCU 注册表）
├── payload.cpp           # 单文件版：内嵌资源打包 / 解压 / 延迟加载 / 退出清理
└── main.cpp              # 启动入口（普通构建与单文件版共用）
```

## 说明

- 镜像均为第三方服务，可用性与速度会随时间变化；应用会自动跳过失效的源。
- 本工具只做下载加速，请遵守所在地区法律与 GitHub 服务条款。
- 卸载 / 清理：单文件版没有安装目录，删掉 exe（以及它旁边的 `data\inkfetch`）即可；
  安装版删 `%APPDATA%\InkFetch`；Windows 早期版本留下的 `HKCU\Software\InkFetch` 只作兼容读取。
- Windows 与 Android 产物均在 GitHub Actions 上构建，本地 Linux 无法交叉编译。

## 许可证

[MIT](LICENSE) © 2026 Roambus
