import Foundation

enum HARExportError: LocalizedError {
    case noEntriesToExport
    case cannotCreateFile
    case writeFailed(Error)

    var errorDescription: String? {
        switch self {
        case .noEntriesToExport:
            return "当前筛选条件下没有可导出的请求。"
        case .cannotCreateFile:
            return "无法创建临时 HAR 文件。"
        case .writeFailed(let underlying):
            return "写入 HAR 文件失败：\(underlying.localizedDescription)"
        }
    }
}

/// Streaming HAR 1.2 exporter (Chrome DevTools / Charles / Proxyman compatible).
enum HARExporter {
    private static let temporaryDirectoryPrefix = "HARExport-"

    // MARK: - Preview

    static func previewStats(context: HARExportContext, options: HARExportOptions) -> HARExportPreviewStats {
        let included = context.resolvedCaptures(for: options)

        var categoryCounts: [CaptureResourceCategory: Int] = [:]
        for capture in context.categoryCountPool(for: options.scope) {
            categoryCounts[capture.resourceCategory, default: 0] += 1
        }

        var truncatedCount = 0
        var evictedCount = 0
        var estimatedBytes: Int64 = included.isEmpty ? 0 : 128
        for capture in included {
            let states = BodyStates(capture)
            if states.isTruncated { truncatedCount += 1 }
            if states.isEvicted { evictedCount += 1 }
            estimatedBytes += estimatedEntryBytes(for: capture, options: options)
        }

        return HARExportPreviewStats(
            totalCount: context.allCaptures.count,
            includedCount: included.count,
            excludedCount: max(0, context.allCaptures.count - included.count),
            truncatedBodyCount: truncatedCount,
            evictedBodyCount: evictedCount,
            estimatedFileBytes: estimatedBytes,
            categoryCounts: categoryCounts
        )
    }

    /// Cheap size estimate: never encodes bodies, only reads their UTF-8 length.
    private static func estimatedEntryBytes(for capture: Capture, options: HARExportOptions) -> Int64 {
        var structure = 620 + 2 * (capture.host.utf8.count + capture.path.utf8.count)
        structure += capture.error?.utf8.count ?? 0

        var headerCount = 0
        for headers in [capture.reqHeaders, capture.respHeaders] {
            for (name, values) in headers {
                for value in values {
                    headerCount += 1
                    structure += 24 + name.utf8.count + value.utf8.count
                }
            }
        }
        if options.prettyPrinted {
            structure += 900 + headerCount * 50
        }

        guard options.includeBodies else { return Int64(structure) }
        // Text bodies grow by roughly 10% from JSON escaping; base64 does not grow.
        let textBytes = capture.reqPreview.utf8.count + capture.respPreview.utf8.count
        let base64Bytes = capture.respBodyBase64?.utf8.count ?? 0
        return Int64(structure + textBytes + textBytes / 10 + base64Bytes)
    }

    // MARK: - Export

    static func exportToTemporaryFile(
        captures: [Capture],
        options: HARExportOptions,
        fileStem: String? = nil
    ) throws -> HARExportResult {
        let httpCaptures = captures.filter { !$0.isTunnelOrNonHTTP }
        guard !httpCaptures.isEmpty else {
            throw HARExportError.noEntriesToExport
        }

        // Parse each date once; entries with an unparsable date go last.
        let dated: [(date: Date, capture: Capture)] = httpCaptures.map { capture in
            (date: capture.startedDate ?? Date.distantFuture, capture: capture)
        }
        let ordered = dated.sorted { lhs, rhs in
            if lhs.date != rhs.date {
                return lhs.date < rhs.date
            }
            return lhs.capture.id < rhs.capture.id
        }

        let fileURL = try makeTemporaryFile(stem: fileStem)
        let handle: FileHandle
        do {
            handle = try FileHandle(forWritingTo: fileURL)
        } catch {
            cleanupTemporaryFile(fileURL)
            throw HARExportError.cannotCreateFile
        }

        var bytesWritten: Int64 = 0
        var truncatedCount = 0
        var evictedCount = 0

        func emit(_ data: Data) throws {
            try handle.write(contentsOf: data)
            bytesWritten += Int64(data.count)
        }

        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = options.prettyPrinted
                ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                : [.sortedKeys, .withoutEscapingSlashes]

            let creator = HARCreator(name: "MitmCat", version: appVersion)
            try emit(documentHeader(creator: creator, encoder: encoder, pretty: options.prettyPrinted))

            for (index, item) in ordered.enumerated() {
                try Task.checkCancellation()
                // One entry in memory at a time.
                try autoreleasepool {
                    // Brotli / non-UTF-8 bodies may still be stored undecoded.
                    let capture = CaptureBodyDecoder.decodeIfNeeded(item.capture)
                    let states = BodyStates(capture)
                    if states.isTruncated { truncatedCount += 1 }
                    if states.isEvicted { evictedCount += 1 }

                    var chunk = Data()
                    if index > 0 {
                        chunk.append(0x2C) // ','
                    }
                    let encoded = try encoder.encode(makeEntry(for: capture, states: states, options: options))
                    if options.prettyPrinted {
                        chunk.append(Data("\n      ".utf8))
                        chunk.append(indentingLines(of: encoded, by: 6))
                    } else {
                        chunk.append(encoded)
                    }
                    try emit(chunk)
                }
            }

            try emit(Data((options.prettyPrinted ? "\n    ]\n  }\n}\n" : "]}}").utf8))
            try handle.close()
        } catch {
            try? handle.close()
            cleanupTemporaryFile(fileURL)
            if error is CancellationError {
                throw error
            }
            throw HARExportError.writeFailed(error)
        }

        return HARExportResult(
            fileURL: fileURL,
            fileSizeBytes: bytesWritten,
            exportedCount: ordered.count,
            truncatedBodyCount: truncatedCount,
            evictedBodyCount: evictedCount
        )
    }

    static func cleanupTemporaryFile(_ url: URL) {
        let manager = FileManager.default
        try? manager.removeItem(at: url)
        // Each export lives in its own directory; never remove a directory we did not create.
        let directory = url.deletingLastPathComponent()
        if directory.lastPathComponent.hasPrefix(temporaryDirectoryPrefix) {
            try? manager.removeItem(at: directory)
        }
    }

    // MARK: - File & Document Framing

    private static var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
    }

    private static let fileNameFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return formatter
    }()

    private static func makeTemporaryFile(stem: String?) throws -> URL {
        let manager = FileManager.default
        // A unique directory keeps the shared file name clean and collision-free.
        let directory = manager.temporaryDirectory
            .appendingPathComponent(temporaryDirectoryPrefix + UUID().uuidString, isDirectory: true)
        do {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw HARExportError.cannotCreateFile
        }

        let name = sanitizedStem(stem) ?? "MitmCat_\(fileNameFormatter.string(from: Date()))"
        let url = directory.appendingPathComponent(name + ".har", isDirectory: false)
        guard manager.createFile(atPath: url.path, contents: nil) else {
            cleanupTemporaryFile(url)
            throw HARExportError.cannotCreateFile
        }
        return url
    }

    private static func sanitizedStem(_ stem: String?) -> String? {
        guard let stem else { return nil }
        let illegal = CharacterSet(charactersIn: "/\\:*?\"<>|")
            .union(.controlCharacters)
            .union(.newlines)
        let cleaned = stem.components(separatedBy: illegal)
            .joined(separator: "-")
            .trimmingCharacters(in: CharacterSet(charactersIn: ". -"))
        // File names are limited to 255 bytes; 60 characters is safe for CJK text.
        return cleaned.isEmpty ? nil : String(cleaned.prefix(60))
    }

    private static func documentHeader(creator: HARCreator, encoder: JSONEncoder, pretty: Bool) throws -> Data {
        let encodedCreator = try encoder.encode(creator)
        var data = Data()
        if pretty {
            data.append(Data("{\n  \"log\" : {\n    \"version\" : \"1.2\",\n    \"creator\" : ".utf8))
            data.append(indentingLines(of: encodedCreator, by: 4))
            data.append(Data(",\n    \"entries\" : [".utf8))
        } else {
            data.append(Data("{\"log\":{\"version\":\"1.2\",\"creator\":".utf8))
            data.append(encodedCreator)
            data.append(Data(",\"entries\":[".utf8))
        }
        return data
    }

    /// Indents structural lines only. Line feeds inside JSON strings are always escaped, so body text is untouched.
    private static func indentingLines(of data: Data, by width: Int) -> Data {
        let indent = Data(repeating: 0x20, count: width)
        var output = Data()
        output.reserveCapacity(data.count + data.count / 8)
        var lineStart = data.startIndex
        while let newline = data[lineStart...].firstIndex(of: 0x0A) {
            output.append(data[lineStart...newline])
            output.append(indent)
            lineStart = data.index(after: newline)
        }
        output.append(data[lineStart...])
        return output
    }

    // MARK: - Entry

    private static func makeEntry(for capture: Capture, states: BodyStates, options: HARExportOptions) -> HAREntry {
        let duration = Double(max(0, capture.durationMs))
        let wait: Double
        let receive: Double
        if let waitMs = capture.waitMs {
            wait = max(0, min(duration, Double(waitMs)))
            receive = max(0, duration - wait)
        } else {
            wait = duration
            receive = 0
        }

        let error = errorMessage(for: capture, redact: options.redactSensitiveData)
        let (request, postDataNote) = makeRequest(for: capture, options: options)
        var notes: [String] = []
        if let error {
            notes.append("错误：\(error)")
        }
        if let tag = states.request.localizedTag {
            notes.append("请求体\(tag)")
        }
        if let tag = states.response.localizedTag {
            notes.append("响应体\(tag)")
        }
        if let postDataNote {
            notes.append(postDataNote)
        }

        return HAREntry(
            startedDateTime: capture.startedISO8601String,
            time: wait + receive,
            request: request,
            response: makeResponse(for: capture, error: error, options: options),
            cache: [:],
            timings: HARTimings(wait: wait, receive: receive),
            comment: notes.isEmpty ? nil : notes.joined(separator: "；"),
            _error: error,
            _reqBodyState: states.request.localizedTag == nil ? nil : states.request.rawValue,
            _respBodyState: states.response.localizedTag == nil ? nil : states.response.rawValue
        )
    }

    /// The proxy synthesizes a 502 when the upstream never answered; HAR represents that as status 0.
    private static func isUpstreamFailure(_ capture: Capture) -> Bool {
        if capture.status == 0 { return true }
        return capture.status == 502 && capture.respHeaders.isEmpty && !(capture.error?.isEmpty ?? true)
    }

    private static func errorMessage(for capture: Capture, redact: Bool) -> String? {
        if let error = capture.error, !error.isEmpty {
            return redact ? HARRedactor.freeText(error) : error
        }
        return capture.status == 0 ? "未收到响应" : nil
    }

    // MARK: - Request

    private static func makeRequest(for capture: Capture, options: HARExportOptions) -> (HARRequest, String?) {
        let redact = options.redactSensitiveData
        let url = redact ? HARRedactor.url(capture.fullURL) : capture.fullURL

        var headers = harHeaders(capture.sortedReqHeaders, redact: redact)
        if !capture.host.isEmpty, !headers.contains(where: { $0.name.lowercased() == "host" }) {
            headers.insert(HARNameValue(name: "Host", value: capture.host), at: 0)
        }

        let (postData, postDataNote) = makePostData(for: capture, options: options)
        let request = HARRequest(
            method: capture.method,
            url: url,
            httpVersion: capture.resolvedHTTPVersion,
            cookies: requestCookies(in: capture.reqHeaders, redact: redact),
            headers: headers,
            // Derived from the already-redacted URL so the two can never disagree.
            queryString: queryItems(inURL: url),
            postData: postData,
            headersSize: -1,
            bodySize: capture.reqSize
        )
        return (request, postDataNote)
    }

    private static func makePostData(for capture: Capture, options: HARExportOptions) -> (HARPostData?, String?) {
        guard options.includeBodies else { return (nil, nil) }
        guard capture.parsedReqBodyState != .decompressFailed else {
            return (nil, "请求体解压失败，未写入 postData")
        }
        let body = BodyContent(
            preview: capture.reqPreview,
            base64: capture.reqBodyBase64,
            encoding: capture.parsedReqBodyEncoding,
            isLegacy: isLegacy(capture)
        )
        let mimeType: String
        if let contentType = capture.requestContentType, !contentType.isEmpty {
            mimeType = contentType
        } else {
            mimeType = "application/octet-stream"
        }
        let lowerMIME = mimeType.lowercased()

        switch body {
        case .none:
            return (nil, nil)
        case .text(let raw):
            if lowerMIME.contains("application/x-www-form-urlencoded") {
                let text = options.redactSensitiveData ? HARRedactor.formBody(raw) : raw
                // HAR 1.2: params and text are mutually exclusive; emit params for form-urlencoded.
                return (HARPostData(mimeType: mimeType, params: parseParameters(text), text: nil, comment: nil), nil)
            }
            if options.redactSensitiveData && lowerMIME.contains("multipart/form-data") {
                return (nil, "已开启脱敏，multipart/form-data 请求体未写入")
            }
            return (HARPostData(mimeType: mimeType, params: nil, text: raw, comment: nil), nil)
        case .base64:
            // HAR 1.2 postData does not support base64 encoding; omit postData and record note on entry.
            return (nil, "二进制请求体（共 \(capture.reqSize) 字节），HAR 1.2 postData 不支持 base64，未写入正文")
        }
    }

    // MARK: - Response

    private static func makeResponse(for capture: Capture, error: String?, options: HARExportOptions) -> HARResponse {
        let redact = options.redactSensitiveData
        let failed = isUpstreamFailure(capture)

        var redirectURL = ""
        if (300..<400).contains(capture.status),
           let location = Capture.headerValue(named: "location", in: capture.respHeaders)
        {
            redirectURL = redact ? HARRedactor.url(location) : location
        }

        return HARResponse(
            status: failed ? 0 : capture.status,
            statusText: failed ? "" : capture.resolvedStatusText,
            httpVersion: capture.resolvedHTTPVersion,
            cookies: responseCookies(for: capture, redact: redact),
            headers: harHeaders(capture.sortedRespHeaders, redact: redact),
            content: makeContent(for: capture, options: options),
            redirectURL: redirectURL,
            headersSize: -1,
            bodySize: capture.respSize,
            _error: error
        )
    }

    private static func makeContent(for capture: Capture, options: HARExportOptions) -> HARContent {
        let size = capture.respDecodedSize ?? capture.respSize
        var content = HARContent(
            size: size,
            compression: size > capture.respSize ? size - capture.respSize : nil,
            mimeType: capture.responseContentType ?? "",
            text: nil,
            encoding: nil
        )
        guard options.includeBodies else { return content }
        guard capture.parsedRespBodyState != .decompressFailed else {
            // Do not emit raw compressed bytes as decoded content when decompression failed.
            return content
        }

        let body = BodyContent(
            preview: capture.respPreview,
            base64: capture.respBodyBase64,
            encoding: capture.parsedRespBodyEncoding,
            isLegacy: isLegacy(capture)
        )
        switch body {
        case .none:
            break
        case .text(let text):
            content.text = text
        case .base64(let base64):
            content.text = base64
            content.encoding = "base64"
        }
        return content
    }

    // MARK: - Headers, Cookies & Parameters

    private static func harHeaders(_ headers: [(key: String, value: String)], redact: Bool) -> [HARNameValue] {
        headers.map { header in
            HARNameValue(
                name: header.key,
                value: redact ? HARRedactor.headerValue(header.value, name: header.key) : header.value
            )
        }
    }

    private static func requestCookies(in headers: [String: [String]], redact: Bool) -> [HARCookie] {
        Capture.headerValues(named: "cookie", in: headers).flatMap { header in
            header.split(separator: ";").compactMap { cookie(fromPair: $0, redact: redact) }
        }
    }

    private static func responseCookies(for capture: Capture, redact: Bool) -> [HARCookie] {
        Capture.headerValues(named: "set-cookie", in: capture.respHeaders).compactMap { header in
            let parts = header.split(separator: ";", omittingEmptySubsequences: false)
            guard let first = parts.first, var result = cookie(fromPair: first, redact: redact) else { return nil }

            var maxAge: Double?
            for part in parts.dropFirst() {
                let (name, value) = splitPair(part)
                switch name.lowercased() {
                case "path":
                    result.path = value
                case "domain":
                    result.domain = value
                case "expires":
                    result.expires = parseCookieDate(value).map { Capture.formatISO8601UTC($0) }
                case "max-age":
                    maxAge = Int64(value).map { Double($0) }
                case "httponly":
                    result.httpOnly = true
                case "secure":
                    result.secure = true
                case "samesite":
                    result.sameSite = value
                default:
                    break
                }
            }
            // RFC 6265: Max-Age takes precedence over Expires. Clamp to 100 years to keep the date valid.
            if let maxAge, let started = capture.startedDate {
                let interval = min(max(0, maxAge), 100 * 365 * 86_400)
                result.expires = Capture.formatISO8601UTC(started.addingTimeInterval(interval))
            }
            return result
        }
    }

    private static func cookie(fromPair pair: Substring, redact: Bool) -> HARCookie? {
        // Without '=' the whole token is the value of a nameless cookie (and is therefore redactable).
        let (name, value) = pair.contains("=")
            ? splitPair(pair)
            : ("", pair.trimmingCharacters(in: .whitespaces))
        guard !(name.isEmpty && value.isEmpty) else { return nil }
        return HARCookie(name: name, value: redact ? HARRedactor.placeholder : value)
    }

    private static func splitPair(_ pair: Substring) -> (String, String) {
        guard let equals = pair.firstIndex(of: "=") else {
            return (pair.trimmingCharacters(in: .whitespaces), "")
        }
        return (
            pair[..<equals].trimmingCharacters(in: .whitespaces),
            pair[pair.index(after: equals)...].trimmingCharacters(in: .whitespaces)
        )
    }

    private static let cookieDateFormatters: [DateFormatter] = [
        "EEE, dd MMM yyyy HH:mm:ss zzz",
        "EEE, dd-MMM-yyyy HH:mm:ss zzz",
        "EEE, dd-MMM-yy HH:mm:ss zzz",
        "EEE MMM d HH:mm:ss yyyy",
    ].map { format in
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = format
        return formatter
    }

    private static func parseCookieDate(_ raw: String) -> Date? {
        for formatter in cookieDateFormatters {
            if let date = formatter.date(from: raw) {
                return date
            }
        }
        return nil
    }

    private static func queryItems(inURL url: String) -> [HARNameValue] {
        let withoutFragment = url.prefix { $0 != "#" }
        guard let mark = withoutFragment.firstIndex(of: "?") else { return [] }
        return parseParameters(String(withoutFragment[withoutFragment.index(after: mark)...]))
    }

    /// Parses `a=1&b=2`, preserving order and duplicate names.
    private static func parseParameters(_ raw: String) -> [HARNameValue] {
        raw.split(separator: "&").map { pair in
            guard let equals = pair.firstIndex(of: "=") else {
                return HARNameValue(name: decodeComponent(pair), value: "")
            }
            return HARNameValue(
                name: decodeComponent(pair[..<equals]),
                value: decodeComponent(pair[pair.index(after: equals)...])
            )
        }
    }

    private static func decodeComponent(_ raw: Substring) -> String {
        let spaced = raw.replacingOccurrences(of: "+", with: " ")
        return spaced.removingPercentEncoding ?? spaced
    }

    fileprivate static func isLegacy(_ capture: Capture) -> Bool {
        (capture.schemaVersion ?? 1) < 2
    }
}

// MARK: - Body Resolution

private enum BodyContent {
    case none
    case text(String)
    case base64(String)

    init(preview: String, base64: String?, encoding: CaptureBodyEncoding, isLegacy: Bool) {
        if encoding != .text || preview.isEmpty {
            if let base64, !base64.isEmpty {
                self = .base64(base64)
                return
            }
            if let embedded = Capture.extractLegacyBinaryBase64(from: preview) {
                self = embedded.isEmpty ? .none : .base64(embedded)
                return
            }
        }
        // Only schema v1 appended the marker; in v2 the same characters would be real body text.
        let text = isLegacy ? Self.strippingTruncationMarker(preview) : preview
        self = text.isEmpty ? .none : .text(text)
    }

    private static func strippingTruncationMarker(_ text: String) -> String {
        let stripped = Capture.stripLegacyTruncationMarker(text)
        guard !stripped.wasTruncated else { return stripped.text }
        let marker = "...[truncated]"
        return text.hasSuffix(marker) ? String(text.dropLast(marker.count)) : text
    }
}

private struct BodyStates {
    let request: CaptureBodyState
    let response: CaptureBodyState

    init(_ capture: Capture) {
        let legacy = HARExporter.isLegacy(capture)
        request = Self.resolve(capture.parsedReqBodyState, preview: capture.reqPreview, isLegacy: legacy)
        response = Self.resolve(capture.parsedRespBodyState, preview: capture.respPreview, isLegacy: legacy)
    }

    var isTruncated: Bool {
        Self.isTruncated(request) || Self.isTruncated(response)
    }

    var isEvicted: Bool {
        request == .evicted || response == .evicted
    }

    private static func isTruncated(_ state: CaptureBodyState) -> Bool {
        state == .truncated || state == .decompressLimit || state == .decompressFailed
    }

    /// Schema v1 kept only the first 4 KiB of binary bodies without marking them truncated.
    private static func resolve(_ state: CaptureBodyState, preview: String, isLegacy: Bool) -> CaptureBodyState {
        guard isLegacy, state == .complete,
              let base64 = Capture.extractLegacyBinaryBase64(from: preview),
              let declared = Int(preview.dropFirst("[binary ".count).prefix { $0.isNumber })
        else { return state }
        return declared > base64.utf8.count / 4 * 3 ? .truncated : state
    }
}

// MARK: - Redaction

private enum HARRedactor {
    static let placeholder = "[REDACTED]"

    private static let sensitiveHeaders: Set<String> = [
        "authorization", "proxy-authorization", "cookie", "set-cookie",
        "x-api-key", "x-auth-token", "x-csrf-token", "x-xsrf-token",
    ]

    /// Headers whose value is itself a URL and may repeat sensitive query parameters.
    private static let urlHeaders: Set<String> = ["referer", "location", "content-location"]

    private static let sensitiveParameters: Set<String> = [
        "token", "access_token", "refresh_token", "id_token", "api_key", "apikey", "key",
        "secret", "client_secret", "password", "passwd", "pwd", "session", "sessionid", "sid",
        "auth", "sig", "signature",
    ]

    private static let unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )

    static func headerValue(_ value: String, name: String) -> String {
        let lower = name.lowercased()
        if sensitiveHeaders.contains(lower) {
            return placeholder
        }
        return urlHeaders.contains(lower) ? url(value) : freeText(value)
    }

    static func url(_ value: String) -> String {
        redact(value, startsWithParameter: false, stopsAtTextDelimiters: false, treatHashAsDelimiter: true, depth: 0)
    }

    static func formBody(_ value: String) -> String {
        // In application/x-www-form-urlencoded, only '&' separates pairs; '#' is part of a value.
        redact(value, startsWithParameter: true, stopsAtTextDelimiters: false, treatHashAsDelimiter: false, depth: 0)
    }

    /// Redacts URL parameters embedded in prose such as error messages or `Link` headers.
    static func freeText(_ value: String) -> String {
        redact(value, startsWithParameter: false, stopsAtTextDelimiters: true, treatHashAsDelimiter: true, depth: 0)
    }

    /// Single pass over the UTF-8 bytes: finds `name=value` after `?`, `&`, `#` or `;` and replaces
    /// the value of sensitive names, leaving every other byte unchanged.
    private static func redact(
        _ text: String,
        startsWithParameter: Bool,
        stopsAtTextDelimiters: Bool,
        treatHashAsDelimiter: Bool,
        depth: Int
    ) -> String {
        let bytes = Array(text.utf8)
        let equals = UInt8(ascii: "=")
        guard bytes.contains(equals) else { return text }

        var output: [UInt8] = []
        output.reserveCapacity(bytes.count)
        var index = 0
        var atParameter = startsWithParameter

        while index < bytes.count {
            guard atParameter else {
                output.append(bytes[index])
                atParameter = isParameterStart(bytes[index], treatHashAsDelimiter: treatHashAsDelimiter)
                index += 1
                continue
            }
            atParameter = false

            var nameEnd = index
            while nameEnd < bytes.count,
                  bytes[nameEnd] != equals,
                  !isParameterStart(bytes[nameEnd], treatHashAsDelimiter: treatHashAsDelimiter),
                  !(stopsAtTextDelimiters && isTextDelimiter(bytes[nameEnd]))
            {
                nameEnd += 1
            }
            guard nameEnd < bytes.count, bytes[nameEnd] == equals else {
                output.append(contentsOf: bytes[index..<nameEnd])
                index = nameEnd
                continue
            }

            let valueStart = nameEnd + 1
            output.append(contentsOf: bytes[index..<valueStart])
            let isSensitive = isSensitiveName(String(decoding: bytes[index..<nameEnd], as: UTF8.self))

            var valueEnd = valueStart
            while valueEnd < bytes.count,
                  !(stopsAtTextDelimiters && isTextDelimiter(bytes[valueEnd]))
            {
                let byte = bytes[valueEnd]
                if byte == UInt8(ascii: "&") || (treatHashAsDelimiter && byte == UInt8(ascii: "#")) { break }
                if !isSensitive && isParameterStart(byte, treatHashAsDelimiter: treatHashAsDelimiter) { break }
                valueEnd += 1
            }

            if isSensitive {
                if valueEnd > valueStart {
                    output.append(contentsOf: Array(placeholder.utf8))
                }
                index = valueEnd
                continue
            }

            // A percent-encoded URL nested in a harmless parameter (e.g. ?redirect=https%3A%2F%2F…%3Ftoken%3D…).
            let rawValue = bytes[valueStart..<valueEnd]
            if depth < 3, rawValue.contains(UInt8(ascii: "%")),
               let decoded = String(decoding: rawValue, as: UTF8.self).removingPercentEncoding
            {
                let cleaned = redact(
                    decoded,
                    startsWithParameter: false,
                    stopsAtTextDelimiters: false,
                    treatHashAsDelimiter: true,
                    depth: depth + 1
                )
                if cleaned != decoded,
                   let encoded = cleaned.addingPercentEncoding(withAllowedCharacters: unreserved)
                {
                    output.append(contentsOf: Array(encoded.utf8))
                    index = valueEnd
                    continue
                }
            }
            output.append(contentsOf: rawValue)
            index = valueEnd
        }
        return String(decoding: output, as: UTF8.self)
    }

    private static func isSensitiveName(_ raw: String) -> Bool {
        let name = (raw.removingPercentEncoding ?? raw)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
        return sensitiveParameters.contains(name)
    }

    private static func isParameterStart(_ byte: UInt8, treatHashAsDelimiter: Bool) -> Bool {
        if !treatHashAsDelimiter {
            return byte == UInt8(ascii: "&")
        }
        return byte == UInt8(ascii: "?") || byte == UInt8(ascii: "&")
            || byte == UInt8(ascii: "#") || byte == UInt8(ascii: ";")
    }

    private static func isTextDelimiter(_ byte: UInt8) -> Bool {
        byte <= 0x20 || byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "'")
            || byte == UInt8(ascii: "<") || byte == UInt8(ascii: ">")
    }
}

// MARK: - HAR 1.2 Model

// Optional properties are omitted (never written as null) by the synthesized encoders.
// Names starting with an underscore are custom fields, as permitted by the HAR specification.

private struct HARCreator: Encodable {
    let name: String
    let version: String
}

private struct HAREntry: Encodable {
    let startedDateTime: String
    let time: Double
    let request: HARRequest
    let response: HARResponse
    let cache: [String: String]
    let timings: HARTimings
    let comment: String?
    let _error: String?
    let _reqBodyState: String?
    let _respBodyState: String?
}

private struct HARTimings: Encodable {
    var blocked: Double = -1
    var dns: Double = -1
    var connect: Double = -1
    var ssl: Double = -1
    var send: Double = 0
    let wait: Double
    let receive: Double
}

private struct HARRequest: Encodable {
    let method: String
    let url: String
    let httpVersion: String
    let cookies: [HARCookie]
    let headers: [HARNameValue]
    let queryString: [HARNameValue]
    let postData: HARPostData?
    let headersSize: Int
    let bodySize: Int64
}

private struct HARResponse: Encodable {
    let status: Int
    let statusText: String
    let httpVersion: String
    let cookies: [HARCookie]
    let headers: [HARNameValue]
    let content: HARContent
    let redirectURL: String
    let headersSize: Int
    let bodySize: Int64
    let _error: String?
}

private struct HARNameValue: Encodable {
    let name: String
    let value: String
}

private struct HARCookie: Encodable {
    let name: String
    let value: String
    var path: String?
    var domain: String?
    var expires: String?
    var httpOnly: Bool?
    var secure: Bool?
    var sameSite: String?

    enum CodingKeys: String, CodingKey {
        case name, value, path, domain, expires, httpOnly, secure
        case sameSite = "_sameSite"
    }
}

private struct HARPostData: Encodable {
    let mimeType: String
    let params: [HARNameValue]?
    let text: String?
    let comment: String?
}

private struct HARContent: Encodable {
    let size: Int64
    let compression: Int64?
    let mimeType: String
    var text: String?
    var encoding: String?
}
