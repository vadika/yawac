import Foundation

/// A destination and its settings captured for one send. Only transport
/// failures throw. Once the server accepts a message it must not be retried.
@MainActor
struct MessageSender {
    struct Sent {
        let result: BridgeSendResult
        let message: UIMessage
        let saveError: SentMessageSaveError?
    }

    let session: SessionViewModel
    let client: WAClient
    let jid: String
    let seconds: Int32
    let directory: URL

    private func dispatch<T: Sendable>(_ send: @escaping @Sendable (WAClient, String, Int32) throws -> T) async throws -> T {
        try await Task.detached(priority: .userInitiated) { [client, jid, seconds] in
            try send(client, jid, seconds)
        }.value
    }

    private func record(_ result: BridgeSendResult, body: UIMessage.Body,
                        quote: BridgeMessage.Quoted? = nil, forwarded: Bool = false, ref: String? = nil,
                        viewOnce: Bool = false, albumID: String? = nil, albumIndex: Int? = nil) async -> Sent {
        var message = UIMessage(id: result.messageID, chatJID: jid, senderJID: "me", fromMe: true,
                                timestamp: Date(timeIntervalSince1970: Double(result.timestamp)), body: body)
        message.hasMediaReference = ref != nil
        message.quotedMessageID = quote?.messageID
        message.quotedSenderJID = quote?.senderJID
        message.quotedFromMe = quote?.fromMe ?? false
        message.quotedKind = quote?.kind
        message.quotedTextSnippet = quote?.snippet
        message.isForwarded = forwarded
        message.isViewOnce = viewOnce
        message.albumID = albumID
        message.albumIndex = albumIndex
        let payload = BridgeMessage(outgoing: message, ownJID: client.ownJID, mediaRefJSON: ref)
        do {
            try await session.recordOutgoing(payload, from: client)
            return Sent(result: result, message: message, saveError: nil)
        } catch {
            return Sent(result: result, message: message, saveError: SentMessageSaveError(messageID: message.id, reason: error.localizedDescription))
        }
    }

    func text(_ body: String, mentions: [String] = [], quote: BridgeMessage.Quoted? = nil) async throws -> Sent {
        let result = try await dispatch { client, jid, seconds in
            if let quote {
                return try client.sendTextReply(jid, body, quotedID: quote.messageID, quotedSenderJID: quote.senderJID,
                    quotedFromMe: quote.fromMe, quotedKind: quote.kind, quotedSnippet: quote.snippet,
                    mentionedJIDs: mentions, ephemeralSeconds: seconds)
            }
            return try client.sendText(jid, body, mentionedJIDs: mentions, ephemeralSeconds: seconds)
        }
        return await record(result, body: .text(body), quote: quote)
    }

    func forwardText(_ text: String) async throws -> Sent {
        let result = try await dispatch { client, jid, seconds in
            try client.forwardText(jid, text: text, ephemeralSeconds: seconds)
        }
        return await record(result, body: .text(text), forwarded: true)
    }

    func forwardMedia(kind: String, ref: String, caption: String, fileName: String?) async throws -> Sent {
        let result = try await dispatch { client, jid, seconds in
            try client.forwardMedia(jid, refJSON: ref, caption: caption, fileName: fileName ?? "", ephemeralSeconds: seconds)
        }
        return await record(result, body: .media(kind: kind, caption: caption.isEmpty ? nil : caption,
                                                fileName: fileName, localPath: nil), forwarded: true, ref: ref)
    }

    func poll(question: String, options: [String], selectable: Int) async throws -> Sent {
        let result = try await dispatch { client, jid, seconds in
            try client.sendPollCreation(jid, question: question, options: options,
                                        selectableCount: selectable, ephemeralSeconds: seconds)
        }
        return await record(.init(messageID: result.messageID, timestamp: result.timestamp),
                            body: .poll(question: result.poll.question, options: result.poll.options,
                                        selectableCount: result.poll.selectableCount))
    }

    func location(_ location: LocationPayload) async throws -> Sent {
        let result = try await dispatch { client, jid, seconds in
            try client.sendLocation(chatJID: jid, latitude: location.lat, longitude: location.lng,
                                    name: location.name, address: location.address, ephemeralSeconds: seconds)
        }
        return await record(result, body: .location(location, isLive: false, sequence: nil))
    }

    func contacts(_ cards: [ContactPayload]) async throws -> Sent {
        let first = cards[0]
        let result = try await dispatch { client, jid, seconds in
            if cards.count == 1 {
                return try client.sendContact(chatJID: jid, vcard: first.vcard,
                                              displayName: first.displayName, ephemeralSeconds: seconds)
            }
            let extra = cards.count - 1
            let name = "\(first.displayName) and \(extra) other\(extra == 1 ? "" : "s")"
            return try client.sendContacts(chatJID: jid, displayName: name,
                                           vcards: cards.map(\.vcard), ephemeralSeconds: seconds)
        }
        return await record(result, body: cards.count == 1 ? .contact(first) : .contacts(cards))
    }

    func voiceNote(_ voice: VoiceRecorder.Result) async throws -> Sent {
        let (result, path) = try await dispatch { client, jid, seconds in
            let result = try client.sendVoiceNote(jid, path: voice.url.path, duration: Int32(voice.durationSec),
                                                  waveform: voice.waveform, ephemeralSeconds: seconds)
            let destination = directory.appendingPathComponent("voice-\(result.messageID).ogg")
            do {
                try FileManager.default.moveItem(at: voice.url, to: destination)
                return (result, destination.path)
            } catch {
                return (result, voice.url.path)
            }
        }
        return await record(result, body: .media(kind: "audio", caption: nil, fileName: nil,
                                                 localPath: path, waveform: voice.waveform, isPTT: true))
    }

    func attachment(url: URL, kind: String, caption: String, viewOnce: Bool) async throws -> Sent {
        let result = try await dispatch { client, jid, seconds in
            switch kind {
            case "image":
                return try client.sendImage(jid, path: url.path, caption: caption,
                                            ephemeralSeconds: seconds, viewOnce: viewOnce)
            case "video":
                return try client.sendVideo(jid, path: url.path, caption: caption,
                                            ephemeralSeconds: seconds, viewOnce: viewOnce)
            case "audio":
                return try client.sendAudio(jid, path: url.path, ephemeralSeconds: seconds)
            default:
                return try client.sendDocument(jid, path: url.path, caption: caption, ephemeralSeconds: seconds)
            }
        }
        return await recordFile(result, url: url, kind: kind, caption: caption, viewOnce: viewOnce)
    }

    func album(_ files: [BridgeAlbumFile], caption: String) async throws -> (items: [Sent], error: String?) {
        let result = try await dispatch { client, jid, seconds in
            try client.sendAlbum(jid, files: files, caption: caption, ephemeralSeconds: seconds)
        }
        var sent: [Sent] = []
        for (index, pair) in zip(files, result.items).enumerated() {
            sent.append(await recordFile(pair.1, url: URL(fileURLWithPath: pair.0.path), kind: pair.0.kind,
                                         caption: index == 0 ? caption : "", albumID: result.albumID, albumIndex: index))
        }
        return (sent, result.error)
    }

    private func recordFile(_ result: BridgeSendResult, url: URL, kind: String, caption: String,
                            viewOnce: Bool = false, albumID: String? = nil, albumIndex: Int? = nil) async -> Sent {
        let cached = await Task.detached(priority: .utility) {
            Self.cacheOutgoingMedia(url, messageID: result.messageID, dir: directory)
        }.value
        return await record(result, body: .media(kind: kind, caption: kind == "audio" || caption.isEmpty ? nil : caption,
            fileName: kind == "document" ? url.lastPathComponent : nil, localPath: cached),
            viewOnce: viewOnce, albumID: albumID, albumIndex: albumIndex)
    }

    func edit(id: String, body: String, mentions: [String]) async throws {
        _ = try await dispatch { client, jid, seconds in
            try client.editText(jid, id, body, mentionedJIDs: mentions, ephemeralSeconds: seconds)
        }
    }

    func react(id: String, sender: String, fromMe: Bool, emoji: String) async throws {
        _ = try await dispatch { client, jid, seconds in
            try client.sendReaction(chatJID: jid, targetMsgID: id, targetSenderJID: sender,
                                    targetFromMe: fromMe, emoji: emoji, ephemeralSeconds: seconds)
        }
    }

    func vote(id: String, sender: String, fromMe: Bool, hashes: [String], options: [BridgePollOption]) async throws {
        let author = fromMe ? client.ownJID : sender
        _ = try await dispatch { client, jid, seconds in
            try client.sendPollVote(chatJID: jid, pollMsgID: id, pollSenderJID: author, pollFromMe: fromMe,
                                    optionHashes: hashes, pollOptions: options, ephemeralSeconds: seconds)
        }
    }

    nonisolated private static func cacheOutgoingMedia(
        _ src: URL, messageID: String, dir: URL
    ) -> String {
        let ext = src.pathExtension.isEmpty ? "" : ".\(src.pathExtension)"
        let dest = dir.appendingPathComponent("out-\(messageID)\(ext)")
        try? FileManager.default.removeItem(at: dest)
        do {
            try FileManager.default.copyItem(at: src, to: dest)
            return dest.path
        } catch {
            return src.path
        }
    }
}
