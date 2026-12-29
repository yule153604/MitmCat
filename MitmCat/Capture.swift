import Foundation

enum CaptureBodyState: String, Codable, Hashable {
    case empty = "empty"
    case complete = "complete"
    case truncated = "truncated"
    case evicted = "evicted"
    case decompressFailed = "decompress_failed"
    case decompressLimit = "decompress_limit"

    var localizedTag: String? {
        switch self {
        case .empty, .complete:
            return nil
        case .truncated:
            return "已截断"
        case .evicted:
            return "已回收"
        case .decompressFailed:
            return "解压失败"
        case .decompressLimit:
            return "解压截断"
        }
    }
}

enum CaptureBodyEncoding: String, Codable, Hashable {
    case text = "text"
    case base64 = "base64"
    case brBase64 = "br-base64"
}

struct CapturePageResponse: Codable {
    let epoch: Int64
    let items: [Capture]
    let nextAfter: Int64
    let hasMore: Bool
    let dropped: Int64
}

struct Capture: Codable, Identifiable, Hashable {
    let id: Int64
    var schemaVersion: Int?
    let time: String
    let method: String
    let scheme: String
    let host: String
    let path: String
    var httpVersion: String?
    let status: Int
    var statusText: String?
    let durationMs: Int64
    var waitMs: Int64?
    let reqSize: Int64
    let respSize: Int64
    var respDecodedSize: Int64?
    let reqHeaders: [String: [String]]
    let respHeaders: [String: [String]]
    var reqPreview: String
    var respPreview: String
    var reqBodyBase64: String?
    var respBodyBase64: String?
    var reqBodyEncoding: String?
    var respBodyEncoding: String?
    var reqBodyState: String?
    var respBodyState: String?
    let error: String?

    init(
        id: Int64,
        schemaVersion: Int? = nil,
        time: String,
        method: String,
        scheme: String,
        host: String,
        path: String,
        httpVersion: String? = nil,
        status: Int,
        statusText: String? = nil,
        durationMs: Int64,
        waitMs: Int64? = nil,
        reqSize: Int64,
        respSize: Int64,
        respDecodedSize: Int64? = nil,
        reqHeaders: [String: [String]],
        respHeaders: [String: [String]],
        reqPreview: String,
        respPreview: String,
        reqBodyBase64: String? = nil,
        respBodyBase64: String? = nil,
        reqBodyEncoding: String? = nil,
        respBodyEncoding: String? = nil,
        reqBodyState: String? = nil,
        respBodyState: String? = nil,
        error: String?
    ) {
        self.id = id
        self.schemaVersion = schemaVersion
        self.time = time
        self.method = method
        self.scheme = scheme
        self.host = host
        self.path = path
        self.httpVersion = httpVersion
        self.status = status
        self.statusText = statusText
        self.durationMs = durationMs
        self.waitMs = waitMs
        self.reqSize = reqSize
        self.respSize = respSize
        self.respDecodedSize = respDecodedSize
        self.reqHeaders = reqHeaders
        self.respHeaders = respHeaders
        self.reqPreview = reqPreview
        self.respPreview = respPreview
        self.reqBodyBase64 = reqBodyBase64
        self.respBodyBase64 = respBodyBase64
        self.reqBodyEncoding = reqBodyEncoding
        self.respBodyEncoding = respBodyEncoding
        self.reqBodyState = reqBodyState
        self.respBodyState = respBodyState
        self.error = error
    }

    // Resilient decoder so legacy v1 sessions.json / favorites.json decode cleanly.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int64.self, forKey: .id)
        schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion)
        time = try c.decode(String.self, forKey: .time)
        method = try c.decode(String.self, forKey: .method)
        scheme = try c.decode(String.self, forKey: .scheme)
        host = try c.decode(String.self, forKey: .host)
        path = try c.decode(String.self, forKey: .path)
        httpVersion = try c.decodeIfPresent(String.self, forKey: .httpVersion)
        status = try c.decode(Int.self, forKey: .status)
        statusText = try c.decodeIfPresent(String.self, forKey: .statusText)
        durationMs = try c.decodeIfPresent(Int64.self, forKey: .durationMs) ?? 0
        waitMs = try c.decodeIfPresent(Int64.self, forKey: .waitMs)
        reqSize = try c.decodeIfPresent(Int64.self, forKey: .reqSize) ?? 0
        respSize = try c.decodeIfPresent(Int64.self, forKey: .respSize) ?? 0
        respDecodedSize = try c.decodeIfPresent(Int64.self, forKey: .respDecodedSize)
        reqHeaders = try c.decodeIfPresent([String: [String]].self, forKey: .reqHeaders) ?? [:]
        respHeaders = try c.decodeIfPresent([String: [String]].self, forKey: .respHeaders) ?? [:]
        reqPreview = try c.decodeIfPresent(String.self, forKey: .reqPreview) ?? ""
        respPreview = try c.decodeIfPresent(String.self, forKey: .respPreview) ?? ""
        reqBodyBase64 = try c.decodeIfPresent(String.self, forKey: .reqBodyBase64)
        respBodyBase64 = try c.decodeIfPresent(String.self, forKey: .respBodyBase64)
        reqBodyEncoding = try c.decodeIfPresent(String.self, forKey: .reqBodyEncoding)
        respBodyEncoding = try c.decodeIfPresent(String.self, forKey: .respBodyEncoding)
        reqBodyState = try c.decodeIfPresent(String.self, forKey: .reqBodyState)
        respBodyState = try c.decodeIfPresent(String.self, forKey: .respBodyState)
        error = try c.decodeIfPresent(String.self, forKey: .error)
    }

    var displayTitle: String {
        "\(method) \(host)\(path)"
    }

    var fullURL: String {
        if scheme.lowercased() == "tcp" {
            return "\(host)\(path)"
        }
        let normalizedPath: String
        if path.isEmpty {
            normalizedPath = "/"
        } else if path.hasPrefix("/") || path.hasPrefix("?") {
            normalizedPath = path
        } else {
            normalizedPath = "/\(path)"
        }
        return "\(scheme)://\(host)\(normalizedPath)"
    }

    var fingerprint: String {
        "\(id)|\(time)|\(method)|\(scheme)|\(host)|\(path)|\(status)|\(reqSize)|\(respSize)"
    }

    var isHTTPS: Bool {
        scheme.lowercased() == "https"
    }

    var isTunnelOrNonHTTP: Bool {
        let upper = method.uppercased()
        return upper == "CONNECT" || upper == "TLS" || scheme.lowercased() == "tcp"
    }

    var hasError: Bool {
        status == 0 || status >= 400 || !(error?.isEmpty ?? true)
    }

    var isSuccessfulHTTP: Bool {
        !isTunnelOrNonHTTP && status >= 200 && status < 400 && (error?.isEmpty ?? true)
    }

    var statusLabel: String {
        status > 0 ? "\(status)" : "ERR"
    }

    var resolvedHTTPVersion: String {
        if let v = httpVersion, !v.isEmpty {
            return v
        }
        return "HTTP/1.1"
    }

    var resolvedStatusText: String {
        if let st = statusText, !st.isEmpty {
            return st
        }
        guard status > 0 else { return "" }
        return HTTPURLResponse.localizedString(forStatusCode: status).capitalized
    }

    var parsedDate: Date? {
        Self.parseDate(time)
    }

    /// True request start date. Schema v2 records start time directly; legacy v1 recorded end time.
    var startedDate: Date? {
        guard let date = parsedDate else { return nil }
        if (schemaVersion ?? 1) >= 2 {
            return date
        }
        guard durationMs > 0 else { return date }
        return date.addingTimeInterval(-Double(durationMs) / 1000.0)
    }

    var startedISO8601String: String {
        if (schemaVersion ?? 1) >= 2, parsedDate != nil {
            return time
        }
        if let date = startedDate {
            return Self.formatISO8601UTC(date)
        }
        return time
    }

    var shortTime: String {
        guard let date = startedDate ?? parsedDate else { return time }
        return Self.shortTimeFormatter.string(from: date)
    }

    var compactDateTime: String {
        guard let date = startedDate ?? parsedDate else { return time }
        return Self.compactDateTimeFormatter.string(from: date)
    }

    var detailedTime: String {
        guard let date = startedDate ?? parsedDate else { return time }
        return Self.detailedTimeFormatter.string(from: date)
    }

    var formattedDuration: String {
        if durationMs >= 1000 {
            return String(format: "%.2f 秒", Double(durationMs) / 1000.0)
        }
        return "\(durationMs) 毫秒"
    }

    var formattedReqSize: String {
        Self.formatBytes(reqSize)
    }

    var formattedRespSize: String {
        Self.formatBytes(respSize)
    }

    var responseContentType: String? {
        Self.headerValue(named: "content-type", in: respHeaders)
    }

    var requestContentType: String? {
        Self.headerValue(named: "content-type", in: reqHeaders)
    }

    var responseContentEncoding: String? {
        Self.headerValue(named: "content-encoding", in: respHeaders)
    }

    var parsedReqBodyState: CaptureBodyState {
        if let raw = reqBodyState, let state = CaptureBodyState(rawValue: raw) {
            return state
        }
        if reqSize == 0 && reqPreview.isEmpty && (reqBodyBase64?.isEmpty ?? true) {
            return .empty
        }
        if reqPreview.hasSuffix("...[truncated]") {
            return .truncated
        }
        return .complete
    }

    var parsedRespBodyState: CaptureBodyState {
        if let raw = respBodyState, let state = CaptureBodyState(rawValue: raw) {
            return state
        }
        if respSize == 0 && respPreview.isEmpty && (respBodyBase64?.isEmpty ?? true) {
            return .empty
        }
        if respPreview.hasSuffix("...[truncated]") {
            return .truncated
        }
        return .complete
    }

    var parsedReqBodyEncoding: CaptureBodyEncoding {
        if let raw = reqBodyEncoding, let enc = CaptureBodyEncoding(rawValue: raw) {
            return enc
        }
        if let b64 = reqBodyBase64, !b64.isEmpty {
            return .base64
        }
        if Self.isBinaryPreview(reqPreview) {
            return .base64
        }
        return .text
    }

    var parsedRespBodyEncoding: CaptureBodyEncoding {
        if let raw = respBodyEncoding, let enc = CaptureBodyEncoding(rawValue: raw) {
            return enc
        }
        if let b64 = respBodyBase64, !b64.isEmpty {
            return .base64
        }
        if Self.isBinaryPreview(respPreview) {
            return .base64
        }
        return .text
    }

    var hasTruncatedOrEvictedBody: Bool {
        let badStates: Set<CaptureBodyState> = [.truncated, .evicted, .decompressLimit, .decompressFailed]
        return badStates.contains(parsedReqBodyState) || badStates.contains(parsedRespBodyState)
    }

    /// Clean request body text for inspector display (falls back to base64 summary for binary).
    var displayReqBody: String {
        if !reqPreview.isEmpty {
            return reqPreview
        }
        if let b64 = reqBodyBase64, !b64.isEmpty {
            return "[binary \(reqSize) bytes] base64:\(b64)"
        }
        return ""
    }

    /// Clean response body text for inspector display (falls back to base64 summary for binary).
    var displayRespBody: String {
        if !respPreview.isEmpty {
            return respPreview
        }
        if let b64 = respBodyBase64, !b64.isEmpty {
            return "[binary \(respSize) bytes] base64:\(b64)"
        }
        return ""
    }

    /// Estimated stored memory/disk footprint of captured bodies (in bytes).
    var storedBodyByteCount: Int {
        reqPreview.utf8.count
            + respPreview.utf8.count
            + (reqBodyBase64?.utf8.count ?? 0)
            + (respBodyBase64?.utf8.count ?? 0)
    }

    /// Returns a copy with stored bodies cleared and marked evicted (preserving full metadata).
    func evictingBodies() -> Capture {
        var copy = self
        if !copy.reqPreview.isEmpty || !(copy.reqBodyBase64?.isEmpty ?? true) {
            copy.reqPreview = ""
            copy.reqBodyBase64 = nil
            copy.reqBodyEncoding = nil
            copy.reqBodyState = CaptureBodyState.evicted.rawValue
        }
        if !copy.respPreview.isEmpty || !(copy.respBodyBase64?.isEmpty ?? true) {
            copy.respPreview = ""
            copy.respBodyBase64 = nil
            copy.respBodyEncoding = nil
            copy.respBodyState = CaptureBodyState.evicted.rawValue
        }
        return copy
    }

    var shortContentType: String? {
        if isTunnelOrNonHTTP {
            return method.uppercased()
        }
        guard let raw = responseContentType?.lowercased() else {
            return CaptureResourceCategory.classify(self).badgeLabel
        }
        let mime = raw.split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? raw
        if mime.hasPrefix("image/") { return "IMG" }
        if mime.hasPrefix("video/") { return "VID" }
        if mime.hasPrefix("audio/") { return "AUD" }
        if mime.hasPrefix("font/") || mime.contains("font") { return "FONT" }
        if mime.contains("json") { return "JSON" }
        if mime.contains("html") { return "HTML" }
        if mime.contains("javascript") || mime.contains("ecmascript") { return "JS" }
        if mime.contains("css") { return "CSS" }
        if mime.contains("xml") { return "XML" }
        if mime.contains("protobuf") || mime.contains("grpc") { return "PROTO" }
        if mime.contains("mpegurl") || mime.contains("dash+xml") { return "VID" }
        if mime.hasPrefix("text/") { return "TEXT" }
        if mime.contains("octet-stream") { return "BIN" }
        return mime.split(separator: "/").last.map { String($0).uppercased() }
    }

    var resourceCategory: CaptureResourceCategory {
        CaptureResourceCategory.classify(self)
    }

    var isJSONResponse: Bool {
        if let ct = responseContentType?.lowercased(), ct.contains("json") {
            return true
        }
        return Self.looksLikeJSON(respPreview)
    }

    var isJSONRequest: Bool {
        if let ct = requestContentType?.lowercased(), ct.contains("json") {
            return true
        }
        return Self.looksLikeJSON(reqPreview)
    }

    /// O(1) prefix/suffix check without allocating a trimmed copy of a large body string.
    private static func looksLikeJSON(_ text: String) -> Bool {
        let utf8 = text.utf8
        guard !utf8.isEmpty else { return false }
        var start = utf8.startIndex
        while start < utf8.endIndex && isASCIIWhitespace(utf8[start]) {
            utf8.formIndex(after: &start)
        }
        guard start < utf8.endIndex else { return false }
        let first = utf8[start]
        guard first == 0x7B || first == 0x5B else { return false } // '{' or '['
        var end = utf8.index(before: utf8.endIndex)
        while end > start && isASCIIWhitespace(utf8[end]) {
            utf8.formIndex(before: &end)
        }
        let last = utf8[end]
        return (first == 0x7B && last == 0x7D) || (first == 0x5B && last == 0x5D)
    }

    private static func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }

    var sortedReqHeaders: [(key: String, value: String)] {
        Self.flattenedHeaders(reqHeaders)
    }

    var sortedRespHeaders: [(key: String, value: String)] {
        Self.flattenedHeaders(respHeaders)
    }

    var cURLCommand: String {
        var parts: [String] = ["curl"]
        let upperMethod = method.uppercased()
        if upperMethod != "GET" {
            parts.append("-X \(upperMethod)")
        }
        let excludedHeaders: Set<String> = ["host", "content-length", "connection", "proxy-connection"]
        for header in sortedReqHeaders {
            if excludedHeaders.contains(header.key.lowercased()) {
                continue
            }
            let escaped = Self.shellEscape("\(header.key): \(header.value)")
            parts.append("-H \(escaped)")
        }
        if !reqPreview.isEmpty && !Self.isBinaryPreview(reqPreview) {
            parts.append("--data-raw \(Self.shellEscape(reqPreview))")
        }
        parts.append(Self.shellEscape(fullURL))
        return parts.joined(separator: " \\\n  ")
    }

    var detailText: String {
        var lines: [String] = []
        lines.append("\(method) \(fullURL)")
        lines.append("状态: \(statusLabel)")
        lines.append("时间: \(startedISO8601String)")
        lines.append("耗时: \(formattedDuration)")
        lines.append("请求大小: \(reqSize) 字节")
        lines.append("响应大小: \(respSize) 字节")
        if let decoded = respDecodedSize, decoded != respSize {
            lines.append("解压后响应大小: \(decoded) 字节")
        }
        if let error, !error.isEmpty {
            lines.append("错误: \(error)")
        }
        lines.append("")
        lines.append("--- 请求头 ---")
        lines.append(Self.formatHeaders(reqHeaders))
        let reqBodyText = displayReqBody
        if !reqBodyText.isEmpty {
            lines.append("")
            lines.append("--- 请求体 ---")
            lines.append(reqBodyText)
        }
        lines.append("")
        lines.append("--- 响应头 ---")
        lines.append(Self.formatHeaders(respHeaders))
        let respBodyText = displayRespBody
        if !respBodyText.isEmpty {
            lines.append("")
            lines.append("--- 响应体 ---")
            lines.append(respBodyText)
        }
        return lines.joined(separator: "\n")
    }

    func matches(query: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return true }
        return host.localizedCaseInsensitiveContains(q)
            || path.localizedCaseInsensitiveContains(q)
            || method.localizedCaseInsensitiveContains(q)
            || statusLabel.localizedCaseInsensitiveContains(q)
            || (shortContentType?.localizedCaseInsensitiveContains(q) ?? false)
            || resourceCategory.title.localizedCaseInsensitiveContains(q)
            || (error?.localizedCaseInsensitiveContains(q) ?? false)
    }

    static func isBinaryPreview(_ text: String) -> Bool {
        text.hasPrefix("[binary ")
    }

    static func extractLegacyBinaryBase64(from preview: String) -> String? {
        guard isBinaryPreview(preview),
              let range = preview.range(of: "base64:")
        else { return nil }
        return String(preview[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func stripLegacyTruncationMarker(_ text: String) -> (text: String, wasTruncated: Bool) {
        let marker = "\n...[truncated]"
        if text.hasSuffix(marker) {
            return (String(text.dropLast(marker.count)), true)
        }
        return (text, false)
    }

    static func prettyJSON(from raw: String, maxInputBytes: Int = 256 * 1024) -> String? {
        guard raw.utf8.count <= maxInputBytes else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isBinaryPreview(trimmed) else { return nil }
        guard let data = trimmed.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]),
              JSONSerialization.isValidJSONObject(object),
              let prettyData = try? JSONSerialization.data(
                  withJSONObject: object,
                  options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
              ),
              let prettyString = String(data: prettyData, encoding: .utf8)
        else {
            return nil
        }
        return prettyString
    }

    static func formatBytes(_ bytes: Int64) -> String {
        if bytes < 1024 {
            return "\(bytes) B"
        }
        let kb = Double(bytes) / 1024.0
        if kb < 1024.0 {
            return kb >= 100 ? String(format: "%.0f KB", kb) : String(format: "%.1f KB", kb)
        }
        let mb = kb / 1024.0
        return mb >= 100 ? String(format: "%.0f MB", mb) : String(format: "%.2f MB", mb)
    }

    static func formatHeaders(_ headers: [String: [String]]) -> String {
        flattenedHeaders(headers)
            .map { "\($0.key): \($0.value)" }
            .joined(separator: "\n")
    }

    static func headerValue(named name: String, in headers: [String: [String]]) -> String? {
        let target = name.lowercased()
        for (key, values) in headers where key.lowercased() == target {
            if let first = values.first {
                return first
            }
        }
        return nil
    }

    static func headerValues(named name: String, in headers: [String: [String]]) -> [String] {
        let target = name.lowercased()
        var result: [String] = []
        for (key, values) in headers where key.lowercased() == target {
            result.append(contentsOf: values)
        }
        return result
    }

    static func formatISO8601UTC(_ date: Date) -> String {
        isoFormatterFractional.string(from: date)
    }

    private static func flattenedHeaders(_ headers: [String: [String]]) -> [(key: String, value: String)] {
        headers.keys.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }.flatMap { key in
            (headers[key] ?? []).map { (key: key, value: $0) }
        }
    }

    private static func shellEscape(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
    }

    private static func parseDate(_ raw: String) -> Date? {
        if let date = isoFormatterFractional.date(from: raw) {
            return date
        }
        return isoFormatterBasic.date(from: raw)
    }

    private static let isoFormatterFractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static let isoFormatterBasic: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    private static let shortTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    private static let compactDateTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm:ss"
        return formatter
    }()

    private static let detailedTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return formatter
    }()
}

#if DEBUG
extension Capture {
    static let previewSamples: [Capture] = [
        Capture(
            id: 105,
            schemaVersion: 2,
            time: "2026-12-23T14:40:12.482Z",
            method: "POST",
            scheme: "https",
            host: "api.github.com",
            path: "/graphql",
            httpVersion: "HTTP/2.0",
            status: 200,
            statusText: "OK",
            durationMs: 148,
            waitMs: 112,
            reqSize: 412,
            respSize: 18420,
            reqHeaders: [
                "Accept": ["application/json"],
                "Authorization": ["Bearer ghp_xxxxxxxxxxxx"],
                "Content-Type": ["application/json"],
                "Host": ["api.github.com"],
                "User-Agent": ["MitmCat/1.0 iOS"],
            ],
            respHeaders: [
                "Cache-Control": ["no-cache"],
                "Content-Type": ["application/json; charset=utf-8"],
                "X-RateLimit-Remaining": ["4981"],
            ],
            reqPreview: #"{"query":"query { viewer { login repositories(first: 5) { nodes { name stargazerCount } } } }"}"#,
            respPreview: #"{"data":{"viewer":{"login":"vincent","repositories":{"nodes":[{"name":"MitmCat","stargazerCount":128,"private":false},{"name":"ProxyKit","stargazerCount":42,"private":true}]}}}}"#,
            reqBodyEncoding: CaptureBodyEncoding.text.rawValue,
            respBodyEncoding: CaptureBodyEncoding.text.rawValue,
            reqBodyState: CaptureBodyState.complete.rawValue,
            respBodyState: CaptureBodyState.complete.rawValue,
            error: nil
        ),
        Capture(
            id: 104,
            schemaVersion: 2,
            time: "2026-12-23T14:40:09.120Z",
            method: "GET",
            scheme: "https",
            host: "cdn.jsdelivr.net",
            path: "/npm/tailwindcss@4.0.0/index.css",
            httpVersion: "HTTP/2.0",
            status: 304,
            statusText: "Not Modified",
            durationMs: 36,
            waitMs: 36,
            reqSize: 188,
            respSize: 0,
            reqHeaders: ["If-None-Match": ["\"abc123\""]],
            respHeaders: ["Content-Type": ["text/css; charset=utf-8"], "ETag": ["\"abc123\""]],
            reqPreview: "",
            respPreview: "",
            reqBodyState: CaptureBodyState.empty.rawValue,
            respBodyState: CaptureBodyState.empty.rawValue,
            error: nil
        ),
        Capture(
            id: 103,
            schemaVersion: 2,
            time: "2026-12-23T14:39:58.801Z",
            method: "DELETE",
            scheme: "https",
            host: "api.example.com",
            path: "/v2/sessions/982341?force=true",
            httpVersion: "HTTP/1.1",
            status: 401,
            statusText: "Unauthorized",
            durationMs: 214,
            waitMs: 205,
            reqSize: 164,
            respSize: 142,
            reqHeaders: ["Accept": ["application/json"]],
            respHeaders: ["Content-Type": ["application/json"]],
            reqPreview: "",
            respPreview: #"{"error":"unauthorized","message":"Session token has expired","code":40102}"#,
            reqBodyState: CaptureBodyState.empty.rawValue,
            respBodyState: CaptureBodyState.complete.rawValue,
            error: nil
        ),
        Capture(
            id: 102,
            schemaVersion: 2,
            time: "2026-12-23T14:39:51.004Z",
            method: "GET",
            scheme: "http",
            host: "captive.apple.com",
            path: "/hotspot-detect.html",
            httpVersion: "HTTP/1.1",
            status: 200,
            statusText: "OK",
            durationMs: 52,
            waitMs: 48,
            reqSize: 120,
            respSize: 67,
            reqHeaders: ["User-Agent": ["CaptiveNetworkSupport-485.100.1 wispr"]],
            respHeaders: ["Content-Type": ["text/html"]],
            reqPreview: "",
            respPreview: "<HTML><HEAD><TITLE>Success</TITLE></HEAD><BODY>Success</BODY></HTML>",
            reqBodyState: CaptureBodyState.empty.rawValue,
            respBodyState: CaptureBodyState.complete.rawValue,
            error: nil
        ),
        Capture(
            id: 101,
            schemaVersion: 2,
            time: "2026-12-23T14:39:44.910Z",
            method: "PUT",
            scheme: "https",
            host: "telemetry.internal.dev",
            path: "/v1/events/batch",
            httpVersion: "HTTP/1.1",
            status: 0,
            durationMs: 1502,
            reqSize: 2048,
            respSize: 0,
            reqHeaders: ["Content-Type": ["application/json"]],
            respHeaders: [:],
            reqPreview: #"{"batchId":"b-921","events":[{"type":"app_open","ts":1766500784}]}"#,
            respPreview: "",
            reqBodyState: CaptureBodyState.complete.rawValue,
            respBodyState: CaptureBodyState.empty.rawValue,
            error: "dial tcp: lookup telemetry.internal.dev: no such host"
        ),
    ]
}
#endif
