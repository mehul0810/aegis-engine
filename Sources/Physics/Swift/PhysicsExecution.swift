import Foundation

/// A shared admission limit for fixed Jolt scratch arenas, including clones.
/// Body, job system and cooked shape memory are outside this ledger.
public final class PhysicsScratchBudget: @unchecked Sendable {
    public let limitBytes: Int
    private let lock = NSLock()
    private var reserved = 0

    public init(limitBytes: Int) throws {
        guard limitBytes >= 0 else { throw PhysicsError.invalidInput }
        self.limitBytes = limitBytes
    }

    public var reservedBytes: Int {
        lock.lock()
        defer { lock.unlock() }
        return reserved
    }

    final class Reservation: Sendable {
        private let budget: PhysicsScratchBudget
        init(_ budget: PhysicsScratchBudget) { self.budget = budget }
        deinit { budget.release() }
        func duplicate() throws -> Reservation { try budget.reserve() }
    }

    func reserve() throws -> Reservation {
        lock.lock()
        defer { lock.unlock() }
        let bytes = PhysicsWorld.scratchAllocatorCapacityBytesPerWorld
        guard bytes <= limitBytes - reserved else { throw PhysicsError.capacityReached }
        reserved += bytes
        return Reservation(self)
    }

    private func release() {
        lock.lock()
        reserved -= PhysicsWorld.scratchAllocatorCapacityBytesPerWorld
        lock.unlock()
    }
}

/// The calling thread always participates. Worker counts exclude that thread.
public enum PhysicsScheduling: Sendable, Equatable {
    case serial
    case adaptive(maxWorkers: Int, minimumActiveBodies: Int)

    func validate() throws {
        if case let .adaptive(workers, threshold) = self {
            guard (1...4).contains(workers), (1...256).contains(threshold) else {
                throw PhysicsError.invalidInput
            }
        }
    }

    func workerLimit(processors: Int, lowPower: Bool, thermal: ProcessInfo.ThermalState) -> Int {
        guard case let .adaptive(limit, _) = self, processors > 2, !lowPower,
              thermal == .nominal || thermal == .fair else { return 0 }
        // Leave one logical CPU for non-physics work in addition to the caller.
        return min(limit, processors - 2)
    }

    var currentLimit: Int {
        guard self != .serial else { return 0 }
        let process = ProcessInfo.processInfo
        return workerLimit(processors: process.activeProcessorCount,
                           lowPower: process.isLowPowerModeEnabled, thermal: process.thermalState)
    }
}
