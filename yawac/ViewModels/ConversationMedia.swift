import Foundation
import Observation

/// Owns the downloads and phone retries for one visible conversation.
/// The account cache can finish a shared download after this view has closed.
@Observable @MainActor
final class ConversationMedia {
    private(set) var localPaths: [String: String] = [:]
    private(set) var downloadErrors: [String: String] = [:]
    @ObservationIgnored weak var session: SessionViewModel?
    private let reader: ConversationHistoryReader?
    private let cache: MediaCache?
    @ObservationIgnored private var jobs: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var batch: Task<Void, Never>?

    init(reader: ConversationHistoryReader?, cache: MediaCache?) {
        self.reader = reader
        self.cache = cache
    }

    func cancel() {
        batch?.cancel()
        batch = nil
        for task in jobs.values { task.cancel() }
        jobs.removeAll()
    }

    func reset() {
        cancel()
        localPaths.removeAll()
        downloadErrors.removeAll()
    }

    private func remove(_ id: String) {
        jobs.removeValue(forKey: id)?.cancel()
        localPaths[id] = nil
        downloadErrors[id] = nil
    }

    func recordSent(id: String, path: String) {
        localPaths[id] = path
        downloadErrors[id] = nil
    }

    func reference(for id: String) async -> String? {
        await reader?.mediaInfo(id: id)?.ref
    }

    func apply(_ snapshot: ConversationHistorySnapshot, visible: [UIMessage]) {
        let unavailable = Set(visible.lazy.filter { $0.viewOnceLocked || $0.locallyDeleted || $0.revokedAt != nil }.map(\.id))
        for (id, path) in snapshot.localPaths where !unavailable.contains(id) && localPaths[id] == nil {
            localPaths[id] = path
        }
        for (id, error) in snapshot.downloadErrors where !unavailable.contains(id) &&
            jobs[id] == nil && localPaths[id] == nil && downloadErrors[id] == nil {
            downloadErrors[id] = error
        }
        for target in snapshot.downloadTargets where !unavailable.contains(target.id) &&
            jobs[target.id] == nil && localPaths[target.id] == nil && downloadErrors[target.id] == nil {
            download(id: target.id, kind: target.kind, ref: target.refJSON, fileName: target.fileName)
        }

        // One history burst per open chat. Use the oldest expired message
        // as anchor but limit retries to the most recent twelve.
        let expired = snapshot.expiredOnLoad.filter {
            !unavailable.contains($0.id) && downloadErrors[$0.id] == "media expired"
        }.sorted { $0.timestamp > $1.timestamp }
        guard batch == nil, let reader, let recovery = session?.recovery, let anchor = expired.last else { return }
        let ids = expired.prefix(12).map(\.id)
        batch = Task { [weak self] in
            guard (try? await recovery.requestHistory(.expiredMedia(anchor.id), for: reader)) == true else { return }
            guard !Task.isCancelled, let self else { return }
            for id in ids where downloadErrors[id] == "media expired" {
                reload(id: id, source: .backfill)
            }
        }
    }

    func apply(rows: [UIMessage], incoming: [MessageWriter.WriteOutcome], retries: [String: Bool]) {
        var unavailable: Set<String> = []
        for row in rows {
            if row.viewOnceLocked || row.locallyDeleted || row.revokedAt != nil {
                unavailable.insert(row.id)
                remove(row.id)
            } else if let ok = retries[row.id] {
                applyRetry(id: row.id, ok: ok)
            }
        }
        for item in incoming where !item.deleted && !unavailable.contains(item.id) && retries[item.id] == nil {
            receive(item.message)
        }
    }

    private func receive(_ message: BridgeMessage) {
        let id = message.id
        guard let media = message.media, let ref = media.ref?.json,
              ["image", "sticker", "video", "audio", "document"].contains(message.kind),
              localPaths[id] == nil, jobs[id] == nil else { return }
        if let size = media.sizeBytes, size > 100 * 1024 * 1024 {
            downloadErrors[id] = String(format: "Too large (%.1f MB)", Double(size) / (1024 * 1024))
            return
        }
        download(id: id, kind: message.kind, ref: ref, fileName: media.fileName)
    }

    func retryHandler(for message: UIMessage) -> (() -> Void)? {
        let id = message.id
        guard case .media = message.body, downloadErrors[id] != nil,
              !message.viewOnceLocked, !message.locallyDeleted, message.revokedAt == nil else { return nil }
        return { [weak self] in self?.reload(id: id, source: .manual) }
    }

    private func applyRetry(id: String, ok: Bool) {
        guard ok else {
            jobs.removeValue(forKey: id)?.cancel()
            downloadErrors[id] = "media expired"
            return
        }
        reload(id: id, source: .phoneRetry)
    }

    private enum RetrySource { case manual, backfill, phoneRetry }

    private func reload(id: String, source: RetrySource) {
        guard let reader else { return }
        jobs[id]?.cancel()
        downloadErrors[id] = nil
        jobs[id] = Task { [weak self] in
            defer { if !Task.isCancelled { self?.jobs[id] = nil } }
            guard var info = await reader.mediaInfo(id: id), !Task.isCancelled else { return }
            if info.expired && source == .manual {
                self?.downloadErrors[id] = "asking phone to re-upload…"
                do {
                    guard try await self?.session?.recovery?.requestHistory(.manualMedia(id), for: reader) == true else { return }
                } catch {
                    if !Task.isCancelled { self?.downloadErrors[id] = "backfill failed: \(error.localizedDescription)" }
                    return
                }
                guard let fresh = await reader.mediaInfo(id: id), !Task.isCancelled else { return }
                info = fresh
            }
            guard let ref = info.ref else {
                self?.downloadErrors[id] = "no download info (re-pair to refresh)"
                return
            }
            if info.expired {
                guard await self?.commit(.mediaExpired(id: id, expired: false), id: id) == true else { return }
            }
            guard !Task.isCancelled else { return }
            await self?.fetch(id: id, kind: info.kind, ref: ref, fileName: info.fileName,
                              afterPhoneRetry: source == .phoneRetry)
        }
    }

    private func download(id: String, kind: String, ref: String, fileName: String?) {
        jobs[id]?.cancel()
        jobs[id] = Task { [weak self] in
            defer { if !Task.isCancelled { self?.jobs[id] = nil } }
            await self?.fetch(id: id, kind: kind, ref: ref, fileName: fileName)
        }
    }

    private func fetch(id: String, kind: String, ref: String, fileName: String?,
                       afterPhoneRetry: Bool = false) async {
        guard !Task.isCancelled, let cache, let reader else { return }
        let ext = extensionFor(kind: kind, refJSON: ref, fileName: fileName)
        downloadErrors[id] = nil
        let result = await cache.ensure(messageID: id, ext: ext, refJSON: ref, using: reader.client)
        guard !Task.isCancelled else { return }
        switch result {
        case .file(let url):
            guard await commit(.mediaPath(id: id, path: url.path), id: id), !Task.isCancelled else { return }
            localPaths[id] = url.path
            downloadErrors[id] = nil
        case .failed(let reason):
            await handleFailure(id: id, reason: reason, afterPhoneRetry: afterPhoneRetry)
        case .missingRef:
            downloadErrors[id] = "no ref"
        }
    }

    private func commit(_ mutation: MessageWriter.MessageMutation, id: String) async -> Bool {
        guard let session, let reader, !Task.isCancelled else { return false }
        do {
            let result = try await session.commit(.mutation(mutation), from: reader.client)
            return result.changed.contains {
                $0.id == id && $0.chatJID == reader.chatJID && !$0.viewOnceLocked && !$0.locallyDeleted && $0.revokedAt == nil
            }
        } catch {
            if !Task.isCancelled { downloadErrors[id] = "Couldn't save media: \(error.localizedDescription)" }
            return false
        }
    }

    private func handleFailure(id: String, reason: String, afterPhoneRetry: Bool) async {
        downloadErrors[id] = reason
        guard let reader, let recovery = session?.recovery else { return }
        do {
            let action = try await recovery.recoverMedia(id: id, reason: reason,
                                                        afterPhoneRetry: afterPhoneRetry, for: reader)
            guard !Task.isCancelled else { return }
            switch action {
            case .requested:
                downloadErrors[id] = "asking phone to re-upload…"
            case .expired:
                if await commit(.mediaExpired(id: id, expired: true), id: id), !Task.isCancelled {
                    downloadErrors[id] = "media expired"
                }
            case .none:
                break
            }
        } catch {
            if !Task.isCancelled { downloadErrors[id] = "retry request failed: \(error.localizedDescription)" }
        }
    }

    private func extensionFor(kind: String, refJSON: String, fileName: String?) -> String {
        switch kind {
        case "image":   return mimeExt(refJSON: refJSON, fallback: "jpg", prefix: "image/")
        case "video":   return mimeExt(refJSON: refJSON, fallback: "mp4", prefix: "video/")
        case "audio":   return mimeExt(refJSON: refJSON, fallback: "ogg", prefix: "audio/")
        case "sticker": return "webp"
        case "document":
            if let fileName {
                let ext = (fileName as NSString).pathExtension
                if !ext.isEmpty { return ext.lowercased() }
            }
            return mimeExt(refJSON: refJSON, fallback: "bin", prefix: "")
        default:
            return "bin"
        }
    }

    private func mimeExt(refJSON: String, fallback: String, prefix: String) -> String {
        guard let data = refJSON.data(using: .utf8),
              let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let mime = dict["mimetype"] as? String,
              !mime.isEmpty else { return fallback }
        switch mime.lowercased() {
        case "image/jpeg":  return "jpg"
        case "image/png":   return "png"
        case "image/gif":   return "gif"
        case "image/webp":  return "webp"
        case "video/mp4":   return "mp4"
        case "video/quicktime": return "mov"
        case "video/webm":  return "webm"
        case "audio/mpeg":  return "mp3"
        case "audio/ogg":   return "ogg"
        case "audio/mp4":   return "m4a"
        case "audio/wav":   return "wav"
        case "audio/ogg; codecs=opus": return "opus"
        case "application/pdf":  return "pdf"
        case "application/zip":  return "zip"
        case "application/msword": return "doc"
        case "application/vnd.openxmlformats-officedocument.wordprocessingml.document": return "docx"
        case "application/vnd.ms-excel": return "xls"
        case "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet": return "xlsx"
        case "text/plain":  return "txt"
        default:
            // Use the subtype as a last resort (e.g. "application/foo" → "foo").
            if let slash = mime.firstIndex(of: "/") {
                let sub = mime[mime.index(after: slash)...]
                let cleaned = sub.split(separator: ";").first.map(String.init) ?? String(sub)
                if !cleaned.isEmpty { return cleaned }
            }
            return fallback
        }
    }

}
