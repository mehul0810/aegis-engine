@testable import AegisPhysics
import XCTest

final class PhysicsWorkerProfileTests: XCTestCase {
    private typealias Profile = PhysicsWorkerProfile

    private func samples(_ mean: UInt64, _ tail: UInt64 = 100) -> [Profile.Run] {
        Array(repeating: .init(meanNanoseconds: mean, p95Nanoseconds: tail), count: 15)
    }

    func testBoundedSelection() throws {
        let base = samples(100)
        for rows in [[], [base], [base, []], [base, base + base], [base, samples(0)],
                     [samples(1, 0), base], Array(repeating: base, count: 6)] {
            XCTAssertThrowsError(try Profile(runsByWorkerCount: rows))
        }
        var wins = samples(90, 110)
        wins[0] = .init(meanNanoseconds: .max, p95Nanoseconds: .max)
        let profile = try Profile(runsByWorkerCount: [base, samples(91), wins, samples(70, 111), wins])
        XCTAssertEqual([Int.min, 0, 1, 2, 3, 4, Int.max].map(profile.recommendedWorkers), [0,0,0,2,2,2,2])
        let extreme = try Profile(runsByWorkerCount: [samples(.max, .max), samples(1, .max)])
        XCTAssertEqual(extreme.recommendedWorkers(ceiling: 4), 1)
        let rounded = try Profile(runsByWorkerCount: [samples(101), samples(91)])
        XCTAssertEqual(rounded.recommendedWorkers(ceiling: 1), 0)
    }

    private func pair(_ round: Int, workers: Int = 2, serialFirst: Bool? = nil,
                      mean: UInt64 = 90, tail: UInt64 = 110) -> Profile.Pair {
        .init(round: round, workers: workers, serialFirst: serialFirst ?? round.isMultiple(of: 2),
              serial: .init(meanNanoseconds: 100, p95Nanoseconds: 100),
              candidate: .init(meanNanoseconds: mean, p95Nanoseconds: tail))
    }

    func testHoldoutRequiresRepeatabilityInBothBlocksAndOrders() throws {
        let profile = try Profile(runsByWorkerCount: [samples(100), samples(89), samples(80), samples(80)])
        let pairs = (0..<16).map { pair($0) }
        var tolerant = pairs
        tolerant[0] = pair(0, mean: .max, tail: .max)
        tolerant[9] = pair(9, tail: 111)
        let accepted = try profile.validate(holdout: tolerant)
        XCTAssertEqual(accepted.verdict, .confirmed)
        XCTAssertEqual(accepted.passingPairs, 14)
        XCTAssertEqual(accepted.profile.recommendedWorkers(ceiling: 4), 2)
        XCTAssertEqual(accepted.profile.recommendedWorkers(ceiling: 1), 0)
        // Same total, but either two misses early or both in serial-first pairs.
        for second in [1, 8] {
            var unstable = pairs
            unstable[0] = pair(0, mean: 91)
            unstable[second] = pair(second, tail: 111)
            let result = try profile.validate(holdout: unstable)
            XCTAssertEqual(result.verdict, .inconclusive)
            XCTAssertEqual(result.passingPairs, 14)
            XCTAssertEqual(result.profile.recommendedWorkers(ceiling: 4), 0)
        }
        let ties = try profile.validate(holdout: (0..<16).map { pair($0, mean: 100) })
        XCTAssertEqual(ties.passingPairs, 0)
        XCTAssertEqual(ties.verdict, .inconclusive)
    }

    func testHoldoutRejectsMixedIncompleteAndInvalidPairs() throws {
        let profile = try Profile(runsByWorkerCount: [samples(100), samples(95), samples(75)])
        let pairs = (0..<16).map { pair($0) }
        XCTAssertThrowsError(try profile.validate(holdout: Array(pairs.dropLast())))
        XCTAssertThrowsError(try profile.validate(holdout: pairs + pairs))
        for invalid in [pair(0), pair(1, workers: 1), pair(1, serialFirst: true),
                        pair(1, mean: 0), pair(1, tail: 0)] {
            var mixed = pairs
            mixed[1] = invalid
            XCTAssertThrowsError(try profile.validate(holdout: mixed))
        }
        let serial = try Profile(runsByWorkerCount: [samples(100), samples(92)])
        XCTAssertThrowsError(try serial.validate(holdout: pairs))
        XCTAssertEqual(try serial.validate(holdout: []).verdict, .serial)
    }

    func testSharedCeilingRefusesInvalidInputBeforeStepping() throws {
        let world = try PhysicsWorld(maxBodies: 1, scheduling: .adaptive(maxWorkers: 1, minimumActiveBodies: 1))
        let body = try world.createSphere(position: [0, 10, 0], radius: 1, motion: .dynamic)
        let before = try world.transform(of: body)
        XCTAssertThrowsError(try world.step(seconds: 1 / 60, sharedWorkerLimit: -1))
        XCTAssertEqual(try world.transform(of: body), before)
        XCTAssertEqual(try world.step(seconds: 1 / 60, sharedWorkerLimit: 0), 0)
        XCTAssertLessThan(try world.transform(of: body).position.y, before.position.y)
        XCTAssertLessThanOrEqual(try world.step(seconds: 1 / 60, sharedWorkerLimit: .max), 1)
    }

    func testTransitionsAndFallbackMatchSerial() throws {
        let policy = PhysicsScheduling.adaptive(maxWorkers: 2, minimumActiveBodies: 1)
        let light = try Profile(runsByWorkerCount: [samples(100), samples(94), samples(99)])
        let dense = try Profile(runsByWorkerCount: [samples(100), samples(85), samples(70), samples(60)])
        let world = try PhysicsWorld(maxBodies: 1, scheduling: policy, workerProfile: light)
        let serial = try PhysicsWorld(maxBodies: 1)
        serial.applyWorkerProfile(dense)
        let body = try world.createSphere(position: [0, 100, 0], radius: 1, motion: .dynamic)
        let reference = try serial.createSphere(position: [0, 100, 0], radius: 1, motion: .dynamic)
        func steps(_ count: Int, _ limit: Int, _ expected: Int) throws {
            for _ in 0..<count {
                try world.step(seconds: 1 / 240, workerLimit: limit)
                try serial.step(seconds: 1 / 240, workerLimit: 4)
                XCTAssertEqual(serial.lastStepWorkerCount, 0)
                XCTAssertEqual(world.lastStepWorkerCount, expected)
                XCTAssertEqual(try world.transform(of: body), try serial.transform(of: reference))
            }
        }
        try steps(60, 4, 0)
        world.applyWorkerProfile(dense)
        try steps(59, 4, 0)
        XCTAssertThrowsError(try world.step(seconds: 1 / 240, scratchBudgetBytes: 0))
        XCTAssertEqual(world.reservedWorkers, 0)
        try steps(1, 4, 2)
        for _ in 0..<40 {
            try steps(1, 1, 0)
            try steps(1, 2, 2)
        }
        try steps(59, 1, 0)
        try steps(1, 1, 1)
        try steps(59, 2, 0)
        try steps(1, 2, 2)
        try steps(1, policy.workerLimit(processors: 8, lowPower: true, thermal: .nominal), 0)
        try steps(59, policy.workerLimit(processors: 8, lowPower: false, thermal: .serious), 0)
        XCTAssertEqual(world.reservedWorkers, 0)
        try steps(59, 2, 0)
        try steps(1, 2, 2)
        world.applyWorkerProfile(light)
        try steps(60, 2, 0)
        XCTAssertEqual(world.reservedWorkers, 0)
        XCTAssertLessThanOrEqual(world.peakScratchBytes, PhysicsWorld.rigidStepScratchBoundBytes)
    }

    func testNoPartialGrantAndCloneRecovery() throws {
        let policy = PhysicsScheduling.adaptive(maxWorkers: 3, minimumActiveBodies: 1)
        let profile = try Profile(runsByWorkerCount: [samples(100), samples(110), samples(120), samples(80)])
        let world = try PhysicsWorld(maxBodies: 1, scheduling: policy, workerProfile: profile)
        _ = try world.createSphere(position: [0, 100, 0], radius: 1, motion: .dynamic)
        for _ in 0..<60 { try world.step(seconds: 1 / 240, workerLimit: 3) }
        XCTAssertEqual(world.reservedWorkers, 3)
        let copy = try world.clone().world
        for _ in 0..<60 { try copy.step(seconds: 1 / 240, workerLimit: 3) }
        XCTAssertEqual(copy.reservedWorkers, 0)
        for _ in 0..<60 { try world.step(seconds: 1 / 240, workerLimit: 0) }
        for _ in 0..<60 { try copy.step(seconds: 1 / 240, workerLimit: 3) }
        XCTAssertEqual(copy.lastStepWorkerCount, 3)
    }
}
