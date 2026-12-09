## 墨取 InkFetch 3.2.1

修复「检查更新」的下载体验：应用内直接完成更新，不再跳转浏览器。

### 更新流程

- **应用内更新恢复可用**：GitHub Release API 未回传安装包摘要时，自动从随版本发布的 `SHA256SUMS.txt` 补全校验值。此前缺失摘要会退到「打开发布页」跳浏览器，现在「应用内更新」按钮始终可用，走内置多源分片下载器。
- **下载失败自动重试**：更新包下载失败后自动换一轮源探测重试一次；主动取消不触发重试。
- **校验阶段有反馈**：下载完成后的 SHA-256 校验期间明确显示「正在校验 SHA-256…」，不再停在 99.9% 静默等待。

### 其他

- 底部导航入口的对齐与排版微调。

### 下载

| 产物 | 说明 |
| --- | --- |
| `InkFetch-3.2.1-android-universal.apk` | 通用 APK，不确定机型时选这个 |
| `InkFetch-3.2.1-android-arm64-v8a.apk` | 现代 Android 设备（体积更小） |
| `InkFetch-3.2.1-android-armeabi-v7a.apk` | 较老的 32 位设备 |
| `InkFetch-3.2.1-android-x86_64.apk` | 模拟器 / x86 设备 |
| `InkFetch-3.2.1-windows-x64.exe` | Windows 单文件便携版，复制后直接运行，无需旁边的 DLL 或 data 目录 |

安装包未做商业签名，首次运行时 Windows SmartScreen 可能提示「未知发布者」，选择「仍要运行」即可；完整校验请核对 `SHA256SUMS.txt`。
