import Foundation

// MARK: - Quick Positive Filter Chips

enum CaptureFilter: String, CaseIterable, Identifiable {
    case all = "全部"
    case errors = "错误"
    case json = "JSON"
    case https = "HTTPS"
    case get = "GET"
    case post = "POST"

    var id: String { rawValue }

    func matches(_ capture: Capture) -> Bool {
        switch self {
        case .all:
            return true
        case .errors:
            return capture.hasError
        case .json:
            return capture.isJSONResponse || capture.isJSONRequest
        case .https:
            return capture.isHTTPS
        case .get:
            return capture.method.uppercased() == "GET"
        case .post:
            return capture.method.uppercased() == "POST"
        }
    }
}

// MARK: - Unified Resource Category Classification

enum CaptureResourceCategory: String, CaseIterable, Identifiable, Codable, Hashable {
    case image
    case media
    case font
    case stylesheet
    case script
    case document
    case data
    case binary
    case tunnel
    case other

    var id: String { rawValue }

    var title: String {
        switch self {
        case .image: return "图片 (IMG)"
        case .media: return "音视频 (VID/AUD)"
        case .font: return "字体 (FONT)"
        case .stylesheet: return "样式表 (CSS)"
        case .script: return "脚本 (JS)"
        case .document: return "网页 (HTML)"
        case .data: return "接口 / 文本"
        case .binary: return "二进制 (BIN)"
        case .tunnel: return "隧道 / 非 HTTP"
        case .other: return "其他"
        }
    }

    var shortTitle: String {
        switch self {
        case .image: return "图片"
        case .media: return "音视频"
        case .font: return "字体"
        case .stylesheet: return "CSS"
        case .script: return "JS"
        case .document: return "HTML"
        case .data: return "接口"
        case .binary: return "二进制"
        case .tunnel: return "隧道"
        case .other: return "其他"
        }
    }

    var badgeLabel: String? {
        switch self {
        case .image: return "IMG"
        case .media: return "MEDIA"
        case .font: return "FONT"
        case .stylesheet: return "CSS"
        case .script: return "JS"
        case .document: return "HTML"
        case .data: return "DATA"
        case .binary: return "BIN"
        case .tunnel: return "TLS"
        case .other: return nil
        }
    }

    var symbolName: String {
        switch self {
        case .image: return "photo"
        case .media: return "play.rectangle"
        case .font: return "textformat"
        case .stylesheet: return "paintbrush"
        case .script: return "chevron.left.forwardslash.chevron.right"
        case .document: return "doc.richtext"
        case .data: return "curlybraces"
        case .binary: return "doc.zipper"
        case .tunnel: return "arrow.left.arrow.right"
        case .other: return "questionmark.circle"
        }
    }

    /// Categories commonly toggled in list/export exclusion UI (ordered by usefulness).
    static let excludableOrder: [CaptureResourceCategory] = [
        .image,
        .media,
        .font,
        .stylesheet,
        .script,
        .document,
        .binary,
        .tunnel,
    ]

    static func classify(_ capture: Capture) -> CaptureResourceCategory {
        if capture.isTunnelOrNonHTTP {
            return .tunnel
        }

        if let rawCT = capture.responseContentType?.lowercased() {
            let mime = rawCT.split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? rawCT
            if let byMIME = classifyMIME(mime) {
                // For generic octet-stream, inspect URL extension to distinguish images/media/fonts.
                if byMIME == .binary, let byExt = classifyPathExtension(capture.path), byExt != .binary {
                    return byExt
                }
                return byMIME
            }
        }

        if let byExt = classifyPathExtension(capture.path) {
            return byExt
        }

        if capture.isJSONResponse || capture.isJSONRequest {
            return .data
        }
        return .other
    }

    private static func classifyMIME(_ mime: String) -> CaptureResourceCategory? {
        guard !mime.isEmpty else { return nil }
        // Check image/ BEFORE xml so image/svg+xml is classified as image.
        if mime.hasPrefix("image/") { return .image }
        if mime.hasPrefix("video/")
            || mime.hasPrefix("audio/")
            || mime == "application/vnd.apple.mpegurl"
            || mime == "application/x-mpegurl"
            || mime == "application/dash+xml"
        {
            return .media
        }
        if mime.hasPrefix("font/")
            || mime.hasPrefix("application/font-")
            || mime.hasPrefix("application/x-font-")
            || mime == "application/vnd.ms-fontobject"
        {
            return .font
        }
        if mime == "text/css" { return .stylesheet }
        if mime.contains("javascript") || mime.contains("ecmascript") { return .script }
        if mime == "text/html" || mime == "application/xhtml+xml" { return .document }
        if mime.contains("json")
            || mime.contains("xml")
            || mime.contains("protobuf")
            || mime.contains("grpc")
            || mime.contains("x-www-form-urlencoded")
            || mime.contains("graphql")
            || mime.hasPrefix("text/")
        {
            return .data
        }
        if mime.contains("octet-stream")
            || mime.contains("pdf")
            || mime.contains("zip")
            || mime.contains("wasm")
            || mime.contains("gzip")
            || mime.contains("tar")
        {
            return .binary
        }
        return nil
    }

    private static func classifyPathExtension(_ rawPath: String) -> CaptureResourceCategory? {
        // Strip query string and fragment before extracting extension.
        let cleanPath: Substring
        if let qIdx = rawPath.firstIndex(where: { $0 == "?" || $0 == "#" }) {
            cleanPath = rawPath[..<qIdx]
        } else {
            cleanPath = Substring(rawPath)
        }
        guard let lastSegment = cleanPath.split(separator: "/").last,
              let dotIdx = lastSegment.lastIndex(of: ".")
        else {
            return nil
        }
        let ext = lastSegment[lastSegment.index(after: dotIdx)...].lowercased()
        guard !ext.isEmpty, ext.count <= 8 else { return nil }

        if imageExtensions.contains(ext) { return .image }
        if mediaExtensions.contains(ext) { return .media }
        if fontExtensions.contains(ext) { return .font }
        if ext == "css" { return .stylesheet }
        if ext == "js" || ext == "mjs" || ext == "cjs" { return .script }
        if ext == "html" || ext == "htm" || ext == "xhtml" { return .document }
        if dataExtensions.contains(ext) { return .data }
        if binaryExtensions.contains(ext) { return .binary }
        return nil
    }

    private static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "svg", "ico", "bmp", "heic", "heif", "avif", "tif", "tiff", "apng",
    ]

    private static let mediaExtensions: Set<String> = [
        "mp4", "m4v", "mov", "webm", "m3u8", "ts", "mpd", "mp3", "m4a", "aac", "ogg", "wav", "flac", "opus",
    ]

    private static let fontExtensions: Set<String> = [
        "woff", "woff2", "ttf", "otf", "eot",
    ]

    private static let dataExtensions: Set<String> = [
        "json", "xml", "txt", "csv", "yaml", "yml",
    ]

    private static let binaryExtensions: Set<String> = [
        "bin", "pdf", "zip", "gz", "tar", "rar", "7z", "wasm", "dmg", "ipa", "pkg", "apk",
    ]
}

// MARK: - Exclusion Presets

enum ResourceExclusionPreset: String, CaseIterable, Identifiable {
    case apiOnly
    case excludeImagesAndMedia
    case excludeTunnelOnly
    case none

    var id: String { rawValue }

    var title: String {
        switch self {
        case .apiOnly: return "仅保留接口/文档"
        case .excludeImagesAndMedia: return "排除图片与音视频"
        case .excludeTunnelOnly: return "保留全部 HTTP"
        case .none: return "显示全部"
        }
    }

    var shortTitle: String {
        switch self {
        case .apiOnly: return "仅接口"
        case .excludeImagesAndMedia: return "去图片/媒体"
        case .excludeTunnelOnly: return "全部 HTTP"
        case .none: return "重置"
        }
    }

    var excludedCategories: Set<CaptureResourceCategory> {
        switch self {
        case .apiOnly:
            return [.image, .media, .font, .stylesheet, .script, .binary, .tunnel]
        case .excludeImagesAndMedia:
            return [.image, .media, .font, .tunnel]
        case .excludeTunnelOnly:
            return [.tunnel]
        case .none:
            return []
        }
    }
}

// MARK: - Shared Filter Criteria (List + SessionDetail + HARExport)

struct CaptureFilterCriteria: Equatable, Hashable {
    var quickFilter: CaptureFilter = .all
    var searchText: String = ""
    var excludedCategories: Set<CaptureResourceCategory> = []
    var excludedKeywords: [String] = []
    var onlySuccessful: Bool = false

    var hasQuickOrSearchFilter: Bool {
        quickFilter != .all || !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var hasActiveFilters: Bool {
        hasQuickOrSearchFilter
            || !excludedCategories.isEmpty
            || !excludedKeywords.isEmpty
            || onlySuccessful
    }

    func matches(_ capture: Capture) -> Bool {
        if !quickFilter.matches(capture) {
            return false
        }
        if !capture.matches(query: searchText) {
            return false
        }
        if !excludedCategories.isEmpty && excludedCategories.contains(capture.resourceCategory) {
            return false
        }
        if onlySuccessful && !capture.isSuccessfulHTTP {
            return false
        }
        if !excludedKeywords.isEmpty {
            let host = capture.host
            let path = capture.path
            for keyword in excludedKeywords where !keyword.isEmpty {
                if host.localizedCaseInsensitiveContains(keyword) || path.localizedCaseInsensitiveContains(keyword) {
                    return false
                }
            }
        }
        return true
    }

    func filter(_ captures: [Capture]) -> [Capture] {
        guard hasActiveFilters else { return captures }
        return captures.filter { matches($0) }
    }

    static func parseKeywords(_ raw: String) -> [String] {
        raw.components(separatedBy: CharacterSet(charactersIn: ",，;\n\t "))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    static func exclusionSummary(for categories: Set<CaptureResourceCategory>) -> String? {
        guard !categories.isEmpty else { return nil }
        let ordered = CaptureResourceCategory.excludableOrder.filter { categories.contains($0) }
        let names = ordered.prefix(2).map(\.shortTitle)
        if ordered.count <= 2 {
            return "已隐藏 \(names.joined(separator: "、"))"
        }
        return "已隐藏 \(names.joined(separator: "、")) 等 \(ordered.count) 类"
    }
}

// MARK: - Shared HAR Export Contracts

enum HARExportScope: Int, CaseIterable, Hashable {
    case entireSession = 0
    case currentFilter = 1
}

struct HARExportOptions: Equatable, Hashable {
    var scope: HARExportScope = .entireSession
    var excludedCategories: Set<CaptureResourceCategory> = [.tunnel]
    var excludedHostKeywords: [String] = []
    var onlySuccessful: Bool = false
    var includeBodies: Bool = true
    var redactSensitiveData: Bool = false
    var prettyPrinted: Bool = false
}

struct HARExportContext {
    let title: String
    let sessionStartedAt: Date
    let allCaptures: [Capture]
    let baseFilterCriteria: CaptureFilterCriteria
    let droppedInExtensionCount: Int64

    init(
        title: String,
        sessionStartedAt: Date,
        allCaptures: [Capture],
        baseFilterCriteria: CaptureFilterCriteria = CaptureFilterCriteria(),
        droppedInExtensionCount: Int64 = 0
    ) {
        self.title = title
        self.sessionStartedAt = sessionStartedAt
        self.allCaptures = allCaptures
        self.baseFilterCriteria = baseFilterCriteria
        self.droppedInExtensionCount = droppedInExtensionCount
    }

    /// Resolves captures after applying scope + export options deterministically.
    /// Non-HTTP tunnel/TLS records are always omitted from standard HAR 1.2 entries.
    func resolvedCaptures(for options: HARExportOptions) -> [Capture] {
        var criteria = CaptureFilterCriteria()
        if options.scope == .currentFilter {
            criteria.quickFilter = baseFilterCriteria.quickFilter
            criteria.searchText = baseFilterCriteria.searchText
        }
        criteria.excludedCategories = options.excludedCategories.union([.tunnel])
        criteria.excludedKeywords = options.excludedHostKeywords
        criteria.onlySuccessful = options.onlySuccessful
        return criteria.filter(allCaptures).filter { !$0.isTunnelOrNonHTTP }
    }

    /// Pool used to display per-category counts in the export sheet.
    func categoryCountPool(for scope: HARExportScope) -> [Capture] {
        guard scope == .currentFilter, baseFilterCriteria.hasQuickOrSearchFilter else {
            return allCaptures
        }
        var base = CaptureFilterCriteria()
        base.quickFilter = baseFilterCriteria.quickFilter
        base.searchText = baseFilterCriteria.searchText
        return base.filter(allCaptures)
    }
}

struct HARExportPreviewStats: Equatable {
    let totalCount: Int
    let includedCount: Int
    let excludedCount: Int
    let truncatedBodyCount: Int
    let evictedBodyCount: Int
    let estimatedFileBytes: Int64
    let categoryCounts: [CaptureResourceCategory: Int]
}

struct HARExportResult {
    let fileURL: URL
    let fileSizeBytes: Int64
    let exportedCount: Int
    let truncatedBodyCount: Int
    let evictedBodyCount: Int
}
