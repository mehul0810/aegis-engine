import AegisCore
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

    private static func boxWorld(_ trial: WorkerTrial, stacked: Bool) throws -> (PhysicsWorld, [PhysicsBody]) {
        let world = try trial.world(capacity: 256, gravity: [0, -10, 0])
        _ = try world.createBox(position: [0,-1,0], halfExtent: [40,1,40], motion: .stationary)
        var bodies = [PhysicsBody]()
        for i in 0..<128 {
            let center: SIMD3<Float> = stacked
                ? [2 * Float(i % 4), 1 + Float(i / 16), 2 * Float((i / 4) % 4)]
                : [2 * Float(i % 16), 2 + 0.1 * Float(i % 8), 2 * Float(i / 16)]
            bodies.append(try world.createBox(position: center, halfExtent: [0.5,0.5,0.5], motion: .dynamic))
        }
        return (world, bodies)
    }

    private static func boxes(_ trial: WorkerTrial, stacked: Bool) throws -> [PhysicsTransform] {
        let (world, bodies) = try boxWorld(trial, stacked: stacked)
        for tick in 1...220 {
            let start = DispatchTime.now().uptimeNanoseconds
            try world.step(seconds: 1 / 240)
            try trial.record(world, tick: tick, elapsed: DispatchTime.now().uptimeNanoseconds - start)
        }
        return try bodies.map { try world.transform(of: $0) }
    }

    static func verifyWorkerCosts(paired: Bool) async throws {
        func measure<State: Equatable>(_ name: String, play: (WorkerTrial) throws -> State) throws -> PhysicsWorkerProfile {
            var reference: State?
            var rows = Array(repeating: [PhysicsWorkerProfile.Run](), count: 5)
            func run(_ workers: Int, _ round: Int, mode: String = "fixed", profile: PhysicsWorkerProfile? = nil) throws -> PhysicsWorkerProfile.Run {
                let trial = WorkerTrial(workers: workers, profile: profile)
                let state = try play(trial)
                if let reference {
                    guard state == reference else { throw Failure.verificationFailed }
                } else {
                    reference = state
                }
                let cost = try trial.result()
                print(name, mode, workers, round, cost.meanNanoseconds,
                      cost.p95Nanoseconds, trial.scratch, separator: ",")
                return cost
            }
            for round in 0..<15 {
                for offset in 0..<5 {
                    let workers = (round + offset) % 5
                    rows[workers].append(try run(workers, round))
                }
            }
            var profile = try PhysicsWorkerProfile(runsByWorkerCount: rows)
            if paired {
                let proposed = profile.recommendedWorkers(ceiling: 4)
                var pairs = [PhysicsWorkerProfile.Pair]()
                for round in 0..<16 {
                    let first = round.isMultiple(of: 2)
                    func control() throws -> PhysicsWorkerProfile.Run {
                        try run(0, round, mode: "control")
                    }
                    func challenge() throws -> PhysicsWorkerProfile.Run {
                        // Serial calibration cannot be promoted using holdout data.
                        if proposed == 0 { return try run(1, round, mode: "diagnostic") }
                        return try run(proposed, round, mode: "candidate", profile: profile)
                    }
                    let a = try first ? control() : challenge()
                    let b = try first ? challenge() : control()
                    if proposed > 0 {
                        pairs.append(.init(round: round, workers: proposed, serialFirst: first,
                                           serial: first ? a : b, candidate: first ? b : a))
                    }
                }
                let result = try profile.validate(holdout: pairs)
                profile = result.profile
                let score = pairs.isEmpty ? "n/a" : "\(result.passingPairs)/16"
                let report = "Holdout \(name) proposed=\(proposed) verdict=\(result.verdict.rawValue) passing=\(score)\n"
                FileHandle.standardError.write(Data(report.utf8))
            }
            let selected = profile.recommendedWorkers(ceiling: 4)
            for round in 0..<15 { _ = try run(selected, round, mode: "selected", profile: profile) }
            return profile
        }
        print("scene,mode,admitted,round,mean_ns,p95_ns,peak_bytes")
        _ = try measure("grid") { try boxes($0, stacked: false) }
        let profile = try measure("stack") { try boxes($0, stacked: true) }
        _ = try measure("convoy") { try convoy(count: 3, batched: true, trial: $0) }
        try await sharedReplay(.rigid(profile))
        try await sharedReplay(.characters)
    }

    private enum SharedLoad {
        case rigid(PhysicsWorkerProfile)
        case characters
    }

    private static func sharedReplay(_ load: SharedLoad) async throws {
        typealias Stream = WorldSectorStream<Int, UInt8>
        let (policy, configuration) = try optionalBudget()
        let ledger = ResourceResidencyBudget(limits: configuration.budgetLimits)
        guard let jobs = EngineJobSystemConfiguration(maximumConcurrentJobs: 5, maximumQueuedJobs: 8),
              let origin = WorldPosition(meters: .zero) else { throw Failure.invalidFixture }
        let runtime = EngineRuntime(configuration: .nativeLab, jobSystemConfiguration: jobs)
        let gate = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let release = Task { for await _ in gate.stream {} }
        defer { gate.continuation.finish() }
        guard let stream = Stream(maximumSectors: 4, maximumSectorBytes: 4, maximumResidentBytes: 16,
                                  maximumConcurrentLoads: 4, runtime: runtime, residencyBudget: ledger,
                                  load: { request in
            await release.value
            return UInt8(request.id)
        }) else { throw Failure.invalidFixture }
        let requests = (1...4).map { Stream.Request(id: $0, origin: origin, residentBytes: 4) }
        let profile: PhysicsWorkerProfile?
        switch load {
        case .rigid(let measured): profile = measured
        case .characters: profile = nil // The stack calibration excludes capsule movement.
        }
        let target = profile?.recommendedWorkers(ceiling: 4) ?? 4
        let (world, bodies) = try boxWorld(WorkerTrial(workers: target, profile: profile), stacked: true)
        let (serial, controls) = try boxWorld(WorkerTrial(workers: 0, profile: nil), stacked: true)
        func moves(_ scene: PhysicsWorld) throws -> [PhysicsCharacterInput] {
            guard case .characters = load else { return [] }
            return try [-8, -6].map { (x: Float) in
                let actor = try scene.createCapsuleCharacter(feet: [x, 0, 0], radius: 0.3, cylinderHalfHeight: 0.5)
                return PhysicsCharacterInput(character: actor, horizontalVelocity: [0, 0, 1], headingRadians: 0)
            }
        }
        let actors = try moves(world), reference = try moves(serial)
        let grant = actors.isEmpty ? PhysicsWorld.rigidStepScratchBoundBytes : PhysicsWorld.characterStepScratchBoundBytes
        @Sendable func advance(_ scene: PhysicsWorld, _ inputs: [PhysicsCharacterInput], tick: UInt64,
                               limit: Int) throws -> Int {
            guard let first = inputs.first else {
                return try scene.step(seconds: 1 / 240, sharedWorkerLimit: limit, scratchBudgetBytes: grant)
            }
            if tick.isMultiple(of: 2) {
                return try scene.step(seconds: 1 / 240, moving: inputs, sharedWorkerLimit: limit, scratchBudgetBytes: grant)
            }
            return try scene.step(seconds: 1 / 240, moving: first.character, horizontalVelocity: first.horizontalVelocity,
                                  headingRadians: first.headingRadians, sharedWorkerLimit: limit, scratchBudgetBytes: grant)
        }
        var pressure = ResourcePressurePolicy(configuration: configuration)
        var coordinator = OptionalWorkOrchestrator.Coordinator(policy: policy)
        try runtime.start()
        do {
            for tick: UInt64 in 1...220 {
                if tick == 121 {
                    gate.continuation.finish()
                    await stream.waitForLoads()
                    for request in requests {
                        guard await stream.payload(for: request) == UInt8(request.id) else { throw Failure.verificationFailed }
                    }
                    try await stream.update([])
                }
                let memory = pressure.evaluate(.init(residency: ledger.snapshot, systemPressure: nil,
                                                     monotonicTimeNanoseconds: tick))
                guard let decision = coordinator.evaluateDetailed(pressure: memory,
                    cpuRatio: tick == 182 ? 1 : 0.5, gpuRatio: 0.5, storageRatio: 0.5, thermalLimited: false,
                    sampledAt: tick, now: tick, maximumAge: 0, activePhysics: 0, physicsBytes: 0,
                    streamingBytes: 16, currentRank: 1, minimumRank: 0, preferredRank: 1,
                    overlapBytes: 1, transitionCooldown: 2) else { throw Failure.verificationFailed }
                if tick == 61 {
                    try await stream.update(required: [], optional: requests,
                        pressure: decision.plan.streamingPressureDecision(atMonotonicTimeNanoseconds: tick))
                    guard runtime.jobMetrics?.runningJobCount == 4 else { throw Failure.verificationFailed }
                }
                let job = try runtime.submitPhysicsStep(decision: decision, maximumWorkers: 4,
                    estimatedMemoryBytes: grant,
                    now: { tick == 181 ? tick + 1 : tick }) { limit in
                    (limit, try advance(world, actors, tick: tick, limit: limit))
                }
                let (limit, admitted) = try await job.value()
                let held = (61...120).contains(tick) || (181...183).contains(tick)
                // Profiled pools need 60 matching ticks. The unprofiled world starts
                // with its local pool, then both must reacquire after the 60 held ticks.
                let ready = (actors.isEmpty ? tick == 60 : tick <= 60) || tick == 180 || tick >= 184
                guard limit == (held ? 0 : 4), admitted == (ready ? target : 0) else { throw Failure.verificationFailed }
                if let first = reference.first {
                    if tick.isMultiple(of: 2) {
                        try serial.step(seconds: 1 / 240, moving: reference)
                    } else {
                        try serial.step(seconds: 1 / 240, moving: first.character,
                                        horizontalVelocity: first.horizontalVelocity, headingRadians: first.headingRadians)
                    }
                } else {
                    try serial.step(seconds: 1 / 240)
                }
                for (actor, control) in zip(actors, reference) {
                    guard try world.characterState(of: actor.character) == serial.characterState(of: control.character)
                    else { throw Failure.verificationFailed }
                }
                for (body, control) in zip(bodies, controls) {
                    guard try world.transform(of: body) == serial.transform(of: control) else {
                        throw Failure.verificationFailed
                    }
                }
            }
        } catch {
            gate.continuation.finish()
            _ = await runtime.shutdownAndDrain(timeout: 5)
            _ = runtime.shutdown()
            throw error
        }
        guard await runtime.shutdownAndDrain(timeout: 5) == .drained, runtime.shutdown().completed,
              runtime.jobMetrics?.succeededCount == 224, runtime.jobMetrics?.reservedMemoryBytes == 0,
              ledger.snapshot.liveLeaseCount == 0 else { throw Failure.verificationFailed }
        let label = actors.isEmpty ? "Shared physics" : "Shared character physics"
        let report = "\(label): 220 ticks, 4 sector loads, ceiling 4/0/4, selected \(target), zero leases\n"
        FileHandle.standardError.write(Data(report.utf8))
    }
}
