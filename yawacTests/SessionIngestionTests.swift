import XCTest
import os
import SwiftData
@testable import yawac

@MainActor
final class SessionIngestionTests: XCTestCase {
    private func message(_ id: String, timestamp: Int64 = 1700000000) -> BridgeMessage {
        BridgeMessage(id: id, chatJID: "123@s.whatsapp.net", senderJID: "456@s.whatsapp.net",
                      senderPushName: "Sender", fromMe: false, timestamp: timestamp,
                      kind: "text", text: "original", media: nil, poll: nil, quoted: nil,
                      isForwarded: false, location: nil, locationSequence: nil,
                      contact: nil, contactsArray: nil, isViewOnce: false)
    }

    private func withSession(makeClient: ((String) throws -> WAClient)? = nil,
                             beforeSave: @escaping @Sendable () throws -> Void = {},
                             _ body: (SessionViewModel, ModelContainer) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let schema = Schema([PersistedMessage.self, PersistedChat.self, PersistedReaction.self,
                             PersistedPollVote.self, PersistedFolder.self])
        let container = try ModelContainer(for: schema, configurations:
            ModelConfiguration(schema: schema, url: directory.appendingPathComponent("messages.store")))
        let path = directory.appendingPathComponent("bridge.sqlite").path
        let client = try makeClient?(path) ?? WAClient(dbPath: path)
        let session = SessionViewModel(container: container)
        await session.prepare(client: client, container: container, beforeSave: beforeSave)
        try await body(session, container)
        await session.stopSessionWork()
    }

    private final class RefreshClient: WAClient {
        nonisolated let reading = XCTestExpectation(description: "first directory read")
        nonisolated let refreshed = XCTestExpectation(description: "new directory applied")
        nonisolated let release = DispatchSemaphore(value: 0)
        nonisolated let firstRead = OSAllocatedUnfairLock(initialState: true)

        override nonisolated func listContacts() throws -> [BridgeContact] {
            let first = firstRead.withLock { pending in
                defer { pending = false }
                return pending
            }
            if first {
                reading.fulfill()
                guard release.wait(timeout: .now() + 5) == .success else { throw URLError(.timedOut) }
                return []
            }
            return [BridgeContact(jid: "123@s.whatsapp.net", name: "Ada", pushName: nil, fullName: "Ada", businessName: nil)]
        }

        override nonisolated func listGroups() throws -> [BridgeGroupModel] { [] }
        override nonisolated func listBlocked() throws -> [String] { [] }
        override nonisolated func listPinnedChats(jids: [String]) throws -> [String] {
            if jids.contains("123@s.whatsapp.net") { refreshed.fulfill() }
            return []
        }
        override nonisolated func listMutedChats(jids: [String]) throws -> [(jid: String, mutedUntilMs: Int64)] { [] }
    }

    func testHistoryDuringRefreshTriggersAnotherDirectoryRead() async throws {
        try await withSession(makeClient: { try RefreshClient(dbPath: $0) }) { session, _ in
            let client = try XCTUnwrap(session.client as? RefreshClient)
            let sync = WAClient.Event.historySync(syncType: "PUSH_NAME", conversations: 1, progress: 10,
                                                   chunkOrder: 1, chunkMessages: 0)
            await session.receive(sync)
            await fulfillment(of: [client.reading], timeout: 3)
            await session.receive(sync)
            client.release.signal()
            await fulfillment(of: [client.refreshed], timeout: 3)
            XCTAssertEqual(session.chatList?.chats.map(\.name), ["Ada"])
            XCTAssertTrue(session.directory.isSavedContact("123@s.whatsapp.net"))
        }
    }

    func testContactAndChatControlsShareCommittedSidebarState() async throws {
        try await withSession { session, _ in
            let list = try XCTUnwrap(session.chatList)
            let jid = "123@s.whatsapp.net"
            let device = "123:4@s.whatsapp.net"
            await session.receive(.message(message("incoming", timestamp: Int64(Date().timeIntervalSince1970))))
            await session.receive(.contactUpdated(jid: device, fullName: "Ada", firstName: "Ada"))
            await session.receive(.pushNames(names: [(jid: jid, name: "Phone nickname")]))
            list.mergeContacts([BridgeContact(jid: device, name: "", pushName: nil, fullName: nil, businessName: nil)])
            XCTAssertEqual(list.chats.map(\.name), ["Ada"])
            XCTAssertEqual(session.displayName(for: device), "Ada")
            XCTAssertTrue(session.directory.isSavedContact(jid))
            XCTAssertEqual(session.totalUnread, 1)
            await session.receive(.chatMuted(chatJID: device, mutedUntilMs: 4_102_444_800_000, timestamp: 10))
            XCTAssertEqual(session.totalUnread, 0)
            await session.receive(.chatMuted(chatJID: jid, mutedUntilMs: 0, timestamp: 11))
            XCTAssertEqual(session.totalUnread, 1)
            list.applyIncomingDelete(chatJID: jid)
            await session.flushPendingWrites()
            XCTAssertEqual(session.deletedChatJID, jid)
            XCTAssertTrue(list.chats.isEmpty)
            XCTAssertEqual(session.totalUnread, 0)
        }
    }

    func testGroupControlsUpdateDirectoryAndPendingRequestsTogether() async throws {
        try await withSession { session, _ in
            let jid = "123@g.us"
            let group = BridgeGroupModel(jid: jid, name: "Club", topic: "", ownerJID: "123@s.whatsapp.net",
                                         created: 4, participants: [])
            await session.receive(.groupJoined(group: group, actorJID: "", timestamp: 10))
            XCTAssertEqual(session.chatList?.chats.map(\.jid), [jid])
            XCTAssertEqual(session.displayName(for: jid), "Club")
            await session.receive(.groupInfoChanged(chatJID: jid, name: "Team", description: "", timestamp: 11))
            XCTAssertEqual(session.displayName(for: jid), "Team")
            XCTAssertEqual(session.chatList?.chats.first?.name, "Team")
            await session.receive(.joinApprovalModeChanged(chatJID: jid, on: true, actorJID: "", timestamp: 12))
            XCTAssertEqual(session.chatList?.chats.first?.joinApprovalMode, true)
            session.joinRequestStore.set(chatJID: jid, count: 2)
            await session.receive(.joinApprovalModeChanged(chatJID: jid, on: false, actorJID: "", timestamp: 13))
            XCTAssertEqual(session.chatList?.chats.first?.joinApprovalMode, false)
            XCTAssertNil(session.joinRequestStore.counts[jid])
        }
    }

    func testManualRecoveryCountsOnlyCommittedMessagesAndDrainsAtShutdown() async throws {
        try await withSession { session, _ in
            let recovery = try XCTUnwrap(session.recovery)
            recovery.fullHistoryRequest = { try await Task.sleep(for: .seconds(300)) }
            recovery.startFullHistorySync()
            await session.receive(.message(message("counted")))
            XCTAssertEqual(session.fullSync.fresh, 0)
            await session.flushPendingWrites()
            XCTAssertEqual(session.fullSync.fresh, 1)
            await session.receive(.message(message("counted")))
            await session.flushPendingWrites()
            XCTAssertEqual(session.fullSync.fresh, 1)
            XCTAssertEqual(session.fullSync.dupe, 1)
            await session.stopSessionWork()
            XCTAssertNil(session.recovery)
            XCTAssertFalse(recovery.fullSync.inFlight)
            XCTAssertEqual(recovery.fullSync.completion, "Session ended")
        }
    }

    func testFailedSaveDoesNotAdvanceManualRecoveryCounts() async throws {
        struct SaveFailure: Error {}
        try await withSession(beforeSave: { throw SaveFailure() }) { session, _ in
            let recovery = try XCTUnwrap(session.recovery)
            recovery.fullHistoryRequest = { try await Task.sleep(for: .seconds(300)) }
            recovery.startFullHistorySync()
            await session.receive(.message(message("failed")))
            await session.flushPendingWrites()
            XCTAssertNotNil(session.persistenceError)
            XCTAssertTrue(session.fullSync.inFlight)
            XCTAssertEqual(session.fullSync.fresh + session.fullSync.dupe, 0)
        }
    }

    func testBurstPersistsWithoutAnyViewsOrConversation() async throws {
        try await withSession { session, container in
            for index in 0..<1500 { await session.receive(.message(message("m\(index)"))) }
            await session.receive(.message(message("m0")))
            await session.flushPendingWrites()
            XCTAssertNil(session.persistenceError)
            XCTAssertNil(session.currentConversation)
            XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<PersistedMessage>()), 1500)
            XCTAssertEqual(session.chatList?.chats.count, 1)
        }
    }

    func testMessageThenEditCommitsInOrder() async throws {
        try await withSession { session, container in
            await session.receive(.message(message("m1")))
            await session.receive(.messageEdited(chatJID: "123@s.whatsapp.net", messageID: "m1",
                                           newText: "edited", timestamp: 1700000001))
            await session.flushPendingWrites()
            let rows = try ModelContext(container).fetch(FetchDescriptor<PersistedMessage>())
            XCTAssertEqual(rows.count, 1)
            XCTAssertEqual(rows.first?.text, "edited")
            XCTAssertEqual(session.chatList?.chats.first?.lastMessage, "edited")
        }
    }

    func testEditBeforeTargetSurvivesSeparateBatches() async throws {
        try await withSession { session, container in
            await session.receive(.messageEdited(chatJID: "123@s.whatsapp.net", messageID: "m1",
                                           newText: "edited", timestamp: 1700000001))
            await session.flushPendingWrites()
            await session.receive(.message(message("m1")))
            await session.flushPendingWrites()
            let rows = try ModelContext(container).fetch(FetchDescriptor<PersistedMessage>())
            XCTAssertEqual(rows.first?.text, "edited")
        }
    }

    func testRawBusBackpressuresWithoutLosingOrReorderingEvents() async throws {
        let bus = WAEventBus()
        defer { bus.finish() }
        let done = expectation(description: "producer released")
        DispatchQueue.global().async {
            for index in 0..<1500 { bus.onEvent("message", jsonPayload: String(index)) }
            done.fulfill()
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while bus.metrics.waits == 0 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(bus.metrics.depth, WAEventBus.capacity)
        XCTAssertGreaterThan(bus.metrics.waits, 0)
        var received: [String] = []
        for await _ in bus.ready {
            received += bus.takeBatch().map(\.payload)
            if received.count == 1500 { break }
        }
        await fulfillment(of: [done], timeout: 2)
        XCTAssertEqual(received, (0..<1500).map(String.init))
        XCTAssertEqual(bus.metrics.peak, WAEventBus.capacity)
    }

    func testFinishReleasesBlockedProducer() async throws {
        let bus = WAEventBus()
        let done = expectation(description: "blocked callback returned")
        DispatchQueue.global().async {
            for _ in 0...WAEventBus.capacity { bus.onEvent("message", jsonPayload: "{}") }
            done.fulfill()
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while bus.metrics.waits == 0 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertGreaterThan(bus.metrics.waits, 0)
        bus.finish()
        await fulfillment(of: [done], timeout: 2)
        XCTAssertEqual(bus.metrics.depth, 0)
    }

    func testBridgeBurstCommitsBeforeFollowingControlEvent() async throws {
        try await withSession { session, container in
            let bus = try XCTUnwrap(session.client?.bus)
            let count = 1500
            let payloads = try (0..<count).map {
                String(decoding: try JSONEncoder().encode(message("raw-\($0)")), as: UTF8.self)
            }
            DispatchQueue.global().async {
                for payload in payloads { bus.onEvent("Message", jsonPayload: payload) }
                bus.onEvent("QR", jsonPayload: #"{"code":"done"}"#)
            }
            let deadline = ContinuousClock.now + .seconds(20)
            while session.qrCode != "done" && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(session.qrCode, "done")
            XCTAssertNil(session.persistenceError)
            XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<PersistedMessage>()), count)
            XCTAssertLessThanOrEqual(bus.metrics.peak, WAEventBus.capacity)
        }
    }

    func testStaleReactionsAndVotesNeverReachOpenConversation() async throws {
        try await withSession { session, container in
            let client = try XCTUnwrap(session.client)
            let jid = "123@s.whatsapp.net"
            let vm = ConversationViewModel(chatJID: jid, client: client, context: container.mainContext)
            session.currentConversation = vm
            func reaction(_ emoji: String, _ timestamp: Int64) -> WAClient.Event {
                .reaction(.init(chatJID: jid, targetMessageID: "m1", targetFromMe: false,
                                senderJID: "peer", emoji: emoji, timestamp: timestamp))
            }
            await session.receive(.message(message("m1")))
            await session.receive(reaction("❤️", 3))
            await session.receive(reaction("👍", 1))
            await session.flushPendingWrites()
            XCTAssertEqual(vm.reactionsBySender["m1"]?["peer"], "❤️")
            await session.receive(reaction("", 2))
            await session.flushPendingWrites()
            XCTAssertEqual(vm.reactionsBySender["m1"]?["peer"], "❤️")
            XCTAssertEqual(try ModelContext(container).fetch(FetchDescriptor<PersistedReaction>()).first?.emoji, "❤️")
            for (timestamp, option) in [(20, "new"), (10, "old")] {
                let payload = #"{"chat_jid":"123@s.whatsapp.net","poll_message_id":"poll","voter_jid":"a:3@s.whatsapp.net","option_hashes":["\#(option)"],"timestamp":\#(timestamp)}"#
                await session.receive(WAClient.decode(kind: "PollVote", payload: payload))
                await session.flushPendingWrites()
            }
            XCTAssertEqual(vm.voters(for: "poll")["new"], ["a@s.whatsapp.net"])
            XCTAssertNil(vm.voters(for: "poll")["old"])
        }
    }

    func testReceiptWaitsForTargetAndUsesCommittedRank() async throws {
        try await withSession { session, container in
            let client = try XCTUnwrap(session.client)
            let jid = "123@s.whatsapp.net"
            let vm = ConversationViewModel(chatJID: jid, client: client, context: container.mainContext)
            session.currentConversation = vm
            func receipt(_ status: String) -> WAClient.Event {
                .receipt(.init(chatJID: jid, senderJID: jid, messageIDs: ["sent"], status: status, timestamp: 2))
            }
            await session.receive(receipt("read"))
            await session.flushPendingWrites()
            XCTAssertNil(vm.receiptStatus["sent"])
            let sent = UIMessage(id: "sent", chatJID: jid, senderJID: "me", fromMe: true,
                                 timestamp: .now, body: .text("hello"))
            try await session.recordOutgoing(BridgeMessage(outgoing: sent, ownJID: "me"), from: client)
            XCTAssertEqual(vm.receiptStatus["sent"], .read)
            let generation = vm.timelineGeneration
            await session.receive(receipt("delivered"))
            await session.flushPendingWrites()
            XCTAssertEqual(vm.receiptStatus["sent"], .read)
            XCTAssertEqual(vm.timelineGeneration, generation)
        }
    }

    func testFailedPurgeDoesNotHideChatOrInstallTombstone() async throws {
        final class Failure: @unchecked Sendable {
            private let lock = NSLock()
            private var fail = false
            func arm() { lock.withLock { fail = true } }
            func check() throws {
                try lock.withLock {
                    if fail { fail = false; throw CocoaError(.fileWriteUnknown) }
                }
            }
        }
        let failure = Failure()
        try await withSession(beforeSave: { try failure.check() }) { session, container in
            let jid = "123@s.whatsapp.net"
            let client = try XCTUnwrap(session.client)
            let vm = ConversationViewModel(chatJID: jid, client: client, context: container.mainContext)
            session.currentConversation = vm
            await session.receive(.message(message("m1")))
            await session.flushPendingWrites()
            failure.arm()
            await session.receive(.chatDeleted(chatJID: jid, timestamp: 1))
            XCTAssertNotNil(session.persistenceError)
            XCTAssertEqual(session.chatList?.chats.first?.jid, jid)
            XCTAssertNil(session.deletedChatJID)
            XCTAssertEqual(vm.messages.map(\.id), ["m1"])
            await session.receive(.message(message("m2")))
            await session.flushPendingWrites()
            XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<PersistedMessage>()), 2)
            session.chatList?.applyIncomingDelete(chatJID: jid)
            XCTAssertEqual(session.chatList?.chats.count, 1)
            await session.flushPendingWrites()
            XCTAssertEqual(session.chatList?.chats.count, 0)
            XCTAssertTrue(vm.messages.isEmpty)
            XCTAssertEqual(session.deletedChatJID, jid)
        }
    }

    func testEditDuringSnapshotLoadCannotBeOverwrittenBySnapshot() async throws {
        actor Gate {
            var continuation: CheckedContinuation<Void, Never>?
            func pause(_ built: XCTestExpectation) async {
                await withCheckedContinuation { continuation = $0; built.fulfill() }
            }
            func release() { continuation?.resume(); continuation = nil }
        }
        try await withSession { session, container in
            await session.receive(.message(message("m1")))
            let jid = "123@s.whatsapp.net"
            func reaction(_ sender: String, _ emoji: String, _ timestamp: Int64) -> WAClient.Event {
                .reaction(.init(chatJID: jid, targetMessageID: "m1", targetFromMe: false,
                                senderJID: sender, emoji: emoji, timestamp: timestamp))
            }
            await session.receive(reaction("removed", "👍", 1))
            await session.receive(reaction("unchanged", "❤️", 1))
            let poll = UIMessage(id: "poll", chatJID: jid, senderJID: "sender", fromMe: false,
                timestamp: Date(timeIntervalSince1970: 1700000000),
                body: .poll(question: "Question", options: [], selectableCount: 1))
            await session.receive(.message(BridgeMessage(outgoing: poll, ownJID: "own")))
            await session.receive(.pollVote(chatJID: jid, pollMessageID: "poll", voterJID: "a", optionHashes: ["old"], timestamp: 1))
            await session.receive(.pollVote(chatJID: jid, pollMessageID: "poll", voterJID: "b", optionHashes: ["old"], timestamp: 1))
            await session.flushPendingWrites()
            let client = try XCTUnwrap(session.client)
            let conversation = ConversationViewModel(chatJID: "123@s.whatsapp.net", client: client,
                context: container.mainContext, session: session)
            session.currentConversation = conversation
            let built = expectation(description: "snapshot built")
            let gate = Gate()
            conversation.history.beforePresentation = { await gate.pause(built) }
            conversation.loadHistory()
            await fulfillment(of: [built], timeout: 3)
            await session.receive(.messageEdited(chatJID: "123@s.whatsapp.net", messageID: "m1",
                newText: "newest", timestamp: 1700000001))
            await session.receive(reaction("removed", "", 2))
            await session.receive(reaction("new", "😆", 2))
            await session.receive(.pollVote(chatJID: jid, pollMessageID: "poll", voterJID: "a", optionHashes: ["new"], timestamp: 2))
            await session.flushPendingWrites()
            await gate.release()
            await conversation.history.waitForLoad()
            XCTAssertEqual(conversation.messages.first?.body, .text("newest"))
            XCTAssertNil(conversation.reactionsBySender["m1"]?["removed"])
            XCTAssertEqual(conversation.reactionsBySender["m1"]?["unchanged"], "❤️")
            XCTAssertEqual(conversation.reactionsBySender["m1"]?["new"], "😆")
            XCTAssertEqual(conversation.voters(for: "poll")["old"], ["b"])
            XCTAssertEqual(conversation.voters(for: "poll")["new"], ["a"])
        }
    }

    func testDeletionOrdersAfterAdmittedMessagesAndSuppressesReplay() async throws {
        try await withSession { session, container in
            await session.receive(.message(message("m1")))
            await session.receive(.chatDeleted(chatJID: "123@s.whatsapp.net", timestamp: Int64(Date().timeIntervalSince1970)))
            await session.flushPendingWrites()
            await session.receive(.message(message("m1")))
            await session.flushPendingWrites()
            XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<PersistedMessage>()), 0)
            XCTAssertEqual(session.chatList?.chats.count, 0)
        }
    }

    func testOfflineDeletionSuppressesReplayButAdmitsNewerMessage() async throws {
        try await withSession { session, container in
            let jid = "123@s.whatsapp.net"
            await session.receive(.chatDeleted(chatJID: jid, timestamp: 1_700_000_000))
            await session.flushPendingWrites()
            let reopened = ChatListViewModel(client: nil, context: container.mainContext, bootstrap: false)
            XCTAssertFalse(reopened.accepts(message("old")))
            await session.receive(.message(message("old")))
            let fresh = UIMessage(id: "fresh", chatJID: jid, senderJID: jid, fromMe: false,
                                  timestamp: Date(timeIntervalSince1970: 1_700_000_001), body: .text("new"))
            await session.receive(.message(BridgeMessage(outgoing: fresh, ownJID: "me")))
            await session.flushPendingWrites()
            let rows = try ModelContext(container).fetch(FetchDescriptor<PersistedMessage>())
            XCTAssertEqual(rows.map(\.id), ["fresh"])
            let restored = ChatListViewModel(client: nil, context: container.mainContext, bootstrap: false)
            XCTAssertTrue(restored.accepts(message("old")))
            XCTAssertEqual(session.chatList?.chats.first?.lastMessage, "new")
        }
    }

    func testRevokeInSameBatchNeverIncrementsUnreadCount() async throws {
        try await withSession { session, _ in
            let jid = "123@s.whatsapp.net"
            let inbound = UIMessage(id: "secret", chatJID: jid, senderJID: jid, fromMe: false,
                                    timestamp: .now, body: .text("private"))
            await session.receive(.message(BridgeMessage(outgoing: inbound, ownJID: "me")))
            await session.receive(.messageRevoked(chatJID: jid, messageID: "secret", revokedBy: jid, timestamp: 2))
            await session.flushPendingWrites()
            XCTAssertEqual(session.chatList?.chats.first?.unread, 0)
            XCTAssertFalse(session.chatList?.chats.first?.lastMessage.contains("private") ?? true)
        }
    }

    func testOutgoingWithoutConversationPersistsAndEndedSessionRejectsLateSend() async throws {
        try await withSession { session, container in
            let client = try XCTUnwrap(session.client)
            let outgoing = BridgeMessage(outgoing: UIMessage(id: "sent", chatJID: "789@s.whatsapp.net",
                senderJID: "me", fromMe: true, timestamp: .now, body: .text("sent elsewhere")), ownJID: "me")
            try await session.recordOutgoing(outgoing, from: client)
            XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<PersistedMessage>()), 1)
            XCTAssertEqual(session.chatList?.chats.first?.lastMessage, "sent elsewhere")
            XCTAssertEqual(session.chatList?.chats.first?.unread, 0)
            await session.stopSessionWork()
            do { try await session.recordOutgoing(message("late"), from: client); XCTFail("Old session accepted a send") }
            catch {}
            await session.receive(.message(message("late-event")))
            await session.flushPendingWrites()
            XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<PersistedMessage>()), 1)
        }
    }

    func testOutgoingAndItsEchoDoNotIncreaseUnreadOrClearUnseenMessages() async throws {
        try await withSession { session, _ in
            let client = try XCTUnwrap(session.client)
            let jid = "123@s.whatsapp.net"
            let inbound = BridgeMessage(outgoing: UIMessage(id: "inbound", chatJID: jid,
                senderJID: "peer", fromMe: false, timestamp: .now,
                body: .text("unseen")), ownJID: "me")
            await session.receive(.message(inbound))
            await session.flushPendingWrites()
            XCTAssertEqual(session.chatList?.chats.first?.unread, 1)

            let outgoing = BridgeMessage(outgoing: UIMessage(id: "outgoing", chatJID: jid,
                senderJID: "me", fromMe: true, timestamp: .now,
                body: .text("reply")), ownJID: "me")
            try await session.recordOutgoing(outgoing, from: client)
            await session.receive(.message(outgoing))
            await session.flushPendingWrites()
            XCTAssertEqual(session.chatList?.chats.first?.lastMessage, "reply")
            XCTAssertEqual(session.chatList?.chats.first?.unread, 1)
        }
    }

}
