import Foundation
import SwiftData
import Testing
@testable import yawac

@MainActor
struct OutgoingIntegrationTests {
    private let jid = "123@s.whatsapp.net"

    private final class Client: WAClient {
        struct Call: Equatable {
            let jid: String
            let body: String
            let seconds: Int32
        }

        // Calls are awaited serially before the test reads the capture.
        nonisolated(unsafe) var calls: [Call] = []
        nonisolated(unsafe) var fail = false
        nonisolated(unsafe) var beforeAcknowledgement: (@Sendable () -> Void)?
        nonisolated(unsafe) var replyID: String?

        override nonisolated func sendText(_ chatJID: String, _ body: String,
                                           mentionedJIDs: [String], ephemeralSeconds: Int32) throws -> BridgeSendResult {
            calls.append(Call(jid: chatJID, body: body, seconds: ephemeralSeconds))
            if fail { throw URLError(.notConnectedToInternet) }
            beforeAcknowledgement?()
            return BridgeSendResult(messageID: "sent-\(calls.count)", timestamp: 1_800_000_000 + Int64(calls.count))
        }

        override nonisolated func sendTextReply(_ chatJID: String, _ body: String, quotedID: String,
                                                quotedSenderJID: String, quotedFromMe: Bool, quotedKind: String,
                                                quotedSnippet: String, mentionedJIDs: [String],
                                                ephemeralSeconds: Int32) throws -> BridgeSendResult {
            replyID = quotedID
            return try sendText(chatJID, body, mentionedJIDs: mentionedJIDs, ephemeralSeconds: ephemeralSeconds)
        }

        override nonisolated func forwardText(_ chatJID: String, text: String,
                                              ephemeralSeconds: Int32) throws -> BridgeSendResult {
            try sendText(chatJID, text, mentionedJIDs: [], ephemeralSeconds: ephemeralSeconds)
        }
    }

    private func withSession(_ body: (SessionViewModel, Client, ModelContainer, ConversationViewModel) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let schema = Schema([PersistedMessage.self, PersistedChat.self, PersistedReaction.self,
                             PersistedPollVote.self, PersistedFolder.self])
        let container = try ModelContainer(for: schema, configurations:
            ModelConfiguration(schema: schema, url: directory.appendingPathComponent("messages.store")))
        let client = try Client(dbPath: directory.appendingPathComponent("bridge.sqlite").path)
        let session = SessionViewModel(container: container)
        await session.prepare(client: client, container: container)
        let list = try #require(session.chatList)
        list.upsertStubChat(jid: jid, displayName: "Test")
        let vm = ConversationViewModel(chatJID: jid, client: client, context: container.mainContext, session: session)
        session.currentConversation = vm
        try await body(session, client, container, vm)
        await session.stopSessionWork()
    }

    @Test func outgoingBaseline() async throws {
        try await withSession { session, _, container, _ in
            let writer = try #require(session.messageWriter)
            let rows = (0..<1500).map { i in
                BridgeMessage(outgoing: UIMessage(id: "seed-\(i)", chatJID: jid, senderJID: "me", fromMe: true,
                    timestamp: Date(timeIntervalSince1970: Double(1_700_000_000 + i)), body: .text("seed \(i)")), ownJID: "456")
            }
            let ingest = try await ContinuousClock().measure { _ = try await writer.enqueue(rows) }
            let url = container.configurations.first!.url
            let nextClient = try Client(dbPath: url.deletingLastPathComponent().appendingPathComponent("reopen.sqlite").path)
            await session.stopSessionWork()
            let prepare = await ContinuousClock().measure { await session.prepare(client: nextClient, container: container) }
            let vm = ConversationViewModel(chatJID: jid, client: nextClient, context: container.mainContext, session: session)
            session.currentConversation = vm
            let history = await ContinuousClock().measure {
                vm.loadHistory()
                await vm.history.waitForLoad()
            }
            #expect(vm.messages.count == ConversationHistory.initialLimit)
            let sends = try await ContinuousClock().measure {
                for i in 0..<25 { _ = try await session.sendText(chatJID: jid, body: "outgoing \(i)") }
            }
            print("Outgoing baseline, 1500 rows: write \(ingest), prepare \(prepare), open \(history), 25 sends \(sends)")
            #expect(nextClient.calls.count == 25)
            #expect(try ModelContext(container).fetchCount(FetchDescriptor<PersistedMessage>()) == 1525)
            #expect(session.chatList?.chats.first?.lastMessage == "outgoing 24")
            let index = MessageIndex(storeURL: container.configurations.first!.url)
            #expect(index.searchGlobal(query: "outgoing").count == 25)
        }
    }

    @Test func composerAndQuickSendUseCurrentTimer() async throws {
        try await withSession { session, client, container, vm async throws in
            await session.receive(.ephemeralTimerChanged(chatJID: jid, seconds: 86400, actorJID: jid, timestamp: 1))
            vm.draft = "  hello  "
            await vm.sendDraft()
            _ = try await session.sendText(chatJID: jid, body: "quick")
            await session.receive(.ephemeralTimerChanged(chatJID: jid, seconds: 0, actorJID: jid, timestamp: 2))
            vm.draft = "off"
            await vm.sendDraft()
            #expect(client.calls.map(\.seconds) == [86400, 86400, 0])
            #expect(vm.messages.map(\.id) == ["sent-1", "sent-2", "sent-3"])
            #expect(try ModelContext(container).fetchCount(FetchDescriptor<PersistedMessage>()) == 3)
            #expect(vm.draft.isEmpty)
        }
    }

    @Test func networkFailureRestoresDraft() async throws {
        try await withSession { _, client, container, vm async throws in
            client.fail = true
            vm.draft = "retry me"
            await vm.sendDraft()
            #expect(vm.draft == "retry me")
            #expect(vm.messages.isEmpty)
            #expect(vm.transientError != nil)
            #expect(try ModelContext(container).fetchCount(FetchDescriptor<PersistedMessage>()) == 0)
        }
    }

    @Test func notificationReplyWorksWithoutAConversation() async throws {
        try await withSession { session, client, container, _ in
            session.currentConversation = nil
            let router = NotificationRouter()
            router.session = session
            await session.receive(.ephemeralTimerChanged(chatJID: jid, seconds: 604800, actorJID: jid, timestamp: 5))
            try await router.reply(chatJID: "123:4@s.whatsapp.net", text: "inline")
            let row = try #require(ModelContext(container).fetch(FetchDescriptor<PersistedMessage>()).first)
            #expect(row.id == "sent-1")
            #expect(row.text == "inline")
            #expect(client.calls == [.init(jid: jid, body: "inline", seconds: 604800)])
            #expect(session.chatList?.chats.first?.unread == 0)
            client.fail = true
            await #expect(throws: URLError.self) { try await router.reply(chatJID: jid, text: "offline") }
            #expect(try ModelContext(container).fetchCount(FetchDescriptor<PersistedMessage>()) == 1)
        }
    }

    @Test func replyAndForwardUseTheirRespectiveDestinations() async throws {
        try await withSession { session, client, container, vm async throws in
            let destination = "456@s.whatsapp.net"
            session.chatList?.applyEphemeralTimer(chatJID: jid, seconds: 86400, timestamp: 4)
            session.chatList?.applyEphemeralTimer(chatJID: destination, seconds: 604800, timestamp: 5)
            session.chatList?.upsertStubChat(jid: destination, displayName: "Destination")
            vm.startReply(to: UIMessage(id: "parent", chatJID: jid, senderJID: jid, fromMe: false,
                                        timestamp: .now, body: .text("original")))
            vm.draft = "reply"
            await vm.sendDraft()
            let reply = try #require(vm.messages.first)
            #expect(client.replyID == "parent")
            #expect(reply.quotedTextSnippet == "original")
            vm.beginForward(reply)
            await vm.executeForward(to: destination) { _ in "Alice" }
            #expect(client.calls.map(\.seconds) == [86400, 604800])
            #expect(vm.messages.count == 1)
            let rows = try ModelContext(container).fetch(FetchDescriptor<PersistedMessage>())
            let forward = try #require(rows.first { $0.chatJID == destination })
            #expect(forward.isForwarded)
            #expect(forward.text == "Alice:\nreply")
            #expect(forward.quotedMessageID == nil)
        }
    }

    @Test func timerSurvivesRestartAndRejectsStaleHistory() async throws {
        try await withSession { session, _, container, _ in
            let list = try #require(session.chatList)
            list.applyEphemeralTimer(chatJID: jid, seconds: 86400, timestamp: 10)
            let url = container.configurations.first!.url
            let reopened = try ModelContainer(for: container.schema, configurations: ModelConfiguration(url: url))
            let restored = ChatListViewModel(client: nil, context: reopened.mainContext, bootstrap: false)
            await restored.runBootstrap()
            #expect(restored.expiration(for: jid) == 86400)
            restored.applyEphemeralTimer(chatJID: jid, seconds: 0, timestamp: 20)
            restored.applyEphemeralTimer(chatJID: jid, seconds: 86400, timestamp: 15)
            #expect(restored.expiration(for: jid) == 0)
            let row = try #require(ModelContext(reopened).fetch(FetchDescriptor<PersistedChat>()).first)
            #expect(row.ephemeralExpirationSeconds == 0)
            #expect(row.ephemeralUpdatedAt == 20)
        }
    }

    @Test(arguments: [false, true])
    func acceptedSendAfterShutdownKeepsServerIDAndCannotRetry(quickSend: Bool) async throws {
        try await withSession { session, client, container, vm async throws in
            let (started, signal) = AsyncStream<Void>.makeStream()
            let resume = DispatchSemaphore(value: 0)
            client.beforeAcknowledgement = {
                signal.yield()
                _ = resume.wait(timeout: .now() + 5)
            }
            let sending = Task {
                defer { signal.finish() }
                if quickSend {
                    let outcome = await QuickSendComposer.attemptSend(chatJID: jid, draft: "accepted",
                        sender: { _ = try await session.sendText(chatJID: $0, body: $1) },
                        onClose: { Issue.record("Quick send should show the save error") })
                    guard case .sentButNotSaved(let reason) = outcome else {
                        Issue.record("Expected a successful send with a local save error")
                        return
                    }
                    #expect(reason.contains("sent-1"))
                } else {
                    vm.draft = "accepted"
                    await vm.sendDraft()
                    #expect(vm.messages.map(\.id) == ["sent-1"])
                    #expect(vm.draft.isEmpty)
                    #expect(vm.transientError?.contains("sent-1") == true)
                }
            }
            for await _ in started { break }
            await session.stopSessionWork()
            resume.signal()
            await sending.value
            #expect(try ModelContext(container).fetchCount(FetchDescriptor<PersistedMessage>()) == 0)
            await #expect(throws: WAClient.WAError.self) { _ = try await session.sendText(chatJID: jid, body: "late") }
            #expect(client.calls.count == 1)
        }
    }
}
