// InkFetch GitHub 加速 PAC
//
// 只有 GitHub 相关域名走中转代理，其它一切流量保持 DIRECT，
// 因此不影响用户任何其它上网行为。
//
// 代理只对 GitHub 主机名开放（服务端白名单），即便 PAC 被改坏
// 也无法被当作开放代理滥用。
//
// ⚠️ 这里的代理地址是**发布时替换**的占位符。
// 仓库里不写真实 IP：真实的 PAC 由部署脚本用实际地址生成后
// 上传到站点；仓库只保留这份带占位符的模板，避免公开服务器地址。
//
// 部署时把 __INKFETCH_RELAY_HOST__ 换成「主机:端口」，
// 例如 relay.example.com:8899（用域名，别把真实 IP 提交回来）。
// 结果文件再上传到站点的 /inkfetch-gh.pac。

var INKFETCH_RELAY = "__INKFETCH_RELAY_HOST__";

function FindProxyForURL(url, host) {
    var h = host.toLowerCase();

    // GitHub 主域及其子域
    if (h === "github.com" || dnsDomainIs(h, ".github.com")) {
        return "PROXY " + INKFETCH_RELAY;
    }
    // raw / objects / avatars 等 CDN
    if (dnsDomainIs(h, ".githubusercontent.com")) {
        return "PROXY " + INKFETCH_RELAY;
    }
    if (h === "githubassets.com" || dnsDomainIs(h, ".githubassets.com")) {
        return "PROXY " + INKFETCH_RELAY;
    }
    if (h === "ghcr.io") {
        return "PROXY " + INKFETCH_RELAY;
    }

    // 其余全部直连
    return "DIRECT";
}
