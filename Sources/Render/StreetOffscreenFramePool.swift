import Metal

/// Dedicated target sets for overlapping offscreen commands on one queue. Call from one
/// executor. Access to a slot ends at release, and its next lease waits for GPU completion.
package final class StreetOffscreenFramePool {
    package struct Ticket: Equatable {
        fileprivate let owner: ObjectIdentifier
        fileprivate let slot: Int
        fileprivate let serial: UInt64
    }

    package enum PoolError: Error, Equatable {
        case invalidCapacity, budgetExceeded, invalidSubmission
    }

    private enum State {
        case free
        case reserved(UInt64)
        case submitted(UInt64, any MTLCommandBuffer)
        case retiring(any MTLCommandBuffer)
    }

    private let queue: any MTLCommandQueue
    private let targets: [StreetOffscreenBindings]
    private var states: [State]
    private var serial: UInt64 = 0
    package let estimatedBytes: Int

    package init(queue: any MTLCommandQueue, plan: OffscreenFramePlan, capacity: Int, budgetBytes: Int) throws {
        guard (1...3).contains(capacity) else { throw PoolError.invalidCapacity }
        let bytes = plan.estimatedTotalBytes.multipliedReportingOverflow(by: capacity)
        guard !bytes.overflow, bytes.partialValue <= budgetBytes else { throw PoolError.budgetExceeded }
        self.queue = queue
        estimatedBytes = bytes.partialValue
        targets = try (0..<capacity).map { _ in
            try StreetOffscreenBindings.allocate(plan: plan, device: queue.device)
        }
        states = Array(repeating: .free, count: capacity)
    }

    package func acquire() -> Ticket? {
        guard serial < UInt64.max else { return nil }
        for index in states.indices {
            if case let .retiring(command) = states[index], Self.finished(command) { states[index] = .free }
            if case .free = states[index] {
                serial += 1
                states[index] = .reserved(serial)
                return Ticket(owner: ObjectIdentifier(self), slot: index, serial: serial)
            }
        }
        return nil
    }

    /// Borrow only while encoding a reserved frame. Do not retain bindings across release.
    package func bindings(for ticket: Ticket) -> StreetOffscreenBindings? {
        guard ticket.owner == ObjectIdentifier(self),
              case .reserved(ticket.serial) = states[ticket.slot] else { return nil }
        return targets[ticket.slot]
    }

    /// Commits the tracked command. Use a standard retaining command buffer from this queue.
    package func submit(_ ticket: Ticket, command: any MTLCommandBuffer) throws {
        guard ticket.owner == ObjectIdentifier(self),
              case .reserved(ticket.serial) = states[ticket.slot],
              command.commandQueue === queue, command.status == .notEnqueued,
              command.retainedReferences else { throw PoolError.invalidSubmission }
        states[ticket.slot] = .submitted(ticket.serial, command)
        command.commit()
    }

    /// A completed readback remains owned by its ticket until release. Copy what the caller needs.
    package func readback(for ticket: Ticket) -> (any MTLBuffer)? {
        guard ticket.owner == ObjectIdentifier(self),
              case let .submitted(serial, command) = states[ticket.slot],
              serial == ticket.serial, command.status == .completed else { return nil }
        return targets[ticket.slot].readback
    }

    package func release(_ ticket: Ticket) {
        guard ticket.owner == ObjectIdentifier(self) else { return }
        switch states[ticket.slot] {
        case .reserved(ticket.serial):
            states[ticket.slot] = .free
        case let .submitted(serial, command) where serial == ticket.serial:
            states[ticket.slot] = Self.finished(command) ? .free : .retiring(command)
        default: break
        }
    }

    private static func finished(_ command: any MTLCommandBuffer) -> Bool {
        let status = command.status
        return status == .completed || status == .error
    }
}
