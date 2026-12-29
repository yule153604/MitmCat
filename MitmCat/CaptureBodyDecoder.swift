import Compression
import CoreFoundation
import Foundation

/// Decodes Brotli-compressed (`br-base64`) and non-UTF-8 text bodies (e.g., GBK/GB18030)
/// on the main app side where Apple's native Compression framework and larger RAM are available.
enum CaptureBodyDecoder {
    static let maxDecompressedBytes = 1 * 1024 * 1024 // 1 MiB safety cap

    enum BrotliOutcome {
        case complete
        case partial
        case limitExceeded
        case failed
    }

    static func decodeIfNeeded(_ capture: Capture) -> Capture {
        var updated = capture
        if updated.reqBodyEncoding == CaptureBodyEncoding.brBase64.rawValue,
           let b64 = updated.reqBodyBase64,
           let raw = Data(base64Encoded: b64)
        {
            let (data, outcome) = decodeBrotli(raw, maxOutput: maxDecompressedBytes)
            applyDecodedRequest(&updated, decoded: data, outcome: outcome)
        } else if updated.reqBodyEncoding == CaptureBodyEncoding.base64.rawValue,
                  updated.reqPreview.isEmpty,
                  let b64 = updated.reqBodyBase64,
                  let raw = Data(base64Encoded: b64),
                  let text = decodeCharsetTextIfApplicable(raw, contentType: updated.requestContentType)
        {
            updated.reqPreview = text
            updated.reqBodyBase64 = nil
            updated.reqBodyEncoding = CaptureBodyEncoding.text.rawValue
        }

        if updated.respBodyEncoding == CaptureBodyEncoding.brBase64.rawValue,
           let b64 = updated.respBodyBase64,
           let raw = Data(base64Encoded: b64)
        {
            let (data, outcome) = decodeBrotli(raw, maxOutput: maxDecompressedBytes)
            applyDecodedResponse(&updated, decoded: data, outcome: outcome)
        } else if updated.respBodyEncoding == CaptureBodyEncoding.base64.rawValue,
                  updated.respPreview.isEmpty,
                  let b64 = updated.respBodyBase64,
                  let raw = Data(base64Encoded: b64),
                  let text = decodeCharsetTextIfApplicable(raw, contentType: updated.responseContentType)
        {
            updated.respPreview = text
            updated.respBodyBase64 = nil
            updated.respBodyEncoding = CaptureBodyEncoding.text.rawValue
        }
        return updated
    }

    static func decodeBrotli(_ input: Data, maxOutput: Int = maxDecompressedBytes) -> (Data, BrotliOutcome) {
        guard !input.isEmpty else { return (Data(), .complete) }
        let streamPtr = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { streamPtr.deallocate() }

        let initStatus = compression_stream_init(streamPtr, COMPRESSION_STREAM_DECODE, COMPRESSION_BROTLI)
        guard initStatus == COMPRESSION_STATUS_OK else {
            return (Data(), .failed)
        }
        defer { compression_stream_destroy(streamPtr) }

        let chunkSize = 32 * 1024
        let dstBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
        defer { dstBuffer.deallocate() }

        var output = Data()
        output.reserveCapacity(min(maxOutput, input.count * 3))

        return input.withUnsafeBytes { rawBuffer -> (Data, BrotliOutcome) in
            guard let srcBase = rawBuffer.bindMemory(to: UInt8.self).baseAddress else {
                return (Data(), .failed)
            }
            streamPtr.pointee.src_ptr = srcBase
            streamPtr.pointee.src_size = rawBuffer.count

            let finalizeFlag = Int32(COMPRESSION_STREAM_FINALIZE.rawValue)
            while true {
                streamPtr.pointee.dst_ptr = dstBuffer
                streamPtr.pointee.dst_size = chunkSize
                let beforeSrcSize = streamPtr.pointee.src_size

                let status = compression_stream_process(streamPtr, finalizeFlag)
                let produced = chunkSize - streamPtr.pointee.dst_size
                if produced > 0 {
                    let remainingRoom = maxOutput - output.count
                    if produced > remainingRoom {
                        if remainingRoom > 0 {
                            output.append(dstBuffer, count: remainingRoom)
                        }
                        return (output, .limitExceeded)
                    }
                    output.append(dstBuffer, count: produced)
                }

                if status == COMPRESSION_STATUS_END {
                    return (output, .complete)
                }
                if status != COMPRESSION_STATUS_OK {
                    return (output, output.isEmpty ? .failed : .partial)
                }
                if produced == 0 && streamPtr.pointee.src_size == beforeSrcSize {
                    return (output, output.isEmpty ? .failed : .partial)
                }
            }
        }
    }

    private static func applyDecodedRequest(_ capture: inout Capture, decoded: Data, outcome: BrotliOutcome) {
        let wasWireTruncated = capture.parsedReqBodyState == .truncated
        switch outcome {
        case .failed:
            capture.reqBodyEncoding = CaptureBodyEncoding.base64.rawValue
            capture.reqBodyState = CaptureBodyState.decompressFailed.rawValue
            return
        case .limitExceeded:
            capture.reqBodyState = CaptureBodyState.decompressLimit.rawValue
        case .partial:
            capture.reqBodyState = CaptureBodyState.truncated.rawValue
        case .complete:
            capture.reqBodyState = wasWireTruncated ? CaptureBodyState.truncated.rawValue : CaptureBodyState.complete.rawValue
        }

        if let text = decodeTextPayload(decoded, contentType: capture.requestContentType, allowTrimUTF8: outcome != .complete || wasWireTruncated) {
            capture.reqPreview = text
            capture.reqBodyBase64 = nil
            capture.reqBodyEncoding = CaptureBodyEncoding.text.rawValue
        } else {
            capture.reqPreview = ""
            capture.reqBodyBase64 = decoded.base64EncodedString()
            capture.reqBodyEncoding = CaptureBodyEncoding.base64.rawValue
        }
    }

    private static func applyDecodedResponse(_ capture: inout Capture, decoded: Data, outcome: BrotliOutcome) {
        let wasWireTruncated = capture.parsedRespBodyState == .truncated
        switch outcome {
        case .failed:
            capture.respBodyEncoding = CaptureBodyEncoding.base64.rawValue
            capture.respBodyState = CaptureBodyState.decompressFailed.rawValue
            return
        case .limitExceeded:
            capture.respBodyState = CaptureBodyState.decompressLimit.rawValue
        case .partial:
            capture.respBodyState = CaptureBodyState.truncated.rawValue
        case .complete:
            capture.respBodyState = wasWireTruncated ? CaptureBodyState.truncated.rawValue : CaptureBodyState.complete.rawValue
        }

        capture.respDecodedSize = Int64(decoded.count)

        if let text = decodeTextPayload(decoded, contentType: capture.responseContentType, allowTrimUTF8: outcome != .complete || wasWireTruncated) {
            capture.respPreview = text
            capture.respBodyBase64 = nil
            capture.respBodyEncoding = CaptureBodyEncoding.text.rawValue
        } else {
            capture.respPreview = ""
            capture.respBodyBase64 = decoded.base64EncodedString()
            capture.respBodyEncoding = CaptureBodyEncoding.base64.rawValue
        }
    }

    private static func decodeTextPayload(_ data: Data, contentType: String?, allowTrimUTF8: Bool) -> String? {
        guard !data.isEmpty else { return "" }
        guard !isStrictlyBinaryContentType(contentType), !data.contains(0) else { return nil }

        if let utf8 = decodeUTF8(data, allowTrimTail: allowTrimUTF8) {
            return utf8
        }
        return decodeCharsetTextIfApplicable(data, contentType: contentType)
    }

    private static func decodeUTF8(_ data: Data, allowTrimTail: Bool) -> String? {
        if let str = String(data: data, encoding: .utf8) {
            return str
        }
        guard allowTrimTail else { return nil }
        for cut in 1...3 where cut < data.count {
            if let str = String(data: data.dropLast(cut), encoding: .utf8) {
                return str
            }
        }
        return nil
    }

    private static func decodeCharsetTextIfApplicable(_ data: Data, contentType: String?) -> String? {
        guard !data.isEmpty, !isStrictlyBinaryContentType(contentType), !data.contains(0) else {
            return nil
        }
        guard let charsetName = extractCharset(from: contentType) else {
            return nil
        }
        let lower = charsetName.lowercased()
        if lower == "utf-8" || lower == "utf8" {
            return decodeUTF8(data, allowTrimTail: true)
        }
        let cfEncoding = CFStringConvertIANACharSetNameToEncoding(charsetName as CFString)
        guard cfEncoding != kCFStringEncodingInvalidId else { return nil }
        let nsEncoding = CFStringConvertEncodingToNSStringEncoding(cfEncoding)
        let swiftEncoding = String.Encoding(rawValue: nsEncoding)
        return String(data: data, encoding: swiftEncoding)
    }

    private static func extractCharset(from contentType: String?) -> String? {
        guard let contentType else { return nil }
        for part in contentType.split(separator: ";").dropFirst() {
            let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.lowercased().hasPrefix("charset=") {
                let value = trimmed.dropFirst("charset=".count)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
                if !value.isEmpty {
                    return value
                }
            }
        }
        return nil
    }

    private static func isStrictlyBinaryContentType(_ contentType: String?) -> Bool {
        guard let raw = contentType?.lowercased() else { return false }
        let mime = raw.split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? raw
        if mime == "image/svg+xml" { return false }
        return mime.hasPrefix("image/")
            || mime.hasPrefix("video/")
            || mime.hasPrefix("audio/")
            || mime.hasPrefix("font/")
            || mime.contains("octet-stream")
            || mime.contains("protobuf")
            || mime.contains("pdf")
            || mime.contains("zip")
            || mime.contains("wasm")
    }
}
