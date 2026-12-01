# 构建配置：站点与中转地址

本仓库**不保存**真实的域名、服务器 IP 和中转口令。所有地址都在构建时注入，
未注入时构建出的是功能完整、但没有自建站点的降级版。

## 为什么要这样

这个仓库是公开的。以前 `lib/core/update_check.dart`、`lib/core/relay.dart`
和 `docs/relay/inkfetch-gh.pac` 里直接写着服务器 IP 与代理端口，等于把
服务器地址挂在公网上给所有扫描器看——nginx 日志里大量针对 `.env`、`.git`
的探测就是这类自动扫描的常态。

现在这些值全部外置，仓库里只剩占位符。

## 三个参数

| 参数 | 作用 | 不填的后果 |
|---|---|---|
| `INKFETCH_SITE_URL` | 产品主页与版本清单的根地址 | 更新检查跳过主站，直接走 GitHub Release |
| `INKFETCH_RELAY_URL` | 中转服务根地址 | 加速功能不可用，界面隐藏入口 |
| `INKFETCH_RELAY_TOKEN` | 中转口令 | 同上 |

`SITE_URL` 与 `RELAY_URL` 可以是同一个域名，也可以分开。

## 本地构建

```powershell
$env:INKFETCH_SITE_URL     = "https://你的域名"
$env:INKFETCH_RELAY_URL    = "https://你的域名"
$env:INKFETCH_RELAY_TOKEN  = "你的口令"
powershell -ExecutionPolicy Bypass -File scripts\build_single_exe.ps1
```

不设这些变量直接构建，得到的是降级版（仍可正常下载、仍会检查 GitHub Release）。

## CI 构建

在仓库 Settings → Secrets and variables → Actions 里配置同名 Secret：

- `INKFETCH_SITE_URL`
- `INKFETCH_RELAY_URL`
- `INKFETCH_RELAY_TOKEN`

`build.yml` 会把它们转成 `--dart-define` 传给 `flutter build`。
没配 Secret 时 CI 依然能过，产出降级版。

> 注意：`--dart-define` 的值会被编进二进制，能从 APK/EXE 里提取出来。
> 所以口令**不是安全边界**——真正的边界在服务端：中转只对 GitHub 主机名开放，
> 且必须携带正确口令。见 `docs/relay/ghproxy.py`。

## PAC 文件

`docs/relay/inkfetch-gh.pac` 是模板，里面是 `__INKFETCH_RELAY_HOST__` 占位符。
部署时把它替换成实际的 `主机:端口` 再上传到站点：

```bash
sed "s/__INKFETCH_RELAY_HOST__/你的中转主机:8899/" docs/relay/inkfetch-gh.pac \
  > /var/www/你的站点/inkfetch-gh.pac
```

## 服务端中转

`docs/relay/ghproxy.py` 的口令和端口都从环境变量读取，不再写死：

```bash
GHRELAY_TOKEN=换成足够长的随机口令 GHRELAY_PORT=8899 python3 ghproxy.py
```

未设置 `GHRELAY_TOKEN` 时进程会拒绝启动——空口令等于没有校验。
