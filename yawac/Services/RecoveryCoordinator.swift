import Foundation
import Observation
import SwiftData

/// The lifetime of one linked client. A phone request can wake the primary
/// device, so every history, resend and media-retry producer shares this owner.
@MainActor @Observable
final class RecoveryCoordinator {
    private let client: WAClient
    private let container: ModelContainer?
    private let backfillKey: String
    private let lastSweepKey: String
    private let flushPendingWrites: () async -> Void
    private(set) var historyBackfillCompleted: Bool
    @ObservationIgnored private var stopped = false
    @ObservationIgnored private var initialTask: Task<Void, Never>?
    @ObservationIgnored private var sweepTask: Task<Void, Never>?
    @ObservationIgnored private var recentChats: Set<String> = []
    @ObservationIgnored private var mediaRetries: Set<String> = []
    @ObservationIgnored private var automaticRefreshes: Set<String> = []

    init(client: WAClient, container: ModelContainer? = nil,
         preference: (String) -> String = { $0 },
         flushPendingWrites: @escaping () async -> Void = {}) {
        self.client = client
        self.container = container
        self.flushPendingWrites = flushPendingWrites
        backfillKey = preference("historyBackfillCompleted")
        lastSweepKey = preference("yawac.lastGapSweepAt")
        historyBackfillCompleted = UserDefaults.standard.bool(forKey: backfillKey)
    }

    private enum Request: Equatable, Sendable {
        case full
        case recent(String)
        case older(HistoryAnchor, count: Int)
        case media(chat: String, sender: String, id: String, fromMe: Bool, ref: String)
        case resend(chat: String, sender: String, id: String)

        func perform(using client: WAClient) throws {
            switch self {
            case .full:
                try client.requestFullHistorySync(durationDays: 3650)
            case .recent(let chat):
                try client.requestRecentHistory(chatJID: chat, count: 50)
            case .older(let anchor, let count):
                try client.requestOlderHistory(chatJID: anchor.jid, oldestMsgID: anchor.msgID,
                    oldestSenderJID: anchor.senderJID, oldestFromMe: anchor.fromMe,
                    oldestTimestampSec: anchor.tsUnix, count: count)
            case .media(let chat, let sender, let id, let fromMe, let ref):
                try client.requestMediaRetry(chatJID: chat, senderJID: sender, msgID: id, fromMe: fromMe, refJSON: ref)
            case .resend(let chat, let sender, let id):
                try client.requestMessageResend(chatJID: chat, senderJID: sender, msgID: id)
            }
        }
    }

    @ObservationIgnored private var active: (request: Request, task: Task<Void, Error>)?

    /// Serialize only the synchronous bridge calls. Waiting for the phone's
    /// asynchronous response must leave the bridge available to other chats.
    private func send(_ request: Request) async throws {
        while let active {
            try Task.checkCancellation()
            guard !stopped else { throw CancellationError() }
            let result = await active.task.result
            if active.request == request {
                try Task.checkCancellation()
                return try result.get()
            }
        }
        try Task.checkCancellation()
        guard !stopped else { throw CancellationError() }
        let task = Task { [client] in
            defer { active = nil }
            try await Task.detached(priority: .utility) { try request.perform(using: client) }.value
        }
        active = (request, task)
        try await task.value
    }

    func stop() async {
        stopped = true
        initialTask?.cancel()
        sweepTask?.cancel()
        cancelFullHistorySync(reason: "Session ended")
        await initialTask?.value
        await sweepTask?.value
        await waitForFullHistorySync()
        _ = await active?.task.result
    }

    func connected() {
        guard !stopped else { return }
        if !historyBackfillCompleted {
            guard initialTask == nil, !fullSync.inFlight else { return }
            initialTask = Task {
                defer { initialTask = nil }
                await requestHistoryBackfillIfNeeded()
            }
        } else if sweepTask == nil, let url = container?.configurations.first?.url {
            sweepTask = Task {
                defer { if !Task.isCancelled { sweepTask = nil } }
                await sweepMissingQuotes(at: url)
            }
        }
    }

    func disconnected() {
        sweepTask?.cancel()
        sweepTask = nil
    }

    func requestHistoryBackfillIfNeeded() async {
        guard !historyBackfillCompleted, !fullSync.inFlight else { return }
        do { try await send(.full) }
        catch is CancellationError {}
        catch { NSLog("[yawac/backfill] history request failed: %@", error.localizedDescription) }
    }

    func requestRecentHistoryIfNeeded(for chatJID: String, emptyChat: Bool = false) async {
        guard !stopped, historyBackfillCompleted || emptyChat else { return }
        let jid = JIDNormalize.canonical(chatJID, client: client)
        guard !jid.isEmpty, recentChats.insert(jid).inserted else { return }
        do { try await send(.recent(jid)) }
        catch {
            recentChats.remove(jid)
            if !(error is CancellationError) {
                NSLog("[yawac/catchup] recent-history failed: %@", error.localizedDescription)
            }
        }
    }

    private func checkSession(_ reader: ConversationHistoryReader) throws {
        try Task.checkCancellation()
        guard !stopped, reader.client === client, reader.container === container else { throw CancellationError() }
    }

    enum Purpose {
        case olderPage
        case pollRefresh
        case expiredMedia(String)
        case manualMedia(String)
    }

    func requestHistory(_ purpose: Purpose, for reader: ConversationHistoryReader) async throws -> Bool {
        try checkSession(reader)
        let position: ConversationHistoryReader.Anchor
        let automatic: Bool
        let delay: Duration
        switch purpose {
        case .olderPage: (position, automatic, delay) = (.oldest, false, .seconds(5))
        case .pollRefresh: (position, automatic, delay) = (.newest, true, .seconds(5))
        case .expiredMedia(let id): (position, automatic, delay) = (.message(id), true, .seconds(10))
        case .manualMedia(let id): (position, automatic, delay) = (.message(id), false, .seconds(10))
        }
        if let anchor = try await reader.anchor(position) {
            let key = anchor.msgID
            if automatic, !automaticRefreshes.insert(key).inserted { return false }
            do {
                try await send(.older(anchor, count: 50))
            } catch {
                if automatic { automaticRefreshes.remove(key) }
                throw error
            }
        } else {
            guard case .olderPage = purpose else { return false }
            // An explicit retry can repeat an unanswered automatic request.
            try await send(.recent(reader.chatJID))
        }
        try await historySleep(delay)
        try Task.checkCancellation()
        guard !stopped else { throw CancellationError() }
        return true
    }

    private static let expiredErrorMarkers: Set<String> = [
        "plaintext sha mismatch",
        "hash of media ciphertext",
        "status code 410",
        "status code 404",
        "failed to decrypt notification",
        "message authentication failed",
        "phone retry returned no path",
    ]

    enum MediaAction { case requested, expired, none }

    func recoverMedia(id: String, reason: String, afterPhoneRetry: Bool,
                      for reader: ConversationHistoryReader) async throws -> MediaAction {
        try checkSession(reader)
        let lower = reason.lowercased()
        if afterPhoneRetry {
            return Self.expiredErrorMarkers.contains(where: lower.contains) ? .expired : .none
        }
        let triggers = ["403", "404", "410", "hash of media ciphertext", "sha mismatch"]
        guard triggers.contains(where: lower.contains), !mediaRetries.contains(id),
              let info = await reader.mediaInfo(id: id), let ref = info.ref,
              !Task.isCancelled, mediaRetries.insert(id).inserted else { return .none }
        do {
            try await send(.media(chat: reader.chatJID, sender: info.fromMe ? reader.chatJID : info.sender,
                                  id: id, fromMe: info.fromMe, ref: ref))
            return .requested
        } catch {
            // Only a cancelled wait leaves the automatic phone attempt unused.
            if error is CancellationError { mediaRetries.remove(id) }
            throw error
        }
    }

    private func sweepMissingQuotes(at url: URL) async {
        let last = UserDefaults.standard.double(forKey: lastSweepKey)
        guard Date().timeIntervalSince1970 - last > 24 * 3600 else { return }
        do { try await historySleep(.seconds(45)) } catch { return }
        guard !Task.isCancelled, !stopped else { return }
        await flushPendingWrites()
        let refs = await Task.detached {
            SQLiteDedupe.orphanQuotedRefs(at: url, sinceDays: 30)
        }.value
        guard !Task.isCancelled, !stopped else { return }
        // A disconnect during the grace period must not consume today's sweep.
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: lastSweepKey)
        for ref in refs.prefix(15) {
            let sender = ref.targetFromMe ? client.ownJID : ref.targetSenderJID
            guard !sender.isEmpty else { continue }
            do { try await send(.resend(chat: ref.chatJID, sender: sender, id: ref.targetMessageID)) }
            catch is CancellationError { return }
            catch { NSLog("[yawac/gap-sweep] request failed: %@", error.localizedDescription) }
            do { try await historySleep(.seconds(4)) } catch { return }
        }
    }

    // MARK: - Full history sync

    struct FullSyncState: Equatable {
        var inFlight = false
        var progress = 0
        var chunks = 0
        var messages = 0
        var attempted = false
        var fresh = 0
        var dupe = 0
        var completion: String?
        var failure: String?
    }

    func receivedChunk(type: String, progress: Int, messages: Int) {
        guard !stopped, ["INITIAL_BOOTSTRAP", "RECENT", "FULL", "ON_DEMAND"].contains(type) else { return }
        if messages > 0, !historyBackfillCompleted {
            historyBackfillCompleted = true
            UserDefaults.standard.set(true, forKey: backfillKey)
        }
        guard fullSync.inFlight else { return }
        // A progress of 100 can refer to just one ON_DEMAND chunk.
        fullSyncState.progress = max(fullSync.progress, progress)
        fullSyncState.chunks += 1
        fullSyncState.messages += messages
        armFullSyncTimeout()
    }

    func committed(_ outcomes: [MessageWriter.WriteOutcome]) {
        guard fullSync.inFlight, !outcomes.isEmpty else { return }
        let duplicates = outcomes.count(where: \.alreadySeen)
        fullSyncState.fresh += outcomes.count - duplicates
        fullSyncState.dupe += duplicates
    }

    private var fullSyncState: FullSyncState = .init()
    var fullSync: FullSyncState {
        var state = fullSyncState
        state.inFlight = fullSyncRun != nil
        return state
    }

    private final class HistoryRun {
        var task: Task<Void, Never>?
        var timeout: Task<Void, Never>?
        var cancellationReason = "Cancelled"
    }
    private var fullSyncRun: HistoryRun?
    // Concrete scheduler seams keep tests independent of a phone and real minutes.
    @ObservationIgnored var historySleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    @ObservationIgnored var historyTimeoutSleep: () async throws -> Void = { try await Task.sleep(for: .seconds(300)) }
    @ObservationIgnored var historyAnchorLoader: (() async throws -> [HistoryAnchor])?
    @ObservationIgnored var historyRequest: ((HistoryAnchor, Int) async throws -> Void)?
    @ObservationIgnored var fullHistoryRequest: (() async throws -> Void)?

    func startFullHistorySync() {
        guard !stopped, fullSyncRun == nil else { return }
        fullSyncState = FullSyncState(attempted: true)
        let run = HistoryRun()
        fullSyncRun = run
        armFullSyncTimeout()
        run.task = Task { [weak self] in
            guard let self else { return }
            defer {
                run.timeout?.cancel()
                if fullSyncRun === run { fullSyncRun = nil }
            }
            do {
                if let fullHistoryRequest { try await fullHistoryRequest() }
                else {
                    do { try await send(.full) }
                    catch is CancellationError { throw CancellationError() }
                    catch { fullSyncState.failure = error.localizedDescription }
                }
                try Task.checkCancellation()
                let result = try await runDeepBackfill()
                guard fullSyncRun === run else { return }
                fullSyncState.completion = result
            } catch is CancellationError {
                if fullSyncRun === run { fullSyncState.completion = run.cancellationReason }
            } catch {
                if fullSyncRun === run {
                    fullSyncState.completion = "History request failed"
                    fullSyncState.failure = error.localizedDescription
                }
            }
        }
    }

    func cancelFullHistorySync(reason: String = "Cancelled") {
        guard let run = fullSyncRun else { return }
        run.cancellationReason = reason
        run.timeout?.cancel()
        run.task?.cancel()
    }

    func waitForFullHistorySync() async { await fullSyncRun?.task?.value }

    private func runDeepBackfill() async throws -> String {
        var stableRounds: [String: Int] = [:]
        var inactiveChats: Set<String> = []
        for round in 1...30 {
            try Task.checkCancellation()
            await flushPendingWrites()
            let before = try await historyTargets()
            try Task.checkCancellation()
            let active = before.anchors.filter { !inactiveChats.contains($0.jid) }
            // Ask once per manual sync. A reply supplies an anchor for the next round.
            let empty = round == 1 ? before.empty : []
            if active.isEmpty && empty.isEmpty { return "No stored anchors available" }
            for jid in empty {
                try Task.checkCancellation()
                try await send(.recent(jid))
                try await historySleep(.milliseconds(100))
            }
            let count = active.count <= 5 ? 500 : 200
            for anchor in active {
                try Task.checkCancellation()
                if let historyRequest { try await historyRequest(anchor, count) }
                else { try await send(.older(anchor, count: count)) }
                try Task.checkCancellation()
                try await historySleep(.milliseconds(100))
            }
            // A flush cannot establish that the phone has finished responding.
            try await historySleep(.seconds(60))
            try Task.checkCancellation()
            await flushPendingWrites()
            let after = Dictionary((try await historyTargets()).anchors.map { ($0.jid, $0.tsUnix) }, uniquingKeysWith: min)
            try Task.checkCancellation()
            var deeper = empty.count(where: { after[$0] != nil })
            for anchor in active {
                if let timestamp = after[anchor.jid], timestamp < anchor.tsUnix {
                    deeper += 1
                    stableRounds[anchor.jid] = 0
                } else {
                    stableRounds[anchor.jid, default: 0] += 1
                    if stableRounds[anchor.jid, default: 0] >= 2 { inactiveChats.insert(anchor.jid) }
                }
            }
            if deeper == 0 { return "No older messages observed in the last round" }
        }
        return "Reached the 30-round limit"
    }

    private func historyTargets() async throws -> (anchors: [HistoryAnchor], empty: [String]) {
        if let historyAnchorLoader { return (try await historyAnchorLoader(), []) }
        guard let container else { return ([], []) }
        return try await ConversationHistoryReader.backfillTargets(in: container)
    }

    private func armFullSyncTimeout() {
        guard let run = fullSyncRun else { return }
        run.timeout?.cancel()
        run.timeout = Task { [weak self] in
            guard let self else { return }
            do { try await historyTimeoutSleep() } catch { return }
            guard !Task.isCancelled, fullSyncRun === run else { return }
            cancelFullHistorySync(reason: "Timed out waiting for history")
        }
    }
}
