import Foundation
import Observation
import os

private let perfLog = Logger(subsystem: "dev.vadikas.yawac.yawac",
                             category: "perf")

@Observable @MainActor
final class ConversationHistory {
    nonisolated static let initialLimit = 60
    nonisolated static let pageSize = 200
    nonisolated static let jumpWindowSize = 2500

    @ObservationIgnored weak var recovery: RecoveryCoordinator?
    private let reader: ConversationHistoryReader?
    private let writer: MessageWriter?
    private(set) var hasMoreStoredHistory = false
    private(set) var loadingOlder = false
    private(set) var olderUnavailable = false
    private(set) var initialAnchorID: String?
    @ObservationIgnored private var cursor: ConversationHistoryCursor?
    @ObservationIgnored private var initialTask: Task<Void, Never>?
    @ObservationIgnored private var pageTask: Task<Void, Never>?
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var windowTask: Task<[UIMessage]?, Never>?
    @ObservationIgnored var beforePresentation: @Sendable () async -> Void = {}

    // Only buffer the interval between starting a read and presenting its result.
    struct Changes {
        var messages: [String: UIMessage] = [:]
        var reactions: [BridgeReaction] = []
        var votes: [(id: String, voter: String, hashes: [String])] = []
    }
    @ObservationIgnored private var changes: Changes?

    init(reader: ConversationHistoryReader?, writer: MessageWriter?) {
        self.reader = reader
        self.writer = writer
    }

    func record(_ rows: [UIMessage]) {
        guard changes != nil else { return }
        for row in rows { changes?.messages[row.id] = row }
    }

    func record(_ reaction: BridgeReaction) { changes?.reactions.append(reaction) }

    func recordVote(id: String, voter: String, hashes: [String]) {
        changes?.votes.append((id, voter, hashes))
    }

    func cancel() {
        initialTask?.cancel()
        pageTask?.cancel()
        pollTask?.cancel()
        windowTask?.cancel()
        pageTask = nil
        pollTask = nil
        windowTask = nil
        changes = nil
        loadingOlder = false
    }

    func waitForLoad() async { await initialTask?.value }

    func load(present: @escaping (ConversationHistorySnapshot, Changes) -> Void,
              failed: @escaping (Error) -> Void) {
        guard let reader else { return }
        cancel()
        changes = Changes()
        initialTask = Task { [weak self, writer, beforePresentation] in
            let started = CFAbsoluteTimeGetCurrent()
            do {
                try await writer?.prepareHistory(chatJID: reader.chatJID)
            } catch {
                guard !Task.isCancelled else { return }
                self?.changes = nil
                failed(error)
                return
            }
            guard !Task.isCancelled else { return }
            let scrubMs = (CFAbsoluteTimeGetCurrent() - started) * 1000
            let snapshot = await Task.detached(priority: .userInitiated) {
                ConversationHistoryReader.buildHistorySnapshot(
                    chatJID: reader.chatJID, container: reader.container,
                    canonicalize: { JIDNormalize.canonical($0, client: reader.client) },
                    prewarmJIDs: { reader.client.prewarmJIDMappings($0) }, limit: Self.initialLimit)
            }.value
            guard !Task.isCancelled else { return }
            await beforePresentation()
            guard !Task.isCancelled, let self, let changes = self.changes else { return }
            self.changes = nil
            cursor = snapshot.olderCursor
            hasMoreStoredHistory = snapshot.hasMoreStoredHistory
            olderUnavailable = false
            initialAnchorID = snapshot.initialAnchorID
            ThumbnailCache.shared.preheat(snapshot.preheatThumbs)
            ThumbnailCache.shared.preheatVideo(snapshot.preheatVideoThumbs)
            ThumbnailCache.shared.preheatAvatar(snapshot.preheatAvatars)
            present(snapshot, changes)
            let t = snapshot.timings
            perfLog.log("loadHistory rows=\(t.rowCount, privacy: .public) scrub=\(scrubMs, format: .fixed(precision: 0), privacy: .public)ms fetch=\(t.fetchMs, format: .fixed(precision: 0), privacy: .public)ms map=\(t.mapMs, format: .fixed(precision: 0), privacy: .public)ms total=\(t.totalMs + scrubMs, format: .fixed(precision: 0), privacy: .public)ms")
        }
    }

    func window(targetID: String, before: Int, after: Int) async throws -> [UIMessage]? {
        guard let reader else { return nil }
        windowTask?.cancel()
        let task = Task.detached(priority: .userInitiated) {
            reader.window(targetID: targetID, before: before, after: after)
        }
        windowTask = task
        let rows = await task.value
        guard !task.isCancelled else { throw CancellationError() }
        windowTask = nil
        try Task.checkCancellation()
        return rows
    }

    func refreshPollTallies() {
        guard let reader, let recovery, pollTask == nil else { return }
        pollTask = Task { [weak self] in
            defer { if !Task.isCancelled { self?.pollTask = nil } }
            _ = try? await recovery.requestHistory(.pollRefresh, for: reader)
        }
    }

    /// The automatic scroll trigger only reads local pages. A user action
    /// can ask the phone once those pages are exhausted.
    func loadOlder(allowPhone: Bool, insert: @escaping ([UIMessage]) -> Bool,
                   failed: @escaping (Error) -> Void) {
        guard let reader, !loadingOlder, changes == nil else { return }
        let requestPhone = !hasMoreStoredHistory
        guard requestPhone ? allowPhone && !olderUnavailable : cursor != nil else { return }
        loadingOlder = true
        pageTask = Task { [weak self] in
            defer { if !Task.isCancelled { self?.loadingOlder = false } }
            if requestPhone {
                do {
                    guard try await self?.recovery?.requestHistory(.olderPage, for: reader) == true else { return }
                } catch {
                    if !Task.isCancelled { failed(error) }
                    return
                }
            }
            // Bound work when several pages contain only hidden or duplicate rows.
            for _ in 0..<4 {
                guard !Task.isCancelled, let cursor = self?.cursor else { break }
                let page = await Task.detached(priority: .userInitiated) {
                    ConversationHistoryReader.buildEarlierSnapshot(
                        chatJID: reader.chatJID, container: reader.container, cursor: cursor,
                        prewarmJIDs: { reader.client.prewarmJIDMappings($0) }, limit: Self.pageSize)
                }.value
                guard !Task.isCancelled, let self else { return }
                if let next = page.olderCursor { self.cursor = next }
                hasMoreStoredHistory = page.hasMoreStoredHistory
                if insert(page.messages) {
                    olderUnavailable = false
                    return
                }
                if !hasMoreStoredHistory { break }
            }
            if requestPhone, !Task.isCancelled, self?.cursor != nil { self?.olderUnavailable = true }
        }
    }
}
