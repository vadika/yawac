import Foundation
import SwiftData
import XCTest
@testable import yawac

@MainActor
final class ConversationLoadingTests: XCTestCase {
    private final class Client: WAClient {
        nonisolated let retried = XCTestExpectation(description: "phone retry")
        nonisolated let started = XCTestExpectation(description: "download started")
        nonisolated let release = DispatchSemaphore(value: 0)

        override nonisolated func downloadMedia(_ refJSON: String, to path: String) throws -> String {
            if refJSON.contains("blocked") {
                started.fulfill()
                guard release.wait(timeout: .now() + 5) == .success else { throw URLError(.timedOut) }
            }
            if refJSON.contains("expired") {
                throw NSError(domain: "test", code: 410, userInfo: [NSLocalizedDescriptionKey: "status code 410"])
            }
            try Data(refJSON.utf8).write(to: URL(fileURLWithPath: path))
            return path
        }

        override nonisolated func requestMediaRetry(chatJID: String, senderJID: String, msgID: String,
                                                     fromMe: Bool, refJSON: String) throws {
            retried.fulfill()
        }

        override nonisolated func requestOlderHistory(chatJID: String, oldestMsgID: String, oldestSenderJID: String,
                                                      oldestFromMe: Bool, oldestTimestampSec: Int64, count: Int) throws {
            XCTFail("Local history was available")
        }
    }

    private let jid = "100@s.whatsapp.net"

    private func withConversation(_ body: (ConversationViewModel, SessionViewModel, Client, ModelContainer) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = root.appendingPathComponent("messages.store")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: AppPaths.mediaCacheURL(for: store))
        }
        let container = try ModelContainer(for: PersistedMessage.self, PersistedChat.self, PersistedReaction.self,
                                           PersistedPollVote.self, PersistedFolder.self,
                                           configurations: ModelConfiguration(url: store))
        let client = try Client(dbPath: root.appendingPathComponent("device.sqlite").path)
        let session = SessionViewModel()
        await session.prepare(client: client, container: container)
        let vm = ConversationViewModel(chatJID: jid, client: client, context: container.mainContext, session: session)
        session.currentConversation = vm
        try await body(vm, session, client, container)
        await session.stopSessionWork()
    }

    private func waitUntil(_ done: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !done(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(done())
    }

    func testOlderPageStaysLocalAndQuoteTargetIsChatScoped() async throws {
        try await withConversation { vm, _, _, container in
            let time = Date(timeIntervalSince1970: 1_750_000_000)
            let ids = (0..<65).map { String(format: "%03d", $0) }
            for id in ids + ["outside"] {
                let chat = id == "outside" ? "200@s.whatsapp.net" : jid
                container.mainContext.insert(PersistedMessage(id: id, chatJID: chat, senderJID: chat,
                                                               fromMe: false, timestamp: time, kind: "text", text: id))
            }
            try container.mainContext.save()
            vm.loadHistory()
            await vm.history.waitForLoad()
            XCTAssertTrue(vm.history.hasMoreStoredHistory)
            await vm.jumpToQuoted(id: "outside")
            XCTAssertNil(vm.pendingScrollToID)
            XCTAssertFalse(vm.messages.contains { $0.id == "outside" })
            await vm.jumpToQuoted(id: "002")
            XCTAssertEqual(vm.pendingScrollToID, "002")
            vm.loadOlder(allowPhone: true)
            vm.loadOlder(allowPhone: true)
            try await waitUntil { !vm.history.loadingOlder }
            XCTAssertFalse(vm.history.hasMoreStoredHistory)
            XCTAssertEqual(vm.messages.map(\.id), ids)

            let found = await vm.rewindowAround(targetID: "059", beforeCount: 2)
            XCTAssertTrue(found)
            XCTAssertEqual(vm.messages.map(\.id), Array(ids.suffix(8)))
        }
    }

    func testStoppingConversationRejectsSuspendedHistoryAndDownloads() async throws {
        try await withConversation { vm, _, _, container in
            let built = expectation(description: "snapshot ready")
            let (stream, resume) = AsyncStream<Void>.makeStream()
            container.mainContext.insert(PersistedMessage(id: "old", chatJID: jid, senderJID: jid,
                fromMe: false, timestamp: .now, kind: "image", mediaRefJSON: "{}"))
            try container.mainContext.save()
            vm.history.beforePresentation = {
                built.fulfill()
                for await _ in stream { break }
            }
            vm.loadHistory()
            await fulfillment(of: [built], timeout: 3)
            vm.stopConversationWork()
            resume.finish()
            await vm.history.waitForLoad()
            XCTAssertTrue(vm.messages.isEmpty)
            XCTAssertNil(vm.history.initialAnchorID)
            XCTAssertTrue(vm.media.localPaths.isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(atPath: AppPaths.mediaCacheURL(
                for: container.configurations.first!.url).appendingPathComponent("old.jpg").path))
        }
    }

    func testSharedDownloadOnlyUpdatesTheReplacementConversation() async throws {
        try await withConversation { first, session, client, container in
            container.mainContext.insert(PersistedMessage(id: "shared", chatJID: jid, senderJID: jid,
                fromMe: false, timestamp: .now, kind: "image", mediaRefJSON: #"{"direct_path":"blocked"}"#))
            try container.mainContext.save()
            first.loadHistory()
            await fulfillment(of: [client.started], timeout: 3)
            first.stopConversationWork()
            let next = ConversationViewModel(chatJID: jid, client: client, context: container.mainContext,
                                             session: session)
            session.currentConversation = next
            next.loadHistory()
            await next.history.waitForLoad()
            client.release.signal()
            try await waitUntil { next.media.localPaths["shared"] != nil }
            XCTAssertNil(first.media.localPaths["shared"])
            XCTAssertNil(first.media.downloadErrors["shared"])
            XCTAssertNil(next.media.downloadErrors["shared"])
        }
    }

    func testRetryUsesCommittedReferenceAndViewOnceCannotReopen() async throws {
        try await withConversation { vm, session, client, container in
            container.mainContext.insert(PersistedMessage(id: "once", chatJID: jid, senderJID: jid, fromMe: false,
                timestamp: .now, kind: "image", mediaRefJSON: #"{"direct_path":"expired"}"#, isViewOnce: true))
            try container.mainContext.save()
            vm.loadHistory()
            await vm.history.waitForLoad()
            await fulfillment(of: [client.retried], timeout: 3)
            let reader = ConversationHistoryReader(chatJID: jid, container: container, client: client)
            let duplicate = try await session.recovery?.recoverMedia(id: "once", reason: "status code 410",
                                                                    afterPhoneRetry: false, for: reader)
            XCTAssertEqual(duplicate, RecoveryCoordinator.MediaAction.none)
            await session.receive(.mediaRetry(messageID: "once", ok: true, newDirectPath: "fresh", error: nil))
            await session.flushPendingWrites()
            try await waitUntil { vm.media.localPaths["once"] != nil }
            let path = try XCTUnwrap(vm.media.localPaths["once"])
            XCTAssertTrue(try String(contentsOfFile: path, encoding: .utf8).contains("fresh"))
            XCTAssertNil(vm.media.downloadErrors["once"])
            XCTAssertEqual(try ModelContext(container).fetch(FetchDescriptor<PersistedMessage>()).first?.mediaPath, path)
            vm.revealViewOnce(messageID: "once")
            try await waitUntil { vm.messages.first?.viewOnceLocked == true }
            XCTAssertNil(vm.media.localPaths["once"])
            XCTAssertFalse(FileManager.default.fileExists(atPath: path))
            // A stale on-disk file must never be treated as a fresh download.
            try Data([1]).write(to: URL(fileURLWithPath: path))
            let snapshot = ConversationHistoryReader.buildHistorySnapshot(
                chatJID: jid, container: container, canonicalize: { $0 }, limit: 10)
            XCTAssertTrue(snapshot.localPaths.isEmpty)
            XCTAssertTrue(snapshot.downloadTargets.isEmpty)
            XCTAssertTrue(snapshot.expiredOnLoad.isEmpty)
        }
    }

    func testAutomaticDownloadCapLeavesOlderMediaAvailableOnDemand() async throws {
        try await withConversation { vm, _, _, container in
            for index in 0..<13 {
                container.mainContext.insert(PersistedMessage(id: "m\(index)", chatJID: jid, senderJID: jid, fromMe: false,
                    timestamp: Date(timeIntervalSince1970: Double(1_750_000_000 + index)), kind: "document",
                    mediaFileName: "note.TXT", mediaRefJSON: "{}"))
            }
            try container.mainContext.save()
            vm.loadHistory()
            await vm.history.waitForLoad()
            try await waitUntil { vm.media.localPaths.count == 12 }
            XCTAssertNil(vm.media.localPaths["m0"])
            XCTAssertEqual(vm.media.downloadErrors["m0"], "tap to load")
            let first = try XCTUnwrap(vm.messages.first)
            XCTAssertTrue(vm.canForward(first))
            let retry = try XCTUnwrap(vm.media.retryHandler(for: first))
            retry()
            try await waitUntil { vm.media.localPaths.count == 13 }
            XCTAssertTrue(vm.media.localPaths["m0"]?.hasSuffix("m0.txt") == true)
            XCTAssertNil(vm.media.downloadErrors["m0"])
        }
    }
}
