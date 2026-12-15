import Foundation
import Bridge

/// One synchronous Go producer and one asynchronous Swift consumer. Only
/// wakeups coalesce. Payloads stay in the FIFO until the consumer takes them.
final class WAEventBus: NSObject, BridgeEventSinkProtocol, @unchecked Sendable {
    typealias RawEvent = (kind: String, payload: String)
    static let capacity = 256

    private let condition = NSCondition()
    private var queue: [RawEvent] = []
    private var closed = false
    private var peak = 0
    private var waits = 0
    private let signal = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))

    var ready: AsyncStream<Void> { signal.stream }

    var metrics: (depth: Int, peak: Int, waits: Int) {
        condition.lock()
        defer { condition.unlock() }
        return (queue.count, peak, waits)
    }

    // Called only on the Go producer thread. Never block a Swift executor.
    func onEvent(_ eventType: String?, jsonPayload: String?) {
        guard let kind = eventType, let payload = jsonPayload else { return }
        condition.lock()
        while !closed && queue.count == Self.capacity {
            waits += 1
            condition.wait()
        }
        guard !closed else { condition.unlock(); return }
        let wake = queue.isEmpty
        queue.append((kind, payload))
        peak = max(peak, queue.count)
        condition.unlock()
        if wake { signal.continuation.yield(()) }
    }

    func takeBatch() -> [RawEvent] {
        condition.lock()
        defer { condition.unlock() }
        let batch = queue
        queue = []
        condition.signal()
        return batch
    }

    func finish() {
        condition.lock()
        closed = true
        queue.removeAll()
        condition.broadcast()
        condition.unlock()
        signal.continuation.finish()
    }
}
