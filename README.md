# MitmCat

简体中文 | [English](README_EN.md)

一款极简的 iOS / iPadOS 网络抓包应用，通过 Network Extension 内嵌 Go HTTP/HTTPS MITM 代理实现本机抓包。

**无需安装根证书** — 在受支持的 iOS 版本上可直接拦截并解密 HTTPS 流量，无需安装或手动信任任何自定义 CA 根证书。

> 当前版本（`v1.2.1`）基于上游 [missuo/MitmCat](https://github.com/missuo/MitmCat) 与 [PR #3](https://github.com/missuo/MitmCat/pull/3)（简体中文界面 + iPad 适配），新增**资源类型过滤**、**完整会话 HAR 1.2 导出**、**压缩正文自动解压**、**扩展临时磁盘溢出暂存**与**分会话大容量持久化**。

## 核心特性

- **零证书配置本机抓包**：Packet Tunnel 扩展创建本地回环隧道并配置 `NEProxySettings`，将 HTTP/HTTPS 流量转发至扩展内嵌的 `127.0.0.1:11451` Go 代理；HTTPS 利用 [CVE-2026-114015](https://nvd.nist.gov/vuln/detail/cve-2026-114015) 畸形叶证书机制（同 [mitmproxy PR #8731](https://github.com/mitmproxy/mitmproxy/pull/8731) / `--boringfail`），无需 WireGuard，也不依赖外部 mitmproxy 进程。
- **先过滤，再导出（资源类型 & 关键词过滤）**：
  - 主列表与历史会话详情页支持快捷筛选标签（全部 / 错误 / JSON / HTTPS / GET / POST）、域名与路径搜索，以及右上角**多选资源排除菜单**，可一键隐藏 **图片 (`IMG`)**、**音视频 (`VID/AUD`)**、**字体 (`FONT`)**、**样式 (`CSS`)**、**脚本 (`JS`)**、**网页 (`HTML`)**、**二进制 (`BIN`)** 及 **隧道记录 (`CONNECT/TLS`)**。
  - 导出 HAR 时自动继承当前列表的筛选与排除规则。
- **完整会话 HAR 1.2 导出**：
  - 支持从**当前抓包列表**、**历史会话列表（长按会话）**、**会话详情页**和**单条请求详情页**导出标准 **HAR 1.2** 文件（兼容 Chrome DevTools、Charles、Proxyman）。
  - 内置 **导出 HAR 配置面板**：实时显示将导出的条数、已过滤条数、预估文件体积，以及截断/回收/丢包数量提示；提供「仅接口 / 去图片媒体 / 全部 HTTP / 重置」快捷预设、逐类资源开关（附实时命中数）、域名/关键词排除，以及**可选敏感信息脱敏**（遮盖 `Authorization`、`Cookie`、`Set-Cookie`、URL 与表单中的敏感参数，脱敏时自动省略 `multipart/form-data` 正文）。
  - 采用流式写盘（`FileHandle` + 逐条 `autoreleasepool`），大批量导出内存占用低；分享面板关闭后自动清理临时 `.har` 文件。
- **采集层增强与内存安全**：
  - Go 代理保持零第三方依赖，按内容类型分档正文采集上限（文本/接口 `512 KiB`、静态 `JS/CSS` `256 KiB`、Protobuf/gRPC `128 KiB`、图片/媒体/二进制 `64 KiB`）；扩展热内存压紧至 `4 MiB`（`2,000` 条）+ `4 MiB` 在途并发预算，超热内存时自动将正文溢出写入扩展自身 `tmp` 临时磁盘文件（上限 **`96 MiB`**，无需 App Group，停止或清空时自动清理），并在必要淘汰时严格按 `媒体/二进制 → JS/CSS 静态资源 → 大正文 (>32 KiB) → 小接口正文` 4 级优先级回收，既守住 iOS PacketTunnel 的 Jetsam 内存红线，又保护后台长时间抓包时的小体积业务/登录接口正文。
  - 自动解压响应正文：Go 侧内置 `gzip` / `deflate`（兼容 zlib 与 raw flate，含 `1 MiB` 防压缩炸弹上限），iOS App 侧通过系统原生 `Compression` 框架流式解码 Brotli (`br`)，并支持按 `Content-Type` 字符集（如 `GBK` / `GB18030`）还原中文文本。
  - 完整记录 `HTTP` 版本、状态文本、非默认端口与 IPv6 主机、请求开始时间及 `waitMs`（TTFB）耗时，便于在 DevTools 瀑布图中还原真实时序。
- **大容量分会话存储与交互体验**：
  - Extension 与 App 之间采用带 `epoch` 游标与零拷贝 C 桥接的分页增量拉取协议（单页 `768 KiB`，支持 IPC 与 Loopback 自动回退）。
  - App 侧单会话最多保留 **5,000 条**请求 / **96 MiB** 正文预算（同构 4 级回收优先级），改为按会话独立文件异步防抖持久化（`sessions/<uuid>.json` + `sessions_index.json`，自动无损迁移旧版 `sessions.json`）。
  - 全简体中文界面，适配 iPhone 与 iPad 横竖屏（内容列最宽 `760pt` 居中）；请求详情页限制 `64 KiB` 预览与 JSON 语法高亮防止大正文卡顿，复制正文或导出 HAR 时仍保留完整已捕获内容。

## 界面预览

<p align="center">
  <img src="docs/screenshots/main.png" width="260" alt="抓包列表" />
  <img src="docs/screenshots/detail.png" width="260" alt="请求与响应详情" />
  <img src="docs/screenshots/history.png" width="260" alt="历史会话与收藏" />
</p>

## 适用系统版本

MitmCat 运行最低要求 **iOS / iPadOS 16.0+**。通过 [CVE-2026-114015](https://nvd.nist.gov/vuln/detail/cve-2026-114015) 实现免证书 HTTPS 解密时，Apple 官方列出以下已修复版本，**低于以下版本的系统受影响（可用）**：

- **iOS / iPadOS**：`18.7.13`、`27.3.1`
- **iPadOS**：`17.7.12`、`26.7.5`
- **macOS**：`14.8.10` (Sonoma)、`15.8.5` (Sequoia)、`26.7.5` (Tahoe)、`27.3.1` (Golden Gate)
- **watchOS**：`26.6.2`、`27.3.1`
- **tvOS / visionOS / Safari / HomePod / HomeView**：`27.3.1`

该漏洞路径可追溯至 iOS 12 / macOS 10.14 Mojave（2018 年，BoringSSL / Network.framework 成为默认 TLS 栈）。Apple 未公布受影响的最低版本，上述起始时间来自公开技术分析估算。

> 想深入了解 CVE-2026-114015 的技术原理与 MitmCat 的工作方式，可阅读：https://moe.is/cve-2026-114015-apple-tls-mitm-and-mitmcat

## 安装方式

请前往本仓库 [Releases](../../releases) 页面下载对应安装包：

- **TrollStore（`MitmCat-trollstore.tipa`）**：使用 TrollStore 直接安装即可，无需签名证书。
- **自签安装（`MitmCat-sideload.ipa` / `MitmCat-unsigned.ipa`）**：
  - **你的签名证书与描述文件（Provisioning Profile）必须同时为 `MitmCat.app` 和 `PlugIns/PacketTunnel.appex` 包含 Network Extension (NE) 权限**（`com.apple.developer.networking.networkextension`，包含 `packet-tunnel-provider`）。
  - 免费 Apple ID 证书**不支持** Network Extension 权限，创建或启动 VPN 隧道时会报 `permission denied`。

## 使用说明

1. 在 iPhone / iPad 上打开 **MitmCat**，首次使用允许添加 VPN 配置，打开顶部 **捕获** 开关。
2. 切换到 Safari 或目标 App 触发网络请求，返回 MitmCat 即可查看实时抓取的 HTTP / HTTPS 流量。
3. 点击右上角 **过滤图标（漏斗）** 可多选隐藏 `图片 (IMG)`、音视频、字体、CSS、JS 等静态资源，快速聚焦业务接口。
4. 点击右上角 **分享图标**（或在 **历史** 页面长按会话 / 进入会话详情页点击导出），打开 **导出 HAR** 面板确认过滤范围、排除类型与脱敏选项后，一键导出 `.har` 至「文件」、AirDrop 或电脑端抓包工具分析。

## 适用范围与局限

- 仅拦截遵循系统代理且使用 Apple 系统 TLS 栈（`NSURLSession`、`WKWebView`、Safari 等）的 HTTP / HTTPS 流量。
- **已知不支持的 App（如微信小程序 `wx.request`、微信输入法等）**：此类应用发起接口请求时不走系统的 `libboringssl` → `Security.framework` 校验路径，而是使用自带的 TLS 栈（如内嵌 Cronet / BoringSSL），不受 [CVE-2026-114015](https://nvd.nist.gov/vuln/detail/cve-2026-114015) 影响，会拒绝畸形叶证书并重置连接（但应用内仍走 `NSURLSession` 的请求，如部分图片下载，仍可解密）。
- 使用自定义 Socket、原始 TCP/UDP、QUIC/HTTP3、SSL Pinning 或自带 TLS 栈的连接无法通过本漏洞解密；拒绝 MITM 的主机会被自动切换为直通隧道，保证目标 App 正常联网。
- 在已修复 [CVE-2026-114015](https://nvd.nist.gov/vuln/detail/cve-2026-114015) 的 iOS 版本上，畸形叶证书握手将会失败。
- 非 443 端口的 `CONNECT` 请求或无法拉取上游证书链的主机，会作为普通 TCP 隧道直通（标准 HAR 导出会自动跳过非 HTTP 隧道/TLS 报错记录）。
- 受限于 iOS Network Extension 的严格内存上限（Jetsam），单条正文超过分档上限（文本 `512 KiB` / 媒体 `64 KiB`）或在后台突发超大流量触发内存预算时，正文可能被截断或回收，导出面板会在导出前明确提示相关数量。

## 本地构建

环境要求：Xcode 16+（推荐，或重新执行 `xcodegen generate`）、iOS 16.0+、Go 1.22+。

```bash
xcodegen generate
open MitmCat.xcodeproj
```

为 `MitmCat` 和 `PacketTunnel` 两个 Target 配置你的 Development Team 与唯一 Bundle Identifier，并确保两者均开启 **Network Extensions (`packet-tunnel-provider`)**。扩展的 Bundle ID 应为 `<app-bundle-id>.tunnel`（`TunnelManager` 会自动识别内嵌 `.appex` 的 Bundle ID）。

本地一键编译打包 arm64 TrollStore（`.tipa`）、Sideload（`.ipa`）与未签名（`.ipa`）：

```bash
bash Scripts/build_ipa.sh
```

运行 Go 代理单元测试：

```bash
cd MitmCatGo && go test -race -v ./...
```

## 目录结构

```text
MitmCat/        UIKit 主应用：抓包控制、流量列表、资源过滤、详情检视、历史与收藏、Brotli 解码、HAR 1.2 流式导出
PacketTunnel/   NEPacketTunnelProvider 扩展与 Go C-Archive 桥接头文件
MitmCatGo/      内嵌 Go MITM 代理（编译为 libmitmcat_go.a，含内存预算、解压与分页协议）
Entitlements/   标准 Network Extension 与 TrollStore 权限配置
Scripts/        Release IPA / TIPA 本地构建脚本
```

## 参考项目

- [missuo/MitmCat](https://github.com/missuo/MitmCat)（上游仓库） & [PR #3](https://github.com/missuo/MitmCat/pull/3)
- [huami1314/mloc](https://github.com/huami1314/mloc)
- [mitmproxy/mitmproxy#8731](https://github.com/mitmproxy/mitmproxy/pull/8731)

## 开源协议

本项目基于 [GNU Affero General Public License v3.0 (AGPL-3.0)](LICENSE) 协议开源。
