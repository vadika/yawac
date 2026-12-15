import Foundation
import SwiftData
import XCTest
@testable import yawac

@MainActor
final class RecoveryCoordinatorTests: XCTestCase {
    final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String] = []
        let fullEntered = XCTestExpectation(description: "full request entered")
        let releaseFull = DispatchSemaphore(value: 0)
        var recorded: [String] { lock.withLock { values } }
        func add(_ value: String) { lock.withLock { values.append(value) } }
    }

    private final class Phone: WAClient {
        nonisolated let calls = Calls()

        override nonisolated func requestFullHistorySync(durationDays: Int32) throws {
            calls.add("full \(durationDays)")
            calls.fullEntered.fulfill()
            guard calls.releaseFull.wait(timeout: .now() + 5) == .success else { throw URLError(.timedOut) }
        }

        override nonisolated func requestRecentHistory(chatJID: String, count: Int) throws {
            calls.add("recent \(chatJID) \(count)")
        }

        override nonisolated func requestOlderHistory(chatJID: String, oldestMsgID: String, oldestSenderJID: String,
                                                      oldestFromMe: Bool, oldestTimestampSec: Int64, count: Int) throws {
            calls.add("older \(oldestMsgID) \(count)")
        }

        override nonisolated func requestMessageResend(chatJID: String, senderJID: String, msgID: String) throws {
            calls.add("resend \(msgID)")
        }
    }

    private let namespace = UUID().uuidString
    private let jid = "100@s.whatsapp.net"
    private func key(_ name: String) -> String { "\(namespace).\(name)" }

    private func withRecovery(_ body: (RecoveryCoordinator, Phone, ModelContainer) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(namespace)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: root)
            UserDefaults.standard.removeObject(forKey: key("historyBackfillCompleted"))
            UserDefaults.standard.removeObject(forKey: key("yawac.lastGapSweepAt"))
        }
        let store = try ModelContainer(for: PersistedMessage.self, PersistedChat.self,
                                       configurations: ModelConfiguration(url: root.appendingPathComponent("messages.store")))
        let phone = try Phone(dbPath: root.appendingPathComponent("bridge.sqlite").path)
        let recovery = RecoveryCoordinator(client: phone, container: store, preference: key)
        recovery.historySleep = { _ in }
        try await body(recovery, phone, store)
        await recovery.stop()
    }

    func testInitialAndManualSyncShareOnePhoneCallAndOnlyHistoryOpensGate() async throws {
        try await withRecovery { recovery, phone, _ in
            recovery.connected()
            await fulfillment(of: [phone.calls.fullEntered], timeout: 2)
            recovery.connected()
            recovery.startFullHistorySync()
            recovery.receivedChunk(type: "PUSH_NAME", progress: 100, messages: 0)
            XCTAssertFalse(recovery.historyBackfillCompleted)
            XCTAssertEqual(recovery.fullSync.chunks, 0)
            recovery.receivedChunk(type: "ON_DEMAND", progress: 100, messages: 3)
            XCTAssertTrue(recovery.historyBackfillCompleted)
            XCTAssertTrue(recovery.fullSync.inFlight)
            XCTAssertEqual(recovery.fullSync.messages, 3)
            await Task.yield()
            phone.calls.releaseFull.signal()
            await recovery.waitForFullHistorySync()
            XCTAssertEqual(phone.calls.recorded, ["full 3650"])
            XCTAssertEqual(recovery.fullSync.completion, "No stored anchors available")
        }
    }

    func testShutdownDrainsActiveBridgeCallAndRejectsWaitingAndLateRequests() async throws {
        try await withRecovery { recovery, phone, _ in
            recovery.connected()
            await fulfillment(of: [phone.calls.fullEntered], timeout: 2)
            recovery.receivedChunk(type: "FULL", progress: 1, messages: 1)
            let waiting = Task { await recovery.requestRecentHistoryIfNeeded(for: jid) }
            await Task.yield()
            var finished = false
            let stop = Task { await recovery.stop(); finished = true }
            await Task.yield()
            XCTAssertFalse(finished)
            phone.calls.releaseFull.signal()
            await stop.value
            await waiting.value
            recovery.startFullHistorySync()
            await recovery.requestRecentHistoryIfNeeded(for: "different@s.whatsapp.net")
            XCTAssertEqual(phone.calls.recorded, ["full 3650"])
            XCTAssertFalse(recovery.fullSync.inFlight)
        }
    }

    func testInterruptedSweepDoesNotSpendDailyBudgetAndResendsAtMostFifteen() async throws {
        try await withRecovery { recovery, phone, store in
            for i in 0..<18 {
                store.mainContext.insert(PersistedMessage(id: "m\(i)", chatJID: jid, senderJID: jid,
                    fromMe: false, timestamp: Date().addingTimeInterval(-Double(i)), kind: "text",
                    quotedMessageID: "missing\(i)", quotedSenderJID: jid))
            }
            try store.mainContext.save()
            let waiting = expectation(description: "waiting for history to settle")
            recovery.historySleep = { duration in
                XCTAssertEqual(duration, .seconds(45))
                waiting.fulfill()
                try await Task.sleep(for: .seconds(300))
            }
            recovery.receivedChunk(type: "INITIAL_BOOTSTRAP", progress: 100, messages: 18)
            recovery.connected()
            await fulfillment(of: [waiting], timeout: 2)
            recovery.disconnected()
            let sweepKey = key("yawac.lastGapSweepAt")
            XCTAssertNil(UserDefaults.standard.object(forKey: sweepKey))
            let sent = expectation(description: "resend throttle")
            sent.expectedFulfillmentCount = 15
            recovery.historySleep = { duration in
                if duration == .seconds(4) { sent.fulfill() }
            }
            recovery.connected()
            await fulfillment(of: [sent], timeout: 3)
            XCTAssertEqual(phone.calls.recorded, (0..<15).map { "resend missing\($0)" })
            XCTAssertNotNil(UserDefaults.standard.object(forKey: sweepKey))
            let next = RecoveryCoordinator(client: phone, container: store, preference: key)
            next.historySleep = { _ in XCTFail("Already swept today") }
            next.connected()
            await Task.yield()
            await next.stop()
        }
    }

    func testRecoveryRejectsAReaderFromAnotherStore() async throws {
        try await withRecovery { recovery, phone, _ in
            let store = try ModelContainer(for: PersistedMessage.self,
                                            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
            let stale = ConversationHistoryReader(chatJID: jid, container: store, client: phone)
            do {
                _ = try await recovery.requestHistory(.olderPage, for: stale)
                XCTFail("Accepted an unbound history reader")
            } catch is CancellationError {}
            do {
                _ = try await recovery.recoverMedia(id: "m", reason: "404", afterPhoneRetry: false, for: stale)
                XCTFail("Accepted an unbound media reader")
            } catch is CancellationError {}
            XCTAssertTrue(phone.calls.recorded.isEmpty)
        }
    }

    func testAutomaticRefreshesAreBoundedButManualHistoryRemainsAvailable() async throws {
        try await withRecovery { recovery, phone, store in
            for id in ["a", "b"] {
                store.mainContext.insert(PersistedMessage(id: id, chatJID: jid, senderJID: jid,
                    fromMe: false, timestamp: Date(timeIntervalSince1970: 1_750_000_000), kind: "image"))
            }
            try store.mainContext.save()
            let reader = ConversationHistoryReader(chatJID: jid, container: store, client: phone)
            var delays: [Duration] = []
            recovery.historySleep = { delays.append($0) }
            for _ in 0..<2 {
                _ = try await recovery.requestHistory(.pollRefresh, for: reader)
                _ = try await recovery.requestHistory(.expiredMedia("a"), for: reader)
            }
            _ = try await recovery.requestHistory(.manualMedia("a"), for: reader)
            _ = try await recovery.requestHistory(.olderPage, for: reader)
            XCTAssertEqual(phone.calls.recorded, ["older b 50", "older a 50", "older a 50", "older a 50"])
            XCTAssertEqual(delays, [.seconds(5), .seconds(10), .seconds(10), .seconds(5)])
        }
    }
}
