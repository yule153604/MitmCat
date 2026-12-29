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

/// Interface stub — full streaming HAR 1.2 implementation is delivered in wt-har.
enum HARExporter {
    static func previewStats(context: HARExportContext, options: HARExportOptions) -> HARExportPreviewStats {
        let included = context.resolvedCaptures(for: options)
        let pool = context.categoryCountPool(for: options.scope)
        var counts: [CaptureResourceCategory: Int] = [:]
        for item in pool {
            counts[item.resourceCategory, default: 0] += 1
        }
        return HARExportPreviewStats(
            totalCount: context.allCaptures.count,
            includedCount: included.count,
            excludedCount: max(0, context.allCaptures.count - included.count),
            truncatedBodyCount: 0,
            evictedBodyCount: 0,
            estimatedFileBytes: 0,
            categoryCounts: counts
        )
    }

    static func exportToTemporaryFile(
        captures: [Capture],
        options: HARExportOptions,
        fileStem: String? = nil
    ) throws -> HARExportResult {
        throw HARExportError.noEntriesToExport
    }

    static func cleanupTemporaryFile(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }
}
