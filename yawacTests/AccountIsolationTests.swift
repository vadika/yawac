import XCTest
import SwiftData
@testable import yawac

@MainActor
final class AccountIsolationTests: XCTestCase {
    private final class Client: WAClient {
        nonisolated(unsafe) var jid = ""
        override var ownJID: String { jid }
        nonisolated(unsafe) var rejectLogout = false
        override nonisolated func logout() throws {
            if rejectLogout { throw URLError(.notConnectedToInternet) }
        }
    }

    private let alice = "11111111@s.whatsapp.net"
    private let bob = "22222222@s.whatsapp.net"
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    private func client(_ jid: String = "") throws -> Client {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let client = try Client(dbPath: root.appendingPathComponent(UUID().uuidString).path)
        client.jid = jid
        return client
    }

    private func message(_ text: String) -> BridgeMessage {
        BridgeMessage(id: "same", chatJID: "123@s.whatsapp.net", senderJID: "456@s.whatsapp.net",
                      senderPushName: "Sender", fromMe: false, timestamp: 1700000000,
                      kind: "text", text: text, media: nil, poll: nil, quoted: nil,
                      isForwarded: false, location: nil, locationSequence: nil,
                      contact: nil, contactsArray: nil, isViewOnce: false)
    }

    func testPairingErrorsClearTheCodeWithoutOpeningAnAccount() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let session = SessionViewModel()
        try await session.start(client: client(), root: root)
        await session.receive(WAClient.decode(kind: "QR", payload: #"{"code":"current"}"#))
        await session.receive(WAClient.decode(kind: "QR", payload: #"{"codes":["invalid"]}"#))
        XCTAssertEqual(session.qrCode, "current")
        await session.receive(WAClient.decode(kind: "PairError", payload: #"{"reason":"client-outdated"}"#))
        XCTAssertNil(session.qrCode)
        guard case .error(let message) = session.state else { return XCTFail("Missing pairing error") }
        XCTAssertTrue(message.contains("update"))
        await session.receive(.qr("replacement"))
        XCTAssertEqual(session.state, .needsPair)
        await session.receive(WAClient.decode(kind: "PairTimeout", payload: "{}"))
        XCTAssertNil(session.qrCode)
        if case .error = session.state {} else { XCTFail("Missing timeout") }
        XCTAssertNil(session.account)
        XCTAssertNil(session.messageWriter)
        await session.stopSessionWork()
    }

    func testPairLogoutSwitchAndRestoreHistory() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let originalDevice = try AppPaths.databaseURL(root: root)
        let first = SessionViewModel()
        let c = try client()
        try await first.start(client: c, root: root)
        await first.receive(.qr("login"))
        await first.receive(.message(message("unpaired")))
        XCTAssertNil(first.messageWriter)
        XCTAssertNil(first.modelContext)
        XCTAssertEqual(first.state, .needsPair)
        c.jid = alice
        await first.receive(.pairSuccess)
        await first.receive(.pairSuccess)
        XCTAssertEqual(first.state, .ready)
        let a = try XCTUnwrap(first.account)
        let media = try XCTUnwrap(first.messageWriter?.media.baseDir)
        let avatar = try XCTUnwrap(first.avatars?.file(for: "123@s.whatsapp.net"))
        let key = first.preference("historyBackfillCompleted")
        defer {
            UserDefaults.standard.removeObject(forKey: key)
            try? FileManager.default.removeItem(at: media)
        }
        try Data([1]).write(to: media.appendingPathComponent("same.jpg"))
        try Data([2]).write(to: avatar)
        await first.receive(.historySync(syncType: "RECENT", conversations: 1, progress: 100, chunkOrder: 1, chunkMessages: 1))
        let router = NotificationRouter()
        router.session = first
        XCTAssertTrue(router.accepts(accountID: a.id))
        await first.receive(.message(message("apricot")))
        await first.logout()
        let nextDevice = try AppPaths.databaseURL(root: root)
        XCTAssertNotEqual(originalDevice, nextDevice)
        XCTAssertEqual(try AppPaths.databaseURL(root: root), nextDevice)
        XCTAssertNil(first.modelContext)
        XCTAssertNil(first.chatList)
        XCTAssertNil(first.client)
        XCTAssertFalse(router.accepts(accountID: a.id))
        await first.receive(.message(message("late")))
        XCTAssertThrowsError(try first.sender(to: "123@s.whatsapp.net", from: c))

        let second = SessionViewModel()
        let other = try client()
        try await second.start(client: other, root: root)
        other.jid = bob
        // An early history event may precede PairSuccess.
        await second.receive(.message(message("banana")))
        await second.receive(.pairSuccess)
        await second.flushPendingWrites()
        router.session = second
        XCTAssertFalse(router.accepts(accountID: a.id))
        XCTAssertFalse(router.accepts(accountID: nil))
        XCTAssertFalse(second.historyBackfillCompleted)
        let writer = try XCTUnwrap(second.messageWriter)
        defer { try? FileManager.default.removeItem(at: writer.media.baseDir) }
        XCTAssertNotEqual(writer.media.baseDir, media)
        XCTAssertNil(ConversationHistoryReader.cachedFilePath(id: "same", kind: "image", mediaFileName: nil, base: writer.media.baseDir))
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(second.avatars?.file(for: "123@s.whatsapp.net")).path))
        XCTAssertTrue(writer.index.searchGlobal(query: "apricot").isEmpty)
        XCTAssertEqual(writer.index.searchGlobal(query: "banana").count, 1)
        let rows = try XCTUnwrap(second.modelContext).fetch(FetchDescriptor<PersistedMessage>())
        XCTAssertEqual(rows.map(\.text), ["banana"])

        let ended = expectation(description: "remote sign-out")
        second.onLogout = { ended.fulfill() }
        other.bus.onEvent("LoggedOut", jsonPayload: "{}")
        await fulfillment(of: [ended], timeout: 5)
        XCTAssertNotEqual(try AppPaths.databaseURL(root: root), nextDevice)
        XCTAssertNil(second.account)
        XCTAssertNil(second.messageWriter)
        XCTAssertNil(second.modelContext)

        let restored = SessionViewModel()
        try await restored.start(client: client("11111111:9@s.whatsapp.net"), root: root)
        XCTAssertEqual(a.storeURL, restored.account?.storeURL)
        XCTAssertTrue(restored.historyBackfillCompleted)
        XCTAssertEqual(restored.messageWriter?.index.searchGlobal(query: "apricot").count, 1)
        XCTAssertEqual(try restored.modelContext?.fetch(FetchDescriptor<PersistedMessage>()).map(\.text), ["apricot"])
        XCTAssertEqual(try Data(contentsOf: avatar), Data([2]))
        await restored.stopSessionWork()
    }

    func testFailedLogoutDoesNotStartAnotherLink() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let device = try AppPaths.databaseURL(root: root)
        let session = SessionViewModel()
        let c = try client(alice)
        c.rejectLogout = true
        try await session.start(client: c, root: root)
        var restarts = 0
        session.onLogout = { restarts += 1 }
        await session.logout()
        guard case .error = session.state else { return XCTFail("Expected logout failure") }
        XCTAssertEqual(restarts, 0)
        XCTAssertNil(session.modelContext)
        XCTAssertEqual(try AppPaths.databaseURL(root: root), device)
        c.rejectLogout = false
        await session.logout()
        XCTAssertEqual(restarts, 1)
        XCTAssertNotEqual(try AppPaths.databaseURL(root: root), device)
    }

    func testChangedIdentityCannotWriteIntoOpenHistory() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let session = SessionViewModel()
        let c = try client(alice)
        try await session.start(client: c, root: root)
        let container = try XCTUnwrap(session.container)
        c.jid = bob
        await session.receive(.connected)
        guard case .error = session.state else { return XCTFail("Expected an identity mismatch") }
        await session.receive(.message(message("wrong")))
        await session.stopSessionWork()
        XCTAssertEqual(try container.mainContext.fetchCount(FetchDescriptor<PersistedMessage>()), 0)
    }

    private func createLegacyStore(sender: String) throws -> URL {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("default.store")
        let schema = Schema([PersistedMessage.self, PersistedChat.self, PersistedReaction.self,
                             PersistedPollVote.self, PersistedFolder.self])
        let container = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: url))
        container.mainContext.insert(PersistedMessage(id: "old", chatJID: "123@s.whatsapp.net", senderJID: sender,
                                                       fromMe: true, timestamp: Date(), kind: "text", text: "legacy"))
        try container.mainContext.save()
        return url
    }

    func testVerifiedLegacyOwnerKeepsOriginalStoreAcrossLinks() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try createLegacyStore(sender: alice)
        try AccountStorage.bindLegacyStore(at: root, linkedJID: alice, cachedJID: alice)
        try AccountStorage.bindLegacyStore(at: root, linkedJID: bob, cachedJID: bob)
        let owner = try AccountStorage(jid: alice, root: root)
        XCTAssertEqual(owner.storeURL, url)
        XCTAssertNotEqual(try AccountStorage(jid: bob, root: root).storeURL, url)
        let container = try owner.open()
        XCTAssertEqual(try container.mainContext.fetch(FetchDescriptor<PersistedMessage>()).first?.text, "legacy")
    }

    func testUnlinkedLegacyStoreCannotBeClaimedByLaterPairing() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try createLegacyStore(sender: alice)
        try AccountStorage.bindLegacyStore(at: root, linkedJID: "", cachedJID: alice)
        try AccountStorage.bindLegacyStore(at: root, linkedJID: bob, cachedJID: bob)
        XCTAssertNotEqual(try AccountStorage(jid: bob, root: root).storeURL, url)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        XCTAssertThrowsError(try AccountStorage(jid: "", root: root))
        XCTAssertThrowsError(try AccountStorage(jid: "123@lid", root: root))
    }

    func testConflictingOwnMessagesQuarantineLegacyStore() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try createLegacyStore(sender: bob)
        try AccountStorage.bindLegacyStore(at: root, linkedJID: alice, cachedJID: alice)
        XCTAssertNotEqual(try AccountStorage(jid: alice, root: root).storeURL, url)
        XCTAssertNotEqual(try AccountStorage(jid: bob, root: root).storeURL, url)
    }
}
