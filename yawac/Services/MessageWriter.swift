import Foundation
import SwiftData

/// Serial owner of message persistence. Outcomes describe committed source rows;
/// search failures are reported separately and repaired from the source store.
actor MessageWriter {
    struct WriteOutcome: Sendable {
        let message: BridgeMessage
        var id: String { message.id }
        let canonicalChatJID: String
        let alreadySeen: Bool
        let preview: String
        let deleted: Bool
    }

    struct ChatPreview: Sendable {
        let jid: String
        let timestamp: Int64
        let text: String
    }

    struct Vote {
        let chat: String
        let message: String
        let voter: String
        let hashes: [String]
    }

    struct Commit {
        let received: [WriteOutcome]
        let changed: [UIMessage]
        let deletedChats: [String: TimeInterval]
        let previews: [ChatPreview]
        let reactions: [BridgeReaction]
        let votes: [Vote]
        let deliveryByChat: [String: [String: UIMessage.Status]]
        let mediaRetries: [String: Bool]
    }

    enum Operation {
        case purgeChat(String, at: TimeInterval = Date().timeIntervalSince1970)
        case message(BridgeMessage)
        case reaction(BridgeReaction)
        case mutation(MessageMutation)
        case receipt(BridgeReceipt)
        case vote(chat: String, message: String, voter: String, hashes: [String], at: Date)
    }

    enum MessageMutation: Sendable {
        case localDelete(id: String, chatJID: String)
        case revoke(id: String, chatJID: String, by: String, at: Date)
        case messagePin(id: String, chatJID: String, pinned: Bool, at: Date)
        case star(id: String, chatJID: String, starred: Bool, at: Date)
        case edit(id: String, chatJID: String, newText: String, at: Date)
        case delivery(id: String, status: String)
        case mediaPath(id: String, path: String)
        case mediaExpired(id: String, expired: Bool)
        case mediaRetry(id: String, directPath: String?)
        case viewOnce(id: String)

        var id: String {
            switch self {
            case .localDelete(let key, _), .revoke(let key, _, _, _),
                 .messagePin(let key, _, _, _), .star(let key, _, _, _), .edit(let key, _, _, _),
                 .delivery(let key, _), .mediaPath(let key, _), .mediaExpired(let key, _),
                 .mediaRetry(let key, _), .viewOnce(let key): return key
            }
        }
    }

    private var pendingMutations: [String: [MessageMutation]] = [:]
    private var pendingOrder: [String] = []
    private let context: ModelContext
    private let canonicalize: @Sendable (String) -> String
    nonisolated let index: MessageIndex
    nonisolated let media: MediaCache
    private var indexIdentity: String?
    private let beforeSave: @Sendable () throws -> Void

    init(container: ModelContainer,
         index: MessageIndex? = nil,
         beforeSave: @Sendable @escaping () throws -> Void = {},
         canonicalize: @Sendable @escaping (String) -> String) {
        self.context = ModelContext(container)
        self.context.autosaveEnabled = false
        let url = container.configurations.first!.url
        self.index = index ?? MessageIndex(storeURL: url)
        self.media = MediaCache(baseDir: AppPaths.mediaCacheURL(for: url))
        self.beforeSave = beforeSave
        self.canonicalize = canonicalize
    }

    func enqueue(_ batch: [BridgeMessage]) throws -> [WriteOutcome] {
        try write(batch.map(Operation.message)).received
    }

    func enqueueReactions(_ batch: [BridgeReaction]) throws {
        _ = try write(batch.map(Operation.reaction))
    }

    func enqueueMutations(_ batch: [MessageMutation]) throws {
        _ = try write(batch.map(Operation.mutation))
    }

    func write(_ operations: [Operation]) throws -> Commit {
        let previousPending = pendingMutations
        let previousOrder = pendingOrder
        var received: [(message: BridgeMessage, jid: String, seen: Bool)] = []
        var changed: [String: PersistedMessage] = [:]
        var contentIDs: Set<String> = []
        var reactions: [String: (index: Int, reaction: BridgeReaction)] = [:]
        var votes: [String: (index: Int, vote: Vote)] = [:]
        var retryIDs: Set<String> = []
        var consumedPaths: [String] = []
        var deletedChats: [String: TimeInterval] = [:]
        var removedIDs: [String] = []
        var previews: [ChatPreview] = []
        var rows = try existingMessages(for: operations)
        do {
            for (index, operation) in operations.enumerated() {
                switch operation {
                case .purgeChat(let jid, let timestamp):
                    let ids = try deleteChatRows(jid)
                    removedIDs += ids
                    for id in ids {
                        rows[id] = nil
                        changed[id] = nil
                    }
                    received.removeAll { $0.jid == jid }
                    reactions = reactions.filter { canonicalize($0.value.reaction.chatJID) != jid }
                    votes = votes.filter { $0.value.vote.chat != jid }
                    retryIDs.subtract(ids)
                    deletedChats[jid] = timestamp
                case .message(let message):
                    let existing = rows[message.id]
                    let jid = canonicalize(message.chatJID)
                    deletedChats[jid] = nil
                    let row = existing ?? PersistedMessage(
                        id: message.id, chatJID: jid, senderJID: message.senderJID,
                        fromMe: message.fromMe,
                        timestamp: Date(timeIntervalSince1970: TimeInterval(message.timestamp)),
                        kind: message.kind)
                    if existing == nil {
                        context.insert(row)
                        rows[message.id] = row
                    }
                    try row.merge(message, canonicalChatJID: jid)
                    changed[row.id] = row
                    contentIDs.insert(row.id)
                    if let pending = pendingMutations.removeValue(forKey: row.id) {
                        pendingOrder.removeAll { $0 == row.id }
                        for mutation in pending {
                            try apply(mutation, to: row)
                            if case .mediaRetry = mutation { retryIDs.insert(row.id) }
                        }
                    }
                    received.append((message, jid, existing != nil))
                case .receipt(let receipt):
                    for id in receipt.messageIDs {
                        let mutation = MessageMutation.delivery(id: id, status: receipt.status)
                        guard let row = rows[id] else { stash(mutation); continue }
                        try apply(mutation, to: row)
                    }
                case .vote(let chat, let message, let voter, let hashes, let at):
                    if let vote = try applyVote(chat: chat, message: message, voter: voter, hashes: hashes, at: at) {
                        votes["\(message)|\(vote.voter)"] = (index, vote)
                    }
                case .reaction(let reaction):
                    if let key = try apply(reaction) { reactions[key] = (index, reaction) }
                case .mutation(let mutation):
                    guard let row = rows[mutation.id] else { stash(mutation); continue }
                    if case .viewOnce = mutation, row.isViewOnce, let path = row.mediaPath {
                        consumedPaths.append(path)
                    }
                    try apply(mutation, to: row)
                    switch mutation {
                    case .delivery: continue
                    case .edit, .localDelete, .revoke, .viewOnce: contentIDs.insert(row.id)
                    case .mediaRetry: retryIDs.insert(row.id)
                    case .mediaPath, .mediaExpired, .messagePin, .star: break
                    }
                    changed[row.id] = row
                }
            }
            for jid in Set(contentIDs.compactMap({ changed[$0]?.chatJID })) {
                var descriptor = FetchDescriptor<PersistedMessage>(predicate: #Predicate {
                    $0.chatJID == jid && $0.kind != "system" && $0.kind != "protocol"
                }, sortBy: [SortDescriptor(\.timestamp, order: .reverse), SortDescriptor(\.id, order: .reverse)])
                descriptor.fetchLimit = 1
                if let row = try context.fetch(descriptor).first {
                    previews.append(ChatPreview(jid: jid, timestamp: Int64(row.timestamp.timeIntervalSince1970), text: row.sidebarPreview))
                }
            }
            try beforeSave()
            try context.save()
        } catch {
            context.rollback()
            pendingMutations = previousPending
            pendingOrder = previousOrder
            throw error
        }
        for path in consumedPaths { try? FileManager.default.removeItem(atPath: path) }
        // The source commit succeeded. An index error must never cause a
        // caller to retry a network send that has already succeeded.
        do {
            let content = contentIDs.compactMap { changed[$0] }
            try index.apply(upserts: content.filter(\.searchable).map(\.indexFields),
                            removing: removedIDs + content.filter { !$0.searchable }.map(\.id))
        } catch {
            index.reportFailure(error)
        }
        // Receipts change the status badge without changing message bodies,
        // search fields, the sidebar preview, or the timeline layout.
        var deliveryByChat: [String: [String: UIMessage.Status]] = [:]
        var mediaRetries: [String: Bool] = [:]
        for row in rows.values {
            if row.fromMe {
                deliveryByChat[row.chatJID, default: [:]][row.id] = UIMessage.Status(delivery: row.deliveryStatus)
            }
            if retryIDs.contains(row.id), !row.viewOnceLocked, !row.locallyDeleted, row.revokedAt == nil,
               row.mediaExpired || row.mediaRefJSON != nil {
                mediaRetries[row.id] = !row.mediaExpired
            }
        }
        // Later operations in this batch may have edited, revoked, or
        // deleted a message before it was ever visible.
        let outcomes = received.compactMap { item -> WriteOutcome? in
            guard let row = changed[item.message.id] else { return nil }
            return WriteOutcome(message: item.message, canonicalChatJID: item.jid, alreadySeen: item.seen,
                                preview: row.sidebarPreview, deleted: row.locallyDeleted || row.revokedAt != nil)
        }
        return Commit(received: outcomes, changed: changed.values.map(\.uiMessage),
                      deletedChats: deletedChats, previews: previews,
                      reactions: reactions.values.sorted { $0.index < $1.index }.map(\.reaction),
                      votes: votes.values.sorted { $0.index < $1.index }.map(\.vote),
                      deliveryByChat: deliveryByChat, mediaRetries: mediaRetries)
    }

    func purgeChat(_ jid: String) throws { _ = try write([.purgeChat(jid)]) }

    private func deleteChatRows(_ jid: String) throws -> [String] {
        let messages = try context.fetch(FetchDescriptor<PersistedMessage>(predicate: #Predicate { $0.chatJID == jid }))
        let ids = messages.map(\.id)
        for row in messages { context.delete(row) }
        for row in try context.fetch(FetchDescriptor<PersistedReaction>(predicate: #Predicate { $0.chatJID == jid })) { context.delete(row) }
        for row in try context.fetch(FetchDescriptor<PersistedPollVote>(predicate: #Predicate { $0.chatJID == jid })) { context.delete(row) }
        for row in try context.fetch(FetchDescriptor<PersistedChat>(predicate: #Predicate { $0.jid == jid })) { context.delete(row) }
        for id in ids { pendingMutations.removeValue(forKey: id) }
        pendingOrder.removeAll { ids.contains($0) }
        return ids
    }

    func maintainStore() {
        let url = context.container.configurations.first!.url
        SwiftDataIndexes.ensure(at: url)
        do { try SwiftDataMaintenance.pruneHistory(at: url, keepDays: 7) }
        catch { NSLog("[yawac/maintenance] %@", error.localizedDescription) }
        SwiftDataMaintenance.maintainIfNeeded(at: url)
    }

    func prepareChats() throws {
        let pairs = try context.fetch(FetchDescriptor<PersistedChat>()).compactMap { row -> (lid: String, pn: String)? in
            let canonical = canonicalize(row.jid)
            return row.jid == canonical ? nil : (row.jid, canonical)
        }
        if !pairs.isEmpty { try mergeChats(pairs) }
    }

    /// Merge metadata and reparent the complete conversation in one source commit.
    func mergeChats(_ pairs: [(lid: String, pn: String)]) throws {
        do {
            for (lid, pn) in pairs where lid != pn {
                let source = try context.fetch(FetchDescriptor<PersistedChat>(predicate: #Predicate { $0.jid == lid })).first
                let target = try context.fetch(FetchDescriptor<PersistedChat>(predicate: #Predicate { $0.jid == pn })).first
                if let source, let target {
                    target.unread += source.unread
                    if source.ephemeralUpdatedAt > target.ephemeralUpdatedAt {
                        target.ephemeralUpdatedAt = source.ephemeralUpdatedAt
                        target.ephemeralExpirationSeconds = source.ephemeralExpirationSeconds
                    }
                    if source.lastTimestamp > target.lastTimestamp {
                        target.lastTimestamp = source.lastTimestamp
                        target.lastMessageText = source.lastMessageText
                    }
                    if target.name.isEmpty || target.name == pn { target.name = source.name }
                    context.delete(source)
                } else { source?.jid = pn }
                for row in try context.fetch(FetchDescriptor<PersistedMessage>(predicate: #Predicate { $0.chatJID == lid })) { row.chatJID = pn }
                for row in try context.fetch(FetchDescriptor<PersistedReaction>(predicate: #Predicate { $0.chatJID == lid })) { row.chatJID = pn }
                for row in try context.fetch(FetchDescriptor<PersistedPollVote>(predicate: #Predicate { $0.chatJID == lid })) { row.chatJID = pn }
            }
            try beforeSave()
            try context.save()
        } catch { context.rollback(); throw error }
        do { try index.reconcile() } catch { index.reportFailure(error) }
    }

    /// Compatibility repairs run before history reads, once per configured store/chat.
    func prepareHistory(chatJID jid: String) throws {
        let prefix = context.container.configurations.first!.url.path
        let scrubKey = "yawac.cvm.scrubbedChat.\(jid)"
        let sweepKey = "yawac.cvm.sweptChat.\(jid)"
        let key = "yawac.historyPrepared.\(prefix).\(jid)"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        var repaired = false
        do {
            if let at = jid.firstIndex(of: "@") {
                let user = String(jid[..<at])
                for row in try context.fetch(FetchDescriptor<PersistedMessage>(
                    predicate: #Predicate { $0.chatJID != jid && $0.chatJID.contains(user) }))
                where canonicalize(row.chatJID) == jid { row.chatJID = jid }
            }
            for row in try context.fetch(FetchDescriptor<PersistedMessage>(
                predicate: #Predicate { $0.chatJID == jid && ($0.kind == "reaction" || $0.kind == "protocol") })) {
                context.delete(row)
            }
            repaired = context.hasChanges
            try beforeSave()
            try context.save()
        } catch { context.rollback(); throw error }
        UserDefaults.standard.set(true, forKey: key)
        UserDefaults.standard.set(true, forKey: scrubKey)
        UserDefaults.standard.set(true, forKey: sweepKey)
        if repaired {
            do { try index.reconcile() } catch { index.reportFailure(error) }
        }
    }

    func configureIndex(ownJID: String, ownPushName: String) {
        let identity = "\(ownJID)|\(ownPushName)"
        guard indexIdentity != identity else { return }
        indexIdentity = identity
        index.setOwnBareJID(ownJID)
        index.setOwnPushName(ownPushName)
        index.setCanonicalizer(canonicalize)
        do { try index.reconcile() } catch { index.reportFailure(error) }
    }

    private func stash(_ mutation: MessageMutation) {
        let id = mutation.id
        if pendingMutations[id] == nil { pendingOrder.append(id) }
        // Bound both unknown target count and repeated updates for one target.
        var pending = pendingMutations[id] ?? []
        pending.append(mutation)
        if pending.count > 32 { pending.removeFirst() }
        pendingMutations[id] = pending
        if pendingOrder.count > 256 { pendingMutations.removeValue(forKey: pendingOrder.removeFirst()) }
    }

    // Only the initial state is prefetched. Inserts and purges update this
    // table in event order, so a mutation cannot see a later message early.
    private func existingMessages(for operations: [Operation]) throws -> [String: PersistedMessage] {
        var ids: Set<String> = []
        for operation in operations {
            switch operation {
            case .message(let message): ids.insert(message.id)
            case .mutation(let mutation): ids.insert(mutation.id)
            case .receipt(let receipt): ids.formUnion(receipt.messageIDs)
            case .reaction, .vote, .purgeChat: break
            }
        }
        var rows: [String: PersistedMessage] = [:]
        try SQLiteDedupe.forEachIDBatch(Array(ids)) { keys in
            let descriptor = FetchDescriptor<PersistedMessage>(predicate: #Predicate { keys.contains($0.id) })
            for row in try context.fetch(descriptor) { rows[row.id] = row }
        }
        return rows
    }

    private func apply(_ reaction: BridgeReaction) throws -> String? {
        let key = "\(reaction.targetMessageID)|\(reaction.senderJID)"
        let existing = try context.fetch(FetchDescriptor<PersistedReaction>(
            predicate: #Predicate { $0.compositeKey == key })).first
        let timestamp = Date(timeIntervalSince1970: TimeInterval(reaction.timestamp))
        if let existing, existing.timestamp > timestamp { return nil }
        if reaction.emoji.isEmpty {
            guard let existing else { return nil }
            context.delete(existing)
        } else if let existing {
            existing.emoji = reaction.emoji
            existing.timestamp = timestamp
            existing.chatJID = canonicalize(reaction.chatJID)
        } else {
            context.insert(PersistedReaction(
                chatJID: canonicalize(reaction.chatJID),
                targetMessageID: reaction.targetMessageID, senderJID: reaction.senderJID,
                emoji: reaction.emoji, timestamp: timestamp))
        }
        return key
    }

    private func applyVote(chat: String, message: String, voter: String, hashes: [String], at: Date) throws -> Vote? {
        let chat = canonicalize(chat)
        let voter = canonicalize(voter)
        let key = "\(message)|\(voter)"
        let json = String(data: try JSONEncoder().encode(hashes), encoding: .utf8)!
        if let row = try context.fetch(FetchDescriptor<PersistedPollVote>(
            predicate: #Predicate { $0.compositeKey == key })).first {
            guard row.timestamp <= at else { return nil }
            row.optionHashesJSON = json
            row.timestamp = at
            row.chatJID = chat
        } else {
            context.insert(PersistedPollVote(chatJID: chat, pollMessageID: message,
                                            voterJID: voter, optionHashesJSON: json, timestamp: at))
        }
        return Vote(chat: chat, message: message, voter: voter, hashes: hashes)
    }

    private func apply(_ mutation: MessageMutation, to row: PersistedMessage) throws {
        switch mutation {
        case .delivery(_, let status):
            if UIMessage.Status(delivery: status).sortOrder > UIMessage.Status(delivery: row.deliveryStatus).sortOrder {
                row.deliveryStatus = status
            }
        case .mediaPath(_, let path):
            if !row.viewOnceLocked { row.mediaPath = path }
        case .mediaExpired(_, let expired):
            row.mediaExpired = expired
        case .mediaRetry(_, let path):
            guard let path else { row.mediaExpired = true; return }
            if let old = row.mediaRefJSON {
                var ref = try JSONSerialization.jsonObject(with: Data(old.utf8)) as? [String: Any] ?? [:]
                ref["direct_path"] = path
                row.mediaRefJSON = String(data: try JSONSerialization.data(withJSONObject: ref), encoding: .utf8)
                row.mediaExpired = false
            }
        case .viewOnce:
            if row.isViewOnce, !row.viewOnceLocked {
                row.viewOnceLocked = true
                row.viewOnceRevealedAt = .now
                row.mediaCaption = nil
                row.mediaPath = nil
            }
        case .localDelete:
            row.locallyDeleted = true
        case .revoke(_, _, let by, let at):
            if row.revokedAt == nil || row.revokedAt! <= at {
                row.revokedAt = at
                row.revokedBy = by
            }
        case .messagePin(_, _, let pinned, let at):
            row.pinnedAt = pinned ? at : nil
        case .star(_, _, let starred, let at):
            row.starredAt = starred ? at : nil
        case .edit(_, _, let text, let at):
            if row.editedAt == nil || row.editedAt! <= at {
                row.text = text
                row.editedAt = at
            }
        }
    }
}
