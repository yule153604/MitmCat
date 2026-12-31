# MitmCat

[简体中文](README.md) | English

A minimal iOS / iPadOS Network Extension app with an embedded Go HTTP/HTTPS MITM proxy.

**No CA certificate installation required** — intercepts and decrypts HTTPS traffic directly on supported iOS versions without installing or trusting any custom root CA certificate.

> Current version (`v1.2.1`) builds on [missuo/MitmCat](https://github.com/missuo/MitmCat) and [PR #3](https://github.com/missuo/MitmCat/pull/3) (Simplified Chinese UI + iPad adaptation), adding **resource-type filtering**, **full-session HAR 1.2 export**, **automatic response decompression**, **bounded extension disk spooling**, and **per-session disk persistence**.

## Highlights

- **Certificate-free local HTTPS interception**: The Packet Tunnel extension creates a local loopback tunnel and configures `NEProxySettings` to route HTTP/HTTPS connections to an embedded Go proxy at `127.0.0.1:11451`. HTTPS uses the [CVE-2026-114015](https://nvd.nist.gov/vuln/detail/cve-2026-114015) malformed-leaf certificate trick (the same idea as [mitmproxy PR #8731](https://github.com/mitmproxy/mitmproxy/pull/8731) / `--boringfail`). No WireGuard and no external mitmproxy process are required.
- **Filter before exporting (Resource Category & Keyword Exclusions)**:
  - Both the live traffic list and session detail screen support quick filter chips (All / Errors / JSON / HTTPS / GET / POST), host/path search, and a multi-select **exclusion menu** to hide **Images (`IMG`)**, **Media (`VID/AUD`)**, **Fonts (`FONT`)**, **Stylesheets (`CSS`)**, **Scripts (`JS`)**, **Documents (`HTML`)**, **Binary (`BIN`)**, and **Tunnel (`CONNECT/TLS`)** entries.
  - Opening the HAR export sheet automatically inherits your active list filters and resource exclusions.
- **Full-session HAR 1.2 export**:
  - Export standard **HAR 1.2** archives (compatible with Chrome DevTools, Charles, and Proxyman) from the live capture list, history session list (long press), session detail screen, or individual capture detail screen.
  - Dedicated **HAR Export Sheet** with live included/excluded counts, estimated size, truncation/eviction/drop indicators, scope switching (Current Filter vs Entire Session), quick presets, per-category toggles with live counts, host/keyword exclusion, and **optional sensitive-data redaction** (masks `Authorization`, `Cookie`, `Set-Cookie`, URL/form secrets, and omits `multipart/form-data` bodies when enabled).
  - Streams entries directly to a temporary `.har` file (`FileHandle` + per-entry `autoreleasepool`) and cleans up temporary files once sharing completes.
- **Enhanced capture pipeline within PacketTunnel memory limits**:
  - Zero third-party Go dependencies; content-aware body capture limits (`512 KiB` text/API, `256 KiB` static JS/CSS, `128 KiB` Protobuf/gRPC, `64 KiB` images/media/binary). Hot RAM inside the extension is tightened to `4 MiB` (`2,000` entries) + `4 MiB` global in-flight budget, automatically spilling excess bodies to a bounded **`96 MiB`** temp spool file inside the extension sandbox (no App Group required, cleaned up on stop/clear) and applying a strict 4-tier eviction order (`media/binary → static JS/CSS → >32 KiB bodies → small API bodies`) so background sessions preserve small API/login payloads without risking Jetsam kills.
  - Automatic decompression for `gzip` and `deflate` (zlib + raw flate with a `1 MiB` bomb cap) in Go, plus native `Compression` framework Brotli (`br`) streaming decompression and IANA charset decoding (e.g., `GBK`/`GB18030`) in the iOS app.
  - Captures HTTP version, status text, non-default ports & IPv6 hosts, exact request start timestamps, and TTFB (`waitMs`) for accurate HAR waterfall timings.
- **Scalable per-session persistence & UI**:
  - Paginated `epoch`-aware sync protocol (`768 KiB` pages, zero-copy C bridge, IPC with loopback fallback).
  - Up to **5,000 requests** / **96 MiB** body budget per session (with matching 4-tier eviction priority), persisted per-session (`sessions/<uuid>.json` + `sessions_index.json`) with automatic migration from legacy `sessions.json`.
  - Simplified Chinese UI with iPad landscape `760pt` centered layout; inspector caps live preview/syntax highlighting at `64 KiB` to keep UI smooth while preserving full captured bodies for copy and HAR export.

## Screenshots

<p align="center">
  <img src="docs/screenshots/main.png" width="260" alt="Capture List" />
  <img src="docs/screenshots/detail.png" width="260" alt="Request & Response Inspector" />
  <img src="docs/screenshots/history.png" width="260" alt="Session History & Favorites" />
</p>

## Applicable versions

MitmCat requires **iOS / iPadOS 16.0+** to run. For certificate-free HTTPS interception via [CVE-2026-114015](https://nvd.nist.gov/vuln/detail/cve-2026-114015), Apple lists the following as fixed releases; earlier versions are affected:

- **iOS/iPadOS**: `18.7.13`, `27.3.1`
- **iPadOS**: `17.7.12`, `26.7.5`
- **macOS**: `14.8.10` (Sonoma), `15.8.5` (Sequoia), `26.7.5` (Tahoe), `27.3.1` (Golden Gate)
- **watchOS**: `26.6.2`, `27.3.1`
- **tvOS / visionOS / Safari / HomePod / HomeView**: `27.3.1`

The vulnerable path appears to date to iOS 12 / macOS 10.14 Mojave (2018), when BoringSSL/Network.framework became the default TLS stack. Apple does not state a minimum affected version; this exposure date is an estimate from public analysis.

> To learn more about the impact of CVE-2026-114015 and how MitmCat works, read: https://moe.is/cve-2026-114015-apple-tls-mitm-and-mitmcat

## Installation

Download prebuilt packages from [Releases](../../releases):

- **TrollStore (`MitmCat-trollstore.tipa`)**: Install directly with TrollStore. No signing certificate is required.
- **Sideload (`MitmCat-sideload.ipa` / `MitmCat-unsigned.ipa`)**:
  - **Your signing certificate and provisioning profile must include the Network Extension (NE) entitlement** (`com.apple.developer.networking.networkextension` containing `packet-tunnel-provider`) for **both** `MitmCat.app` and `PlugIns/PacketTunnel.appex`.
  - Free Apple ID certificates do **not** grant Network Extension entitlements and will fail with `permission denied` when creating or starting the VPN tunnel.

## Scope / limitations

- Intercepts HTTP/HTTPS traffic that respects the system proxy and uses Apple's system TLS stack (`NSURLSession`, `WKWebView`, Safari, etc.).
- **Known unsupported apps (e.g., WeChat Mini Programs `wx.request`, WeType)**: These apps do not use Apple's system `libboringssl` → `Security.framework` bridge for API requests; instead, they ship their own bundled TLS stack (such as Tencent's embedded Cronet/BoringSSL). Because the bundled stack validates the certificate chain itself and is not affected by [CVE-2026-114015](https://nvd.nist.gov/vuln/detail/cve-2026-114015), it rejects the malformed leaf certificate and resets the connection. (Requests inside WeChat that still use `NSURLSession`, such as image downloads from `mmbiz.qpic.cn`, can still be decrypted.)
- Apps using custom sockets, raw TCP/UDP, QUIC/HTTP3, SSL pinning, or bundled non-system TLS stacks cannot be decrypted via [CVE-2026-114015](https://nvd.nist.gov/vuln/detail/cve-2026-114015); hosts that reject MITM are automatically switched to passthrough tunnels so those apps remain online.
- On iOS versions with the [CVE-2026-114015](https://nvd.nist.gov/vuln/detail/cve-2026-114015) fix, the malformed-leaf TLS handshake fails.
- Non-443 CONNECT requests and hosts whose upstream certificate chain cannot be fetched are passed through as plain TCP tunnels (and are excluded from standard HAR 1.2 entries).
- Due to iOS Network Extension memory limits (Jetsam), very large bodies (`> 512 KiB` text or `> 64 KiB` media) or heavy background bursts may have bodies truncated or evicted; the HAR export preview explicitly reports these counts before exporting.

## Build

Requirements: Xcode 16+ (or regenerate project with `xcodegen`), iOS 16+, Go 1.22+.

```bash
xcodegen generate
open MitmCat.xcodeproj
```

Set your development team and a unique bundle identifier for both `MitmCat` and `PacketTunnel`, and ensure **Network Extensions (`packet-tunnel-provider`)** is enabled on both targets. The extension bundle ID should be `<app-bundle-id>.tunnel` (`TunnelManager` detects the embedded `.appex` bundle ID automatically).

To build arm64 TrollStore (`.tipa`), Sideload (`.ipa`), and raw unsigned (`.ipa`) packages locally:

```bash
bash Scripts/build_ipa.sh
```

To run Go proxy tests:

```bash
cd MitmCatGo && go test -race -v ./...
```

## Files

```text
MitmCat/        UIKit app: capture toggle, traffic inspector, resource filter, history & favorites, Brotli decoder, HAR 1.2 exporter
PacketTunnel/   NEPacketTunnelProvider + Go c-archive bridging header
MitmCatGo/      Embedded Go MITM proxy (built as libmitmcat_go.a)
Entitlements/   Network Extension & TrollStore entitlements
Scripts/        Release IPA / TIPA build script
```

## References

- [missuo/MitmCat](https://github.com/missuo/MitmCat) & [PR #3](https://github.com/missuo/MitmCat/pull/3)
- [huami1314/mloc](https://github.com/huami1314/mloc)
- [mitmproxy/mitmproxy#8731](https://github.com/mitmproxy/mitmproxy/pull/8731)

## License

Licensed under the [GNU Affero General Public License v3.0 (AGPL-3.0)](LICENSE).
