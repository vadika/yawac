import AppKit
import Foundation
import Observation
import SwiftData

@Observable @MainActor
final class ChatListViewModel {
    var chats: [Chat] = []
    var totalUnread: Int {
        let now = Date()
        return chats.reduce(0) { total, chat in
            (chat.mutedUntil ?? .distantPast) > now ? total : total + chat.unread
        }
    }

    /// True while the cold-start bootstrap (`runBootstrap`) is in flight.
    /// Observable so the sidebar can show a `ProgressView` and any
    /// auto-selection (e.g. `lastSelectedChatJID` restore) can wait until
    /// `chats` is populated. Flips to `false` once the background snapshot
    /// has been committed on MainActor.
    private(set) var bootstrapping: Bool = true
    private let client: WAClient?
    private let context: ModelContext?
    private let directory: ContactDirectory
    private let joinRequests: JoinRequestStore
    private let notificationAccount: () -> String?
    private let onDelete: ((String) -> Void)?

    init(client: WAClient?, context: ModelContext? = nil, bootstrap: Bool = true,
         directory: ContactDirectory? = nil, joinRequests: JoinRequestStore? = nil,
         notificationAccount: @escaping () -> String? = { nil }, onDelete: ((String) -> Void)? = nil) {
        self.directory = directory ?? ContactDirectory(client: client)
        self.joinRequests = joinRequests ?? JoinRequestStore()
        self.notificationAccount = notificationAccount
        self.onDelete = onDelete
        self.client = client
        self.context = context
        // F5: defer the SwiftData fetch + raw SQLite scan that
        // `loadChats` performs to a background Task so the cold-start
        // MainActor is not blocked before the first sidebar paint. The
        // sidebar renders a ProgressView while `bootstrapping == true`.
        if bootstrap {
            Task { [weak self] in await self?.runBootstrap() }
        }
    }

    /// Coalesce sidebar sorts and saves across committed message batches.
    @ObservationIgnored private var dirtyChatJIDs: Set<String> = []
    @ObservationIgnored private var pendingFlush: Task<Void, Never>?

    private func markChatDirty(_ jid: String) {
        dirtyChatJIDs.insert(jid)
        if pendingFlush != nil { return }
        pendingFlush = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
            self?.flushDirtyChats()
        }
    }

    func flushDirtyChats() {
        pendingFlush?.cancel()
        pendingFlush = nil
        guard !dirtyChatJIDs.isEmpty else { return }
        sortChats()
        var updates: [String: Chat] = [:]
        for chat in chats where dirtyChatJIDs.contains(chat.jid) { updates[chat.jid] = chat }
        dirtyChatJIDs.removeAll(keepingCapacity: true)
        upsertPersisted(updates, includePreviews: true)
    }

    // MARK: - Delete tombstones

    /// Persistent map of deleted-chat JID → deletion time (unix seconds).
    /// A deleted *chat* is still a *contact* in the address book and its
    /// history may be re-delivered by a later history sync, so without this
    /// `mergeContacts`/`ingest` would re-add it. A tombstoned chat resurfaces
    /// only when a message *newer than the deletion* arrives (matching
    /// WhatsApp) or when the user explicitly starts the chat again.
    private var tombstoneKey: String {
        let url = context?.container.configurations.first?.url
        if url == nil || url == AppPaths.messageStoreURL { return "yawac.deletedChats" }
        return "yawac.deletedChats.\(url!.path)"
    }
    // One sidebar owns the account's deletion markers. Reading defaults per
    // contact or message would deserialize the entire map during every lookup.
    @ObservationIgnored private lazy var deletedChats =
        UserDefaults.standard.dictionary(forKey: tombstoneKey) as? [String: Double] ?? [:]

    private func tombstone(_ jid: String, at timestamp: TimeInterval) {
        deletedChats[jid] = timestamp
        UserDefaults.standard.set(deletedChats, forKey: tombstoneKey)
    }

    private func untombstone(_ jid: String) {
        guard deletedChats.removeValue(forKey: jid) != nil else { return }
        UserDefaults.standard.set(deletedChats, forKey: tombstoneKey)
    }

    private func isTombstoned(_ jid: String) -> Bool { deletedChats[jid] != nil }
    /// True when a message at `timestamp` (unix seconds) should keep the chat
    /// suppressed (it's an old replay of a deleted conversation).
    private func suppressedByTombstone(_ jid: String, messageTS: Int64) -> Bool {
        guard let deletedAt = deletedChats[jid] else { return false }
        return Double(messageTS) <= deletedAt
    }

    // MARK: - F5: cold-start bootstrap (off MainActor)

    /// Cached sidebar values read after storage preparation.
    private struct ChatListBootstrap: Sendable { let chats: [Chat] }

    /// Read summaries off-main; message and identifier repairs belong to storage.
    nonisolated private static func buildBootstrap(
        container: ModelContainer,
        tombstones: Set<String>
    ) -> ChatListBootstrap {
        let context = ModelContext(container)
        let descriptor = FetchDescriptor<PersistedChat>(
            sortBy: [SortDescriptor(\.lastTimestamp, order: .reverse)])
        guard let rows = try? context.fetch(descriptor) else {
            return ChatListBootstrap(chats: [])
        }

        let keepers = Dictionary(rows.map { ($0.jid, $0) }, uniquingKeysWith: { first, _ in first })

        // Derive a fresh per-chat (lastTimestamp, lastMessageText) from
        // raw SQLite — going through SwiftData materialises every row
        // and freezes main on chats with thousands of messages.
        // `latestMessagePerChat` opens its own read-only connection,
        // safe to call off MainActor.
        var latestByChat: [String: (ts: Date, text: String)] = [:]
        for row in SQLiteDedupe.latestMessagePerChat(at: container.configurations.first!.url) {
            // SwiftData stores Date as Apple-epoch seconds; convert.
            let date = Date(timeIntervalSinceReferenceDate: row.timestampAppleEpoch)
            // Mirror previewText(for:) for deletions — otherwise the raw text
            // of a revoked / locally-deleted message resurfaces on every
            // launch, overriding the correctly-tombstoned PersistedChat row.
            let preview: String
            if row.revoked {
                preview = "🚫 message deleted"
            } else if row.locallyDeleted {
                preview = "🚫 you deleted this"
            } else if let t = row.text, !t.isEmpty {
                preview = t
            } else {
                switch row.kind {
                case "image":    preview = "📷 Photo"
                case "video":    preview = "🎥 Video"
                case "audio":    preview = "🎤 Audio"
                case "document": preview = "📄 Document"
                case "sticker":  preview = "Sticker"
                case "location": preview = "📍 Location"
                case "poll":     preview = "📊 Poll"
                default:         preview = "[\(row.kind)]"
                }
            }
            latestByChat[row.chatJID] = (date, preview)
        }

        // Mention resolution is deferred to the MainActor apply phase
        // (`ContactDirectory` is MainActor-isolated). The raw preview
        // is carried as-is in `Chat.lastMessage` here and resolved in
        // place before the snapshot is committed.
        let messageBearing = SQLiteDedupe.chatJIDsWithAnyMessage(at: container.configurations.first!.url)
        let chats: [Chat] = keepers.values
            .map { row -> Chat in
                let derived = latestByChat[row.jid]
                // F122/F123: derived (latest previewable message row) is
                // authoritative for preview AND sort position — the
                // PersistedChat cache can hold system-message text and a
                // system-bumped lastTimestamp from before the preview
                // gates. A chat whose rows are all system/protocol
                // (derived nil but message-bearing) sinks to the bottom:
                // only real messages float a chat.
                let systemRowsOnly = derived == nil && messageBearing.contains(row.jid)
                let ts = derived?.ts.timeIntervalSince1970
                    ?? (systemRowsOnly ? 0 : row.lastTimestamp.timeIntervalSince1970)
                let rawPreview = derived?.text
                    ?? (systemRowsOnly ? "" : row.lastMessageText ?? "")
                return Chat(
                    jid: row.jid, name: row.name,
                    lastMessage: rawPreview,
                    lastTimestamp: Int64(ts.isFinite ? ts : 0),
                    unread: row.unread,
                    bellEnabled: row.bellEnabled,
                    folderIDs: row.folderIDs,
                    isCommunityParent: row.isCommunityParent,
                    communityParentJID: row.communityParentJID,
                    isDefaultSubGroup: row.isDefaultSubGroup,
                    pinnedAt: row.pinnedAt,
                    archivedAt: row.archivedAt,
                    mutedUntil: row.mutedUntil,
                    groupDescription: row.groupDescription,
                    ephemeralExpirationSeconds: row.ephemeralExpirationSeconds,
                    ephemeralUpdatedAt: row.ephemeralUpdatedAt)
            }
            .filter { !tombstones.contains($0.jid) }
            .sorted(by: Self.chatOrder)

        return ChatListBootstrap(
            chats: chats)
    }

    /// Build off-main, resolve names, and publish the cached sidebar.
    func runBootstrap() async {
        guard let container = context?.container else {
            bootstrapping = false
            return
        }
        // Snapshot inputs MainActor-side so the detached Task sees
        // value-typed sendables only.
        let tombstones = Set(deletedChats.keys)
        let snap = await Task.detached(priority: .userInitiated) {
            ChatListViewModel.buildBootstrap(
                container: container,
                tombstones: tombstones)
        }.value

        let resolved: [Chat] = snap.chats.map { c in
            var c = c
            c.lastMessage = resolveMentionsText(c.lastMessage) { [directory] jid in
                directory.displayName(for: jid)
            }
            return c
        }

        // Race guard: messages that ingested while the bootstrap was
        // building (history-sync, offline-queue drain) added rows to
        // `self.chats` first. Merge by jid — bootstrap wins for chats
        // not yet seen post-init; ingest-created rows survive.
        if self.chats.isEmpty {
            self.chats = resolved
        } else {
            let bootstrapByJID = Dictionary(resolved.map { ($0.jid, $0) },
                                            uniquingKeysWith: { first, _ in first })
            let existingJIDs = Set(self.chats.map { $0.jid })
            let newcomers = resolved.filter { !existingJIDs.contains($0.jid) }
            // For chats that exist both pre- and post-bootstrap (rare:
            // the row was created by an in-flight ingest), keep the
            // ingest version — it's newer.
            self.chats = self.chats + newcomers
            // Carry through pinned/archived/muted/group metadata for any
            // matching ingest-side row that lacked it (ingest creates
            // bare rows).
            for i in self.chats.indices {
                if let bootstrap = bootstrapByJID[self.chats[i].jid],
                   self.chats[i].lastTimestamp < bootstrap.lastTimestamp {
                    // Bootstrap strictly newer than the ingest-created row
                    // → adopt it. At equality the ingest version wins:
                    // ingest arrived after the bootstrap fetch, so it's
                    // the more recent state in wall-clock terms even if
                    // its `lastTimestamp` matches the bootstrap's.
                    self.chats[i] = bootstrap
                }
            }
            self.chats.sort(by: Self.chatOrder)
        }
        bootstrapping = false

    }

    /// Total ordering for the sidebar. Pinned chats float to the
    /// top (newest pin first), unpinned fall back to recency.
    nonisolated private static func chatOrder(_ a: Chat, _ b: Chat) -> Bool {
        switch (a.pinnedAt, b.pinnedAt) {
        case let (l?, r?): return l > r
        case (_?, nil):    return true
        case (nil, _?):    return false
        case (nil, nil):
            if a.lastTimestamp != b.lastTimestamp {
                return a.lastTimestamp > b.lastTimestamp
            }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
    }

    func accepts(_ message: BridgeMessage) -> Bool {
        // F35: drop protocol-only carriers, but allow synthetic
        // kind="system" rows with a body text through (the bridge now
        // emits these for encryption-key changes + disappearing-timer
        // changes so the user sees what's happening in the chat).
        if message.kind == "protocol" { return false }
        if message.kind == "system",
           (message.text ?? "").isEmpty { return false }
        let chatJID = JIDNormalize.canonical(message.chatJID, client: client)

        return !suppressedByTombstone(chatJID, messageTS: message.timestamp)
    }

    func applyCommittedMessages(_ outcomes: [MessageWriter.WriteOutcome], previews: [MessageWriter.ChatPreview]) {
        if !deletedChats.isEmpty {
            for outcome in outcomes { untombstone(outcome.canonicalChatJID) }
        }
        var working = chats
        var positions = Dictionary(working.enumerated().map { ($1.jid, $0) }, uniquingKeysWith: { first, _ in first })
        for outcome in outcomes {
            applyChatRowUpdate(chats: &working, idxByJID: &positions, outcome: outcome)
        }
        for preview in previews {
            guard let i = positions[preview.jid] else { continue }
            working[i].lastMessage = resolveMentionsText(preview.text) { [directory] jid in
                directory.displayName(for: jid)
            }
            working[i].lastTimestamp = preview.timestamp
            markChatDirty(preview.jid)
        }
        chats = working
    }

    /// MainActor commit step after the background writer persists a
    /// batch. Updates the in-memory `chats` array (preview / unread /
    /// push-name resolve / broadcast resolve) and fires the inbound
    /// notification. Iterating in batch order means the last message
    /// for a given chat wins on preview / lastTimestamp, matching the
    /// pre-F3 per-event behavior.
    /// F37: takes a shadow `chats` array + a jid → index cache so the
    /// per-outcome loop in `ingest`'s flush can apply 1000+ updates
    /// off the published `self.chats` and publish the shadow back
    /// once. Eliminates both the O(#chats) `firstIndex(where:)` per
    /// outcome AND the 1000+ @Observable publishes that re-rendered
    /// the sidebar mid-history-sync.
    private func applyChatRowUpdate(chats: inout [Chat],
                                    idxByJID: inout [String: Int],
                                    outcome: MessageWriter.WriteOutcome) {
        let message = outcome.message
        guard message.kind != "system", message.kind != "protocol" else { return }
        let chatJID = outcome.canonicalChatJID
        let alreadySeen = outcome.alreadySeen || outcome.deleted
        let preview = resolveMentionsText(outcome.preview) { [directory] jid in
            directory.displayName(for: jid)
        }
        let now = message.timestamp
        if let idx = idxByJID[chatJID] {
            var c = chats[idx]
            let advancesTip = now >= c.lastTimestamp
            if advancesTip {
                c.lastMessage = preview
                c.lastTimestamp = now
            }
            // F31: only bump unread for messages that advance the chat
            // tip (genuine new arrival). Backfill replays from F30
            // multi-round HistorySync ingest are older than the current
            // tip and would otherwise inflate unread by every historical
            // message pulled — observed counts in the thousands after a
            // single full-sync run even though the user had read those
            // messages on the phone weeks ago.
            if !alreadySeen, !message.fromMe, advancesTip { c.unread += 1 }
            let looksLikePhonePlaceholder: Bool = {
                guard c.name.hasPrefix("+") else { return c.name == c.jid }
                return c.name.dropFirst().allSatisfy(\.isNumber)
            }()
            if !message.fromMe,
               let push = message.senderPushName, !push.isEmpty,
               looksLikePhonePlaceholder,
               !chatJID.hasSuffix("@broadcast") {
                c.name = push
            }
            if chatJID.hasSuffix("@broadcast") {
                c.name = directory.displayName(for: chatJID)
            }
            chats[idx] = c
        } else {
            let initialName = chatJID.hasSuffix("@broadcast") ? directory.displayName(for: chatJID) : chatJID
            // F31: brand-new chat row. Only mark unread=1 if the
            // message is fresh (within ~5 min of now). Otherwise it's a
            // backfill replay from F30 deep sync — don't inflate.
            let nowSeconds = Int64(Date().timeIntervalSince1970)
            let isFresh = (nowSeconds - now) < 300
            let unread = (!alreadySeen && !message.fromMe && isFresh) ? 1 : 0
            let c = Chat(
                jid: chatJID,
                name: initialName,
                lastMessage: preview,
                lastTimestamp: now,
                unread: unread)
            chats.append(applyingPendingTimer(c))
            // F37: memoize the new row in the per-flush cache.
            idxByJID[chatJID] = chats.count - 1
        }
        markChatDirty(chatJID)

        if !AppPaths.isRunningTests, !alreadySeen, !message.fromMe, !NSApp.isActive, !preview.isEmpty {
            let title = chats.first(where: { $0.jid == chatJID })?.name ?? chatJID
            // Group chats: surface sender name as subtitle so recipients can
            // tell who said what without opening the chat. 1:1 chats: title
            // already names the sender — skip subtitle.
            let subtitle: String? = {
                guard chatJID.hasSuffix("@g.us") else { return nil }
                let s = directory.displayName(for: message.senderJID)
                if !s.isEmpty {
                    return s
                }
                if let push = message.senderPushName, !push.isEmpty {
                    return push
                }
                return nil
            }()
            if isMutedForNotification(chatJID: chatJID, message: message) {
                // Suppressed by mute (unless mention pierces).
            } else {
                // F73-F74: per-chat bell gate. Default to true when the
                // row hasn't been resolved yet so we don't accidentally
                // silence chats during cold-start.
                let bell = chats.first(where: { $0.jid == chatJID })?.bellEnabled ?? true
                NotificationService.notify(
                    accountID: notificationAccount(),
                    title: title,
                    body: preview,
                    chatJID: chatJID,
                    subtitle: subtitle,
                    resolveMentions: { [directory] jid in directory.displayName(for: jid) },
                    bellEnabled: bell)
            }
        }
    }

    func markRead(_ jid: String) {
        guard let i = chats.firstIndex(where: { $0.jid == jid }) else { return }
        chats[i].unread = 0
        upsertPersisted(chats[i])
    }

    /// Decrement a chat's unread count by 1 (clamped at 0). Called by
    /// `ConversationViewModel` when a visible message satisfies the
    /// dwell threshold and gets marked read.
    func decrementUnread(_ jid: String, by n: Int = 1) {
        guard let i = chats.firstIndex(where: { $0.jid == jid }) else { return }
        chats[i].unread = max(0, chats[i].unread - n)
        upsertPersisted(chats[i])
    }

    /// Insert a placeholder chat for a JID that isn't yet known locally
    /// (typically because the user just searched for an unknown phone
    /// number and tapped the "Start chat" suggestion). Idempotent: if a
    /// row for `jid` already exists, returns its id without touching it.
    @discardableResult
    func upsertStubChat(jid: String, displayName: String) -> Chat.ID {
        if let existing = chats.first(where: { $0.jid == jid }) {
            return existing.id
        }
        // Explicit re-open of a previously deleted chat clears its tombstone.
        untombstone(jid)
        let chat = applyingPendingTimer(Chat(
            jid: jid,
            name: displayName,
            lastMessage: "",
            lastTimestamp: Int64(Date().timeIntervalSince1970),
            unread: 0))
        chats.append(chat)
        sortChats()
        upsertPersisted(chat)
        return chat.id
    }

    /// Persists every incoming reaction so the conversation view can hydrate
    /// the chip strip when it later opens (or re-opens) the chat. Live
    /// reactions arrive once via the global event stream — without this,
    /// closing/reopening a chat would drop all of them.
    func notifyReaction(_ r: BridgeReaction) {
        // Notify only when somebody reacts to OUR message (`targetFromMe`)
        // and the window isn't focused. Skip self-reactions and clears.
        guard !AppPaths.isRunningTests, !r.emoji.isEmpty,
              r.targetFromMe,
              r.senderJID != "me",
              !NSApp.isActive else { return }
        let canonChat = JIDNormalize.canonical(r.chatJID, client: client)
        let chatName = chats.first(where: { $0.jid == canonChat })?.name ?? canonChat
        let reactSubtitle: String? = {
            guard canonChat.hasSuffix("@g.us") else { return nil }
            let s = directory.displayName(for: r.senderJID)
            return s.isEmpty ? nil : s
        }()
        if isMuted(canonChat, now: Date()) {
            // Reaction notifications suppressed for muted chats.
        } else {
            // F73-F74: per-chat bell gate (see message notification above).
            let bell = chats.first(where: { $0.jid == canonChat })?.bellEnabled ?? true
            NotificationService.notify(
                accountID: notificationAccount(),
                title: chatName,
                body: "\(r.emoji) reacted to your message",
                chatJID: canonChat,
                subtitle: reactSubtitle,
                resolveMentions: { [directory] jid in directory.displayName(for: jid) },
                bellEnabled: bell)
        }
    }

    func mergeGroups(_ groups: [BridgeGroupModel]) {
        guard !groups.isEmpty else { return }
        let snapshotTime = Int64(Date().timeIntervalSince1970)
        var rows = chats
        var positions = Dictionary(uniqueKeysWithValues: rows.enumerated().map { ($1.jid, $0) })
        var updates: [String: Chat] = [:]
        for group in groups {
            let jid = JIDNormalize.canonical(group.jid, client: client)
            guard !isTombstoned(jid) else { continue }
            directory.setName(group.name, for: jid)
            let index = positions[jid] ?? rows.count
            if index == rows.count {
                rows.append(Chat(jid: jid, name: jid, lastMessage: group.topic, lastTimestamp: 0, unread: 0))
                positions[jid] = index
                pendingTimers.removeValue(forKey: jid)
            }
            var chat = rows[index]
            if chat.name == jid && !group.name.isEmpty { chat.name = group.name }
            if chat.lastTimestamp == 0 { chat.lastTimestamp = max(0, group.created) }
            chat.isCommunityParent = group.isParent
            chat.communityParentJID = group.linkedParentJID.flatMap { $0.hasSuffix("@g.us") ? $0 : nil }
            chat.isDefaultSubGroup = group.isDefaultSubGroup
            chat.joinApprovalMode = group.joinApprovalMode
            chat.amAdmin = isCurrentUserAdmin(group: group)
            chat.ephemeralExpirationSeconds = group.ephemeralExpirationSeconds
            chat.ephemeralUpdatedAt = snapshotTime
            chat.isAnnounce = group.isAnnounce
            chat.isLocked = group.isLocked
            chat.isAllMemberAdd = group.isAllMemberAdd
            rows[index] = chat
            updates[jid] = chat
        }
        guard !updates.isEmpty else { return }
        upsertPersisted(updates)
        chats = rows.sorted(by: Self.chatOrder)
    }

    func mergeJoinedGroup(_ group: BridgeGroupModel, at date: Date) {
        let jid = JIDNormalize.canonical(group.jid, client: client)
        untombstone(jid)
        mergeGroups([group])
        guard let idx = chats.firstIndex(where: { $0.jid == jid }) else { return }
        let timestamp = Int64(date.timeIntervalSince1970)
        guard timestamp > chats[idx].lastTimestamp else { return }
        chats[idx].lastTimestamp = timestamp
        upsertPersisted(chats[idx])
        sortChats()
    }

    /// Preserve history-sync conversation metadata for groups whose newest
    /// item is a non-renderable system stub (for example "added you"). The
    /// group snapshot may already have supplied its much older creation date,
    /// so advance the row whenever the history envelope is newer. A rendered
    /// message arriving afterward remains authoritative for the preview.
    func applyHistoryConversation(chatJID: String, name: String, at date: Date) {
        guard chatJID.hasSuffix("@g.us") else { return }
        guard let idx = chats.firstIndex(where: { $0.jid == chatJID }) else {
            let chat = applyingPendingTimer(Chat(
                jid: chatJID,
                name: name.isEmpty ? chatJID : name,
                lastMessage: "",
                lastTimestamp: Int64(date.timeIntervalSince1970),
                unread: 0))
            chats.append(chat)
            upsertPersisted(chat)
            sortChats()
            return
        }
        let timestamp = Int64(date.timeIntervalSince1970)
        guard timestamp > chats[idx].lastTimestamp else { return }
        if !name.isEmpty { chats[idx].name = name }
        chats[idx].lastTimestamp = timestamp
        upsertPersisted(chats[idx])
        sortChats()
    }

    /// True when the paired account participates in `group` as an admin
    /// or super-admin. Matches the inspector's gate (see
    /// `ChatInfoView.isCurrentUserAdmin`) so badge visibility and admin
    /// affordances stay in lockstep.
    private func isCurrentUserAdmin(group g: BridgeGroupModel) -> Bool {
        let rawOwn = client?.ownJID ?? ""
        guard !rawOwn.isEmpty else { return false }
        return g.participants.contains { p in
            guard p.isAdmin || p.isSuper else { return false }
            return JIDNormalize.same(p.jid, rawOwn, client: client)
        }
    }

    func mergeContacts(_ contacts: [BridgeContact]) {
        var rows = chats
        var positions = Dictionary(uniqueKeysWithValues: rows.enumerated().map { ($1.jid, $0) })
        var updates: [String: Chat] = [:]
        for contact in contacts {
            let jid = JIDNormalize.bare(contact.jid)
            directory.setName(contact.name, for: jid, isSaved: contact.fullName?.isEmpty == false)
            if let i = positions[jid] {
                guard !contact.name.isEmpty, rows[i].name != contact.name else { continue }
                rows[i].name = contact.name
                updates[jid] = rows[i]
            } else {
                guard !isTombstoned(jid) else { continue }
                let chat = applyingPendingTimer(Chat(jid: jid, name: directory.names[jid] ?? jid,
                                                     lastMessage: "", lastTimestamp: 0, unread: 0))
                positions[jid] = rows.count
                rows.append(chat)
                updates[jid] = chat
            }
        }
        guard !updates.isEmpty else { return }
        upsertPersisted(updates)
        chats = rows.sorted(by: Self.chatOrder)
    }

    private func sortChats() {
        chats.sort(by: Self.chatOrder)
    }

    private func upsertPersisted(_ chat: Chat) {
        upsertPersisted([chat.jid: chat])
    }

    private func upsertPersisted(_ updates: [String: Chat], includePreviews: Bool = false) {
        guard let context, !updates.isEmpty else { return }
        do {
            var existing: [String: PersistedChat] = [:]
            try SQLiteDedupe.forEachIDBatch(Array(updates.keys)) { keys in
                let descriptor = FetchDescriptor<PersistedChat>(predicate: #Predicate { keys.contains($0.jid) })
                for row in try context.fetch(descriptor) { existing[row.jid] = row }
            }
            for (jid, chat) in updates {
                let timestamp = Date(timeIntervalSince1970: TimeInterval(chat.lastTimestamp))
                let row: PersistedChat
                if let stored = existing[jid] {
                    row = stored
                    row.name = chat.name
                    row.lastTimestamp = timestamp
                    row.unread = chat.unread
                } else {
                    row = PersistedChat(jid: jid, name: chat.name, lastMessageText: nil,
                                        lastTimestamp: timestamp, unread: chat.unread)
                }
                if includePreviews { row.lastMessageText = chat.lastMessage }
                row.communityParentJID = chat.communityParentJID
                row.isCommunityParent = chat.isCommunityParent
                row.isDefaultSubGroup = chat.isDefaultSubGroup
                row.pinnedAt = chat.pinnedAt
                row.archivedAt = chat.archivedAt
                row.mutedUntil = chat.mutedUntil
                row.bellEnabled = chat.bellEnabled
                row.folderIDs = chat.folderIDs
                row.groupDescription = chat.groupDescription
                row.ephemeralExpirationSeconds = chat.ephemeralExpirationSeconds
                row.ephemeralUpdatedAt = chat.ephemeralUpdatedAt
                if existing[jid] == nil { context.insert(row) }
            }
            try context.save()
        } catch {
            NSLog("[yawac/sidebar] Could not persist chats: %@", String(describing: error))
        }
    }

    /// Toggle pin state for `chat`. Sends an appstate patch (the
    /// server fans out to peer devices) and mutates the row eagerly;
    /// peer-device echoes converge via `applyIncomingChatPin`.
    func pinChat(_ chat: Chat, pinned: Bool) {
        guard let client else { return }
        Task { @MainActor in
            do {
                try await Task.detached(priority: .userInitiated) {
                    try client.pinChat(chatJID: chat.jid, pinned: pinned)
                }.value
                self.applyLocalPin(chatJID: chat.jid,
                                   pinnedAt: pinned ? Date() : nil)
            } catch {
                NSLog("[yawac/pinChat] failed jid=%@ err=%@",
                      chat.jid, String(describing: error))
            }
        }
    }

    func applyIncomingChatPin(chatJID: String, pinned: Bool, at: Date) {
        applyLocalPin(chatJID: chatJID, pinnedAt: pinned ? at : nil)
    }

    func refresh(writer: MessageWriter) async throws {
        guard let client else { return }
        let contacts = await Task.detached(priority: .utility) { (try? client.listContacts()) ?? [] }.value
        guard !Task.isCancelled else { return }
        mergeContacts(contacts)
        let groups = await Task.detached(priority: .utility) { (try? client.listGroups()) ?? [] }.value
        guard !Task.isCancelled else { return }
        mergeGroups(groups)
        try await reconcileLIDDuplicates(writer: writer)
        guard !Task.isCancelled else { return }
        await reconcileSettings()
    }

    static func muteDate(_ milliseconds: Int64) -> Date? {
        milliseconds == 0 ? nil : Date(timeIntervalSince1970: Double(milliseconds) / 1000)
    }

    // Already-synced app state is not replayed on connect. Compare each
    // field with its pre-read value so a live update wins during the read.
    func reconcileSettings() async {
        guard let client else { return }
        let baseline = Dictionary(uniqueKeysWithValues: chats.map { ($0.jid, ($0.pinnedAt, $0.mutedUntil)) })
        let jids = Array(baseline.keys)
        guard !jids.isEmpty else { return }
        let (pins, mutes) = await Task.detached(priority: .utility) {
            var pins: Set<String>?
            var mutes: [String: Int64]?
            do { pins = try Set(client.listPinnedChats(jids: jids)) }
            catch { NSLog("[yawac/pin-reconcile] failed: %@", String(describing: error)) }
            do {
                mutes = try Dictionary(client.listMutedChats(jids: jids).map { ($0.jid, $0.mutedUntilMs) },
                                       uniquingKeysWith: { first, _ in first })
            } catch { NSLog("[yawac/mute-reconcile] failed: %@", String(describing: error)) }
            return (pins, mutes)
        }.value
        guard !Task.isCancelled else { return }
        var rows = chats
        var updates: [String: Chat] = [:]
        let now = Date()
        for i in rows.indices {
            var chat = rows[i]
            guard let (pin, mute) = baseline[chat.jid] else { continue }
            if let pins, chat.pinnedAt == pin {
                chat.pinnedAt = pins.contains(chat.jid) ? (pin ?? now) : nil
            }
            if let mutes, chat.mutedUntil == mute {
                chat.mutedUntil = Self.muteDate(mutes[chat.jid] ?? 0)
            }
            guard chat != rows[i] else { continue }
            rows[i] = chat
            updates[chat.jid] = chat
        }
        guard !updates.isEmpty else { return }
        upsertPersisted(updates)
        chats = rows.sorted(by: Self.chatOrder)
    }

    /// Collapse `@lid` chats that now resolve (via whatsmeow's LID map) to a
    /// phone JID we already have a chat for — the WhatsApp LID/PN duality that
    /// surfaces the same person as two rows. The startup dedupe only catches
    /// mappings known at load time; this re-runs it live once a mapping has
    /// been learned (e.g. after a block resolves one, or on reconnect/sync).
    /// Merges unread/last/name into the phone chat, reparents the LID chat's
    /// messages, and drops the LID row. No-op when no resolvable dups exist.
    private func reconcileLIDDuplicates(writer: MessageWriter) async throws {
        guard let client else { return }
        let pnJIDs = Set(chats.filter { $0.jid.hasSuffix("@s.whatsapp.net") }.map(\.jid))
        var pairs: [(lid: String, pn: String)] = []
        for c in chats where c.jid.hasSuffix("@lid") {
            let pn = client.resolveLIDToPN(c.jid)
            if pn != c.jid, pn.hasSuffix("@s.whatsapp.net"), pnJIDs.contains(pn) {
                pairs.append((lid: c.jid, pn: pn))
            }
        }
        guard !pairs.isEmpty else { return }
        try await writer.mergeChats(pairs)
        chats.removeAll { chat in pairs.contains { $0.lid == chat.jid || $0.pn == chat.jid } }
        await runBootstrap()
    }

    private func applyLocalPin(chatJID: String, pinnedAt: Date?) {
        if let idx = chats.firstIndex(where: { $0.jid == chatJID }) {
            chats[idx].pinnedAt = pinnedAt
            upsertPersisted(chats[idx])
        } else if let context {
            let descriptor = FetchDescriptor<PersistedChat>(
                predicate: #Predicate { $0.jid == chatJID })
            if let row = try? context.fetch(descriptor).first {
                row.pinnedAt = pinnedAt
                try? context.save()
            }
        }
        sortChats()
    }

    // MARK: - Mute

    /// Sentinel "Always" mute end. Matches whatsmeow's MutedForever
    /// (year 9999, UTC) to the second; treat any `mutedUntil > now + 100y`
    /// as "Always" in the UI label.
    static let muteForever = Date(timeIntervalSinceReferenceDate: 253_402_300_799)

    private var ownPhoneDigits: String {
        guard let jid = client?.ownJID, let at = jid.firstIndex(of: "@") else {
            return ""
        }
        return String(jid[..<at])
    }

    /// True when `chatJID`'s `mutedUntil` is in the future relative to `now`.
    /// `now` injectable for deterministic tests.
    func isMuted(_ chatJID: String, now: Date = Date()) -> Bool {
        guard let c = chats.first(where: { $0.jid == chatJID }),
              let until = c.mutedUntil else { return false }
        return until > now
    }

    /// Notification-gate predicate. Returns true when an inbound event
    /// should NOT trigger a banner.
    ///
    /// Suppression rules:
    /// - Not muted → false.
    /// - Muted, not in a group → true.
    /// - Muted, in a group, message body contains `@<ownPhoneDigits>` →
    ///   false (direct mention pierces mute).
    /// - Muted, in a group, otherwise → true.
    func isMutedForNotification(
        chatJID: String,
        message: BridgeMessage,
        ownPhoneDigits: String? = nil
    ) -> Bool {
        guard isMuted(chatJID, now: Date()) else { return false }
        let isGroup = chatJID.hasSuffix("@g.us")
        guard isGroup else { return true }
        let digits = ownPhoneDigits ?? self.ownPhoneDigits
        guard !digits.isEmpty else { return true }
        let body = message.text ?? ""
        return !body.contains("@\(digits)")
    }

    /// Local optimistic apply for a mute toggle initiated by this device.
    /// `mutedUntil == nil` = unmute.
    func applyLocalMute(chatJID: String, mutedUntil: Date?) {
        if let idx = chats.firstIndex(where: { $0.jid == chatJID }) {
            chats[idx].mutedUntil = mutedUntil
            upsertPersisted(chats[idx])
        } else if let context {
            let descriptor = FetchDescriptor<PersistedChat>(
                predicate: #Predicate { $0.jid == chatJID })
            if let row = try? context.fetch(descriptor).first {
                row.mutedUntil = mutedUntil
                try? context.save()
            }
        }
        sortChats()
    }

    /// Apply a mute change that arrived via `events.Mute`. Last-event-wins
    /// for this state — `mutedUntil` is a state value (end-of-mute), not
    /// an operation timestamp, so no time-based reconciliation against it.
    func applyIncomingMute(chatJID: String, mutedUntil: Date?, at _: Date) {
        applyLocalMute(chatJID: chatJID, mutedUntil: mutedUntil)
    }

    /// Issues the bridge mute call + optimistic local apply.
    /// `until == nil` unmutes.
    func muteChat(_ chat: Chat, until: Date?) {
        guard let client else { return }
        let muteMs: Int64 = until.map { Int64($0.timeIntervalSince1970 * 1000) } ?? 0
        Task { @MainActor in
            do {
                try await Task.detached(priority: .userInitiated) {
                    try client.muteChat(chatJID: chat.jid,
                                        mute: until != nil,
                                        mutedUntilMs: muteMs)
                }.value
                self.applyLocalMute(chatJID: chat.jid, mutedUntil: until)
            } catch {
                NSLog("[yawac/muteChat] failed jid=%@ err=%@",
                      chat.jid, String(describing: error))
            }
        }
    }

    /// F74: flip the per-chat bell. Local-only state — phone does not
    /// see this preference. Persists via the existing `upsertPersisted`
    /// round-trip (which copies `bellEnabled` from Chat → PersistedChat).
    func setBellEnabled(chatJID: String, enabled: Bool) {
        guard let idx = chats.firstIndex(where: { $0.jid == chatJID }) else { return }
        chats[idx].bellEnabled = enabled
        upsertPersisted(chats[idx])
    }

    /// F91 hotfix: re-read PersistedChat.folderIDs into the in-memory
    /// chats[] cache after rail mutations. `jid == nil` refreshes every
    /// chat (used after deleteFolder which scrubs all memberships).
    func refreshFolderIDs(for jid: String?) {
        guard let context else { return }
        let descriptor = FetchDescriptor<PersistedChat>()
        let persisted = (try? context.fetch(descriptor)) ?? []
        let byJID = Dictionary(uniqueKeysWithValues: persisted.map { ($0.jid, $0.folderIDs) })
        if let jid {
            if let idx = chats.firstIndex(where: { $0.jid == jid }),
               let folderIDs = byJID[jid] {
                chats[idx].folderIDs = folderIDs
            }
        } else {
            for i in chats.indices {
                if let folderIDs = byJID[chats[i].jid] {
                    chats[i].folderIDs = folderIDs
                }
            }
        }
    }

    // MARK: - Group info (name + description)

    /// Issues `SetGroupName` to the bridge + optimistic local apply.
    func setGroupName(_ chat: Chat, to name: String) {
        guard let client else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        Task { @MainActor in
            do {
                try await Task.detached(priority: .userInitiated) {
                    try client.setGroupName(chatJID: chat.jid, name: trimmed)
                }.value
                self.applyLocalGroupInfo(chatJID: chat.jid,
                                        name: trimmed,
                                        description: nil)
            } catch {
                NSLog("[yawac/setGroupName] failed jid=%@ err=%@",
                      chat.jid, String(describing: error))
            }
        }
    }

    /// Issues `SetGroupDescription` to the bridge + optimistic local apply.
    /// Empty string clears the description on the server and stores nil
    /// locally.
    func setGroupDescription(_ chat: Chat, to description: String) {
        guard let client else { return }
        let trimmed = description.trimmingCharacters(in: .whitespacesAndNewlines)
        Task { @MainActor in
            do {
                try await Task.detached(priority: .userInitiated) {
                    try client.setGroupDescription(chatJID: chat.jid,
                                                   description: trimmed)
                }.value
                self.applyLocalGroupInfo(chatJID: chat.jid,
                                        name: nil,
                                        description: trimmed)
            } catch {
                NSLog("[yawac/setGroupDescription] failed jid=%@ err=%@",
                      chat.jid, String(describing: error))
            }
        }
    }

    /// Updates the `chats[]` entry and persists. `name == nil` leaves
    /// name untouched. `description == nil` leaves description
    /// untouched. Empty `description` ("" from an explicit clear) stores
    /// `nil` locally so the placeholder renders.
    func applyLocalGroupInfo(chatJID: String, name: String?, description: String?) {
        if let idx = chats.firstIndex(where: { $0.jid == chatJID }) {
            if let n = name, !n.isEmpty {
                chats[idx].name = n
            }
            if let d = description {
                chats[idx].groupDescription = d.isEmpty ? nil : d
            }
            upsertPersisted(chats[idx])
        } else if let context {
            let descriptor = FetchDescriptor<PersistedChat>(
                predicate: #Predicate { $0.jid == chatJID })
            if let row = try? context.fetch(descriptor).first {
                if let n = name, !n.isEmpty { row.name = n }
                if let d = description {
                    row.groupDescription = d.isEmpty ? nil : d
                }
                try? context.save()
            }
        }
        if let n = name, !n.isEmpty {
            directory.setName(n, for: chatJID)
        }
    }

    /// Event-path equivalent. Last-event-wins (state values, not
    /// operation timestamps — same pattern as mute).
    func applyIncomingGroupInfo(chatJID: String,
                                name: String?,
                                description: String?,
                                at _: Date) {
        applyLocalGroupInfo(chatJID: chatJID,
                            name: name, description: description)
    }

    /// Apply a live `joinApprovalModeChanged` event onto the in-memory
    /// `Chat.joinApprovalMode` flag so the sidebar admin-chip gate flips
    /// without waiting for the next `mergeGroups`. Runtime-only —
    /// `joinApprovalMode` is not persisted (a fresh ListGroups on the
    /// next connect repopulates it).
    func applyIncomingJoinApprovalMode(chatJID: String, on: Bool) {
        guard let idx = chats.firstIndex(where: { $0.jid == chatJID }) else {
            return
        }
        chats[idx].joinApprovalMode = on
    }

    // A timer can precede the first message that creates its sidebar row.
    @ObservationIgnored private var pendingTimers: [String: (seconds: Int32, timestamp: Int64)] = [:]

    func expiration(for jid: String) -> Int32 {
        chats.first { $0.jid == jid }?.ephemeralExpirationSeconds ?? pendingTimers[jid]?.seconds ?? 0
    }

    private func applyingPendingTimer(_ chat: Chat) -> Chat {
        guard let timer = pendingTimers.removeValue(forKey: chat.jid) else { return chat }
        var chat = chat
        chat.ephemeralExpirationSeconds = timer.seconds
        chat.ephemeralUpdatedAt = timer.timestamp
        return chat
    }

    func applyEphemeralTimer(chatJID: String, seconds: Int32, timestamp: Int64 = 0) {
        guard let idx = chats.firstIndex(where: { $0.jid == chatJID }) else {
            if timestamp >= (pendingTimers[chatJID]?.timestamp ?? 0) {
                pendingTimers[chatJID] = (seconds, timestamp)
            }
            return
        }
        // Older history hints must not undo a newer change, including "off".
        guard timestamp >= chats[idx].ephemeralUpdatedAt else { return }
        var chat = chats[idx]
        let changed = chat.ephemeralExpirationSeconds != seconds
        guard changed || timestamp > chat.ephemeralUpdatedAt else { return }
        chat.ephemeralExpirationSeconds = seconds
        chat.ephemeralUpdatedAt = timestamp
        chats[idx] = chat
        if changed { upsertPersisted(chat) }
        else { markChatDirty(chatJID) }
    }

    /// Apply a live "Only admins can send messages" flip (or an optimistic
    /// local toggle from the group-admin inspector row) onto `Chat.isAnnounce`
    /// so the inspector reflects the new state without waiting for the next
    /// `mergeGroups`. Runtime-only — the field is not persisted (a fresh
    /// ListGroups on the next connect repopulates it).
    func applyGroupAnnounce(chatJID: String, on: Bool) {
        guard let idx = chats.firstIndex(where: { $0.jid == chatJID }) else {
            return
        }
        chats[idx].isAnnounce = on
    }

    /// Apply a live "Only admins can edit group info" flip (or an optimistic
    /// local toggle from the group-admin inspector row) onto `Chat.isLocked`
    /// so the inspector reflects the new state without waiting for the next
    /// `mergeGroups`. Runtime-only — the field is not persisted (a fresh
    /// ListGroups on the next connect repopulates it).
    func applyGroupLocked(chatJID: String, on: Bool) {
        guard let idx = chats.firstIndex(where: { $0.jid == chatJID }) else {
            return
        }
        chats[idx].isLocked = on
    }

    /// Apply a live "Any member can add new members" flip (or an optimistic
    /// local toggle from the group-admin inspector row) onto
    /// `Chat.isAllMemberAdd` so the inspector reflects the new state without
    /// waiting for the next `mergeGroups`. Runtime-only — the field is not
    /// persisted (a fresh ListGroups on the next connect repopulates it).
    /// `true` means whatsmeow's "all_member_add"; `false` is "admin_add".
    func applyGroupMemberAddMode(chatJID: String, allMembersCanAdd: Bool) {
        guard let idx = chats.firstIndex(where: { $0.jid == chatJID }) else {
            return
        }
        chats[idx].isAllMemberAdd = allMembersCanAdd
    }

    /// Pending join-request count to render in the sidebar chip for
    /// `chat`. Returns `nil` when the user is not an admin or there is
    /// nothing to show. Centralises the (amAdmin && count > 0) gate so
    /// `ChatListView` stays declarative.
    func pendingRequestsChip(for chat: Chat) -> Int? {
        guard chat.amAdmin else { return nil }
        guard let n = joinRequests.counts[chat.jid],
              n > 0 else { return nil }
        return n
    }

    // MARK: - Group participants

    /// Snapshot of the latest GroupParticipantsChanged event seen, plus a
    /// monotonic tick that observers can watch via `.onChange`. The Chat
    /// model has no roster cache today — this is purely a notification
    /// sentinel so the open inspector reloads from the server.
    struct GroupParticipantsChange: Equatable {
        let chatJID: String
        let action: String  // add | remove | promote | demote
        let jids: [String]
        let at: Date
    }

    var groupParticipantsTick: Int = 0
    private(set) var lastParticipantsChange: GroupParticipantsChange? = nil

    /// Read-only accessor for collaborators that need to call bridge methods
    /// directly (e.g. ChatSearchViewModel for invite-link preview).
    var clientRef: WAClient? { client }

    // MARK: - Invite link preview

    enum InviteLinkPreviewState: Equatable {
        case loading(code: String)
        case ready(BridgeGroupModel, code: String)
        case joining(code: String)
        case pending(code: String, joinedJID: String)
        case error(message: String)

        static func == (lhs: InviteLinkPreviewState,
                        rhs: InviteLinkPreviewState) -> Bool {
            switch (lhs, rhs) {
            case (.loading(let a), .loading(let b)): return a == b
            case (.ready(let a, let b), .ready(let c, let d)):
                return a.jid == c.jid && b == d
            case (.joining(let a), .joining(let b)): return a == b
            case (.pending(let a, let b), .pending(let c, let d)):
                return a == c && b == d
            case (.error(let a), .error(let b)): return a == b
            default: return false
            }
        }
    }

    var inviteLinkPreview: InviteLinkPreviewState? = nil

    func applyGroupParticipantsChange(chatJID: String,
                                      action: String,
                                      jids: [String],
                                      at: Date) {
        lastParticipantsChange = GroupParticipantsChange(
            chatJID: chatJID, action: action, jids: jids, at: at)
        groupParticipantsTick &+= 1
    }

    // MARK: - Archive / delete / contact

    /// Latest persisted message metadata for `chatJID`, used to anchor the
    /// archive/delete app-state patch. Returns zero values when unknown.
    private func lastMessageMeta(_ chatJID: String) -> (id: String, ts: Int64, fromMe: Bool) {
        guard let context else { return ("", 0, false) }
        var d = FetchDescriptor<PersistedMessage>(
            predicate: #Predicate { $0.chatJID == chatJID },
            sortBy: [SortDescriptor(\.timestamp, order: .reverse)])
        d.fetchLimit = 1
        guard let row = try? context.fetch(d).first else { return ("", 0, false) }
        return (row.id, Int64(row.timestamp.timeIntervalSince1970), row.fromMe)
    }

    /// Toggle archive state. Sends the app-state patch (server fans out to
    /// peer devices) and updates the row on success; peer echoes converge
    /// via `applyIncomingArchive`.
    func archiveChat(_ chat: Chat, archived: Bool) {
        guard let client else { return }
        let last = lastMessageMeta(chat.jid)
        Task { @MainActor in
            do {
                try await Task.detached(priority: .userInitiated) {
                    try client.archiveChat(
                        chatJID: chat.jid, archived: archived,
                        lastTS: last.ts, lastMsgID: last.id,
                        fromMe: last.fromMe)
                }.value
                self.applyLocalArchive(chatJID: chat.jid, archivedAt: archived ? Date() : nil)
            } catch {
                NSLog("[yawac/archiveChat] failed jid=%@ err=%@",
                      chat.jid, String(describing: error))
            }
        }
    }

    func applyIncomingArchive(chatJID: String, archived: Bool) {
        applyLocalArchive(chatJID: chatJID, archivedAt: archived ? Date() : nil)
    }

    private func applyLocalArchive(chatJID: String, archivedAt: Date?) {
        // whatsmeow's BuildArchive auto-unpins on archive, so mirror that
        // locally — otherwise an archived chat keeps a stale pinnedAt and
        // briefly re-floats to the Pinned section on unarchive.
        if let idx = chats.firstIndex(where: { $0.jid == chatJID }) {
            chats[idx].archivedAt = archivedAt
            if archivedAt != nil { chats[idx].pinnedAt = nil }
            upsertPersisted(chats[idx])
        } else if let context {
            let descriptor = FetchDescriptor<PersistedChat>(
                predicate: #Predicate { $0.jid == chatJID })
            if let row = try? context.fetch(descriptor).first {
                row.archivedAt = archivedAt
                if archivedAt != nil { row.pinnedAt = nil }
                try? context.save()
            }
        }
        sortChats()
    }

    /// Delete a chat locally and on every device. Sends the DeleteChat
    /// app-state patch, then removes the local rows.
    func deleteChat(_ chat: Chat) {
        let last = lastMessageMeta(chat.jid)
        if let client {
            Task { @MainActor in
                do {
                    try await Task.detached(priority: .userInitiated) {
                        try client.deleteChat(
                            chatJID: chat.jid, lastTS: last.ts,
                            lastMsgID: last.id, fromMe: last.fromMe)
                    }.value
                } catch {
                    NSLog("[yawac/deleteChat] failed jid=%@ err=%@",
                          chat.jid, String(describing: error))
                }
            }
        }
        applyIncomingDelete(chatJID: chat.jid)
    }

    func applyIncomingDelete(chatJID: String) {
        if let onDelete {
            onDelete(chatJID)
        } else {
            hideDeletedChat(chatJID)
        }
    }

    func hideDeletedChat(_ jid: String, at timestamp: TimeInterval = Date().timeIntervalSince1970) {
        tombstone(jid, at: timestamp)
        pendingTimers.removeValue(forKey: jid)
        dirtyChatJIDs.remove(jid)
        chats.removeAll { $0.jid == jid }
    }

    /// Save a contact name (synced to the phone). Updates the local name on
    /// success; peer echoes converge via `applyIncomingContact`.
    func addContact(_ chat: Chat, fullName: String, firstName: String) {
        guard let client, !fullName.isEmpty else { return }
        Task { @MainActor in
            do {
                try await Task.detached(priority: .userInitiated) {
                    try client.setContactName(
                        jid: chat.jid, fullName: fullName,
                        firstName: firstName)
                }.value
                self.applyIncomingContact(jid: chat.jid, fullName: fullName)
            } catch {
                NSLog("[yawac/addContact] failed jid=%@ err=%@",
                      chat.jid, String(describing: error))
            }
        }
    }

    func applyIncomingContact(jid: String, fullName: String) {
        guard !fullName.isEmpty else { return }
        let bare = JIDNormalize.bare(jid)
        directory.setName(fullName, for: bare, isSaved: true)
        if let idx = chats.firstIndex(where: { $0.jid == bare }) {
            chats[idx].name = fullName
            upsertPersisted(chats[idx])
            sortChats()
        }
    }

    /// F91: pure folder-selection filter applied BEFORE bucket logic
    /// (pinned / archived header / sections). `.all` and `.custom` hide
    /// archived chats — the rail's Archived sentinel is now their only
    /// surface. `.archived` shows them flat.
    nonisolated static func chatsFor(selection: FolderSelection,
                                     allChats: [Chat]) -> [Chat] {
        switch selection {
        case .all:
            return allChats.filter { $0.archivedAt == nil }
        case .archived:
            return allChats.filter { $0.archivedAt != nil }
        case .custom(let id):
            return allChats.filter {
                $0.archivedAt == nil && $0.folderIDs.contains(id)
            }
        }
    }
}
