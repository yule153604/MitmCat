import Foundation

struct CaptureSession: Codable, Identifiable, Hashable {
    let id: UUID
    let startedAt: Date
    var endedAt: Date?
    var captures: [Capture]
    var droppedCount: Int64
    var cachedRequestCount: Int?
    var cachedErrorCount: Int?
    var cachedTotalBytes: Int64?
    var isCapturesLoaded: Bool

    init(
        id: UUID,
        startedAt: Date,
        endedAt: Date? = nil,
        captures: [Capture],
        droppedCount: Int64 = 0,
        cachedRequestCount: Int? = nil,
        cachedErrorCount: Int? = nil,
        cachedTotalBytes: Int64? = nil,
        isCapturesLoaded: Bool = true
    ) {
        self.id = id
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.captures = captures
        self.droppedCount = droppedCount
        self.cachedRequestCount = cachedRequestCount
        self.cachedErrorCount = cachedErrorCount
        self.cachedTotalBytes = cachedTotalBytes
        self.isCapturesLoaded = isCapturesLoaded
    }

    enum CodingKeys: String, CodingKey {
        case id, startedAt, endedAt, captures, droppedCount
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        startedAt = try c.decode(Date.self, forKey: .startedAt)
        endedAt = try c.decodeIfPresent(Date.self, forKey: .endedAt)
        captures = try c.decodeIfPresent([Capture].self, forKey: .captures) ?? []
        droppedCount = try c.decodeIfPresent(Int64.self, forKey: .droppedCount) ?? 0
        cachedRequestCount = nil
        cachedErrorCount = nil
        cachedTotalBytes = nil
        isCapturesLoaded = true
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(startedAt, forKey: .startedAt)
        try c.encodeIfPresent(endedAt, forKey: .endedAt)
        try c.encode(captures, forKey: .captures)
        if droppedCount > 0 {
            try c.encode(droppedCount, forKey: .droppedCount)
        }
    }

    var requestCount: Int {
        isCapturesLoaded ? captures.count : (cachedRequestCount ?? captures.count)
    }

    var errorCount: Int {
        if isCapturesLoaded {
            return captures.reduce(0) { $0 + ($1.hasError ? 1 : 0) }
        }
        return cachedErrorCount ?? 0
    }

    var totalBytes: Int64 {
        if isCapturesLoaded {
            return captures.reduce(0) { $0 + $1.reqSize + $1.respSize }
        }
        return cachedTotalBytes ?? 0
    }

    var formattedStartDateTime: String {
        Self.fullDateTimeFormatter.string(from: startedAt)
    }

    var formattedCompactDateTime: String {
        Self.compactDateTimeFormatter.string(from: startedAt)
    }

    var formattedDuration: String? {
        guard let endedAt else { return nil }
        let seconds = max(0, Int(endedAt.timeIntervalSince(startedAt)))
        if seconds < 60 {
            return "\(seconds) 秒"
        }
        let minutes = seconds / 60
        let remainSec = seconds % 60
        if minutes < 60 {
            return remainSec > 0 ? "\(minutes) 分 \(remainSec) 秒" : "\(minutes) 分"
        }
        let hours = minutes / 60
        let remainMin = minutes % 60
        return remainMin > 0 ? "\(hours) 小时 \(remainMin) 分" : "\(hours) 小时"
    }

    private static let fullDateTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()

    private static let compactDateTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm:ss"
        return formatter
    }()
}

struct FavoriteCapture: Codable, Identifiable, Hashable {
    let id: String
    let savedAt: Date
    let capture: Capture

    init(capture: Capture, savedAt: Date = Date()) {
        self.id = capture.fingerprint
        self.savedAt = savedAt
        self.capture = capture
    }

    var formattedSavedAt: String {
        Self.savedAtFormatter.string(from: savedAt)
    }

    private static let savedAtFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()
}

struct CaptureSessionMeta: Codable, Equatable {
    let id: UUID
    let startedAt: Date
    let endedAt: Date?
    let requestCount: Int
    let errorCount: Int
    let totalBytes: Int64
    let droppedCount: Int64

    init(_ session: CaptureSession) {
        id = session.id
        startedAt = session.startedAt
        endedAt = session.endedAt
        requestCount = session.requestCount
        errorCount = session.errorCount
        totalBytes = session.totalBytes
        droppedCount = session.droppedCount
    }

    var summary: CaptureSession {
        CaptureSession(
            id: id, startedAt: startedAt, endedAt: endedAt, captures: [],
            droppedCount: droppedCount, cachedRequestCount: requestCount,
            cachedErrorCount: errorCount, cachedTotalBytes: totalBytes, isCapturesLoaded: false
        )
    }
}

enum HistoryPersistence {
    static let maxSessions = 100
    private static let files = FileManager.default
    private static let storageDirectory = (files.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        ?? files.temporaryDirectory).appendingPathComponent("MitmCat", isDirectory: true)
    private static let sessionsDirectory = storageDirectory.appendingPathComponent("sessions", isDirectory: true)
    private static let indexURL = storageDirectory.appendingPathComponent("sessions_index.json")
    private static let legacyURL = storageDirectory.appendingPathComponent("sessions.json")
    private static let favoritesURL = storageDirectory.appendingPathComponent("favorites.json")

    // 同步兼容入口与后台 actor 共用同一把锁，避免索引的读改写交错。
    private static let lock = NSLock()

    @discardableResult
    private static func access<T>(_ operation: () throws -> T) -> T? {
        lock.lock()
        defer { lock.unlock() }
        do {
            return try operation()
        } catch {
            NSLog("捕获历史读写失败：%@", error.localizedDescription)
            return nil
        }
    }

    private static func sessionURL(_ id: UUID) -> URL {
        sessionsDirectory.appendingPathComponent("\(id.uuidString).json")
    }

    private static func read<T: Decodable>(_ type: T.Type, from url: URL) throws -> T? {
        guard files.fileExists(atPath: url.path) else { return nil }
        // 文件保护、磁盘故障等读取错误不能当作 JSON 损坏处理。
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            return try decoder.decode(type, from: data)
        } catch {
            var stamp = Int64(Date().timeIntervalSince1970 * 1000)
            var backup = url.appendingPathExtension("corrupted.\(stamp)")
            while files.fileExists(atPath: backup.path) {
                stamp += 1
                backup = url.appendingPathExtension("corrupted.\(stamp)")
            }
            // 备份失败时抛出错误，中止本次操作，保留原文件。
            try files.moveItem(at: url, to: backup)
            NSLog("捕获历史文件解码失败，已备份为 %@", backup.lastPathComponent)
            return nil
        }
    }

    private static func write<T: Encodable>(_ value: T, to url: URL) throws {
        try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(value).write(to: url, options: .atomic)
    }

    private static func sessionFiles() throws -> [(id: UUID, url: URL)] {
        guard files.fileExists(atPath: sessionsDirectory.path) else { return [] }
        return try files.contentsOfDirectory(at: sessionsDirectory, includingPropertiesForKeys: [.contentModificationDateKey])
            .compactMap { url in
                guard url.pathExtension == "json",
                      let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent) else { return nil }
                return (id, url)
            }
    }

    private static func readIndex() throws -> [CaptureSessionMeta] {
        if let index = try read([CaptureSessionMeta].self, from: indexURL) {
            return index
        }

        // 首次迁移或中断后重试。单个会话校验成功后才纳入新索引。
        var index: [CaptureSessionMeta] = []
        let legacy = try read([CaptureSession].self, from: legacyURL)
        if let legacy {
            for session in legacy {
                let url = sessionURL(session.id)
                try write(session.captures, to: url)
                guard try read([Capture].self, from: url) == session.captures else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                index.append(CaptureSessionMeta(session))
            }
        }

        // 只剩明细时从请求时间推断会话边界，扩展丢弃数无法从明细恢复。
        let migrated = index
        let migratedIDs = Set(migrated.map(\.id))
        for (id, url) in try sessionFiles() where !migratedIDs.contains(id) {
            guard let captures = try read([Capture].self, from: url) else { continue }
            let modified = try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate ?? Date()
            let session = CaptureSession(
                id: id, startedAt: captures.last?.startedDate ?? modified,
                endedAt: modified, captures: captures
            )
            index.append(CaptureSessionMeta(session))
        }
        index.sort { $0.startedAt > $1.startedAt }
        try write(index, to: indexURL)
        if legacy != nil {
            // 扫描所得的文件时间可能含小数秒，ISO 8601 编码会舍去这部分精度。
            guard let verified = try read([CaptureSessionMeta].self, from: indexURL),
                  verified.map(\.id) == index.map(\.id),
                  migrated.allSatisfy({ verified.contains($0) }) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let archive = legacyURL.appendingPathExtension("migrated")
            if files.fileExists(atPath: archive.path) {
                let stamp = Int64(Date().timeIntervalSince1970 * 1000)
                try files.moveItem(at: archive, to: archive.appendingPathExtension("\(stamp)"))
            }
            try files.moveItem(at: legacyURL, to: archive)
        }
        return index
    }

    static func loadSessionSummaries() -> [CaptureSession] {
        access { try readIndex().map(\.summary) } ?? []
    }

    static func loadCaptures(for sessionID: UUID) async -> [Capture] {
        await SessionPersistenceActor.shared.loadCaptures(for: sessionID)
    }

    fileprivate static func readCaptures(for sessionID: UUID) -> [Capture] {
        access { try read([Capture].self, from: sessionURL(sessionID)) ?? [] } ?? []
    }

    static func loadSessions() -> [CaptureSession] {
        access {
            try readIndex().map { meta in
                var session = meta.summary
                if let captures = try read([Capture].self, from: sessionURL(meta.id)) {
                    session.captures = captures
                    session.isCapturesLoaded = true
                }
                return session
            }
        } ?? []
    }

    static func saveSessions(_ sessions: [CaptureSession]) {
        access {
            let previous = try readIndex()
            let kept = sessions.prefix(maxSessions)
            for session in kept where session.isCapturesLoaded {
                try write(session.captures, to: sessionURL(session.id))
            }
            try replaceIndex(previous, with: kept.map(CaptureSessionMeta.init))
        }
    }

    private static func replaceIndex(_ previous: [CaptureSessionMeta], with index: [CaptureSessionMeta]) throws {
        let kept = Set(index.map(\.id))
        for meta in previous where !kept.contains(meta.id) {
            let url = sessionURL(meta.id)
            if files.fileExists(atPath: url.path) {
                try files.removeItem(at: url)
            }
        }
        try write(index, to: indexURL)
    }

    fileprivate static func saveSession(_ session: CaptureSession) -> Bool {
        access {
            let previous = try readIndex()
            var index = previous
            if session.isCapturesLoaded {
                try write(session.captures, to: sessionURL(session.id))
            }
            let meta = CaptureSessionMeta(session)
            if let i = index.firstIndex(where: { $0.id == session.id }) {
                index[i] = meta
            } else {
                index.insert(meta, at: 0)
            }
            try replaceIndex(previous, with: Array(index.prefix(maxSessions)))
            return true
        } ?? false
    }

    fileprivate static func deleteSession(id: UUID) {
        access {
            let index = try readIndex()
            let url = sessionURL(id)
            if files.fileExists(atPath: url.path) {
                try files.removeItem(at: url)
            }
            try write(index.filter { $0.id != id }, to: indexURL)
        }
    }

    fileprivate static func clearAllSessions() {
        access {
            if files.fileExists(atPath: sessionsDirectory.path) {
                let items = try files.contentsOfDirectory(at: sessionsDirectory, includingPropertiesForKeys: nil)
                for url in items {
                    try? files.removeItem(at: url)
                }
            }
            if files.fileExists(atPath: storageDirectory.path) {
                let topItems = try files.contentsOfDirectory(at: storageDirectory, includingPropertiesForKeys: nil)
                for url in topItems {
                    let name = url.lastPathComponent
                    if name == "sessions.json"
                        || name.hasPrefix("sessions.json.migrated")
                        || name.hasPrefix("sessions.json.corrupted")
                        || name.hasPrefix("sessions_index.json.corrupted")
                    {
                        try? files.removeItem(at: url)
                    }
                }
            }
            try write([CaptureSessionMeta](), to: indexURL)
        }
    }

    static func loadFavorites() -> [FavoriteCapture] {
        access { try read([FavoriteCapture].self, from: favoritesURL) ?? [] } ?? []
    }

    static func saveFavorites(_ favorites: [FavoriteCapture]) {
        access {
            // 即使调用方未先加载，也要在覆盖前保留损坏的收藏文件。
            _ = try read([FavoriteCapture].self, from: favoritesURL)
            try write(favorites, to: favoritesURL)
        }
    }
}

actor SessionPersistenceActor {
    static let shared = SessionPersistenceActor()

    private struct Pending {
        let session: CaptureSession
        let firstChange: ContinuousClock.Instant
        let timer: Task<Void, Never>
    }

    private var pending: [UUID: Pending] = [:]

    func loadSessionSummaries() -> [CaptureSession] {
        HistoryPersistence.loadSessionSummaries()
    }

    func loadCaptures(for id: UUID) -> [Capture] {
        if let session = pending[id]?.session, session.isCapturesLoaded {
            return session.captures
        }
        return HistoryPersistence.readCaptures(for: id)
    }

    func saveFavorites(_ favorites: [FavoriteCapture]) {
        HistoryPersistence.saveFavorites(favorites)
    }

    func scheduleSave(_ session: CaptureSession) {
        let id = session.id
        let now = ContinuousClock().now
        let first = pending[id]?.firstChange ?? now
        pending[id]?.timer.cancel()
        let deadline = min(now.advanced(by: .seconds(2)), first.advanced(by: .seconds(10)))
        let timer = Task { [weak self] in
            do {
                try await Task.sleep(until: deadline, clock: .continuous)
            } catch {
                return
            }
            await self?.timerFired(id: id)
        }
        pending[id] = Pending(session: session, firstChange: first, timer: timer)
        if now >= deadline {
            flush(id: id)
        }
    }

    private func timerFired(id: UUID) {
        guard !Task.isCancelled else { return }
        flush(id: id)
    }

    private func flush(id: UUID) {
        guard let change = pending.removeValue(forKey: id) else { return }
        change.timer.cancel()
        if !HistoryPersistence.saveSession(change.session) {
            // 磁盘暂时不可用时保留最新快照，供下次修改或立即刷盘重试。
            pending[id] = change
        }
    }

    func flushNow() {
        for id in Array(pending.keys) {
            flush(id: id)
        }
    }

    func deleteSession(id: UUID) {
        pending.removeValue(forKey: id)?.timer.cancel()
        HistoryPersistence.deleteSession(id: id)
    }

    func clearAllSessions() {
        for change in pending.values {
            change.timer.cancel()
        }
        pending.removeAll()
        HistoryPersistence.clearAllSessions()
    }
}
