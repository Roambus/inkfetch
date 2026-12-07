import 'models.dart';

/// 实测结论（2026-12，中国电信出口，测 ripgrep Release 资产首 1MB）：
///
/// | 源                | 内容一致 | Range | 速度      |
/// |-------------------|---------|-------|-----------|
/// | GitHub 官方        | —       | 是    | 2.2 MB/s  |
/// | gh.dpik.top       | 是      | 是    | 0.62 MB/s |
/// | fastgit.cc        | 是      | 是    | 0.61 MB/s |
/// | githubproxy.cc    | 是      | 是    | 0.58 MB/s |
/// | gh.monlor.com     | 是      | 是    | 0.53 MB/s |
/// | gh-proxy.com      | 是      | 是    | 0.50 MB/s |
/// | github.ednovas.xyz| 是      | 是    | 0.49 MB/s |
/// | gh.nxnow.top      | 是      | 是    | 0.41 MB/s |
/// | gh.noki.icu       | 是      | 是    | 0.35 MB/s |
/// | ghproxy.net       | 是      | 是    | 0.09 MB/s |
/// | githubfast.com    | 是      | 否    | —         |
///
/// 两条结论：
///
/// 1. 这些代理源**内容都是对的**（MD5 与官方一致），所以留着不会污染结果，
///    只会慢。它们的价值是「官方连不上时的兜底」，不是「比官方快」。
/// 2. 他们的速度普遍只有官方的 1/4 到 1/20。所以分层探测里它们必须排在
///    官方源之后，且不应该抢占连接——这一点由 priority 与 lane 体现，
///    测速之后实际配权也会自然把连接让给快的源。
///
/// 不支持 Range 的源（githubfast.com）没有收录：分片下载拿它没办法，
/// 留着只会让探测多花时间。

const _rawOnly = {UrlKind.raw};
const _everything = {
  UrlKind.raw,
  UrlKind.release,
  UrlKind.archive,
  UrlKind.gist,
};
const _releaseArchive = {UrlKind.release, UrlKind.archive};
const _archiveOnly = {UrlKind.archive};

/// Hugging Face 链接只能由 HF 自己的源处理。
///
/// 把 HF 直链塞进 ghproxy 之类的 GitHub 镜像没有意义（它们的后端只会
/// 认 github.com），所以这里用独立的 supports 集合把它们隔开。
const _hfOnly = {UrlKind.hfFile};

MirrorSpec _proxyMirror(String id, String name, String base, int priority) =>
    MirrorSpec(
      id: id,
      name: name,
      kind: MirrorKind.prefix,
      base: base,
      supports: _everything,
      maxConns: 6,
      priority: priority,
      experimental: false,
      lane: 'proxy',
    );

final List<MirrorSpec> builtinMirrors = [
  MirrorSpec(
    id: 'official',
    name: 'GitHub 官方',
    kind: MirrorKind.official,
    base: '',
    supports: _everything,
    maxConns: 8,
    priority: 0,
    experimental: false,
    lane: 'official',
  ),
  MirrorSpec(
    id: 'official-codeload',
    name: 'GitHub codeload',
    kind: MirrorKind.codeload,
    base: '',
    supports: _archiveOnly,
    maxConns: 8,
    priority: 1,
    experimental: false,
    lane: 'official',
  ),
  MirrorSpec(
    id: 'jsdelivr-cdn',
    name: 'jsDelivr CDN',
    kind: MirrorKind.jsDelivr,
    base: 'https://cdn.jsdelivr.net',
    supports: _rawOnly,
    maxConns: 4,
    priority: 10,
    experimental: false,
    lane: 'cdn',
  ),
  MirrorSpec(
    id: 'jsdelivr-fastly',
    name: 'jsDelivr Fastly',
    kind: MirrorKind.jsDelivr,
    base: 'https://fastly.jsdelivr.net',
    supports: _rawOnly,
    maxConns: 4,
    priority: 11,
    experimental: true,
    lane: 'cdn',
  ),
  MirrorSpec(
    id: 'jsdelivr-gcore',
    name: 'jsDelivr Gcore',
    kind: MirrorKind.jsDelivr,
    base: 'https://gcore.jsdelivr.net',
    supports: _rawOnly,
    maxConns: 4,
    priority: 12,
    experimental: true,
    lane: 'cdn',
  ),
  MirrorSpec(
    id: 'jsdelivr-testingcf',
    name: 'jsDelivr TestingCF',
    kind: MirrorKind.jsDelivr,
    base: 'https://testingcf.jsdelivr.net',
    supports: _rawOnly,
    maxConns: 4,
    priority: 13,
    experimental: true,
    lane: 'cdn',
  ),
  MirrorSpec(
    id: 'jsdmirror',
    name: 'JSD Mirror CDN',
    kind: MirrorKind.jsDelivr,
    base: 'https://cdn.jsdmirror.com',
    supports: _rawOnly,
    maxConns: 4,
    priority: 14,
    experimental: true,
    lane: 'cdn',
  ),
  MirrorSpec(
    id: 'statically',
    name: 'Statically CDN',
    kind: MirrorKind.statically,
    base: 'https://cdn.statically.io',
    supports: _rawOnly,
    maxConns: 4,
    priority: 15,
    experimental: true,
    lane: 'cdn',
  ),
  MirrorSpec(
    id: 'githack',
    name: 'RawGitHack',
    kind: MirrorKind.gitHack,
    base: 'https://raw.githack.com',
    supports: _rawOnly,
    maxConns: 4,
    priority: 16,
    experimental: true,
    lane: 'cdn',
  ),
  MirrorSpec(
    id: 'gitcdn',
    name: 'GitCDN',
    kind: MirrorKind.gitHack,
    base: 'https://gitcdn.link/repo',
    supports: _rawOnly,
    maxConns: 4,
    priority: 17,
    experimental: true,
    lane: 'cdn',
  ),
  MirrorSpec(
    id: 'raw-gitmirror',
    name: 'GitMirror Raw',
    kind: MirrorKind.rawHost,
    base: 'https://raw.gitmirror.com',
    supports: _rawOnly,
    maxConns: 6,
    priority: 20,
    experimental: false,
    lane: 'cdn',
  ),
  MirrorSpec(
    id: 'ghproxy',
    name: 'GhProxy',
    kind: MirrorKind.prefix,
    base: 'https://gh-proxy.com',
    supports: _everything,
    maxConns: 6,
    priority: 30,
    experimental: false,
    lane: 'proxy',
  ),
  MirrorSpec(
    id: 'ghfast',
    name: 'GhFast',
    kind: MirrorKind.prefix,
    base: 'https://ghfast.top',
    supports: _everything,
    maxConns: 6,
    priority: 31,
    experimental: false,
    lane: 'proxy',
  ),
  MirrorSpec(
    id: 'ghproxy-net',
    name: 'GhProxy.net',
    kind: MirrorKind.prefix,
    base: 'https://ghproxy.net',
    supports: _everything,
    maxConns: 6,
    priority: 32,
    experimental: false,
    lane: 'proxy',
  ),
  MirrorSpec(
    id: 'mirror-ghproxy',
    name: 'Mirror GhProxy',
    kind: MirrorKind.prefix,
    base: 'https://mirror.ghproxy.com',
    supports: _everything,
    maxConns: 6,
    priority: 33,
    experimental: true,
    lane: 'proxy',
  ),
  MirrorSpec(
    id: 'moeyy',
    name: 'Moeyy Proxy',
    kind: MirrorKind.prefix,
    base: 'https://github.moeyy.xyz',
    supports: _everything,
    maxConns: 6,
    priority: 34,
    experimental: true,
    lane: 'proxy',
  ),
  MirrorSpec(
    id: 'llkk',
    name: 'LLKK Proxy',
    kind: MirrorKind.prefix,
    base: 'https://gh.llkk.cc',
    supports: _everything,
    maxConns: 6,
    priority: 35,
    experimental: false,
    lane: 'proxy',
  ),
  MirrorSpec(
    id: 'gitmirror-hub',
    name: 'GitMirror Hub',
    kind: MirrorKind.prefix,
    base: 'https://hub.gitmirror.com',
    supports: _everything,
    maxConns: 6,
    priority: 36,
    experimental: true,
    lane: 'proxy',
  ),
  MirrorSpec(
    id: 'githubproxy-cc',
    name: 'GitHubProxy.cc',
    kind: MirrorKind.prefix,
    base: 'https://githubproxy.cc',
    supports: _everything,
    maxConns: 6,
    priority: 37,
    experimental: false,
    lane: 'proxy',
  ),
  MirrorSpec(
    id: 'gh-chjina',
    name: 'CHJina Proxy',
    kind: MirrorKind.prefix,
    base: 'https://gh.chjina.com',
    supports: _everything,
    maxConns: 6,
    priority: 38,
    experimental: false,
    lane: 'proxy',
  ),
  MirrorSpec(
    id: 'gh-dpik',
    name: 'DPIK Proxy',
    kind: MirrorKind.prefix,
    base: 'https://gh.dpik.top',
    supports: _everything,
    maxConns: 6,
    priority: 39,
    experimental: false,
    lane: 'proxy',
  ),
  MirrorSpec(
    id: 'gh-nxnow',
    name: 'NxNow Proxy',
    kind: MirrorKind.prefix,
    base: 'https://gh.nxnow.top',
    supports: _everything,
    maxConns: 6,
    priority: 40,
    experimental: false,
    lane: 'proxy',
  ),
  MirrorSpec(
    id: 'gh-lixxing',
    name: 'Lixxing Proxy',
    kind: MirrorKind.prefix,
    base: 'https://github-proxy.lixxing.top',
    supports: _everything,
    maxConns: 6,
    priority: 41,
    experimental: false,
    lane: 'proxy',
  ),
  MirrorSpec(
    id: 'ghm-078465',
    name: 'GHM 078465',
    kind: MirrorKind.prefix,
    base: 'https://ghm.078465.xyz',
    supports: _everything,
    maxConns: 6,
    priority: 42,
    experimental: false,
    lane: 'proxy',
  ),
  MirrorSpec(
    id: 'gh-boki',
    name: 'Boki Proxy',
    kind: MirrorKind.prefix,
    base: 'https://github.boki.moe',
    supports: _everything,
    maxConns: 6,
    priority: 43,
    experimental: false,
    lane: 'proxy',
  ),
  MirrorSpec(
    id: 'gh-ednovas',
    name: 'Ednovas Proxy',
    kind: MirrorKind.prefix,
    base: 'https://github.ednovas.xyz',
    supports: _everything,
    maxConns: 6,
    priority: 44,
    experimental: false,
    lane: 'proxy',
  ),
  MirrorSpec(
    id: 'gh-monlor',
    name: 'Monlor Proxy',
    kind: MirrorKind.prefix,
    base: 'https://gh.monlor.com',
    supports: _everything,
    maxConns: 6,
    priority: 45,
    experimental: false,
    lane: 'proxy',
  ),
  MirrorSpec(
    id: 'gh-hwinzniej',
    name: 'Hwinzniej Proxy',
    kind: MirrorKind.prefix,
    base: 'https://ghpxy.hwinzniej.top',
    supports: _everything,
    maxConns: 6,
    priority: 46,
    experimental: false,
    lane: 'proxy',
  ),
  MirrorSpec(
    id: 'tvv-tw',
    name: 'TVV Proxy',
    kind: MirrorKind.prefix,
    base: 'https://tvv.tw',
    supports: _everything,
    maxConns: 6,
    priority: 47,
    experimental: false,
    lane: 'proxy',
  ),
  MirrorSpec(
    id: 'git-yylx',
    name: 'YYLX Proxy',
    kind: MirrorKind.prefix,
    base: 'https://git.yylx.win',
    supports: _everything,
    maxConns: 6,
    priority: 48,
    experimental: false,
    lane: 'proxy',
  ),
  MirrorSpec(
    id: 'fastgit-cc',
    name: 'FastGit.cc',
    kind: MirrorKind.prefix,
    base: 'https://fastgit.cc',
    supports: _everything,
    maxConns: 6,
    priority: 49,
    experimental: true,
    lane: 'proxy',
  ),
  MirrorSpec(
    id: 'ghproxy-cc',
    name: 'GhProxy.cc',
    kind: MirrorKind.prefix,
    base: 'https://ghproxy.cc',
    supports: _everything,
    maxConns: 6,
    priority: 50,
    experimental: true,
    lane: 'proxy',
  ),
  MirrorSpec(
    id: 'ghproxy-legacy',
    name: 'GhProxy 旧域名',
    kind: MirrorKind.prefix,
    base: 'https://ghproxy.com',
    supports: _everything,
    maxConns: 6,
    priority: 51,
    experimental: true,
    lane: 'proxy',
  ),
  MirrorSpec(
    id: 'ghproxy-org',
    name: 'GhProxy.org',
    kind: MirrorKind.prefix,
    base: 'https://gh-proxy.org',
    supports: _everything,
    maxConns: 6,
    priority: 52,
    experimental: true,
    lane: 'proxy',
  ),
  MirrorSpec(
    id: 'ghps',
    name: 'GHPS Proxy',
    kind: MirrorKind.prefix,
    base: 'https://ghps.cc',
    supports: _everything,
    maxConns: 6,
    priority: 53,
    experimental: true,
    lane: 'proxy',
  ),
  MirrorSpec(
    id: 'h233',
    name: 'H233 Proxy',
    kind: MirrorKind.prefix,
    base: 'https://gh.h233.eu.org',
    supports: _everything,
    maxConns: 6,
    priority: 54,
    experimental: true,
    lane: 'proxy',
  ),
  MirrorSpec(
    id: 'gh-ddlc',
    name: 'DDLC Proxy',
    kind: MirrorKind.prefix,
    base: 'https://gh.ddlc.top',
    supports: _everything,
    maxConns: 6,
    priority: 55,
    experimental: true,
    lane: 'proxy',
  ),
  MirrorSpec(
    id: 'ghfile-geekertao',
    name: 'Geekertao Proxy',
    kind: MirrorKind.prefix,
    base: 'https://ghfile.geekertao.top',
    supports: _everything,
    maxConns: 6,
    priority: 56,
    experimental: true,
    lane: 'proxy',
  ),
  MirrorSpec(
    id: 'ghp-keleyaa',
    name: 'Keleyaa Proxy',
    kind: MirrorKind.prefix,
    base: 'https://ghp.keleyaa.com',
    supports: _everything,
    maxConns: 6,
    priority: 57,
    experimental: true,
    lane: 'proxy',
  ),
  MirrorSpec(
    id: 'gitproxy-mrhjx',
    name: 'MRHJX Proxy',
    kind: MirrorKind.prefix,
    base: 'https://gitproxy.mrhjx.cn',
    supports: _everything,
    maxConns: 6,
    priority: 58,
    experimental: true,
    lane: 'proxy',
  ),
  MirrorSpec(
    id: 'ghproxy-cxkpro',
    name: 'CXKPro Proxy',
    kind: MirrorKind.prefix,
    base: 'https://ghproxy.cxkpro.top',
    supports: _everything,
    maxConns: 6,
    priority: 59,
    experimental: true,
    lane: 'proxy',
  ),
  MirrorSpec(
    id: 'gh-idayer',
    name: 'iDayer Proxy',
    kind: MirrorKind.prefix,
    base: 'https://gh.idayer.com',
    supports: _everything,
    maxConns: 6,
    priority: 60,
    experimental: true,
    lane: 'proxy',
  ),
  MirrorSpec(
    id: 'ghproxy-1888866',
    name: '1888866 Proxy',
    kind: MirrorKind.prefix,
    base: 'https://ghproxy.1888866.xyz',
    supports: _everything,
    maxConns: 6,
    priority: 61,
    experimental: true,
    lane: 'proxy',
  ),
  MirrorSpec(
    id: 'gitfast-run',
    name: 'GitFast.run',
    kind: MirrorKind.prefix,
    base: 'https://gitfast.run',
    supports: _everything,
    maxConns: 6,
    priority: 62,
    experimental: true,
    lane: 'proxy',
  ),
  MirrorSpec(
    id: 'gh-99988866',
    name: '99988866 Proxy',
    kind: MirrorKind.prefix,
    base: 'https://gh.api.99988866.xyz',
    supports: _everything,
    maxConns: 6,
    priority: 63,
    experimental: true,
    lane: 'proxy',
  ),
  MirrorSpec(
    id: 'kkgithub',
    name: 'KKGitHub',
    kind: MirrorKind.domainReplace,
    base: 'kkgithub.com',
    supports: _releaseArchive,
    maxConns: 4,
    priority: 70,
    experimental: true,
    lane: 'domain',
  ),
  MirrorSpec(
    id: 'bgithub',
    name: 'BGitHub',
    kind: MirrorKind.domainReplace,
    base: 'bgithub.xyz',
    supports: _releaseArchive,
    maxConns: 4,
    priority: 71,
    experimental: true,
    lane: 'domain',
  ),
  MirrorSpec(
    id: 'githubfast',
    name: 'GitHubFast',
    kind: MirrorKind.domainReplace,
    base: 'githubfast.com',
    supports: _releaseArchive,
    maxConns: 4,
    priority: 72,
    experimental: true,
    lane: 'domain',
  ),

  // 社区公共加速源：整理自 mirror-cn、XIU2/GitHub 增强高速下载、
  // Github Download Booster、GH-Proxy 文档等开源工具的公开镜像列表。
  _proxyMirror('gh-proxy-net', 'GH-Proxy.net', 'https://gh-proxy.net', 80),
  _proxyMirror(
    'gitproxy-click',
    'GitProxy.click',
    'https://gitproxy.click',
    81,
  ),
  _proxyMirror('github-tbedu', 'TBedu Proxy', 'https://github.tbedu.top', 82),
  _proxyMirror(
    'github-whrstudio',
    'WHRStudio Proxy',
    'https://github.whrstudio.top',
    83,
  ),
  _proxyMirror(
    'github-class3',
    'Class3 Proxy',
    'https://github.proxy.class3.fun',
    84,
  ),
  _proxyMirror('gp-us-fyan', 'Fyan US Proxy', 'https://gp-us.fyan.top', 85),
  _proxyMirror(
    'gitproxy-127731',
    '127731 Proxy',
    'https://gitproxy.127731.xyz',
    86,
  ),
  _proxyMirror('github-acmsz', 'ACMSZ Proxy', 'https://github.acmsz.top', 87),
  _proxyMirror(
    'github-cmsz',
    'CMSZ Proxy',
    'https://github.cmsz.dpdns.org',
    88,
  ),
  _proxyMirror(
    'ghproxy-fangkuai',
    'Fangkuai Proxy',
    'https://ghproxy.fangkuai.fun',
    89,
  ),
  _proxyMirror('github-dpik', 'GitHub DPIK', 'https://github.dpik.top', 90),
  _proxyMirror('github-3x25', '3x25 Proxy', 'https://github.3x25.com', 91),
  _proxyMirror('slink', 'SLink Proxy', 'https://slink.ltd', 92),
  _proxyMirror('ghproxy-cfd', 'GhProxy CFD', 'https://ghproxy.cfd', 93),
  _proxyMirror('ghdd-862510', 'GHDD Proxy', 'https://ghdd.862510.xyz', 94),
  _proxyMirror(
    'gh-jasonzeng',
    'JasonZeng Proxy',
    'https://gh.jasonzeng.dev',
    95,
  ),
  _proxyMirror(
    'gh-proxy-linioi',
    'Linioi Proxy',
    'https://gh-proxy.linioi.com',
    96,
  ),
  _proxyMirror(
    'firewall-lxstd',
    'LXSTD Proxy',
    'https://firewall.lxstd.org',
    97,
  ),
  _proxyMirror(
    'mirrors-chenby',
    'Chenby Mirror',
    'https://mirrors.chenby.cn',
    98,
  ),
  _proxyMirror(
    'github-wuzhij',
    'Wuzhij Proxy',
    'https://github.wuzhij.com',
    99,
  ),
  _proxyMirror('cdn-crashmc', 'CrashMC CDN', 'https://cdn.crashmc.com', 100),
  _proxyMirror('gh-xxooo', 'XXOOO Proxy', 'https://gh.xxooo.cf', 101),
  _proxyMirror(
    'ghproxy-xiaopa',
    'Xiaopa Proxy',
    'https://ghproxy.xiaopa.cc',
    102,
  ),
  _proxyMirror('gh-944446', '944446 Proxy', 'https://gh.944446.xyz', 103),
  _proxyMirror(
    'github-limoruirui',
    'Limoruirui Proxy',
    'https://github.limoruirui.com',
    104,
  ),
  _proxyMirror(
    'api-gh-muran',
    'Muran Proxy',
    'https://api-gh.muran.eu.org',
    105,
  ),
  _proxyMirror('gh-zwnes', 'ZWNES Proxy', 'https://gh.zwnes.xyz', 106),
  _proxyMirror('gh-proxy-ygxz', 'YGXZ Proxy', 'https://gh-proxy.ygxz.in', 107),
  _proxyMirror('gh-zwy', 'ZWY Proxy', 'https://gh.zwy.one', 108),
  _proxyMirror(
    'ghproxy-monkeyray',
    'MonkeyRay Proxy',
    'https://ghproxy.monkeyray.net',
    109,
  ),
  _proxyMirror('gh-xx9527', 'XX9527 Proxy', 'https://gh.xx9527.cn', 110),
  _proxyMirror('wget-la', 'Wget.la', 'https://wget.la', 111),
  _proxyMirror(
    'ghproxy-herozhu',
    'HeroZhu Proxy',
    'https://ghproxy.herozhu.com',
    112,
  ),
  _proxyMirror('ghproxy-mrkt', 'MRKT Proxy', 'https://ghproxy.mrkt.top', 113),
  _proxyMirror('gh-6yit', '6yit Proxy', 'https://gh.6yit.com', 114),
  _proxyMirror('ghp-ci', 'GHP.ci', 'https://ghp.ci', 115),
  _proxyMirror(
    'ghproxy-homeboyc',
    'HomeBoyC Proxy',
    'https://ghproxy.homeboyc.cn',
    116,
  ),
  _proxyMirror('dl-ghpig', 'GHpig Proxy', 'https://dl.ghpig.top', 117),
  _proxyMirror('gh-con-sh', 'GH.con.sh', 'https://gh.con.sh', 118),
  _proxyMirror('cf-ghproxy-cc', 'CF GhProxy.cc', 'https://cf.ghproxy.cc', 119),
  _proxyMirror(
    'www-ghproxy-cc',
    'WWW GhProxy.cc',
    'https://www.ghproxy.cc',
    120,
  ),
  _proxyMirror('ghproxy-cn', 'GhProxy.cn', 'https://ghproxy.cn', 121),
  _proxyMirror(
    'www-ghproxy-cn',
    'WWW GhProxy.cn',
    'https://www.ghproxy.cn',
    122,
  ),
  _proxyMirror('gh-jiasu-in', 'Jiasu.in Proxy', 'https://gh.jiasu.in', 123),

  MirrorSpec(
    id: 'dgithub',
    name: 'D GitHub',
    kind: MirrorKind.domainReplace,
    base: 'dgithub.xyz',
    supports: _releaseArchive,
    maxConns: 4,
    priority: 130,
    experimental: false,
    lane: 'domain',
  ),
  MirrorSpec(
    id: 'download-ixnic',
    name: 'IXNIC Download',
    kind: MirrorKind.domainReplace,
    base: 'download.ixnic.net',
    supports: _releaseArchive,
    maxConns: 4,
    priority: 131,
    experimental: false,
    lane: 'domain',
  ),
  MirrorSpec(
    id: 'download-nuaa',
    name: 'NUAA Download',
    kind: MirrorKind.domainReplace,
    base: 'download.nuaa.cf',
    supports: _releaseArchive,
    maxConns: 4,
    priority: 132,
    experimental: false,
    lane: 'domain',
  ),
  MirrorSpec(
    id: 'download-scholar',
    name: 'Scholar Download',
    kind: MirrorKind.domainReplace,
    base: 'download.scholar.rr.nu',
    supports: _releaseArchive,
    maxConns: 4,
    priority: 133,
    experimental: false,
    lane: 'domain',
  ),
  MirrorSpec(
    id: 'download-yzuu',
    name: 'YZUU Download',
    kind: MirrorKind.domainReplace,
    base: 'download.yzuu.cf',
    supports: _releaseArchive,
    maxConns: 4,
    priority: 134,
    experimental: false,
    lane: 'domain',
  ),
  MirrorSpec(
    id: 'hub-incept',
    name: 'Incept Hub',
    kind: MirrorKind.domainReplace,
    base: 'hub.incept.pw',
    supports: _releaseArchive,
    maxConns: 4,
    priority: 135,
    experimental: true,
    lane: 'domain',
  ),
  MirrorSpec(
    id: 'hub-nuaa',
    name: 'NUAA Hub',
    kind: MirrorKind.domainReplace,
    base: 'hub.nuaa.cf',
    supports: _releaseArchive,
    maxConns: 4,
    priority: 136,
    experimental: true,
    lane: 'domain',
  ),
  MirrorSpec(
    id: 'hub-yzuu',
    name: 'YZUU Hub',
    kind: MirrorKind.domainReplace,
    base: 'hub.yzuu.cf',
    supports: _releaseArchive,
    maxConns: 4,
    priority: 137,
    experimental: true,
    lane: 'domain',
  ),
  MirrorSpec(
    id: 'hub-scholar',
    name: 'Scholar Hub',
    kind: MirrorKind.domainReplace,
    base: 'hub.scholar.rr.nu',
    supports: _releaseArchive,
    maxConns: 4,
    priority: 138,
    experimental: true,
    lane: 'domain',
  ),
  MirrorSpec(
    id: 'hub-fgit',
    name: 'FGit Hub',
    kind: MirrorKind.domainReplace,
    base: 'hub.fgit.cf',
    supports: _releaseArchive,
    maxConns: 4,
    priority: 139,
    experimental: true,
    lane: 'domain',
  ),
  MirrorSpec(
    id: 'hub-njuu',
    name: 'NJUU Hub',
    kind: MirrorKind.domainReplace,
    base: 'hub.njuu.cf',
    supports: _releaseArchive,
    maxConns: 4,
    priority: 140,
    experimental: true,
    lane: 'domain',
  ),

  MirrorSpec(
    id: 'jsdelivr-us',
    name: 'jsDelivr US',
    kind: MirrorKind.jsDelivr,
    base: 'https://cdn.jsdelivr.us',
    supports: _rawOnly,
    maxConns: 4,
    priority: 175,
    experimental: false,
    lane: 'cdn',
  ),
  MirrorSpec(
    id: 'jsdelivr-bcdn',
    name: 'jsDelivr B-CDN',
    kind: MirrorKind.jsDelivr,
    base: 'https://jsdelivr.b-cdn.net',
    supports: _rawOnly,
    maxConns: 4,
    priority: 176,
    experimental: true,
    lane: 'cdn',
  ),
  MirrorSpec(
    id: 'raw-kkgithub',
    name: 'KKGitHub Raw',
    kind: MirrorKind.rawHost,
    base: 'https://raw.kkgithub.com',
    supports: _rawOnly,
    maxConns: 4,
    priority: 180,
    experimental: true,
    lane: 'cdn',
  ),
  MirrorSpec(
    id: 'fastraw-ixnic',
    name: 'FastRaw IXNIC',
    kind: MirrorKind.rawHost,
    base: 'https://fastraw.ixnic.net',
    supports: _rawOnly,
    maxConns: 4,
    priority: 181,
    experimental: true,
    lane: 'cdn',
  ),
  MirrorSpec(
    id: 'raw-ixnic',
    name: 'Raw IXNIC',
    kind: MirrorKind.rawHost,
    base: 'https://raw.ixnic.net',
    supports: _rawOnly,
    maxConns: 4,
    priority: 182,
    experimental: true,
    lane: 'cdn',
  ),

  // ── Hugging Face ──────────────────────────────────────────────
  // HF 直链本身是可以 Range 的（实测 LFS 走 302 到 CDN 后仍返回 206，
  // 见 tool/hf_range_probe.dart 的实测输出），所以这里只列官方源与
  // 社区反代，分片策略与 GitHub 一致。
  //
  // 注意 hf-mirror.com 是**域名替换**型反代，不是前缀型：
  //   https://hf-mirror.com/{owner}/{repo}/resolve/...    ✅ 307 正常
  //   https://hf-mirror.com/https://huggingface.co/...    ❌ 404
  // 实测见上，所以它的 kind 必须是 domainReplace（下面 case 处理），
  // 不能走 prefix 分支，否则拼出来的地址是死的。
  MirrorSpec(
    id: 'hf-official',
    name: 'Hugging Face 官方',
    kind: MirrorKind.official,
    base: '',
    supports: _hfOnly,
    maxConns: 8,
    priority: 0,
    experimental: false,
    lane: 'official',
  ),
  // 实测（2026-12）质量最好的反代：小文件与 LFS 都原生返回 206 +
  // Content-Range，且 LFS **不跳转**到另一个 CDN 域名（hf-mirror.com
  // 会 302 到 cas-bridge.xethub.hf.co）。不跳转意味着续传时目标地址
  // 不会变，重试与分片都更稳。priority 排在 hf-mirror.com 之前。
  MirrorSpec(
    id: 'hf-mirror-net',
    name: 'HF Mirror (net)',
    kind: MirrorKind.domainReplace,
    base: 'hf-mirror.net',
    supports: _hfOnly,
    maxConns: 6,
    priority: 180,
    experimental: false,
    lane: 'proxy',
  ),
  // 延迟最低的一个（实测 ~0.8s）。LFS 会 302 到 us.aws.cdn.hf.co，
  // 那条链路在本网络实测可达，所以它能拿到与 hf-mirror.com 不同的
  // CDN 路径——这是它值得单独占一个源的理由，而不只是「多一个域名」。
  MirrorSpec(
    id: 'hf-aifasthub',
    name: 'AIFastHub',
    kind: MirrorKind.domainReplace,
    base: 'aifasthub.com',
    supports: _hfOnly,
    maxConns: 6,
    priority: 190,
    experimental: true,
    lane: 'proxy',
  ),
  MirrorSpec(
    id: 'hf-mirror',
    name: 'HF Mirror',
    kind: MirrorKind.domainReplace,
    base: 'hf-mirror.com',
    supports: _hfOnly,
    maxConns: 6,
    priority: 200,
    experimental: false,
    lane: 'proxy',
  ),
];

const Map<String, String> laneNames = {
  'official': '官方',
  'cdn': 'CDN',
  'proxy': '加速代理',
  'domain': '域名镜像',
};

String _encodePath(String path) => path
    .split('/')
    .map((s) => s.isEmpty ? s : Uri.encodeComponent(s))
    .join('/');

String? _rawPath(ParsedUrl parsed) {
  final owner = parsed.owner;
  final repo = parsed.repo;
  final ref = parsed.gitRef;
  final path = parsed.path;
  if (owner == null || repo == null || ref == null || path == null) {
    return null;
  }
  return '$owner/$repo/${_encodePath(ref)}/${_encodePath(path)}';
}

String? buildMirrorUrl(MirrorSpec spec, ParsedUrl parsed) {
  // 站点隔离：GitHub 镜像不接 HF 链接，HF 镜像也不接 GitHub 链接。
  // 少这一层的话，ghproxy 会把 HF 直链当 GitHub 路径拼成无效地址，
  // 白白多探几十个必然失败的源。
  final isHf = parsed.site == SiteKind.huggingFace;
  if (isHf && spec.id != 'hf-official' && spec.kind == MirrorKind.official) {
    return null;
  }
  if (!isHf && spec.id.startsWith('hf-')) return null;

  switch (spec.kind) {
    case MirrorKind.official:
      return parsed.normalized;
    case MirrorKind.codeload:
      if (parsed.kind != UrlKind.archive) return null;
      final owner = parsed.owner;
      final repo = parsed.repo;
      final ref = parsed.gitRef;
      final format = parsed.archiveFormat;
      if (owner == null || repo == null || ref == null || format == null) {
        return null;
      }
      return 'https://codeload.github.com/$owner/$repo/$format/${_encodePath(ref)}';
    case MirrorKind.prefix:
      return '${spec.base}/${parsed.normalized}';
    case MirrorKind.rawHost:
      if (parsed.kind != UrlKind.raw) return null;
      final path = _rawPath(parsed);
      if (path == null) return null;
      return '${spec.base}/$path';
    case MirrorKind.jsDelivr:
      if (parsed.kind != UrlKind.raw) return null;
      final owner = parsed.owner;
      final repo = parsed.repo;
      final ref = parsed.gitRef;
      final path = parsed.path;
      if (owner == null || repo == null || ref == null || path == null) {
        return null;
      }
      if (ref.contains('/')) return null;
      return '${spec.base}/gh/$owner/$repo@${_encodePath(ref)}/${_encodePath(path)}';
    case MirrorKind.statically:
      if (parsed.kind != UrlKind.raw) return null;
      final ref = parsed.gitRef;
      if (ref == null || ref.contains('/')) return null;
      final path = _rawPath(parsed);
      if (path == null) return null;
      return '${spec.base}/gh/$path';
    case MirrorKind.gitHack:
      if (parsed.kind != UrlKind.raw) return null;
      final path = _rawPath(parsed);
      if (path == null) return null;
      return '${spec.base}/$path';
    case MirrorKind.domainReplace:
      // Hugging Face 的域名替换：只换 host，路径原样保留。
      //   https://huggingface.co/{owner}/{repo}/resolve/... →
      //   https://hf-mirror.com/{owner}/{repo}/resolve/...
      if (parsed.site == SiteKind.huggingFace) {
        if (parsed.kind != UrlKind.hfFile) return null;
        final uri = Uri.tryParse(parsed.normalized);
        if (uri == null || uri.host.isEmpty) return null;
        return uri.replace(host: spec.base).toString();
      }
      if (parsed.kind != UrlKind.release && parsed.kind != UrlKind.archive) {
        return null;
      }
      const officialPrefix = 'https://github.com/';
      if (!parsed.normalized.startsWith(officialPrefix)) return null;
      return 'https://${spec.base}/${parsed.normalized.substring(officialPrefix.length)}';
  }
}

List<SourceCandidate> buildCandidates(
  ParsedUrl parsed,
  List<String> disabledIds,
) {
  // 通用直链：没有任何镜像能加速它（内置镜像的 supports 集合都不含
  // UrlKind.generic，这个分支是唯一出口），所以只有一个直连源。
  //
  // maxConns 给 32 而不是镜像常见的 4/6：下游 planThreads 是「按源分配
  // 连接」，只有这一条源时全部连接都会压在它身上，SiteAllocation.maxConns
  // 就是硬上限。给 4 会把多线程下载卡成 4 条，等于白瞎了分片。
  if (parsed.kind == UrlKind.generic) {
    return [
      SourceCandidate(
        id: 'direct',
        name: '直连',
        url: parsed.normalized,
        lane: 'official',
        maxConns: 32,
        priority: 0,
        experimental: false,
      ),
    ];
  }

  final seen = <String>{};
  final output = <SourceCandidate>[];
  for (final spec in builtinMirrors) {
    if (disabledIds.contains(spec.id)) continue;
    if (!spec.supports.contains(parsed.kind)) continue;
    final url = buildMirrorUrl(spec, parsed);
    if (url == null || url.isEmpty) continue;
    if (!seen.add(url)) continue;
    output.add(
      SourceCandidate(
        id: spec.id,
        name: spec.name,
        url: url,
        lane: spec.lane,
        maxConns: spec.maxConns,
        priority: spec.priority,
        experimental: spec.experimental,
      ),
    );
  }
  return output;
}

List<MirrorSpec> get mirrorCatalog => builtinMirrors;
