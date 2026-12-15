import AppKit
import Foundation
import Observation
import SwiftData
import UniformTypeIdentifiers

/// A file the user picked but hasn't sent yet — staged in the composer so a
/// caption can be added and the set edited before sending.
struct PendingAttachment: Identifiable, Equatable {
    let id = UUID()
    let url: URL
    let kind: String   // image | video | audio | document
    var viewOnce: Bool = false
    var thumbnail: NSImage? = nil

    var canJoinAlbum: Bool { !viewOnce && (kind == "image" || kind == "video") }
}

@Observable @MainActor
final class ConversationViewModel {
    let chatJID: String
    var messages: [UIMessage] = []
    /// O(1) dedupe mirror of `messages.map(\.id)`. Maintained at every
    /// `messages.append/insert/=` site so `ingest` can short-circuit
    /// duplicates without walking the array. `@ObservationIgnored` —
    /// it's a lookup index, not visible state.
    @ObservationIgnored private var messageIDs: Set<String> = []
    var draft: String = "" {
        didSet { scheduleDraftSave() }
    }
    private(set) var peerTyping: Bool = false
    /// Auto-clear timer for `peerTyping`. WhatsApp refreshes the
    /// `composing` packet ~every 10s while the peer is actively typing;
    /// if the `paused` packet is dropped (network blip, sender app
    /// backgrounded mid-type, socket reconnect) the indicator would
    /// otherwise stick until chat-switch or relaunch.
    @ObservationIgnored private var peerTypingClearTask: Task<Void, Never>?
    /// Grace = 1.5× whatsmeow's ~10s composing refresh cadence.
    static let peerTypingTTL: Duration = .seconds(15)

    /// Apply a typing-state event from the peer. Re-arms a TTL on every
    /// `true` (so a stream of `composing` refreshes keeps the indicator
    /// alive) and clears immediately on `false`.
    func setPeerTyping(_ typing: Bool) {
        peerTypingClearTask?.cancel()
        peerTypingClearTask = nil
        peerTyping = typing
        guard typing else { return }
        peerTypingClearTask = Task { [weak self] in
            try? await Task.sleep(for: Self.peerTypingTTL)
            guard !Task.isCancelled, let self else { return }
            self.peerTyping = false
        }
    }
    var receiptStatus: [String: UIMessage.Status] = [:]
    let history: ConversationHistory
    let media: ConversationMedia
    /// Attachments staged in the composer, awaiting a caption / send.
    var pendingAttachments: [PendingAttachment] = []
    /// Locations staged in the composer alongside files / contacts. Kept
    /// in a parallel array (rather than folded into `PendingAttachment`)
    /// because the file-staging struct is URL-only — locations have no
    /// on-disk artifact.
    var pendingLocations: [LocationPayload] = []
    /// Contact cards staged in the composer alongside files / locations.
    var pendingContacts: [ContactPayload] = []
    // Per-message reactions: targetMessageID -> senderJID -> emoji.
    // Nested so removing/updating a sender's reaction is O(1).
    var reactionsBySender: [String: [String: String]] = [:]
    // Per-poll vote tally: pollMessageID -> optionHash -> Set<voterJID>.
    var pollVotes: [String: [String: Set<String>]] = [:]
    let client: WAClient
    private var context: ModelContext?
    var replyTarget: UIMessage?
    var editTarget:  UIMessage?
    /// Surfaces fire-and-forget error to the view (toast/banner). View
    /// clears after display.
    var transientError: String?

    var pendingScrollToID: String?
    var highlightedID: String?
    /// Forward selection mode. `forwardSelection` holds the chosen message ids.
    var forwardSelecting = false
    var forwardSelection: Set<String> = []

    /// Drives the PollComposerView modal sheet. Toggled by the composer's
    /// "+" menu and by Cancel / on-success inside the sheet.
    var showPollComposer: Bool = false

    /// Inbound message ids that still owe a read receipt — populated
    /// from `PersistedChat.unread` (last-N inbound rows) at history
    /// load and from `ingest` on the fly. `markVisibleAsRead` drains
    /// entries as their rows clear the 2s viewport-dwell threshold.
    var unreadInboundIDs: Set<String> = []
    private weak var session: SessionViewModel?
    var chatList: ChatListViewModel? {
        guard session?.client === client else { return nil }
        return session?.chatList
    }

    // MARK: - Sectioned timeline cache
    //
    // ConversationView used to call `timeline()` from within `ForEach`,
    // walking `messages` and building a fresh `[TimelineItem]` (with
    // per-day `dateHeader`s) on every body evaluation — O(n) per redraw.
    // The same view also computed `messageRevisionToken` by reducing
    // every UIMessage to count `starredAt != nil`, another O(n) pass.
    //
    // We now cache the sectioned array and invalidate it lazily via a
    // generation counter that is bumped only when the timeline's inputs
    // (`messages`, `localPaths`, or `starredAt`) actually change. The
    // cache-hit path is O(1) (Int compare).
    //
    // `timelineGeneration` is observable so views can react to
    // invalidations (ChatInfoView reads it as `messageRevision`); the
    // backing array + last-seen generation are
    // `@ObservationIgnored` so reading/writing the cache itself does
    // *not* trigger a view re-eval.
    @ObservationIgnored private var cachedTimeline: [TimelineItem] = []
    @ObservationIgnored private var cachedTimelineGen: Int = -1
    private(set) var timelineGeneration: Int = 0

    /// Returns the sectioned (date-headers + messages) timeline, served
    /// from cache when the generation hasn't moved. Rebuilds only when
    /// `invalidateTimeline()` has been called since the last build.
    func timeline() -> [TimelineItem] {
        if cachedTimelineGen == timelineGeneration {
            return cachedTimeline
        }
        cachedTimeline = TimelineItem.sectioned(messages)
        cachedTimelineGen = timelineGeneration
        return cachedTimeline
    }

    /// Bumps the timeline generation counter. Call after every mutation
    /// to `messages`, `localPaths`, or any per-message field that
    /// influences the displayed timeline (e.g. `starredAt`,
    /// `locallyDeleted`, `revokedAt`, `editedAt`, `pinnedAt`,
    /// `viewOnceLocked`).
    private func invalidateTimeline() {
        timelineGeneration &+= 1
    }

    // MARK: - In-chat find bar
    var messageIndex: MessageIndex?
    var findActive: Bool = false {
        didSet {
            if !findActive {
                findQuery = ""
                findHits = []
                findCurrentIdx = 0
            }
        }
    }
    var findQuery: String = "" {
        didSet { scheduleFind() }
    }
    /// Optional filter knobs applied on top of the find-bar query.
    /// Mutating any field re-runs the search (no debounce — filter
    /// changes are tap-driven not key-stroke driven).
    var findFilters: MessageIndex.SearchFilters = .init() {
        didSet { if oldValue != findFilters { scheduleFind() } }
    }
    var findHits: [MessageIndex.Hit] = []
    var findCurrentIdx: Int = 0
    var findHitIDs: Set<String> { Set(findHits.map(\.messageID)) }

    /// Sender (jid, displayName) pairs from the FTS index for this
    /// chat. Drives the in-chat Sender filter picker. The chip value is
    /// the JID so filter equality survives push-name changes; the label
    /// resolves via `session.displayName` when known, falling back to
    /// the indexed push name.
    /// Async because the backing FTS5 GROUP BY blocks its serial queue —
    /// never call the index synchronously from a view body.
    func knownSendersInChat(session: SessionViewModel) async -> [(jid: String, name: String)] {
        guard let idx = messageIndex else { return [] }
        let jid = chatJID
        let rows = await Task.detached(priority: .userInitiated) {
            idx.distinctSendersInChat(jid: jid)
        }.value
        return rows.map { row in
            let resolved = session.displayName(for: row.jid)
            let label = resolved.isEmpty ? row.name : resolved
            return (jid: row.jid, name: label)
        }
    }

    @ObservationIgnored private var findTask: Task<Void, Never>?
    private let findDebounceMs: Int = 120

    private func scheduleFind() {
        findTask?.cancel()
        let q = findQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if q.isEmpty && findFilters.isEmpty {
            findHits = []
            findCurrentIdx = 0
            return
        }
        let jid = chatJID
        guard let idx = messageIndex else { return }
        let f = findFilters
        findTask = Task { [weak self, findDebounceMs] in
            try? await Task.sleep(for: .milliseconds(findDebounceMs))
            guard let self, !Task.isCancelled else { return }
            let hits = await Task.detached(priority: .userInitiated) {
                idx.searchInChat(jid: jid, query: q, filters: f)
            }.value
            guard !Task.isCancelled else { return }
            self.findHits = hits
            self.findCurrentIdx = 0
            if let first = hits.first { self.pendingScrollToID = first.messageID }
        }
    }

    /// Synchronous test seam — bypasses the debounce.
    func runFindForTest() async {
        let q = findQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if q.isEmpty && findFilters.isEmpty {
            findHits = []; findCurrentIdx = 0; return
        }
        guard let idx = messageIndex else { return }
        let jid = chatJID
        let f = findFilters
        let hits = await Task.detached(priority: .userInitiated) {
            idx.searchInChat(jid: jid, query: q, filters: f)
        }.value
        findHits = hits
        findCurrentIdx = 0
    }

    func findNext() {
        guard !findHits.isEmpty else { return }
        findCurrentIdx = (findCurrentIdx + 1) % findHits.count
        pendingScrollToID = findHits[findCurrentIdx].messageID
    }

    func findPrev() {
        guard !findHits.isEmpty else { return }
        findCurrentIdx = (findCurrentIdx - 1 + findHits.count) % findHits.count
        pendingScrollToID = findHits[findCurrentIdx].messageID
    }

    func jumpToQuoted(id: String) async {
        if messages.count > ConversationHistory.jumpWindowSize {
            if await rewindowAround(targetID: id) { pendingScrollToID = id }
            return
        }
        if !messages.contains(where: { $0.id == id }) {
            do {
                guard let row = try await history.window(targetID: id, before: 0, after: 0)?.first else {
                    transientError = "Original not available"
                    return
                }
                if messageIDs.insert(row.id).inserted {
                    let idx = messages.firstIndex { ($0.timestamp, $0.id) > (row.timestamp, row.id) } ?? messages.count
                    messages.insert(row, at: idx)
                    invalidateTimeline()
                }
            } catch { return } // A newer jump or conversation replaced this one.
        }
        pendingScrollToID = id
    }

    /// Keep SwiftUI scroll-to work bounded for large timelines.
    func rewindowAround(targetID: String, beforeCount: Int? = nil) async -> Bool {
        let size = ConversationHistory.jumpWindowSize
        let before = min(max(0, beforeCount ?? size / 2), size - 1)
        do {
            guard let window = try await history.window(targetID: targetID, before: before, after: size - before - 1) else {
                transientError = "Original not available"
                return false
            }
            messages = window
            messageIDs = Set(window.map(\.id))
            invalidateTimeline()
            return true
        } catch { return false }
    }

    func didFinishScroll(to id: String) {
        highlightedID = id
        Task { [weak self] in
            // F36: bumped 1.2 s → 2.5 s so the user has time to spot
            // the highlight after the scroll-into-view animation
            // finishes (≈0.25 s) and the row settles. Previously the
            // highlight started fading before the user even noticed
            // anything happened.
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard let self else { return }
            if self.highlightedID == id { self.highlightedID = nil }
        }
    }

    private static func quotedKind(of m: UIMessage) -> String {
        switch m.body {
        case .text:                       return "text"
        case .media(let kind, _, _, _, _, _):   return kind
        case .poll:                       return "poll"
        case .location(_, let isLive, _): return isLive ? "location_live" : "location"
        case .contact:                    return "contact"
        case .contacts:                   return "contacts"
        case .system:                     return "system"
        }
    }

    private static func quotedSnippet(of m: UIMessage) -> String {
        func trunc(_ s: String) -> String {
            s.count > 120 ? String(s.prefix(120)) + "…" : s
        }
        switch m.body {
        case .text(let t):
            return trunc(t)
        case .media(let kind, let caption, let fileName, _, _, _):
            if let c = caption, !c.isEmpty { return trunc(c) }
            if kind == "document", let n = fileName, !n.isEmpty { return trunc(n) }
            return "[\(kind)]"
        case .poll(let q, _, _):
            return trunc(q)
        case .location(let loc, let isLive, _):
            let label = isLive ? "Live location" : "Location"
            return loc.name.isEmpty ? label : trunc("\(label): \(loc.name)")
        case .contact(let c):
            return trunc("Contact: \(c.displayName)")
        case .contacts(let cs):
            return trunc("Contacts: \(cs.count)")
        case .system:
            return ""
        }
    }

    func startReply(to msg: UIMessage) {
        editTarget = nil
        replyTarget = msg
    }

    func startEdit(_ msg: UIMessage) {
        replyTarget = nil
        editTarget = msg
    }

    /// Pulls up the most recent own text message that's still within the
    /// edit window and starts editing it. Used by the arrow-up keyboard
    /// shortcut in the composer when the draft is empty. No-op when
    /// nothing eligible is found.
    func editLastOwnMessage() {
        guard let msg = messages.reversed().first(where: { m in
            MessageLifecycle.canEdit(m)
        }) else { return }
        startEdit(msg)
    }

    func cancelCompose() {
        replyTarget = nil
        editTarget = nil
    }

    /// Whether a message can be forwarded: text always; media only if we can
    /// rebuild it (a stored media ref) or it has a caption to forward as text;
    /// poll / system / revoked / locally-deleted never.
    func canForward(_ m: UIMessage) -> Bool {
        if m.revokedAt != nil || m.locallyDeleted || m.viewOnceLocked { return false }
        switch m.body {
        case .text:
            return true
        case .media(_, let caption, _, _, _, _):
            if let c = caption, !c.isEmpty { return true }
            return m.hasMediaReference
        case .poll, .location, .contact, .contacts, .system:
            return false
        }
    }

    func beginForward(_ m: UIMessage) {
        forwardSelecting = true
        if canForward(m) { forwardSelection.insert(m.id) }
    }

    func toggleForward(_ id: String) {
        if forwardSelection.contains(id) {
            forwardSelection.remove(id)
        } else if let m = messages.first(where: { $0.id == id }), canForward(m) {
            forwardSelection.insert(id)
        }
    }

    func cancelForward() {
        forwardSelecting = false
        forwardSelection.removeAll()
    }

    /// Forward the selected messages to `chatJID` in chronological order.
    /// WhatsApp forwards carry no original author, so we embed the source
    /// sender's display name as a header line in the text / caption —
    /// otherwise a batch forwarded from several people is indistinguishable.
    /// `senderName` resolves a JID to a display name.
    func executeForward(to chatJID: String, senderName: (String) -> String) async {
        let ids = forwardSelection
        let ordered = messages.filter { ids.contains($0.id) }
        let bridge = client
        for m in ordered {
            let srcJID = m.fromMe ? bridge.ownJID : m.senderJID
            var author = senderName(srcJID)
            if author.isEmpty || author == srcJID {
                author = m.fromMe ? "You" : ""
            }
            let prefix = author.isEmpty ? "" : "\(author):\n"
            do {
                let sender = try sender(to: chatJID)
                let sent: MessageSender.Sent
                switch m.body {
                case .text(let text):
                    sent = try await sender.forwardText(prefix + text)
                case .media(let kind, let caption, let fileName, _, _, _):
                    if let ref = await media.reference(for: m.id) {
                        sent = try await sender.forwardMedia(kind: kind, ref: ref,
                            caption: prefix + (caption ?? ""), fileName: fileName)
                    } else if let caption, !caption.isEmpty {
                        sent = try await sender.forwardText(prefix + caption)
                    } else {
                        continue
                    }
                case .poll, .location, .contact, .contacts, .system:
                    continue
                }
                present(sent)
            } catch {
                let sys = UIMessage(
                    id: UUID().uuidString, chatJID: self.chatJID, senderJID: "system",
                    fromMe: false, timestamp: .now,
                    body: .system("forward failed: \(error.localizedDescription)"))
                messages.append(sys)
                messageIDs.insert(sys.id)
                invalidateTimeline()
            }
        }
        cancelForward()
    }

    init(chatJID: String, client: WAClient, context: ModelContext? = nil, session: SessionViewModel? = nil) {
        self.session = session
        let writer = session?.messageWriter
        self.chatJID = chatJID
        self.client = client
        self.context = context
        let reader = context.map { ConversationHistoryReader(chatJID: chatJID, container: $0.container, client: client) }
        history = ConversationHistory(reader: reader, writer: writer)
        media = ConversationMedia(reader: reader, cache: writer?.media)
        self.messageIndex = writer?.index
        history.recovery = session?.recovery
        media.session = session
    }

    deinit { peerTypingClearTask?.cancel() }

    func stopConversationWork() {
        history.cancel()
        media.cancel()
    }

    func loadHistory() {
        restoreDraftIfNeeded()
        history.load { [weak self] snapshot, changes in
            self?.applyHistorySnapshot(snapshot, changes: changes)
        } failed: { [weak self] error in
            self?.transientError = error.localizedDescription
        }
    }

    private func applyHistorySnapshot(_ snap: ConversationHistorySnapshot, changes: ConversationHistory.Changes) {
        if let session {
            for (jid, name) in snap.pushNames {
                session.directory.ingestPushName(jid: jid, name: name)
            }
        }
        let liveByID = Dictionary(messages.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
            .merging(changes.messages) { _, committed in committed }
        let snapIDs = Set(snap.messages.map(\.id))
        messages = (snap.messages.map { liveByID[$0.id] ?? $0 }
            + messages.filter { !snapIDs.contains($0.id) })
            .sorted { ($0.timestamp, $0.id) < ($1.timestamp, $1.id) }
        messageIDs = Set(messages.map(\.id))
        receiptStatus.merge(snap.receiptStatus) { old, new in old.sortOrder >= new.sortOrder ? old : new }
        reactionsBySender.merge(snap.reactionsBySender) { _, snapshot in snapshot }
        pollVotes.merge(snap.pollVotes) { _, snapshot in snapshot }
        // Replay against the loaded base to preserve unrelated participants.
        for reaction in changes.reactions { applyReaction(reaction) }
        for vote in changes.votes { applyPollVote(pollMessageID: vote.id, voterJID: vote.voter, optionHashes: vote.hashes) }
        unreadInboundIDs.formUnion(snap.unreadInboundIDs)
        media.apply(snap, visible: messages)
        invalidateTimeline()
    }

    func loadOlder(allowPhone: Bool) {
        history.loadOlder(allowPhone: allowPhone) { [weak self] rows in
            guard let self else { return false }
            let new = rows.filter { !self.messageIDs.contains($0.id) }
            guard !new.isEmpty else { return false }
            // A quote jump may already have inserted a row from this page.
            let overlaps = messages.first.map { first in
                new.contains { ($0.timestamp, $0.id) > (first.timestamp, first.id) }
            } ?? false
            messages.insert(contentsOf: new, at: 0)
            if overlaps { messages.sort { ($0.timestamp, $0.id) < ($1.timestamp, $1.id) } }
            messageIDs.formUnion(new.map(\.id))
            invalidateTimeline()
            return true
        } failed: { [weak self] error in
            guard let self else { return }
            let message = UIMessage(id: UUID().uuidString, chatJID: chatJID, senderJID: "system",
                                    fromMe: false, timestamp: .now,
                                    body: .system("history request failed: \(error.localizedDescription)"))
            messages.insert(message, at: 0)
            messageIDs.insert(message.id)
            invalidateTimeline()
        }
    }

    func sendDraft() async {
        let raw = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return }
        draft = ""

        let mentionsSnapshot = activeMentions
        activeMentions = []

        let allP = (groupParticipants ?? []).map(\.jid)
        let (body, mentionedJIDs) = Self.encodeMentions(
            body: raw, mentions: mentionsSnapshot, allParticipants: allP)

        let replyTo = replyTarget
        replyTarget = nil

        let quote = replyTo.map {
            BridgeMessage.Quoted(messageID: $0.id, senderJID: $0.senderJID, fromMe: $0.fromMe,
                                 kind: Self.quotedKind(of: $0), snippet: Self.quotedSnippet(of: $0))
        }
        let tempID = "local:" + UUID().uuidString
        let optimistic = UIMessage(id: tempID, chatJID: chatJID, senderJID: "me", fromMe: true,
                                   timestamp: .now, body: .text(body), quotedMessageID: quote?.messageID,
                                   quotedSenderJID: quote?.senderJID, quotedFromMe: quote?.fromMe ?? false,
                                   quotedTextSnippet: quote?.snippet, quotedKind: quote?.kind)
        messages.append(optimistic)
        messageIDs.insert(tempID)
        invalidateTimeline()
        receiptStatus[tempID] = .sent

        do {
            let sent = try await sender().text(body, mentions: mentionedJIDs, quote: quote)
            messages.removeAll { $0.id == tempID }
            messageIDs.remove(tempID)
            receiptStatus[tempID] = nil
            present(sent)
        } catch {
            // Roll back optimistic append; restore composer state.
            messages.removeAll { $0.id == tempID }
            messageIDs.remove(tempID)
            receiptStatus[tempID] = nil
            invalidateTimeline()
            replyTarget = replyTo
            draft = raw
            activeMentions = mentionsSnapshot
            transientError = "Couldn't send: \(error.localizedDescription)"
        }
    }

    func applyCommitted(_ commit: MessageWriter.Commit) {
        if commit.deletedChats[chatJID] != nil {
            history.cancel()
            messages.removeAll()
            messageIDs.removeAll()
            unreadInboundIDs.removeAll()
            receiptStatus.removeAll()
            reactionsBySender.removeAll()
            pollVotes.removeAll()
            media.reset()
            invalidateTimeline()
            return
        }
        for reaction in commit.reactions { applyReaction(reaction) }
        for vote in commit.votes where vote.chat == chatJID {
            applyPollVote(pollMessageID: vote.message, voterJID: vote.voter, optionHashes: vote.hashes)
        }
        if let delivery = commit.deliveryByChat[chatJID] {
            receiptStatus.merge(delivery) { _, committed in committed }
        }
        let rows = commit.changed.filter { $0.chatJID == chatJID }
        guard !rows.isEmpty else { return }
        let incoming = commit.received.filter { $0.canonicalChatJID == chatJID }
        history.record(rows)
        if let container = context?.container { context = ModelContext(container) }
        let incomingIDs = Set(incoming.map(\.id))
        var positions = Dictionary(messages.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        var working = messages
        for row in rows {
            if let position = positions[row.id] { working[position] = row }
            else if incomingIDs.contains(row.id) {
                positions[row.id] = working.count
                working.append(row)
                if !row.fromMe && !row.locallyDeleted && row.revokedAt == nil { unreadInboundIDs.insert(row.id) }
            }
        }
        messages = working.sorted { ($0.timestamp, $0.id) < ($1.timestamp, $1.id) }
        messageIDs = Set(messages.map(\.id))
        invalidateTimeline()
        media.apply(rows: rows, incoming: incoming, retries: commit.mediaRetries)
    }

    /// Called once a MessageRow has been in the viewport for the
    /// dwell window AND the app is frontmost. Fires the read receipt
    /// and decrements the sidebar badge.
    func markVisibleAsRead(messageID: String) {
        guard unreadInboundIDs.contains(messageID) else { return }
        guard let msg = messages.first(where: { $0.id == messageID }),
              !msg.fromMe
        else {
            unreadInboundIDs.remove(messageID)
            return
        }
        unreadInboundIDs.remove(messageID)
        sendReadReceipts(for: [(msg.id, msg.senderJID)])
        chatList?.decrementUnread(chatJID)
    }

    /// Sends read receipts for all currently-loaded inbound messages.
    /// Called once on chat open. Groups by senderJID because whatsmeow's
    /// `MarkRead` requires a single sender per call (in groups, multiple
    /// participants may have sent the unread batch).
    func markAllAsRead() {
        let inbound = messages.filter { !$0.fromMe }
        sendReadReceipts(for: inbound.map { ($0.id, $0.senderJID) })
    }

    private func sendReadReceipts(for pairs: [(id: String, senderJID: String)]) {
        guard !pairs.isEmpty else { return }
        let chat = chatJID
        let client = self.client
        // Group ids by sender so each MarkRead call has a coherent sender.
        var bySender: [String: [String]] = [:]
        for p in pairs {
            bySender[p.senderJID, default: []].append(p.id)
        }
        Task.detached(priority: .utility) {
            for (sender, ids) in bySender {
                try? client.markRead(chatJID: chat, senderJID: sender, messageIDs: ids)
            }
        }
    }
    private func sendReadReceipts(for messages: [BridgeMessage]) {
        sendReadReceipts(for: messages.map { ($0.id, $0.senderJID) })
    }

    @ObservationIgnored private var typingState = false
    @ObservationIgnored private var typingSentAt = Date.distantPast

    func setTyping(_ typing: Bool) {
        // ponytail: resend "composing" every 10s while typing; WA expires it server-side
        let now = Date()
        if typing == typingState,
           !typing || now.timeIntervalSince(typingSentAt) < 10 { return }
        typingState = typing
        typingSentAt = now
        let client = self.client
        let chatJID = self.chatJID
        Task.detached(priority: .utility) {
            try? client.sendTyping(chatJID, typing)
        }
    }

    func sendVoiceNote(_ result: VoiceRecorder.Result) async {
        do {
            present(try await sender().voiceNote(result))
        } catch {
            let sys = UIMessage(
                id: UUID().uuidString,
                chatJID: chatJID,
                senderJID: "system",
                fromMe: false,
                timestamp: .now,
                body: .system("voice note failed: \(error.localizedDescription)"))
            messages.append(sys)
            messageIDs.insert(sys.id)
            invalidateTimeline()
            try? FileManager.default.removeItem(at: result.url)
        }
    }

    /// Classifies a picked file into a send kind.
    static func attachmentKind(_ url: URL) -> String {
        let type = (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType
        guard let type else { return "document" }
        if type.conforms(to: .image) { return "image" }
        if type.conforms(to: .movie) || type.conforms(to: .video) { return "video" }
        if type.conforms(to: .audio) { return "audio" }
        return "document"
    }

    /// Stage a picked file in the composer (does NOT send). The user can add
    /// a caption, remove it, or add more before sending.
    func stageAttachment(at url: URL) {
        let att = PendingAttachment(url: url, kind: Self.attachmentKind(url))
        pendingAttachments.append(att)
        guard att.kind == "image" else { return }
        // Decode the 56pt chip preview off-main once; body must never touch disk.
        Task.detached(priority: .userInitiated) { [id = att.id] in
            let img = decodedImage(fromFile: url.path, maxPixel: 112)
            await MainActor.run { [weak self] in
                guard let self,
                      let idx = self.pendingAttachments.firstIndex(where: { $0.id == id })
                else { return }
                self.pendingAttachments[idx].thumbnail = img
            }
        }
    }

    func removePendingAttachment(_ id: PendingAttachment.ID) {
        pendingAttachments.removeAll { $0.id == id }
    }

    /// Toggle the view-once flag on a staged image/video attachment. No-op
    /// for non-media kinds (audio/document don't support view-once in WA).
    func toggleViewOnce(_ id: PendingAttachment.ID) {
        guard let idx = pendingAttachments.firstIndex(where: { $0.id == id }) else { return }
        let kind = pendingAttachments[idx].kind
        guard kind == "image" || kind == "video" else { return }
        pendingAttachments[idx].viewOnce.toggle()
    }

    /// Stage a chosen location in the composer. Appends to
    /// `pendingLocations`; rendered as a chip in the composer strip and
    /// dispatched by `sendPendingAttachments`.
    func stageLocation(_ p: LocationPayload) {
        pendingLocations.append(p)
    }

    /// Stage a chosen contact in the composer. Appends to
    /// `pendingContacts`; rendered as a chip in the composer strip and
    /// dispatched by `sendPendingAttachments`.
    func stageContact(_ p: ContactPayload) {
        pendingContacts.append(p)
    }

    /// Remove a staged location by index (composer chip's "x" button).
    func removePendingLocation(at index: Int) {
        guard pendingLocations.indices.contains(index) else { return }
        pendingLocations.remove(at: index)
    }

    /// Remove a staged contact by index (composer chip's "x" button).
    func removePendingContact(at index: Int) {
        guard pendingContacts.indices.contains(index) else { return }
        pendingContacts.remove(at: index)
    }

    /// Send all staged attachments, clearing the composer. The typed caption
    /// rides on the first file attachment only. Consecutive photos/videos
    /// share an album; view-once, audio and documents send individually.
    /// Locations and contacts dispatch after files; they don't carry
    /// captions.
    func sendPendingAttachments() async {
        let items = pendingAttachments
        let locs = pendingLocations
        let cards = pendingContacts
        guard !items.isEmpty || !locs.isEmpty || !cards.isEmpty else { return }
        let caption = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        pendingAttachments = []
        pendingLocations = []
        pendingContacts = []
        draft = ""
        var index = 0
        while index < items.count {
            let run = Array(items[index...].prefix(while: { $0.canJoinAlbum }))
            let batch = run.count >= 2 ? run : [items[index]]
            let text = index == 0 ? caption : ""
            let sent: Int
            do {
                let sender = try sender()
                if batch.count >= 2 {
                    let files = batch.map { BridgeAlbumFile(path: $0.url.path, kind: $0.kind) }
                    let album = try await sender.album(files, caption: text)
                    for item in album.items { present(item) }
                    if let error = album.error { transientError = "Couldn't finish sending album: \(error)" }
                    sent = album.items.count
                } else {
                    let item = batch[0]
                    present(try await sender.attachment(url: item.url, kind: item.kind, caption: text, viewOnce: item.viewOnce))
                    sent = 1
                }
            } catch {
                transientError = "Couldn't send attachment: \(error.localizedDescription)"
                sent = 0
            }
            index += sent
            if sent < batch.count {
                pendingAttachments.insert(contentsOf: items[index...], at: 0)
                pendingLocations.insert(contentsOf: locs, at: 0)
                pendingContacts.insert(contentsOf: cards, at: 0)
                if index == 0, !caption.isEmpty {
                    draft = draft.isEmpty ? caption : caption + "\n" + draft
                }
                return
            }
        }
        for (index, location) in locs.enumerated() {
            do {
                present(try await sender().location(location))
            } catch {
                pendingLocations.insert(contentsOf: locs[index...], at: 0)
                pendingContacts.insert(contentsOf: cards, at: 0)
                transientError = "Couldn't send location: \(error.localizedDescription)"
                return
            }
        }
        if !cards.isEmpty {
            do {
                present(try await sender().contacts(cards))
            } catch {
                pendingContacts.insert(contentsOf: cards, at: 0)
                transientError = "Couldn't send contacts: \(error.localizedDescription)"
            }
        }
    }

    private func sender(to destination: String? = nil) throws -> MessageSender {
        guard let session else { throw WAClient.WAError.bridgeFailure("The session has ended") }
        return try session.sender(to: destination ?? chatJID, from: client)
    }

    private func present(_ sent: MessageSender.Sent) {
        if let error = sent.saveError { transientError = error.localizedDescription }
        let message = sent.message
        guard JIDNormalize.same(message.chatJID, chatJID, client: client) else { return }
        // A commit or a bridge echo can already have published the real row.
        if messageIDs.insert(message.id).inserted {
            messages.append(message)
        }
        if case .media(_, _, _, let path?, _, _) = message.body {
            media.recordSent(id: message.id, path: path)
        }
        if receiptStatus[message.id] == nil { receiptStatus[message.id] = .sent }
        invalidateTimeline()
    }

    @discardableResult
    private func commit(_ operation: MessageWriter.Operation) async -> Bool {
        do {
            guard let session else { throw WAClient.WAError.bridgeFailure("The session has ended") }
            let result = try await session.commit(operation, from: client)
            if session.currentConversation !== self { applyCommitted(result) }
            return true
        } catch {
            transientError = "Couldn't save message change: \(error.localizedDescription)"
            return false
        }
    }

    func sendPoll(question: String,
                  options: [String],
                  allowMultiple: Bool) async {
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        let opts = options
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !q.isEmpty, opts.count >= 2, opts.count <= 12 else { return }

        let selectable = allowMultiple ? 0 : 1
        do {
            present(try await sender().poll(question: q, options: opts, selectable: selectable))
        } catch {
            transientError =
                "Couldn't create poll: \(error.localizedDescription)"
        }
    }

    func saveEdit(_ newBody: String) async {
        guard let m = editTarget else { return }
        let trimmed = newBody.trimmingCharacters(in: .whitespacesAndNewlines)
        let current: String = {
            if case .text(let t) = m.body { return t }
            return ""
        }()
        guard !trimmed.isEmpty, trimmed != current else {
            cancelCompose()
            return
        }
        let mentionsSnapshot = activeMentions
        activeMentions = []
        let allP = (groupParticipants ?? []).map(\.jid)
        let (body, mentionedJIDs) = Self.encodeMentions(
            body: trimmed, mentions: mentionsSnapshot, allParticipants: allP)
        do {
            try await sender().edit(id: m.id, body: body, mentions: mentionedJIDs)
            applyLocalEdit(messageID: m.id, newText: body, at: Date())
            editTarget = nil
        } catch {
            activeMentions = mentionsSnapshot
            transientError = "Edit not accepted: \(error.localizedDescription)"
        }
    }

    func deleteForEveryone(_ msg: UIMessage) async {
        do {
            let client = self.client
            let chatJID = self.chatJID
            _ = try await Task.detached(priority: .userInitiated) {
                try client.revokeMessage(
                    chatJID, msg.id, msg.senderJID, msg.fromMe)
            }.value
            applyLocalRevoke(messageID: msg.id, by: msg.senderJID, at: Date())
        } catch {
            transientError = "Couldn't delete for everyone: \(error.localizedDescription)"
        }
    }

    func deleteForMe(_ msg: UIMessage) {
        if let idx = messages.firstIndex(where: { $0.id == msg.id }) {
            messages[idx].locallyDeleted = true
            invalidateTimeline()
        }
        Task { await commit(.mutation(.localDelete(id: msg.id, chatJID: chatJID))) }
    }

    private func applyLocalEdit(messageID: String, newText: String, at: Date) {
        Task { await commit(.mutation(.edit(id: messageID, chatJID: chatJID, newText: newText, at: at))) }
    }

    private func applyLocalRevoke(messageID: String, by jid: String, at: Date) {
        Task { await commit(.mutation(.revoke(id: messageID, chatJID: chatJID, by: jid, at: at))) }
    }

    /// Emoji aggregated for a message (one per unique sender, latest emoji wins).
    func reactions(for messageID: String) -> [String] {
        Array((reactionsBySender[messageID] ?? [:]).values)
    }

    /// Senders grouped by emoji for a message — chips use this to surface
    /// who reacted with what on hover/popover.
    func reactors(for messageID: String) -> [String: [String]] {
        Dictionary(grouping: reactionsBySender[messageID] ?? [:], by: \.value)
            .mapValues { $0.map(\.key) }
    }

    /// Per-option vote counts for a given poll, keyed by option hash.
    func voteCounts(for pollMessageID: String) -> [String: Int] {
        (pollVotes[pollMessageID] ?? [:]).mapValues(\.count)
    }

    /// Per-option voter JIDs (sorted) for a given poll, keyed by option
    /// hash. The Swift side renders these via `mentionResolver` so the
    /// list shows display names rather than raw JIDs.
    func voters(for pollMessageID: String) -> [String: [String]] {
        (pollVotes[pollMessageID] ?? [:]).mapValues { $0.sorted() }
    }

    /// Option hashes the current user has selected (used to highlight the
    /// radio/checkbox in the poll UI). Matches against the account's own
    /// JID — the phone's echo of our own vote comes back with that JID
    /// (not "me"), and historical hydrated votes are keyed the same way.
    func mySelections(for pollMessageID: String) -> Set<String> {
        guard let byHash = pollVotes[pollMessageID] else { return [] }
        let me = client.ownJID
        guard !me.isEmpty else { return [] }
        var out: Set<String> = []
        for (hash, voters) in byHash where voters.contains(me) {
            out.insert(hash)
        }
        return out
    }

    func applyPollVote(pollMessageID: String, voterJID: String, optionHashes: [String]) {
        history.recordVote(id: pollMessageID, voter: voterJID, hashes: optionHashes)
        var byHash = pollVotes[pollMessageID] ?? [:]
        // A new vote from this voter replaces any prior selections — matches
        // WhatsApp semantics for both single- and multi-select polls.
        for hash in byHash.keys {
            byHash[hash]?.remove(voterJID)
            if byHash[hash]?.isEmpty == true {
                byHash.removeValue(forKey: hash)
            }
        }
        for hash in optionHashes {
            var set = byHash[hash] ?? []
            set.insert(voterJID)
            byHash[hash] = set
        }
        if byHash.isEmpty {
            pollVotes.removeValue(forKey: pollMessageID)
        } else {
            pollVotes[pollMessageID] = byHash
        }
    }

    /// Cast a vote on the poll with the given message ID. `hashes` is the
    /// list of option hashes the user picked; `options` is the full option
    /// list from the original poll so the bridge can map hashes → names.
    func castVote(messageID: String,
                  hashes: [String],
                  options: [BridgePollOption],
                  pollSenderJID: String,
                  pollFromMe: Bool) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await sender().vote(id: messageID, sender: pollSenderJID, fromMe: pollFromMe,
                                        hashes: hashes, options: options)
                let me = self.client.ownJID
                if !me.isEmpty {
                    _ = await commit(.vote(chat: chatJID, message: messageID, voter: me,
                                           hashes: hashes, at: .now))
                }
            } catch {
                let sys = UIMessage(
                    id: UUID().uuidString,
                    chatJID: self.chatJID,
                    senderJID: "system",
                    fromMe: false,
                    timestamp: .now,
                    body: .system("vote failed: \(error.localizedDescription)"))
                self.messages.append(sys)
                self.messageIDs.insert(sys.id)
                self.invalidateTimeline()
            }
        }
    }

    /// Post or clear our reaction on a target message. emoji="" clears it.
    /// Tallies optimistically under voter id "me" — matches castVote.


    func sendReaction(messageID: String,
                      targetSenderJID: String,
                      targetFromMe: Bool,
                      emoji: String) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await sender().react(id: messageID, sender: targetSenderJID, fromMe: targetFromMe, emoji: emoji)
                let rx = BridgeReaction(
                    chatJID: self.chatJID,
                    targetMessageID: messageID,
                    targetFromMe: targetFromMe,
                    senderJID: "me",
                    emoji: emoji,
                    timestamp: Int64(Date().timeIntervalSince1970))
                _ = await self.commit(.reaction(rx))
            } catch {
                let sys = UIMessage(
                    id: UUID().uuidString,
                    chatJID: self.chatJID,
                    senderJID: "system",
                    fromMe: false,
                    timestamp: .now,
                    body: .system("reaction failed: \(error.localizedDescription)"))
                self.messages.append(sys)
                self.messageIDs.insert(sys.id)
                self.invalidateTimeline()
            }
        }
    }

    /// The current user's reaction on a message, if any. Used by MessageRow
    /// to highlight the active emoji in the quick-pick menu.
    func myReaction(for messageID: String) -> String? {
        reactionsBySender[messageID]?["me"]
    }

    /// Toggle the starred state on a message. Sends an appstate patch
    /// to WhatsApp (which fans out to the user's other devices) and
    /// mutates the row optimistically — peer-device echoes arrive as
    /// `messageStarred` events and converge on the same row via
    /// the shared writer.
    func starMessage(_ msg: UIMessage, starred: Bool) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let client = self.client
                let chatJID = self.chatJID
                try await Task.detached(priority: .userInitiated) {
                    try client.starMessage(
                        chatJID: chatJID,
                        targetMsgID: msg.id,
                        targetSenderJID: msg.senderJID,
                        targetFromMe: msg.fromMe,
                        starred: starred)
                }.value
                let when = Date()
                self.applyLocalStar(messageID: msg.id,
                                    starredAt: starred ? when : nil)
            } catch {
                let sys = UIMessage(
                    id: UUID().uuidString,
                    chatJID: self.chatJID,
                    senderJID: "system",
                    fromMe: false,
                    timestamp: .now,
                    body: .system("star failed: \(error.localizedDescription)"))
                self.messages.append(sys)
                self.messageIDs.insert(sys.id)
                self.invalidateTimeline()
            }
        }
    }

    private func applyLocalStar(messageID: String, starredAt: Date?) {
        Task { await commit(.mutation(.star(id: messageID, chatJID: chatJID,
                                           starred: starredAt != nil, at: starredAt ?? .now))) }
    }

    /// Report consumption only after the writer commits the permanent lock.
    @MainActor
    func revealViewOnce(messageID: String) {
        Task { await commit(.mutation(.viewOnce(id: messageID))) }
    }

    /// The newest currently-pinned message in this chat, or nil. The
    /// banner above the conversation shows this row's snippet and
    /// jumps to it on tap. WhatsApp allows multiple pinned messages;
    /// we surface the most recent and rely on the message list /
    /// info pane for the rest.
    var pinnedBannerMessage: UIMessage? {
        messages.filter { $0.pinnedAt != nil
                       && $0.revokedAt == nil
                       && !$0.locallyDeleted }
            .max { ($0.pinnedAt ?? .distantPast) < ($1.pinnedAt ?? .distantPast) }
    }

    /// Toggle in-chat pin. Sends a PinInChatMessage stanza — every
    /// participant receives it as a regular message event and the
    /// shared writer persists it, which converges
    /// with our optimistic mutation here.
    func pinMessage(_ msg: UIMessage, pinned: Bool) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let client = self.client
                let chatJID = self.chatJID
                _ = try await Task.detached(priority: .userInitiated) {
                    try client.pinMessageInChat(
                        chatJID: chatJID,
                        targetMsgID: msg.id,
                        targetSenderJID: msg.senderJID,
                        targetFromMe: msg.fromMe,
                        pinned: pinned)
                }.value
                let when = Date()
                self.applyLocalMessagePin(messageID: msg.id,
                                          pinnedAt: pinned ? when : nil)
            } catch {
                let sys = UIMessage(
                    id: UUID().uuidString,
                    chatJID: self.chatJID,
                    senderJID: "system",
                    fromMe: false,
                    timestamp: .now,
                    body: .system("pin failed: \(error.localizedDescription)"))
                self.messages.append(sys)
                self.messageIDs.insert(sys.id)
                self.invalidateTimeline()
            }
        }
    }

    private func applyLocalMessagePin(messageID: String, pinnedAt: Date?) {
        Task { await commit(.mutation(.messagePin(id: messageID, chatJID: chatJID,
                                                 pinned: pinnedAt != nil, at: pinnedAt ?? .now))) }
    }

    func applyReaction(_ r: BridgeReaction) {
        guard JIDNormalize.canonical(r.chatJID, client: client) == chatJID else { return }
        history.record(r)
        var byMsg = reactionsBySender[r.targetMessageID] ?? [:]
        if r.emoji.isEmpty {
            byMsg.removeValue(forKey: r.senderJID)
        } else {
            byMsg[r.senderJID] = r.emoji
        }
        if byMsg.isEmpty {
            reactionsBySender.removeValue(forKey: r.targetMessageID)
        } else {
            reactionsBySender[r.targetMessageID] = byMsg
        }
        // F54: reactions extend a message bubble's content (reaction strip
        // below the bubble) but don't change `messages.count`, so the
        // ConversationView's `.onChange(of: vm.messages.count)` auto-scroll
        // hook never fires. Bumping the timeline generation lets the view
        // observe a single "content might have moved" signal and reapply
        // the scroll-to-bottom-if-atBottom logic.
        invalidateTimeline()
    }

    // MARK: - Draft persistence

    @ObservationIgnored private var draftSaveTask: Task<Void, Never>?

    /// Debounced PersistedChat.draft write triggered by every `draft`
    /// mutation. Coalesces rapid typing into a single SwiftData save
    /// after the user pauses for 500 ms. Send / saveEdit set `draft = ""`,
    /// which lands here too and persists `nil` (cleared).
    private func scheduleDraftSave() {
        draftSaveTask?.cancel()
        let snapshot = draft
        draftSaveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard let self, !Task.isCancelled else { return }
            self.persistDraft(snapshot)
        }
    }

    private func persistDraft(_ text: String) {
        guard let context else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let value: String? = trimmed.isEmpty ? nil : text
        let jid = chatJID
        let descriptor = FetchDescriptor<PersistedChat>(
            predicate: #Predicate { $0.jid == jid })
        guard let row = try? context.fetch(descriptor).first,
              row.draft != value else { return }
        row.draft = value
        try? context.save()
    }

    /// Called from loadHistory once the chat opens. Pulls the persisted
    /// draft into `vm.draft` so the composer fills in immediately.
    /// Idempotent — re-entry during refreshes is harmless.
    func restoreDraftIfNeeded() {
        guard draft.isEmpty, let context else { return }
        let jid = chatJID
        let descriptor = FetchDescriptor<PersistedChat>(
            predicate: #Predicate { $0.jid == jid })
        if let row = try? context.fetch(descriptor).first,
           let saved = row.draft, !saved.isEmpty {
            draft = saved
        }
    }

    // MARK: - Mentions

    nonisolated struct ActiveMention: Equatable {
        let displayName: String
        let jid: String   // MentionPickerViewModel.everyoneSentinelJID for @everyone
    }

    /// Live picker state shared with ComposerView.
    var picker = MentionPickerViewModel()

    /// Captures every successful pick during the current draft session;
    /// cleared on a successful send / edit.
    var activeMentions: [ActiveMention] = []

    /// Cached group participants for this chat. Lazily fetched on first
    /// composer `@` keystroke. nil = not yet fetched; [] = fetched empty
    /// or non-group.
    var groupParticipants: [BridgeParticipantModel]?

    /// Pure helper — testable without spinning up a CVM. Walks `mentions`
    /// in order, swapping each `@<displayName>` in `body` for `@<phone>`
    /// (or expanding `@everyone` to every participant) and returning a
    /// de-duplicated `mentionedJIDs` list.
    nonisolated static func encodeMentions(
        body: String,
        mentions: [ActiveMention],
        allParticipants: [String]
    ) -> (String, [String]) {
        var out = body
        var jids: [String] = []
        for m in mentions {
            let needle = "@\(m.displayName)"
            if m.jid == MentionPickerViewModel.everyoneSentinelJID {
                if out.contains(needle) {
                    jids.append(contentsOf: allParticipants)
                }
            } else {
                let replacement = "@" + Self.phoneDigits(jid: m.jid)
                if let r = out.range(of: needle) {
                    out.replaceSubrange(r, with: replacement)
                    jids.append(m.jid)
                }
            }
        }
        var seen = Set<String>()
        let deduped = jids.filter { seen.insert($0).inserted }
        return (out, deduped)
    }

    /// Substring before the first `@` of a JID — the phone or LID number
    /// WhatsApp wants in the body text. Returns the full string if `@`
    /// not present (defensive).
    nonisolated private static func phoneDigits(jid: String) -> String {
        guard let at = jid.firstIndex(of: "@") else { return jid }
        return String(jid[..<at])
    }

    /// Lazily fetches group participants for this chat. No-op for 1:1
    /// chats. Caller awaits before opening the mention picker; UI shows
    /// a "Loading…" row in the strip while in-flight.
    func loadGroupParticipantsIfNeeded() async {
        if groupParticipants != nil { return }
        guard chatJID.hasSuffix("@g.us") else {
            groupParticipants = []
            return
        }
        do {
            // Detached: the IQ blocks (whatsmeow retries with a 750ms
            // sleep when the socket isn't ready) — on MainActor this
            // beachballed group chat switches.
            let jid = chatJID
            let client = self.client
            let info = try await Task.detached(priority: .userInitiated) {
                try client.getGroupInfo(jid: jid)
            }.value
            self.groupParticipants = info.participants
            // Side-effect: keep chat-list's groupDescription in sync
            // with the freshly-fetched group topic.
            if !info.topic.isEmpty {
                chatList?.applyLocalGroupInfo(chatJID: chatJID,
                                              name: nil,
                                              description: info.topic)
            }
        } catch {
            self.groupParticipants = []
        }
    }
}
