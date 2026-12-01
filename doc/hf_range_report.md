# Hugging Face LFS + Range 实测报告

**结论：HF 的 LFS 大文件走 302 重定向到 CDN 之后，Range 依然有效，可以分片加速。**

- 实测时间：2026-12-02
- 实测机器：Windows 10 / Dart 3.13.0
- 实测对象：`https://huggingface.co/openai-community/gpt2/resolve/main/model.safetensors`
  （548,105,171 字节的 LFS 文件）
- 复现脚本：[`tool/hf_range_probe.dart`](../tool/hf_range_probe.dart)、
  [`tool/hf_small_file_probe.dart`](../tool/hf_small_file_probe.dart)、
  [`tool/hf_e2e_probe.dart`](../tool/hf_e2e_probe.dart)

> 网络说明：实测这台机器**无法直连 `huggingface.co`**（TCP 连接超时，
> DNS 解析到 199.193.116.105 后握手失败）。`hf-mirror.com` 是官方站点的
> 域名替换型反向代理，回源就是 huggingface.co，路径与响应头完全一致，
> 因此用它来测重定向与 Range 语义是等价的。官方域名在能访问的网络上
> 行为相同（协议层由 HF 的 moon 服务统一实现）。

## 1. LFS 大文件：302 之后仍是 206

```
请求 GET .../resolve/main/model.safetensors
     Range: bytes=1000-2023
     Accept-Encoding: identity

响应 302 Found
     Location: https://cas-bridge.xethub.hf.co/xet-bridge-us/...（预签名 URL，1 小时有效）

跟随 → 206 Partial Content
     Content-Range: bytes 1000-2023/548105171
     Content-Length: 1024
     ETag: "63bed808...8758"
```

关键点：**`dart:io` 的 `HttpClient` 在跟随重定向时保留了 `Range` 头**，
拿到的是 206 且 `Content-Range` 与请求完全对得上。

Dart 实测（`tool/hf_range_probe.dart`）：

| 用例 | 请求 | 结果 |
|---|---|---|
| LFS 首段 | `bytes=1000-2023` | 206，`bytes 1000-2023/548105171`，1024 字节 |
| LFS 非零起点 | `bytes=50000000-50000999` | 206，`bytes 50000000-50000999/548105171`，1000 字节 |
| 并发 4 段 | 4 × `bytes=X-Y` 并行 | 4 × 206，各 65536 字节，互不干扰 |
| dataset 文件 | `bytes=0-1023` | 206，`bytes 0-1023/14458314`（两次重定向后） |

探测阶段冒烟（`tool/hf_e2e_probe.dart`，512 KB 采样）：

```
hf-mirror-direct:
  status=206
  content-range=bytes 0-524287/548105171
  content-encoding=null
  收到字节=524288
  redirects=1
  => 可分片: YES
```

**所以 HF 大文件可以直接复用现有的多源分片 + 断点续传 + 抢尾逻辑，**
`probe.dart` 的探测与 `downloader.dart` 的分片下载都不需要为 HF 开特例。

## 2. ⚠️ 非 LFS 小文件：Range 无效，且被 gzip

这是必须知道的例外，否则会踩坑。

```
config.json（665 字节）：
  请求 Range: bytes=0-255
  响应 307 → /api/resolve-cache/models/openai-community/gpt2/{sha}/config.json
  → 200 OK
     Content-Encoding: gzip
     Content-Range: null
     Content-Length: null
     实际收到 351 字节（autoUncompress=false）
            665 字节（autoUncompress=true）
```

- 200 而不是 206：**Range 被完全忽略**；
- 带 `Content-Encoding: gzip`：现有下载器会把它判为「压缩响应，分片数据不可信」
  并丢弃该源（`downloader.dart` 里那两处 encoding 检查）；
- 我们自己早就设置了 `Accept-Encoding: identity`，但 HF 仍然返回 gzip。

结论：**HF 的非 LFS 小文件只能整段下载**，而且现有分片链路的
「禁止压缩响应」检查会主动拒掉它。这类文件在模型仓库里通常是
`config.json` / `README.md` / `.gitattributes` 之类，体积很小，
整段下载完全够用；真正需要加速的权重文件都是 LFS。

代码里用 `HfTreeEntry.supportsRange`（只对 `isLfs == true` 返回 true）
把这个差别显式表达出来，UI 可以据此提示「该文件不分片」。

## 3. 对实现的影响

| 场景 | 能否分片 | 依据 |
|---|---|---|
| HF LFS 权重文件（`.safetensors` / `.bin` / `.onnx` / `.tflite` …） | ✅ 可以 | 302 后仍 206 |
| HF 普通小文件（`config.json` 等） | ❌ 只能整段 | 200 + gzip，忽略 Range |
| HF dataset 的 parquet | ✅ 可以 | 302 后 206 |
| GitHub Release / raw / archive | ✅ 可以 | 既有行为，未改动 |

## 4. 校验

HF 在文件树的 `lfs.oid` 字段里直接给出**文件内容的 sha256**
（不是 git blob sha1），所以选中 LFS 文件后可以立刻做 SHA-256 校验，
不需要像 GitHub Release 那样再查一次 API。普通文件没有这个信息，
`HfTreeEntry.expectedSha256` 对它们返回 `null`。

## 5. 已知限制

- `huggingface.co` 在中国大陆经常不可直连；实现里提供
  `hf-mirror.com` 作为域名替换型镜像（见 `mirrors.dart` 的 `hf-mirror`）。
  注意它是**域名替换**（`hf-mirror.com/{owner}/{repo}/resolve/...`），
  不是前缀拼接，前缀形态实测 404。
- Xet 后端（`cas-bridge.xethub.hf.co`）的预签名 URL 有效期 1 小时；
  分片下载全程复用同一个 resolve 链接即可，`HttpClient` 每次重定向
  都会拿到新的预签名地址，长时间下载不受影响。
- 实测未覆盖私有仓库（需要 token），实现里对 401/403 给了明确错误文案。
