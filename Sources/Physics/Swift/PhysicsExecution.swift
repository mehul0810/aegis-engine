import Foundation

/// A shared admission limit for fixed Jolt scratch arenas, including clones.
/// Body, job system and cooked shape memory are outside this ledger.
public final class PhysicsScratchBudget: @unchecked Sendable {
    /// A consistent ledger observation. Rejections count local budget denials,
    /// not native process-slot failures after a reservation was made.
    public struct Snapshot: Equatable, Sendable {
        public let limitBytes: Int
        public let reservedBytes: Int
        public let peakReservedBytes: Int
        public let rejectedAdmissions: UInt64
    }

    public let limitBytes: Int
    private let lock = NSLock()
    private var reserved = 0
    private var peakReserved = 0
    private var rejected: UInt64 = 0

    public init(limitBytes: Int) throws {
        guard limitBytes >= 0 else { throw PhysicsError.invalidInput }
        self.limitBytes = limitBytes
    }

    public var reservedBytes: Int {
        lock.lock()
        defer { lock.unlock() }
        return reserved
    }

    /// Values are sampled together while holding the ledger lock. Peak records
    /// admitted capacity, including a reservation later rolled back on native
    /// creation failure. It is not a measurement of physical memory use.
    public var snapshot: Snapshot {
        lock.lock()
        defer { lock.unlock() }
        return Snapshot(limitBytes: limitBytes, reservedBytes: reserved,
                        peakReservedBytes: peakReserved, rejectedAdmissions: rejected)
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
        guard bytes <= limitBytes - reserved else {
            if rejected < UInt64.max { rejected += 1 }
            throw PhysicsError.capacityReached
        }
        reserved += bytes
        peakReserved = max(peakReserved, reserved)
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

/// A caller-owned calibration for one workload, build and device configuration.
/// Pass 15 matched runs per size, indexed by workers (serial first). Measure
/// the same ticks, excluding warmup. Rebuild when the workload or pin changes.
public struct PhysicsWorkerProfile: Sendable {
    public struct Run: Sendable {
        public let meanNanoseconds: UInt64
        public let p95Nanoseconds: UInt64

        public init(meanNanoseconds: UInt64, p95Nanoseconds: UInt64) {
            self.meanNanoseconds = meanNanoseconds
            self.p95Nanoseconds = p95Nanoseconds
        }
    }

    /// One precomputed decision per ceiling. No timings enter the simulation.
    private let choices: [Int]

    public init(runsByWorkerCount runs: [[Run]]) throws {
        guard (2...5).contains(runs.count) else { throw PhysicsError.invalidInput }
        var choices = [0]
        var serialMean: UInt64 = 0, serialTail: UInt64 = 0, best: UInt64 = 0
        for (workers, samples) in runs.enumerated() {
            guard samples.count == 15, samples.allSatisfy({
                $0.meanNanoseconds > 0 && $0.p95Nanoseconds > 0
            }) else { throw PhysicsError.invalidInput }
            let mean = samples.map(\.meanNanoseconds).sorted()[7]
            let tail = samples.map(\.p95Nanoseconds).sorted()[7]
            if workers == 0 {
                serialMean = mean
                serialTail = tail
                best = mean
                continue
            }
            // Require a 10% saving, at most 10% tail growth and prefer
            // smaller pools on ties. Subtraction avoids overflowing timings.
            let savesEnough = mean < serialMean && serialMean - mean >= (serialMean - 1) / 10 + 1
            let tailFits = tail <= serialTail || tail - serialTail <= serialTail / 10
            if savesEnough && tailFits && mean < best {
                choices.append(workers)
                best = mean
            } else {
                choices.append(choices[workers - 1])
            }
        }
        self.choices = choices
    }

    public func recommendedWorkers(ceiling: Int) -> Int {
        choices[min(max(ceiling, 0), choices.count - 1)]
    }
}
