import AegisMetal
import AegisPhysics
import Foundation

extension InteractionSimulation {
    /// Sample-only calibration. Keep timing, fixture identity and comparisons outside the solver.
    final class WorkerTrial {
        let workers: Int
        let profile: PhysicsWorkerProfile?
        private var timings = [UInt64]()
        private(set) var scratch = 0

        init(workers: Int, profile: PhysicsWorkerProfile?) {
            self.workers = workers
            self.profile = profile
            timings.reserveCapacity(960)
        }

        func world(capacity: Int, gravity: SIMD3<Float> = [0, -9.81, 0]) throws -> PhysicsWorld {
            let limit = profile == nil ? workers : 4
            let policy: PhysicsScheduling = limit == 0 ? .serial : .adaptive(maxWorkers: limit, minimumActiveBodies: 1)
            return try PhysicsWorld(maxBodies: capacity, gravity: gravity, scheduling: policy, workerProfile: profile)
        }

        func record(_ world: PhysicsWorld, tick: Int, elapsed: UInt64) throws {
            guard tick > 60 else { return }
            guard world.lastStepWorkerCount == workers else {
                throw RenderError.badCommand("Worker calibration requires \(workers) available workers at tick \(tick), got \(world.lastStepWorkerCount)")
            }
            scratch = world.peakScratchBytes
            guard scratch <= PhysicsWorld.rigidStepScratchBoundBytes else { throw Failure.verificationFailed }
            timings.append(elapsed)
        }

        func result() throws -> PhysicsWorkerProfile.Run {
            guard !timings.isEmpty else { throw Failure.verificationFailed }
            return .init(meanNanoseconds: timings.reduce(0, +) / UInt64(timings.count),
                         p95Nanoseconds: timings.sorted()[(timings.count * 95 - 1) / 100])
        }
    }

    private static func boxes(_ trial: WorkerTrial, stacked: Bool) throws -> [PhysicsTransform] {
        let world = try trial.world(capacity: 256, gravity: [0, -10, 0])
        _ = try world.createBox(position: [0,-1,0], halfExtent: [40,1,40], motion: .stationary)
        var bodies = [PhysicsBody]()
        for i in 0..<128 {
            let center: SIMD3<Float> = stacked
                ? [2 * Float(i % 4), 1 + Float(i / 16), 2 * Float((i / 4) % 4)]
                : [2 * Float(i % 16), 2 + 0.1 * Float(i % 8), 2 * Float(i / 16)]
            bodies.append(try world.createBox(position: center, halfExtent: [0.5,0.5,0.5], motion: .dynamic))
        }
        for tick in 1...220 {
            let start = DispatchTime.now().uptimeNanoseconds
            try world.step(seconds: 1 / 240)
            try trial.record(world, tick: tick, elapsed: DispatchTime.now().uptimeNanoseconds - start)
        }
        return try bodies.map { try world.transform(of: $0) }
    }

    static func verifyWorkerCosts() throws {
        func measure<State: Equatable>(_ name: String, play: (WorkerTrial) throws -> State) throws {
            var reference: State?
            var rows = Array(repeating: [PhysicsWorkerProfile.Run](), count: 5)
            func run(_ workers: Int, _ round: Int, profile: PhysicsWorkerProfile? = nil) throws -> PhysicsWorkerProfile.Run {
                let trial = WorkerTrial(workers: workers, profile: profile)
                let state = try play(trial)
                if let reference {
                    guard state == reference else { throw Failure.verificationFailed }
                } else {
                    reference = state
                }
                let cost = try trial.result()
                print(name, profile == nil ? "fixed" : "selected", workers, round, cost.meanNanoseconds,
                      cost.p95Nanoseconds, trial.scratch, separator: ",")
                return cost
            }
            for round in 0..<15 {
                for offset in 0..<5 {
                    let workers = (round + offset) % 5
                    rows[workers].append(try run(workers, round))
                }
            }
            let profile = try PhysicsWorkerProfile(runsByWorkerCount: rows)
            let selected = profile.recommendedWorkers(ceiling: 4)
            for round in 0..<15 { _ = try run(selected, round, profile: profile) }
        }
        print("scene,mode,admitted,round,mean_ns,p95_ns,peak_bytes")
        try measure("grid") { try boxes($0, stacked: false) }
        try measure("stack") { try boxes($0, stacked: true) }
        try measure("convoy") { try convoy(count: 3, batched: true, trial: $0) }
    }
}
