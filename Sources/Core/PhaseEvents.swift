/// Single-owner, synchronous dispatch. All accepted events are mandatory.
/// Install subscribers at idle boundaries only. Failed batches remain caller-owned.
public final class PhaseEvents<Event> {
    public enum Phase: Int, CaseIterable { case physics, gameplay, presentation }
    public final class Subscription {
        fileprivate init() {}
    }
    public enum Failure: Error { case busy, capacity, stale, noReceiver, closed }
    private struct Receiver {
        let token: Subscription
        let phase: Phase
        let deliver: (Event) -> Void
    }
    private let eventLimit, receiverLimit: Int
    private var receivers: [Receiver] = []
    private var pending: [Event] = []
    private var dispatching = false
    private var closed = false
    public private(set) var count = 0
    public var logicalStorageBytes: Int {
        receiverLimit * MemoryLayout<Receiver>.stride + eventLimit * MemoryLayout<Event>.stride
    }

    public init?(maximumEvents: Int, maximumReceivers: Int) {
        guard (1...1024).contains(maximumEvents), (1...32).contains(maximumReceivers),
              MemoryLayout<Event>.stride <= 4096 else { return nil }
        eventLimit = maximumEvents
        receiverLimit = maximumReceivers
        pending.reserveCapacity(eventLimit)
        receivers.reserveCapacity(receiverLimit)
    }

    private func checkIdle() throws {
        guard !closed else { throw Failure.closed }
        guard !dispatching, pending.isEmpty else { throw Failure.busy }
    }

    public func subscribe(_ phase: Phase, _ deliver: @escaping (Event) -> Void) throws -> Subscription {
        try checkIdle()
        guard receivers.count < receiverLimit else { throw Failure.capacity }
        let token = Subscription()
        receivers.append(Receiver(token: token, phase: phase, deliver: deliver))
        return token
    }

    public func unsubscribe(_ token: Subscription) throws {
        try checkIdle()
        guard let i = receivers.firstIndex(where: { $0.token === token }) else { throw Failure.stale }
        receivers.remove(at: i)
    }

    public func enqueue(_ batch: [Event]) throws {
        guard !closed else { throw Failure.closed }
        guard !dispatching else { throw Failure.busy }
        guard !receivers.isEmpty else { throw Failure.noReceiver }
        guard batch.count <= eventLimit - pending.count else { throw Failure.capacity }
        pending.append(contentsOf: batch)
        count = pending.count
    }

    /// All events in a phase finish before the next phase. Registration order
    /// breaks ties within one event. Recursive mutations fail synchronously.
    public func flush() throws {
        guard !closed else { throw Failure.closed }
        guard !dispatching else { throw Failure.busy }
        dispatching = true
        for phase in Phase.allCases {
            for event in pending {
                for receiver in receivers where receiver.phase == phase { receiver.deliver(event) }
            }
        }
        count = 0
        pending.removeAll(keepingCapacity: true)
        dispatching = false
    }

    public func close() throws {
        try checkIdle()
        closed = true
        receivers.removeAll()
        pending.removeAll()
    }
}
