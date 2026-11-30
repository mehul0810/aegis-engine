import Foundation

/// Three reusable admission slots owned by one native driver. Stop cancels reservations
/// and rejects new submissions. Already committed work releases its slot on Metal completion.
final class NativeFrameSubmissions: @unchecked Sendable {
    // A ticket keeps this identity alive without retaining the driver or its resources.
    fileprivate final class Owner: Equatable, Sendable {
        static func == (lhs: Owner, rhs: Owner) -> Bool { lhs === rhs }
    }

    struct Ticket: Equatable, Sendable {
        fileprivate let owner: Owner
        let slot: Int
        fileprivate let serial: UInt64
    }

    private enum Slot {
        case free, reserved(UInt64), submitted(UInt64)
    }

    // Metal can complete on a different thread. Every mutable field is protected by this lock.
    static let capacity = 3
    private let lock = NSLock()
    private let owner = Owner()
    private var slots = Array(repeating: Slot.free, count: capacity)
    private var serial: UInt64 = 0
    private var closed = false

    func reserve() -> Ticket? {
        lock.withLock {
            guard !closed, serial < UInt64.max,
                  let slot = slots.firstIndex(where: { if case .free = $0 { true } else { false } }) else { return nil }
            serial += 1
            slots[slot] = .reserved(serial)
            return Ticket(owner: owner, slot: slot, serial: serial)
        }
    }

    func abandon(_ ticket: Ticket) {
        guard ticket.owner === owner else { return }
        lock.withLock {
            if case .reserved(ticket.serial) = slots[ticket.slot] { slots[ticket.slot] = .free }
        }
    }

    func submit(_ ticket: Ticket) -> Bool {
        guard ticket.owner === owner else { return false }
        return lock.withLock {
            guard !closed, case .reserved(ticket.serial) = slots[ticket.slot] else { return false }
            slots[ticket.slot] = .submitted(ticket.serial)
            return true
        }
    }

    func complete(_ ticket: Ticket) {
        guard ticket.owner === owner else { return }
        lock.withLock {
            if case .submitted(ticket.serial) = slots[ticket.slot] { slots[ticket.slot] = .free }
        }
    }

    /// Cancels pending reservations. Committed work retains its accounting until completion.
    func close() {
        lock.withLock {
            closed = true
            for index in slots.indices {
                if case .reserved = slots[index] { slots[index] = .free }
            }
        }
    }

    var pending: Int {
        lock.withLock {
            slots.reduce(into: 0) { total, slot in
                if case .submitted = slot { total += 1 }
            }
        }
    }
}
