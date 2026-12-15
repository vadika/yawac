import XCTest
@testable import yawac

@MainActor
final class ChatListViewModelMuteTests: XCTestCase {

    private func makeVM() -> ChatListViewModel {
        // No client / no context — pure helpers don't need either.
        ChatListViewModel(client: nil, context: nil)
    }

    private func seed(_ vm: ChatListViewModel, _ chats: [Chat]) {
        vm.chats = chats
    }

    private func chat(_ jid: String, mutedUntil: Date? = nil,
                      unread: Int = 0) -> Chat {
        var c = Chat(jid: jid, name: jid, lastMessage: "",
                     lastTimestamp: 0, unread: unread)
        c.mutedUntil = mutedUntil
        return c
    }

    func testIsMutedNilReturnsFalse() {
        let vm = makeVM()
        seed(vm, [chat("a@s.whatsapp.net")])
        XCTAssertFalse(vm.isMuted("a@s.whatsapp.net", now: Date()))
    }

    func testIsMutedFutureReturnsTrue() {
        let vm = makeVM()
        let until = Date().addingTimeInterval(3600)
        seed(vm, [chat("a@s.whatsapp.net", mutedUntil: until)])
        XCTAssertTrue(vm.isMuted("a@s.whatsapp.net", now: Date()))
    }

    func testIsMutedPastReturnsFalse() {
        let vm = makeVM()
        let until = Date().addingTimeInterval(-3600)
        seed(vm, [chat("a@s.whatsapp.net", mutedUntil: until)])
        XCTAssertFalse(vm.isMuted("a@s.whatsapp.net", now: Date()))
    }

    func testApplyLocalMuteSetsMutedUntil() {
        let vm = makeVM()
        seed(vm, [chat("a@s.whatsapp.net")])
        let until = Date().addingTimeInterval(3600)
        vm.applyLocalMute(chatJID: "a@s.whatsapp.net", mutedUntil: until)
        XCTAssertEqual(vm.chats.first?.mutedUntil, until)
    }

    func testApplyLocalMuteNilUnmutes() {
        let vm = makeVM()
        let until = Date().addingTimeInterval(3600)
        seed(vm, [chat("a@s.whatsapp.net", mutedUntil: until)])
        vm.applyLocalMute(chatJID: "a@s.whatsapp.net", mutedUntil: nil)
        XCTAssertNil(vm.chats.first?.mutedUntil)
    }

    func testIsMutedForNotificationNonMuted() {
        let vm = makeVM()
        seed(vm, [chat("a@s.whatsapp.net")])
        let msg = BridgeMessage.stubText(chatJID: "a@s.whatsapp.net", text: "hi")
        XCTAssertFalse(vm.isMutedForNotification(chatJID: "a@s.whatsapp.net",
                                                 message: msg))
    }

    func testIsMutedForNotificationMutedNoMention() {
        let vm = makeVM()
        let until = Date().addingTimeInterval(3600)
        seed(vm, [chat("group@g.us", mutedUntil: until)])
        let msg = BridgeMessage.stubText(chatJID: "group@g.us", text: "hello")
        XCTAssertTrue(vm.isMutedForNotification(chatJID: "group@g.us",
                                                message: msg,
                                                ownPhoneDigits: "5550100"))
    }

    func testIsMutedForNotificationMentionPierces() {
        let vm = makeVM()
        let until = Date().addingTimeInterval(3600)
        seed(vm, [chat("group@g.us", mutedUntil: until)])
        let msg = BridgeMessage.stubText(chatJID: "group@g.us",
                                         text: "ping @5550100 plz")
        XCTAssertFalse(vm.isMutedForNotification(chatJID: "group@g.us",
                                                 message: msg,
                                                 ownPhoneDigits: "5550100"))
    }

    private final class SettingsClient: WAClient {
        nonisolated let started = XCTestExpectation(description: "reading pins")
        nonisolated let release = DispatchSemaphore(value: 0)

        override nonisolated func listPinnedChats(jids: [String]) throws -> [String] {
            started.fulfill()
            guard release.wait(timeout: .now() + 5) == .success else { throw URLError(.timedOut) }
            return ["cached"]
        }

        override nonisolated func listMutedChats(jids: [String]) throws -> [(jid: String, mutedUntilMs: Int64)] {
            [("cached", 4_102_444_800_000)]
        }
    }

    func testSettingsSnapshotPreservesLiveEditsAndNewRows() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let client = try SettingsClient(dbPath: root.appendingPathComponent("device.sqlite").path)
        let list = ChatListViewModel(client: client, bootstrap: false)
        list.chats = [chat("cached"), chat("live")]
        let read = Task { await list.reconcileSettings() }
        await fulfillment(of: [client.started], timeout: 3)
        let edited = Date(timeIntervalSince1970: 42)
        list.applyIncomingChatPin(chatJID: "live", pinned: true, at: edited)
        list.applyIncomingMute(chatJID: "live", mutedUntil: .distantFuture, at: edited)
        list.chats.append(chat("new", mutedUntil: .distantFuture))
        client.release.signal()
        await read.value
        let rows = Dictionary(uniqueKeysWithValues: list.chats.map { ($0.jid, $0) })
        XCTAssertNotNil(rows["cached"]?.pinnedAt)
        XCTAssertEqual(rows["cached"]?.mutedUntil, Date(timeIntervalSince1970: 4_102_444_800))
        XCTAssertEqual(rows["live"]?.pinnedAt, edited)
        XCTAssertEqual(rows["live"]?.mutedUntil, .distantFuture)
        XCTAssertEqual(rows["new"]?.mutedUntil, .distantFuture)
    }
}

private extension BridgeMessage {
    /// Minimal text-only stub for notification-gate tests.
    static func stubText(chatJID: String, text: String) -> BridgeMessage {
        BridgeMessage(id: UUID().uuidString,
                      chatJID: chatJID,
                      senderJID: "x@s.whatsapp.net",
                      senderPushName: nil,
                      fromMe: false,
                      timestamp: Int64(Date().timeIntervalSince1970),
                      kind: "text",
                      text: text,
                      media: nil,
                      poll: nil,
                      quoted: nil,
                      isForwarded: false,
                      location: nil,
                      locationSequence: nil,
                      contact: nil,
                      contactsArray: nil,
                      isViewOnce: false)
    }
}
