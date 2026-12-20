import SwiftData
import Foundation
import Testing
@testable import yawac

@MainActor
struct EmptyHistoryTests {
    private final class Phone: WAClient {
        private let lock = NSLock()
        nonisolated(unsafe) private var calls: [String] = []
        nonisolated var requests: [String] { lock.withLock { calls } }

        override nonisolated func requestRecentHistory(chatJID: String, count: Int) throws {
            lock.withLock { calls.append("recent \(chatJID)") }
        }

        override nonisolated func requestOlderHistory(chatJID: String, oldestMsgID: String, oldestSenderJID: String,
                                                     oldestFromMe: Bool, oldestTimestampSec: Int64, count: Int) throws {
            lock.withLock { calls.append("older \(oldestMsgID)") }
        }
    }

    private let jid = "100@s.whatsapp.net"

    private func withRecovery(_ body: (RecoveryCoordinator, Phone, ModelContainer) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let phone = try Phone(dbPath: root.appendingPathComponent("dev.sqlite").path)
        let store = try ModelContainer(for: PersistedMessage.self, PersistedChat.self,
                                       configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let prefix = UUID().uuidString
        defer { UserDefaults.standard.removeObject(forKey: prefix + "historyBackfillCompleted") }
        let recovery = RecoveryCoordinator(client: phone, container: store, preference: { prefix + $0 })
        recovery.historySleep = { _ in }
        try await body(recovery, phone, store)
        await recovery.stop()
    }

    @Test func openingAnEmptyChatCanRecoverBeforeAnyHistoryArrives() async throws {
        try await withRecovery { recovery, phone, _ in
            await recovery.requestRecentHistoryIfNeeded(for: jid, emptyChat: true)
            #expect(phone.requests == ["recent \(jid)"])
            recovery.receivedChunk(type: "INITIAL_BOOTSTRAP", progress: 100, messages: 0)
            #expect(!recovery.historyBackfillCompleted)
            await recovery.requestRecentHistoryIfNeeded(for: jid, emptyChat: true)
            #expect(phone.requests == ["recent \(jid)"])
            recovery.receivedChunk(type: "RECENT", progress: 100, messages: 12)
            #expect(recovery.historyBackfillCompleted)
        }
    }

    @Test func manualRetryWorksAfterAnUnansweredRequest() async throws {
        try await withRecovery { recovery, phone, store in
            let reader = ConversationHistoryReader(chatJID: jid, container: store, client: phone)
            let history = ConversationHistory(reader: reader, writer: nil)
            history.recovery = recovery
            for _ in 0..<2 {
                history.loadOlder(allowPhone: true, insert: { _ in false }, failed: { Issue.record($0) })
                let deadline = ContinuousClock.now + .seconds(2)
                while history.loadingOlder, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(5))
                }
                #expect(!history.olderUnavailable)
            }
            #expect(phone.requests == ["recent \(jid)", "recent \(jid)"])
        }
    }

    @Test func fullSyncSeedsEmptyChatsAndPaginatesFromTheFirstReply() async throws {
        try await withRecovery { recovery, phone, store in
            let context = store.mainContext
            context.insert(PersistedChat(jid: jid, name: "Chat", lastTimestamp: .now))
            context.insert(PersistedChat(jid: "200@s.whatsapp.net", name: "Contact", lastTimestamp: Date(timeIntervalSince1970: 0)))
            try context.save()
            recovery.fullHistoryRequest = {}
            recovery.historySleep = { duration in
                if duration == .seconds(60), phone.requests == ["recent \(jid)"] {
                    context.insert(PersistedMessage(id: "first", chatJID: jid, senderJID: jid, fromMe: false,
                                                    timestamp: .now, kind: "text", text: "First"))
                    try context.save()
                }
            }
            recovery.startFullHistorySync()
            await recovery.waitForFullHistorySync()
            #expect(phone.requests == ["recent \(jid)", "older first"])
        }
    }
}
