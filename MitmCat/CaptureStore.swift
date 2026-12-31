import Combine
import Foundation
import NetworkExtension
import UIKit

@MainActor
final class CaptureStore: ObservableObject {
    let tunnel = TunnelManager()

    @Published private(set) var captures: [Capture] = [] {
        didSet {
            filteredCache = nil
            countsCache = nil
            totalsCache = nil
        }
    }
    @Published private(set) var sessions: [CaptureSession] = []
    @Published private(set) var favorites: [FavoriteCapture] = []
    @Published private(set) var activeSessionID: UUID?
    @Published private(set) var activeSessionDroppedCount: Int64 = 0

    @Published var searchText: String = "" {
        didSet { if searchText != oldValue { filteredCache = nil } }
    }
    @Published var selectedFilter: CaptureFilter = .all {
        didSet { if selectedFilter != oldValue { filteredCache = nil } }
    }
    @Published var excludedCategories: Set<CaptureResourceCategory> = [] {
        didSet {
            if excludedCategories != oldValue {
                filteredCache = nil
                countsCache = nil
            }
        }
    }
    @Published private(set) var isStartingVPN: Bool = false
    @Published private(set) var proxyLog: String = ""
    @Published private(set) var isLoadingLog: Bool = false

    private var refreshTimer: Timer?
    private var cancellables: Set<AnyCancellable> = []
    private var shouldStartFreshSession = false
    private var disconnectRequested = false
    private var needsRemoteClear = false
    private var clearingRemote = false
    private var syncEpoch: Int64 = 0
    private var lastSyncedID: Int64 = 0
    private var storedBodyBytes = 0
    private var sessionGeneration: Int = 0
    private var refreshingGeneration: Int?
    private var displayedSessionID: UUID?
    private var historyLoad: Task<Void, Never>?
    private var persistenceTail: Task<Void, Never>?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var filteredCache: [Capture]?
    private var countsCache: [CaptureFilter: Int]?
    private var totalsCache: (errors: Int, bytes: Int64)?
    private var favoriteIDs: Set<String> = []

    init() {
        favorites = HistoryPersistence.loadFavorites()
        favoriteIDs = Set(favorites.map(\.id))
        // 首次迁移或索引重建可能涉及所有正文，也放在后台执行。
        historyLoad = Task { [weak self] in
            let summaries = await SessionPersistenceActor.shared.loadSessionSummaries()
            guard let self, !Task.isCancelled else { return }
            self.sessions = summaries
            self.historyLoad = nil
        }
        persistenceTail = historyLoad

        tunnel.objectWillChange
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)

        tunnel.$status
            .removeDuplicates()
            .sink { [weak self] status in
                self?.handleStatusChange(status)
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)
            .sink { [weak self] _ in self?.flushInBackground() }
            .store(in: &cancellables)

        startTimer()
    }

    deinit {
        refreshTimer?.invalidate()
    }

    var isEffectivelyConnected: Bool {
        tunnel.status == .connected
    }

    var currentFilterCriteria: CaptureFilterCriteria {
        CaptureFilterCriteria(
            quickFilter: selectedFilter,
            searchText: searchText,
            excludedCategories: excludedCategories
        )
    }

    var activeExclusionSummary: String? {
        CaptureFilterCriteria.exclusionSummary(for: excludedCategories)
    }

    var filteredCaptures: [Capture] {
        if let filteredCache { return filteredCache }
        let result = currentFilterCriteria.filter(captures)
        filteredCache = result
        return result
    }

    private var totals: (errors: Int, bytes: Int64) {
        if let totalsCache { return totalsCache }
        var result = (errors: 0, bytes: Int64(0))
        for capture in captures {
            if capture.hasError { result.errors += 1 }
            result.bytes += capture.reqSize + capture.respSize
        }
        totalsCache = result
        return result
    }

    var errorCount: Int { totals.errors }
    var totalBytes: Int64 { totals.bytes }

    var isFiltered: Bool {
        currentFilterCriteria.hasActiveFilters
    }

    func count(for filter: CaptureFilter) -> Int {
        if let countsCache { return countsCache[filter, default: 0] }
        // 与原列表一致，快捷筛选计数只受资源排除项影响。
        var counts: [CaptureFilter: Int] = [:]
        let filters = CaptureFilter.allCases
        for capture in captures {
            if !excludedCategories.isEmpty && excludedCategories.contains(capture.resourceCategory) { continue }
            for item in filters where item.matches(capture) {
                counts[item, default: 0] += 1
            }
        }
        countsCache = counts
        return counts[filter, default: 0]
    }

    func toggleExcludedCategory(_ category: CaptureResourceCategory) {
        Haptics.selection()
        if excludedCategories.contains(category) {
            excludedCategories.remove(category)
        } else {
            excludedCategories.insert(category)
        }
    }

    func applyExclusionPreset(_ preset: ResourceExclusionPreset) {
        Haptics.selection()
        excludedCategories = preset.excludedCategories
    }

    func resetFilters() {
        selectedFilter = .all
        searchText = ""
        excludedCategories = []
    }

    func loadCaptures(for sessionID: UUID) async -> [Capture] {
        let generation = sessionGeneration
        if let historyLoad { await historyLoad.value }
        guard generation == sessionGeneration, !Task.isCancelled,
              let session = sessions.first(where: { $0.id == sessionID }) else { return [] }
        if session.isCapturesLoaded { return session.captures }
        // 刚结束的会话可能已经切换为摘要，但最终快照还在等待提交。
        await persistenceTail?.value
        guard generation == sessionGeneration, !Task.isCancelled else { return [] }
        let loaded = await HistoryPersistence.loadCaptures(for: sessionID)
        guard generation == sessionGeneration, !Task.isCancelled,
              let current = sessions.first(where: { $0.id == sessionID }) else { return [] }
        if current.isCapturesLoaded { return current.captures }
        guard !loaded.isEmpty || session.requestCount == 0 else { return [] }
        return loaded
    }

    func makeCurrentSessionExportContext() -> HARExportContext? {
        guard !captures.isEmpty else { return nil }
        let activeSession = displayedSessionID.flatMap { id in sessions.first { $0.id == id } }
        let startedAt = activeSession?.startedAt ?? captures.last?.startedDate ?? Date()
        return HARExportContext(
            title: "当前会话",
            sessionStartedAt: startedAt,
            allCaptures: captures,
            baseFilterCriteria: currentFilterCriteria,
            droppedInExtensionCount: activeSessionDroppedCount
        )
    }

    func makeExportContext(
        for sessionID: UUID,
        filterCriteria: CaptureFilterCriteria = CaptureFilterCriteria()
    ) async -> HARExportContext? {
        let generation = sessionGeneration
        let loaded = await loadCaptures(for: sessionID)
        guard generation == sessionGeneration, !Task.isCancelled, !loaded.isEmpty,
              let session = sessions.first(where: { $0.id == sessionID }) else { return nil }
        return HARExportContext(
            title: session.formattedCompactDateTime,
            sessionStartedAt: session.startedAt,
            allCaptures: loaded,
            baseFilterCriteria: filterCriteria,
            droppedInExtensionCount: session.droppedCount
        )
    }

    // 独立 Task 进入 actor 的顺序没有保证。串联提交，删除、清空和刷盘都排在此前的快照之后。
    @discardableResult
    private func enqueuePersistence(
        _ operation: @escaping @Sendable (SessionPersistenceActor) async -> Void
    ) -> Task<Void, Never> {
        let previous = persistenceTail
        let task = Task {
            await previous?.value
            await operation(.shared)
        }
        persistenceTail = task
        return task
    }

    func flushPendingPersistence() {
        enqueuePersistence { await $0.flushNow() }
    }

    private func flushInBackground() {
        endBackgroundTask()
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "保存捕获会话") { [weak self] in
            self?.endBackgroundTask()
        }
        let identifier = backgroundTask
        let work = enqueuePersistence { await $0.flushNow() }
        Task {
            await work.value
            if backgroundTask == identifier { endBackgroundTask() }
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    // MARK: - VPN Control

    func setVPNEnabled(_ enabled: Bool) {
        let currentlyActive = isEffectivelyConnected || tunnel.isConnectedOrConnecting
        guard enabled != currentlyActive else { return }
        Haptics.impact(.medium)
        if !enabled {
            shouldStartFreshSession = false
            disconnectRequested = true
            finalizeActiveSession()
            tunnel.disconnect()
            return
        }
        sessionGeneration &+= 1
        disconnectRequested = false
        shouldStartFreshSession = true
        isStartingVPN = true
        Task { @MainActor in
            await tunnel.connect()
            isStartingVPN = false
            if tunnel.lastError != nil { shouldStartFreshSession = false }
        }
    }

    private func handleStatusChange(_ status: NEVPNStatus) {
        switch status {
        case .connected:
            disconnectRequested = false
            if shouldStartFreshSession {
                finalizeActiveSession()
                resetDisplayedSession()
                needsRemoteClear = true
            } else if activeSessionID == nil {
                resetDisplayedSession()
            }
            let generation = sessionGeneration
            Task {
                guard generation == sessionGeneration else { return }
                await refreshCaptures()
            }
        case .disconnecting, .disconnected, .invalid:
            needsRemoteClear = false
            finalizeActiveSession()
        default:
            break
        }
    }

    // MARK: - Captures & Sessions

    private func canRefresh(_ generation: Int) -> Bool {
        generation == sessionGeneration && !Task.isCancelled && !disconnectRequested
            && tunnel.status == .connected && UIApplication.shared.applicationState != .background
    }

    // 清空未确认前禁止拉取旧数据。若两个通道都失败，下一轮刷新先重试清空。
    private func clearRemoteIfNeeded(generation: Int) async -> Bool {
        guard canRefresh(generation), !clearingRemote else { return false }
        guard needsRemoteClear else { return true }
        clearingRemote = true
        defer { clearingRemote = false }
        let reply = await tunnel.sendMessage("__clear_captures__")
        guard generation == sessionGeneration, reply == Data("ok".utf8) else { return false }
        needsRemoteClear = false
        return true
    }

    func refreshCaptures() async {
        var generation = sessionGeneration
        guard canRefresh(generation), refreshingGeneration != generation, !clearingRemote else { return }
        refreshingGeneration = generation
        defer {
            if refreshingGeneration == generation { refreshingGeneration = nil }
        }

        if let historyLoad { await historyLoad.value }
        guard canRefresh(generation), await clearRemoteIfNeeded(generation: generation),
              canRefresh(generation) else { return }
        if shouldStartFreshSession {
            shouldStartFreshSession = false
            beginSession(startedAt: Date())
        }

        for _ in 0..<20 {
            guard canRefresh(generation),
                  let page = await tunnel.fetchCapturesPage(epoch: syncEpoch, afterID: lastSyncedID),
                  canRefresh(generation) else { return }

            if page.epoch != syncEpoch {
                if syncEpoch != 0 {
                    // 扩展重启后 ID 会从头分配，保留上一轮记录并分开两个会话。
                    finalizeActiveSession()
                    resetDisplayedSession()
                    generation = sessionGeneration
                    refreshingGeneration = generation
                }
                syncEpoch = page.epoch
                lastSyncedID = 0
            }

            let cursor = lastSyncedID
            var offset = 0
            while offset < page.items.count {
                guard canRefresh(generation) else { return }
                let start = offset
                let afterID = lastSyncedID
                let batch = await Task.detached(priority: .userInitiated) {
                    // 扩展按完成入库的顺序递增分配 ID，游标也能挡住重复页与页内重复项。
                    var fresh: [Capture] = []
                    var bytes = 0
                    var end = start
                    // 传输上限只约束压缩后的大小，分批合并以限制解码峰值。
                    while end < page.items.count && bytes < 8 * 1024 * 1024 {
                        let capture = page.items[end]
                        end += 1
                        guard capture.id > (fresh.last?.id ?? afterID) else { continue }
                        let decoded = CaptureBodyDecoder.decodeIfNeeded(capture)
                        bytes += decoded.storedBodyByteCount
                        fresh.append(decoded)
                    }
                    return (items: fresh, bytes: bytes, end: end)
                }.value
                guard canRefresh(generation) else { return }
                offset = batch.end
                guard let newest = batch.items.last else { continue }
                if activeSessionDroppedCount != page.dropped { activeSessionDroppedCount = page.dropped }
                if activeSessionID == nil {
                    beginSession(startedAt: batch.items.first?.startedDate ?? Date())
                }
                mergeCaptures(batch.items, bodyBytes: batch.bytes)
                lastSyncedID = newest.id
                syncCapturesToActiveSession()
            }
            if activeSessionDroppedCount != page.dropped {
                activeSessionDroppedCount = page.dropped
                syncCapturesToActiveSession()
            }
            lastSyncedID = max(lastSyncedID, page.nextAfter)
            guard page.hasMore, lastSyncedID > cursor else { break }
        }
    }

    private func mergeCaptures(_ fresh: [Capture], bodyBytes: Int) {
        var merged = Array(fresh.reversed()) + captures
        let bodyBudget = 96 * 1024 * 1024
        storedBodyBytes += bodyBytes
        // 严格 4 级优先级，每级都从最旧的请求开始回收：
        // 1) 媒体/二进制/字体  2) CSS/JS 静态资源  3) >= 64 KiB 大正文  4) 其余小正文（最后才动）。
        enum EvictionTier {
            case mediaBinary, staticAsset, largeBody, remaining
            func matches(_ capture: Capture) -> Bool {
                switch self {
                case .mediaBinary:
                    switch capture.resourceCategory {
                    case .image, .media, .font, .binary: return true
                    default: return false
                    }
                case .staticAsset:
                    switch capture.resourceCategory {
                    case .stylesheet, .script: return true
                    default: return false
                    }
                case .largeBody:
                    return capture.storedBodyByteCount >= 64 * 1024
                case .remaining:
                    return true
                }
            }
        }
        tierLoop: for tier in [EvictionTier.mediaBinary, .staticAsset, .largeBody, .remaining] {
            guard storedBodyBytes > bodyBudget else { break }
            for index in merged.indices.reversed() {
                let size = merged[index].storedBodyByteCount
                guard size > 0, tier.matches(merged[index]) else { continue }
                merged[index] = merged[index].evictingBodies()
                storedBodyBytes -= size
                if storedBodyBytes <= bodyBudget { break tierLoop }
            }
        }
        if merged.count > 5_000 {
            for item in merged[5_000...] { storedBodyBytes -= item.storedBodyByteCount }
            merged.removeSubrange(5_000...)
        }
        captures = merged
    }

    private func beginSession(startedAt: Date) {
        let session = CaptureSession(
            id: UUID(), startedAt: startedAt, captures: [], droppedCount: activeSessionDroppedCount
        )
        activeSessionID = session.id
        displayedSessionID = session.id
        sessions.insert(session, at: 0)
    }

    private func syncCapturesToActiveSession() {
        guard let id = activeSessionID, let index = sessions.firstIndex(where: { $0.id == id }) else { return }
        var session = sessions[index]
        session.captures = captures
        session.droppedCount = activeSessionDroppedCount
        sessions[index] = session
        guard !captures.isEmpty else { return }
        // 空连接不挤占历史名额。磁盘上的旧会话由新快照写入时一并淘汰。
        if sessions.count > HistoryPersistence.maxSessions {
            sessions.removeSubrange(HistoryPersistence.maxSessions...)
        }
        enqueuePersistence { [session] in await $0.scheduleSave(session) }
    }

    private func finalizeActiveSession() {
        sessionGeneration &+= 1
        syncEpoch = 0
        lastSyncedID = 0
        guard let id = activeSessionID else { return }
        activeSessionID = nil
        guard let index = sessions.firstIndex(where: { $0.id == id }) else { return }
        if sessions[index].captures.isEmpty {
            sessions.remove(at: index)
            displayedSessionID = nil
            enqueuePersistence { await $0.deleteSession(id: id) }
        } else {
            sessions[index].endedAt = Date()
            let session = sessions[index]
            enqueuePersistence { await $0.scheduleSave(session) }
        }
        flushPendingPersistence()
    }

    private func resetDisplayedSession() {
        if let id = displayedSessionID, let index = sessions.firstIndex(where: { $0.id == id }) {
            sessions[index] = CaptureSessionMeta(sessions[index]).summary
        }
        displayedSessionID = nil
        activeSessionID = nil
        activeSessionDroppedCount = 0
        syncEpoch = 0
        lastSyncedID = 0
        storedBodyBytes = 0
        captures = []
    }

    func deleteSession(_ session: CaptureSession) async {
        guard let index = sessions.firstIndex(where: { $0.id == session.id }) else { return }
        Haptics.impact(.light)
        sessionGeneration &+= 1
        sessions.remove(at: index)
        let deletion = enqueuePersistence { await $0.deleteSession(id: session.id) }
        if session.id == displayedSessionID {
            resetDisplayedSession()
            needsRemoteClear = tunnel.isConnectedOrConnecting
            _ = await clearRemoteIfNeeded(generation: sessionGeneration)
        }
        await deletion.value
    }

    func deleteSessions(at offsets: IndexSet) {
        let targets = offsets.compactMap { index -> CaptureSession? in
            guard sessions.indices.contains(index) else { return nil }
            return sessions[index]
        }
        Task {
            for target in targets {
                await deleteSession(target)
            }
        }
    }

    func clearAllSessions() async {
        Haptics.impact(.light)
        sessionGeneration &+= 1
        historyLoad?.cancel()
        historyLoad = nil
        sessions = []
        resetDisplayedSession()
        let clearing = enqueuePersistence { await $0.clearAllSessions() }
        needsRemoteClear = tunnel.isConnectedOrConnecting
        _ = await clearRemoteIfNeeded(generation: sessionGeneration)
        await clearing.value
    }

    // MARK: - Favorites

    private func persistFavorites() {
        let snapshot = favorites
        enqueuePersistence { await $0.saveFavorites(snapshot) }
    }

    func isFavorite(_ capture: Capture) -> Bool {
        favoriteIDs.contains(capture.fingerprint)
    }

    @discardableResult
    func toggleFavorite(_ capture: Capture) -> Bool {
        let key = capture.fingerprint
        Haptics.selection()
        if favoriteIDs.contains(key) {
            favoriteIDs.remove(key)
            favorites.removeAll { $0.id == key }
            persistFavorites()
            return false
        } else {
            favoriteIDs.insert(key)
            let entry = FavoriteCapture(capture: capture, savedAt: Date())
            favorites.insert(entry, at: 0)
            persistFavorites()
            return true
        }
    }

    func removeFavorite(_ favorite: FavoriteCapture) {
        Haptics.impact(.light)
        favoriteIDs.remove(favorite.id)
        favorites.removeAll { $0.id == favorite.id }
        persistFavorites()
    }

    func removeFavorites(at offsets: IndexSet) {
        Haptics.impact(.light)
        let removedIDs = offsets.compactMap { index -> String? in
            guard favorites.indices.contains(index) else { return nil }
            return favorites[index].id
        }
        for id in removedIDs {
            favoriteIDs.remove(id)
        }
        for index in offsets.reversed() where favorites.indices.contains(index) {
            favorites.remove(at: index)
        }
        persistFavorites()
    }

    func clearAllFavorites() {
        Haptics.impact(.light)
        favoriteIDs.removeAll()
        favorites = []
        persistFavorites()
    }

    // MARK: - Proxy Logs

    var combinedLogText: String {
        var sections: [String] = []
        let appBundleID = Bundle.main.bundleIdentifier ?? "未知"
        let header = [
            "应用: \(appBundleID)",
            "扩展: \(TunnelManager.providerBundleIdentifier)",
            "状态: \(tunnel.statusText)",
            "通道: \(tunnel.activeTransportDescription)",
        ].joined(separator: "\n")
        sections.append("=== 诊断信息 ===\n\(header)")

        if !tunnel.diagnosticLogs.isEmpty {
            sections.append("=== 隧道事件 ===\n\(tunnel.diagnosticLogs.joined(separator: "\n"))")
        }

        let trimmedProxy = proxyLog.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedProxy.isEmpty {
            sections.append("=== 代理日志 ===\n\(trimmedProxy)")
        } else if tunnel.status == .connected {
            sections.append("=== 代理日志 ===\n(暂无代理日志)")
        }
        return sections.joined(separator: "\n\n")
    }

    func fetchProxyLog() async {
        guard tunnel.status == .connected else { return }
        isLoadingLog = true
        defer { isLoadingLog = false }
        if let data = await tunnel.sendMessage("__log__") {
            proxyLog = String(decoding: data, as: UTF8.self)
        }
    }

    func clearProxyLog() async {
        Haptics.impact(.light)
        tunnel.clearDiagnostics()
        if tunnel.status == .connected {
            _ = await tunnel.sendMessage("__clear_log__")
        }
        proxyLog = ""
    }

    private func startTimer() {
        refreshTimer?.invalidate()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.refreshCaptures()
            }
        }
    }
}

enum Haptics {
    static func impact(_ style: UIImpactFeedbackGenerator.FeedbackStyle = .light) {
        let generator = UIImpactFeedbackGenerator(style: style)
        generator.impactOccurred()
    }

    static func selection() {
        let generator = UISelectionFeedbackGenerator()
        generator.selectionChanged()
    }

    static func success() {
        let generator = UINotificationFeedbackGenerator()
        generator.notificationOccurred(.success)
    }
}
