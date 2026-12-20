import AppKit
import SwiftData

struct HistoryAnchor: Sendable, Equatable {
    let jid: String
    let msgID: String
    let senderJID: String
    let fromMe: Bool
    let tsUnix: Int64
}

/// Values cross the task boundary. Every fetch uses a context local to the read.
struct ConversationHistoryReader: Sendable {
    let chatJID: String
    let container: ModelContainer
    let client: WAClient

    enum Anchor: Sendable {
        case oldest, newest, message(String)
    }

    func anchor(_ position: Anchor) async throws -> HistoryAnchor? {
        try await Task.detached(priority: .userInitiated) {
            try Self.anchor(position, chatJID: chatJID, in: ModelContext(container))
        }.value
    }

    static func backfillTargets(in container: ModelContainer) async throws -> (anchors: [HistoryAnchor], empty: [String]) {
        try await Task.detached(priority: .userInitiated) {
            let context = ModelContext(container)
            let chats = try context.fetch(FetchDescriptor<PersistedChat>(
                sortBy: [SortDescriptor(\.lastTimestamp, order: .reverse)]))
            var anchors: [HistoryAnchor] = []
            var empty: [String] = []
            for chat in chats {
                if let oldest = try anchor(.oldest, chatJID: chat.jid, in: context) {
                    anchors.append(oldest)
                } else if !chat.isCommunityParent,
                          chat.lastTimestamp.timeIntervalSince1970 > 0 || chat.lastMessageID != nil || chat.unread > 0 {
                    // The sidebar also persists address-book contacts with no conversation.
                    empty.append(chat.jid)
                }
            }
            return (anchors, empty)
        }.value
    }

    private static func anchor(_ position: Anchor, chatJID jid: String, in context: ModelContext) throws -> HistoryAnchor? {
        var descriptor: FetchDescriptor<PersistedMessage>
        switch position {
        case .message(let id):
            descriptor = FetchDescriptor(predicate: #Predicate { $0.chatJID == jid && $0.id == id })
        case .oldest, .newest:
            let order: SortOrder
            if case .oldest = position { order = .forward } else { order = .reverse }
            descriptor = FetchDescriptor(predicate: #Predicate { $0.chatJID == jid },
                sortBy: [SortDescriptor(\.timestamp, order: order), SortDescriptor(\.id, order: order)])
        }
        descriptor.fetchLimit = 1
        guard let row = try context.fetch(descriptor).first else { return nil }
        return HistoryAnchor(jid: jid, msgID: row.id, senderJID: row.senderJID,
                             fromMe: row.fromMe, tsUnix: Int64(row.timestamp.timeIntervalSince1970))
    }

    struct MediaInfo: Sendable {
        let kind: String
        let fileName: String?
        let ref: String?
        let expired: Bool
        let sender: String
        let fromMe: Bool
    }

    func mediaInfo(id: String) async -> MediaInfo? {
        await Task.detached(priority: .userInitiated) {
            let context = ModelContext(container)
            let jid = chatJID
            let descriptor = FetchDescriptor<PersistedMessage>(predicate: #Predicate { $0.chatJID == jid && $0.id == id })
            guard let row = try? context.fetch(descriptor).first,
                  !row.viewOnceLocked, !row.locallyDeleted, row.revokedAt == nil else { return nil }
            return MediaInfo(kind: row.kind, fileName: row.mediaFileName, ref: row.mediaRefJSON,
                             expired: row.mediaExpired, sender: row.senderJID, fromMe: row.fromMe)
        }.value
    }

    func window(targetID: String, before: Int, after: Int) -> [UIMessage]? {
        let jid = chatJID
        let context = ModelContext(container)
        let target = FetchDescriptor<PersistedMessage>(predicate: #Predicate {
            $0.chatJID == jid && $0.id == targetID
        })
        guard let row = try? context.fetch(target).first else { return nil }
        let ts = row.timestamp
        var result: [UIMessage] = []
        if before > 0 {
            var descriptor = FetchDescriptor<PersistedMessage>(predicate: #Predicate {
                $0.chatJID == jid && ($0.timestamp < ts || ($0.timestamp == ts && $0.id < targetID))
            }, sortBy: [SortDescriptor(\.timestamp, order: .reverse), SortDescriptor(\.id, order: .reverse)])
            descriptor.fetchLimit = before
            result = ((try? context.fetch(descriptor)) ?? []).reversed().map(\.uiMessage)
        }
        result.append(row.uiMessage)
        if after > 0 {
            var descriptor = FetchDescriptor<PersistedMessage>(predicate: #Predicate {
                $0.chatJID == jid && ($0.timestamp > ts || ($0.timestamp == ts && $0.id > targetID))
            }, sortBy: [SortDescriptor(\.timestamp), SortDescriptor(\.id)])
            descriptor.fetchLimit = after
            result += ((try? context.fetch(descriptor)) ?? []).map(\.uiMessage)
        }
        return result
    }

    private static func page(in context: ModelContext, chatJID jid: String,
                             before cursor: ConversationHistoryCursor?, limit: Int)
        -> (rows: [PersistedMessage], cursor: ConversationHistoryCursor?, more: Bool) {
        let predicate: Predicate<PersistedMessage>
        if let cursor {
            let timestamp = cursor.timestamp
            let id = cursor.messageID
            predicate = #Predicate {
                $0.chatJID == jid && ($0.timestamp < timestamp || ($0.timestamp == timestamp && $0.id < id))
            }
        } else {
            predicate = #Predicate { $0.chatJID == jid }
        }
        var descriptor = FetchDescriptor(predicate: predicate, sortBy: [
            SortDescriptor(\.timestamp, order: .reverse), SortDescriptor(\.id, order: .reverse)
        ])
        let count = max(1, limit)
        descriptor.fetchLimit = count + 1
        let rows = (try? context.fetch(descriptor)) ?? []
        let slice = rows.prefix(count)
        // Advance past hidden protocol rows too, including an entirely hidden page.
        let next = slice.last.map { ConversationHistoryCursor(timestamp: $0.timestamp, messageID: $0.id) }
        let visible = slice.reversed().filter {
            $0.kind != "reaction" && $0.kind != "protocol" && ($0.kind != "system" || !($0.text ?? "").isEmpty)
        }
        return (visible, next, rows.count > count)
    }

    static func buildEarlierSnapshot(
        chatJID jid: String, container: ModelContainer, cursor: ConversationHistoryCursor,
        prewarmJIDs: @Sendable ([String]) -> Void = { _ in }, limit: Int
    ) -> ConversationEarlierSnapshot {
        let context = ModelContext(container)
        let page = page(in: context, chatJID: jid, before: cursor, limit: limit)
        let messages = page.rows.map(\.uiMessage)
        prewarmJIDs(Array(Set(messages.map { JIDNormalize.bare($0.senderJID) })))
        return .init(messages: messages, olderCursor: page.cursor, hasMoreStoredHistory: page.more)
    }

    static func buildHistorySnapshot(
        chatJID jid: String,
        container: ModelContainer,
        canonicalize: @Sendable (String) -> String,
        prewarmJIDs: @Sendable ([String]) -> Void = { _ in },
        limit: Int
    ) -> ConversationHistorySnapshot {
        let context = ModelContext(container)
        let t1 = CFAbsoluteTimeGetCurrent()
        let page = page(in: context, chatJID: jid, before: nil, limit: limit)
        let t2 = CFAbsoluteTimeGetCurrent()
        let displayable = page.rows
        let messages = displayable.map(\.uiMessage)
        prewarmJIDs(Array(Set(messages.map {
            JIDNormalize.bare($0.senderJID)
        })))
        var receiptStatus: [String: UIMessage.Status] = [:]
        for p in displayable where p.fromMe {
            receiptStatus[p.id] = UIMessage.Status(delivery: p.deliveryStatus)
        }

        var pushNames: [String: String] = [:]
        for p in displayable where !p.fromMe {
            if let push = p.senderPushName, !push.isEmpty {
                pushNames[p.senderJID] = push
            }
        }

        let ids = Set(displayable.map { $0.id })
        let rxDescriptor = FetchDescriptor<PersistedReaction>(
            predicate: #Predicate { ids.contains($0.targetMessageID) })
        var reactionsBySender: [String: [String: String]] = [:]
        if let rxRows = try? context.fetch(rxDescriptor) {
            for r in rxRows {
                var byHash = reactionsBySender[r.targetMessageID] ?? [:]
                byHash[r.senderJID] = r.emoji
                reactionsBySender[r.targetMessageID] = byHash
            }
        }

        var pollVotes: [String: [String: Set<String>]] = [:]
        let pollIDs = Set(displayable.filter { $0.kind == "poll" }.map { $0.id })
        if !pollIDs.isEmpty {
            let pvDescriptor = FetchDescriptor<PersistedPollVote>(
                predicate: #Predicate { pollIDs.contains($0.pollMessageID) })
            if let pvRows = try? context.fetch(pvDescriptor) {
                for v in pvRows {
                    guard let data = v.optionHashesJSON.data(using: .utf8),
                          let hashes = try? JSONDecoder().decode([String].self, from: data)
                    else { continue }
                    var byHash = pollVotes[v.pollMessageID] ?? [:]
                    for h in hashes {
                        var set = byHash[h] ?? []
                        set.insert(v.voterJID)
                        byHash[h] = set
                    }
                    pollVotes[v.pollMessageID] = byHash
                }
            }
        }

        let mediaBase = AppPaths.mediaCacheURL(for: container.configurations.first!.url)
        var localPaths: [String: String] = [:]
        var downloadErrors: [String: String] = [:]
        var downloadTargets: [ConversationHistorySnapshot.DownloadTarget] = []
        var expiredOnLoad: [ConversationHistorySnapshot.ExpiredEntry] = []
        let downloadable: Set<String> = ["image", "sticker", "video", "audio", "document"]
        for p in displayable where !p.viewOnceLocked && !p.locallyDeleted && p.revokedAt == nil {
            if let path = p.mediaPath, FileManager.default.fileExists(atPath: path) {
                localPaths[p.id] = path
                continue
            }
            guard downloadable.contains(p.kind) else { continue }

            if let cached = Self.cachedFilePath(
                id: p.id, kind: p.kind, mediaFileName: p.mediaFileName, base: mediaBase) {
                localPaths[p.id] = cached
                continue
            }
            if p.mediaExpired {
                downloadErrors[p.id] = "media expired"
                expiredOnLoad.append(.init(id: p.id, timestamp: p.timestamp))
                continue
            }

            guard let refJSON = p.mediaRefJSON else {
                downloadErrors[p.id] = "no download info (re-pair to refresh)"
                continue
            }
            downloadTargets.append(
                .init(id: p.id, kind: p.kind, refJSON: refJSON, fileName: p.mediaFileName))
        }

        // Each failed download may wake the phone with a retry request.
        let maxAutoDownloads = 12
        if downloadTargets.count > maxAutoDownloads {
            let trimmed = Array(downloadTargets.suffix(maxAutoDownloads))
            let skipped = downloadTargets.dropLast(maxAutoDownloads)
            for t in skipped {
                downloadErrors[t.id] = "tap to load"
            }
            downloadTargets = trimmed
        }

        let pcDescriptor = FetchDescriptor<PersistedChat>(
            predicate: #Predicate { $0.jid == jid })
        let unread = (try? context.fetch(pcDescriptor))?.first?.unread ?? 0
        var initialAnchorID: String?
        var unreadInboundIDs: Set<String> = []
        if unread > 0 && !messages.isEmpty {
            if unread <= messages.count {
                let firstUnreadIdx = messages.count - unread
                initialAnchorID = messages[firstUnreadIdx].id
            } else {
                initialAnchorID = messages.first?.id
            }
        } else {
            initialAnchorID = messages.last?.id
        }
        if unread > 0 {
            let inbound = messages.filter { !$0.fromMe }
            let take = min(unread, inbound.count)
            for m in inbound.suffix(take) {
                unreadInboundIDs.insert(m.id)
            }
        }
        var preheatThumbs: [String: PreheatImage] = [:]
        var preheatVideoThumbs: [String: PreheatImage] = [:]
        for row in displayable.reversed() {
            if preheatThumbs.count >= 20 && preheatVideoThumbs.count >= 20 { break }
            guard let path = localPaths[row.id] else { continue }
            if row.kind == "video", preheatVideoThumbs.count < 20 {
                let url = VideoThumbnailView.cachePath(for: path)
                preheatVideoThumbs[path] = preheat(url, maxPixel: ThumbnailCache.videoThumbMaxPixelExternal)
            } else if (row.kind == "image" || row.kind == "sticker"), preheatThumbs.count < 20 {
                preheatThumbs[path] = preheat(URL(fileURLWithPath: path), maxPixel: ThumbnailCache.imageBubbleMaxPixelExternal)
            }
        }

        var preheatAvatars: [String: PreheatImage] = [:]
        var seenSenderRaw: Set<String> = []
        var seenAvatarKeys: Set<String> = []
        for message in messages.reversed() {
            if preheatAvatars.count >= 60 { break }
            // Deduplicate raw senders before crossing the bridge to resolve LIDs.
            guard seenSenderRaw.insert(message.senderJID).inserted else { continue }
            let key = canonicalize(message.senderJID)
            guard seenAvatarKeys.insert(key).inserted else { continue }
            let url = AvatarCache.cachedURL(for: key, mediaBase: mediaBase)
            preheatAvatars[url.path] = preheat(url, maxPixel: ThumbnailCache.avatarMaxPixelExternal)
        }
        let t3 = CFAbsoluteTimeGetCurrent()
        return ConversationHistorySnapshot(
            messages: messages,
            olderCursor: page.cursor,
            hasMoreStoredHistory: page.more,
            receiptStatus: receiptStatus,
            reactionsBySender: reactionsBySender,
            pollVotes: pollVotes,
            localPaths: localPaths,
            preheatThumbs: preheatThumbs,
            preheatVideoThumbs: preheatVideoThumbs,
            preheatAvatars: preheatAvatars,
            initialAnchorID: initialAnchorID,
            unreadInboundIDs: unreadInboundIDs,
            downloadTargets: downloadTargets,
            downloadErrors: downloadErrors,
            expiredOnLoad: expiredOnLoad,
            pushNames: pushNames,
            timings: .init(
                fetchMs: (t2 - t1) * 1000,
                mapMs: (t3 - t2) * 1000,
                totalMs: (t3 - t1) * 1000,
                rowCount: messages.count))
    }
    private static func preheat(_ url: URL, maxPixel: Int) -> PreheatImage? {
        let cap = 5 * 1024 * 1024
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= cap,
              let data = try? Data(contentsOf: url), data.count <= cap,
              let image = ThumbnailCache.decode(data: data, maxPixel: maxPixel) else { return nil }
        return PreheatImage(image)
    }

    static func cachedFilePath(
        id: String, kind: String, mediaFileName: String?, base: URL
    ) -> String? {
        guard !id.contains("/") else { return nil }
        let fm = FileManager.default
        var candidates: [String] = []
        if kind == "document", let fn = mediaFileName {
            let e = (fn as NSString).pathExtension.lowercased()
            if !e.isEmpty { candidates.append(e) }
        }
        switch kind {
        case "image":    candidates.append(contentsOf: ["jpg", "png", "webp", "gif"])
        case "video":    candidates.append(contentsOf: ["mp4", "mov", "webm"])
        case "audio":    candidates.append(contentsOf: ["ogg", "mp3", "m4a", "opus", "wav"])
        case "sticker":  candidates.append("webp")
        case "document": candidates.append(contentsOf: ["pdf", "bin"])
        default:         candidates.append("bin")
        }
        for ext in candidates {
            let path = base.appendingPathComponent("\(id).\(ext)").path
            if fm.fileExists(atPath: path) { return path }
        }
        return nil
    }
}
