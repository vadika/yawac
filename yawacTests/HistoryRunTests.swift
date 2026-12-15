import XCTest
@testable import yawac

@MainActor
final class HistoryRunTests: XCTestCase {
    private func anchor(_ id: Int) -> HistoryAnchor {
        .init(jid: "\(id)@s.whatsapp.net", msgID: "m\(id)", senderJID: "sender", fromMe: false, tsUnix: 100)
    }

    func testDoubleStartOneRoundUsesOneAnchorSnapshotForRequests() async throws {
        let recovery = RecoveryCoordinator(client: try StubRecentHistoryClient.make())
        var fullRequests = 0
        var requests: [Int] = []
        var samples = 0
        var sleeps: [Duration] = []
        recovery.fullHistoryRequest = { fullRequests += 1 }
        recovery.historyAnchorLoader = { samples += 1; return (0..<7).map(self.anchor) }
        recovery.historyRequest = { _, count in requests.append(count) }
        recovery.historySleep = { sleeps.append($0) }
        recovery.startFullHistorySync()
        recovery.startFullHistorySync()
        await recovery.waitForFullHistorySync()
        XCTAssertEqual(fullRequests, 1)
        XCTAssertEqual(requests, Array(repeating: 200, count: 7))
        XCTAssertEqual(samples, 2)
        XCTAssertEqual(sleeps.last, .seconds(60))
        XCTAssertFalse(recovery.fullSync.inFlight)
        XCTAssertEqual(recovery.fullSync.completion, "No older messages observed in the last round")
    }

    func testCancellationWaitsForOutstandingRequestAndStopsScheduling() async throws {
        let recovery = RecoveryCoordinator(client: try StubRecentHistoryClient.make())
        let entered = expectation(description: "request entered")
        var resume: CheckedContinuation<Void, Never>?
        var requests = 0
        recovery.fullHistoryRequest = {}
        recovery.historyAnchorLoader = { [self.anchor(1), self.anchor(2)] }
        recovery.historyRequest = { _, _ in
            requests += 1
            await withCheckedContinuation { resume = $0; entered.fulfill() }
        }
        recovery.startFullHistorySync()
        await fulfillment(of: [entered], timeout: 2)
        recovery.cancelFullHistorySync()
        XCTAssertTrue(recovery.fullSync.inFlight, "An outstanding bridge call still belongs to the run")
        recovery.startFullHistorySync()
        resume?.resume()
        await recovery.waitForFullHistorySync()
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(recovery.fullSync.completion, "Cancelled")
        XCTAssertFalse(recovery.fullSync.inFlight)
    }

    func testTimeoutCancelsTheRunDuringThrottle() async throws {
        let recovery = RecoveryCoordinator(client: try StubRecentHistoryClient.make())
        let throttling = expectation(description: "throttle entered")
        var resumeTimeout: CheckedContinuation<Void, Never>?
        var requests = 0
        recovery.fullHistoryRequest = {}
        recovery.historyAnchorLoader = { [self.anchor(1), self.anchor(2)] }
        recovery.historyTimeoutSleep = { await withCheckedContinuation { resumeTimeout = $0 } }
        recovery.historyRequest = { _, _ in requests += 1 }
        recovery.historySleep = { _ in
            throttling.fulfill()
            try await Task.sleep(for: .seconds(3600))
        }
        recovery.startFullHistorySync()
        await fulfillment(of: [throttling], timeout: 2)
        resumeTimeout?.resume()
        await recovery.waitForFullHistorySync()
        XCTAssertEqual(requests, 1)
        XCTAssertFalse(recovery.fullSync.inFlight)
        XCTAssertEqual(recovery.fullSync.completion, "Timed out waiting for history")
    }

    func testRequestFailureIsReportedAndStopsTheRun() async throws {
        struct Failure: Error {}
        let recovery = RecoveryCoordinator(client: try StubRecentHistoryClient.make())
        var requests = 0
        recovery.fullHistoryRequest = {}
        recovery.historyAnchorLoader = { [self.anchor(1), self.anchor(2)] }
        recovery.historyRequest = { _, _ in requests += 1; throw Failure() }
        recovery.startFullHistorySync()
        await recovery.waitForFullHistorySync()
        XCTAssertEqual(requests, 1)
        XCTAssertNotNil(recovery.fullSync.failure)
        XCTAssertEqual(recovery.fullSync.completion, "History request failed")
    }
}
