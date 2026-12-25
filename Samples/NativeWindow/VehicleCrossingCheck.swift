import AegisAssets
import AegisCore
import Darwin
import Foundation
import AegisPhysics

extension InteractionSimulation {
    private struct CrossingFrame {
        let chassis: PhysicsTransform
        let cell: UInt64
        let assigned: UInt64?
        let transferred: UInt64?
        let driving: Bool
        let wheels: [PhysicsTransform]
    }

    /// Wheel presentation can lose its grant. Chassis contact and lane ownership cannot.
    static func verifyVehicleCrossing(policy: OptionalWorkOrchestrator, configuration: ResourcePressurePolicy.Configuration) throws {
        try verifyHandling()
        try verifyVehicleSeats()
        for count in [1, 3] {
            let serial = try convoy(count: count, batched: false)
            guard try convoy(count: count, batched: true) == serial else { throw Failure.verificationFailed }
        }
        let reference = try driveCrossing(policy: policy, configuration: configuration, reduce: false)
        let reduced = try driveCrossing(policy: policy, configuration: configuration, reduce: true)
        for (index, frame) in reduced.enumerated() {
            let original = reference[index]
            guard frame.chassis == original.chassis, frame.cell == original.cell,
                  frame.assigned == original.assigned, frame.transferred == original.transferred,
                  frame.driving == original.driving, original.wheels.count == 4,
                  frame.wheels == (deferred(index) ? [] : original.wheels)
            else { throw Failure.verificationFailed }
        }
        guard let transfer = reference.firstIndex(where: { $0.transferred != nil }),
              let released = reference.firstIndex(where: { $0.assigned == nil }) else { throw Failure.verificationFailed }
        let detailed = reduced.filter { !$0.wheels.isEmpty }.count
        print("Vehicle crossing matched \(reference.count) ticks, \(detailed) detailed, transfer \(transfer + 1), "
              + "release \(released + 1), held z \(reference[239].chassis.position.z) m.")
    }

    enum VehicleSlot {
        case record(URL), restore(URL)
    }

    private struct Playback: Encodable {
        let tick: Int
        let cell: UInt64
        let reservedBy: UInt64?
        let driving: Bool
        let positions: [SIMD3<Float>]
        let rotations: [SIMD4<Float>]
    }

    /// The reader executes only ticks 106...480. Emit the same interval on both paths.
    static func verifyVehicleRestart(policy: OptionalWorkOrchestrator, configuration: ResourcePressurePolicy.Configuration,
                                     slot: VehicleSlot) throws {
        let frames = try driveCrossing(policy: policy, configuration: configuration, reduce: false, slot: slot)
        let result = frames.suffix(375).enumerated().map { index, frame in
            let parts = [frame.chassis] + frame.wheels
            return Playback(tick: 106 + index, cell: frame.cell, reservedBy: frame.assigned, driving: frame.driving,
                            positions: parts.map(\.position), rotations: parts.map(\.rotation))
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        print(String(decoding: try encoder.encode(result), as: UTF8.self))
    }

    private static func deferred(_ index: Int) -> Bool {
        (30..<120).contains(index) || (240..<320).contains(index)
    }

    static func crossingVehicle(trackHalfWidth x: Float = 0.7, axleOffset z: Float = 0.9) throws -> VehicleController {
        guard let spring = WheelSuspension(restLength: 0.5, springRate: 25_000, damping: 4_000,
                                          maximumLoad: 9_000, friction: 1),
              let drive = WheelDrivetrain(radius: 0.35, inertia: 2, driveTorque: 400, brakeTorque: 1_200,
                                          slipStiffness: 1_000, maximumSteerRadians: 0.4) else { throw Failure.invalidFixture }
        let mounts: [SIMD3<Float>] = [[-x, 0, -z], [x, 0, -z], [-x, 0, z], [x, 0, z]]
        let wheels = mounts.compactMap {
            VehicleController.Wheel(mount: $0, suspension: spring, drivetrain: drive, steers: $0.z > 0, driven: true)
        }
        guard let vehicle = VehicleController(wheels: wheels) else { throw Failure.invalidFixture }
        return vehicle
    }

    struct ConvoyFrame: Equatable {
        let owner: UInt64?
        let transfer: UInt64?
        let driving: [UInt64]
        let waiting: [UInt64]
        let live: [UInt64]
        let poses: [PhysicsTransform]
    }

    /// Same bodies and initial ordering in Jolt. Reverse only the submitted batch.
    static func convoy(count: Int, batched: Bool, trial: WorkerTrial? = nil) throws -> [ConvoyFrame] {
        typealias Gate = IntersectionControl
        let world = try trial?.world(capacity: count + 1) ?? PhysicsWorld(maxBodies: count + 1)
        _ = try world.createBox(position: [0, -0.5, 0], halfExtent: [10, 0.5, 50], motion: .stationary)
        let template = try crossingVehicle()
        var cars = try (0..<count).map { index in
            let body = try world.createBox(position: [0, 0.8, -5 * Float(index)], halfExtent: [0.8, 0.2, 1.2],
                                           motion: .dynamic, mass: 1_000)
            return VehicleController.Entry(id: UInt64(42 + index), chassis: body, controller: template, input: .disconnected)
        }
        let order = cars.map(\.id)
        if batched { cars.reverse() }
        func gate() throws -> Gate {
            try Gate(movements: [.init(id: 1, kind: .lane, zones: 1)], capacity: count, maximumWaitTicks: 60)
        }
        var link = try Gate.Link(upstream: gate(), departure: 1, downstream: gate(), receiving: 1)
        var first = [Gate.Permit]()
        var last = [Gate.Permit]()
        var departures = [UInt64]()
        var frames = [ConvoyFrame]()
        var elapsed = [UInt64]()
        var contacts = 0
        var simultaneous = 0
        for tick: UInt64 in 1...960 {
            func sample(_ permit: Gate.Permit, at z: Double) throws -> Gate.ExitSample {
                guard let car = cars.first(where: { $0.id == permit.agent }),
                      let plane = Gate.ExitPlane(movement: 1, point: [0, z], outward: [0, 1])
                else { throw Failure.unexpectedEntity }
                let p = try world.transform(of: car.chassis).position
                return try .init(permit: permit, exit: plane, center: [Double(p.x), Double(p.z)],
                                 forward: [0, 1], halfLength: 1.5, halfWidth: 1.5)
            }
            let arrivals = tick == 1 ? cars.map { Gate.Request(agent: $0.id, movement: 1) } : []
            let result = try link.advance(tick: tick,
                upstream: .init(green: [1], arrivals: arrivals, checking: first.map { try sample($0, at: 3) }),
                downstream: .init(green: [1], obstructedZones: tick <= 240 ? 1 : 0,
                                  checking: last.map { try sample($0, at: 14) }))
            if let prior = last.first, result.downstream.active.isEmpty {
                guard let index = cars.firstIndex(where: { $0.id == prior.agent }),
                      try world.transform(of: cars[index].chassis).position.z > 15.5 else { throw Failure.verificationFailed }
                try world.remove(cars[index].chassis)
                departures.append(cars.remove(at: index).id)
            }
            first = result.upstream.active
            last = result.downstream.active
            let driving = (first + last).map(\.agent)
            let waiting = result.upstream.waiting + result.downstream.waiting
            let live = cars.map(\.id).sorted()
            guard (driving + waiting).sorted() == live, driving.count <= 1 else { throw Failure.verificationFailed }
            for i in cars.indices {
                let id = cars[i].id
                if let rank = result.upstream.waiting.firstIndex(of: id) {
                    // Approach assigned queue positions without entering the junction.
                    let target = -1.5 - 5 * Float(rank)
                    let z = try world.transform(of: cars[i].chassis).position.z
                    cars[i].input = z < target - 1.4 ? .init(throttle: 0.25) : .disconnected
                } else {
                    cars[i].input = driving.contains(id) ? .init(throttle: 1) : .disconnected
                }
            }
            if !cars.isEmpty {
                let start = DispatchTime.now().uptimeNanoseconds
                var hits = 0
                if batched {
                    hits = try VehicleController.step(&cars, in: world, seconds: 1.0 / 60,
                        sharedWorkerLimit: .max, scratchBudgetBytes: PhysicsWorld.rigidStepScratchBoundBytes,
                        frictionAtContact: { _, _ in 1 }, lateralResistance: 2_000).contacts
                } else {
                    for i in cars.indices {
                        let car = cars[i]
                        var controller = car.controller
                        hits += try controller.apply(in: world, chassis: car.chassis, seconds: 1.0 / 60,
                            input: car.input, friction: 1, lateralResistance: 2_000)
                        cars[i] = .init(id: car.id, chassis: car.chassis, controller: controller, input: car.input)
                    }
                    try world.step(seconds: 1.0 / 60)
                }
                elapsed.append(DispatchTime.now().uptimeNanoseconds - start)
                try trial?.record(world, tick: elapsed.count, elapsed: elapsed[elapsed.count - 1])
                guard hits == cars.count * 4 else { throw Failure.verificationFailed }
                contacts += hits
            }
            var poses = [PhysicsTransform]()
            var ahead: Float?
            var moving = 0
            for car in cars.sorted(by: { $0.id < $1.id }) {
                let pose = try world.transform(of: car.chassis)
                if let ahead, ahead - pose.position.z < 4 { throw Failure.verificationFailed }
                guard abs(pose.position.x) < 0.1, tick > 240 || pose.position.z + 1.5 < 14
                else { throw Failure.verificationFailed }
                if result.upstream.waiting.contains(car.id), pose.position.z + 1.5 >= 3 {
                    throw Failure.verificationFailed
                }
                if try world.velocity(at: pose.position, of: car.chassis).z > 0.5 { moving += 1 }
                ahead = pose.position.z
                poses.append(pose)
                poses.append(contentsOf: car.controller.wheels.map(\.localPose))
            }
            if moving == count { simultaneous += 1 }
            frames.append(.init(owner: result.reservedBy, transfer: result.transferred, driving: driving,
                                waiting: waiting, live: live, poses: poses))
            if cars.isEmpty { break }
        }
        guard simultaneous >= 10, departures == order, frames.compactMap(\.transfer) == order, !elapsed.isEmpty,
              frames.last?.owner == nil else { throw Failure.verificationFailed }
        let p95 = elapsed.sorted()[(elapsed.count * 95 - 1) / 100]
        if trial == nil {
            print("Convoy", count, batched ? "batch" : "serial", "drain", frames.count, "contacts", contacts,
                  "moving", simultaneous, "p95_ns", p95, "peak_scratch_bytes", world.peakScratchBytes)
        }
        guard p95 < 10_000_000 else { throw Failure.verificationFailed }
        return frames
    }

    private static func driveCrossing(policy: OptionalWorkOrchestrator, configuration: ResourcePressurePolicy.Configuration,
                                      reduce: Bool, slot: VehicleSlot? = nil) throws -> [CrossingFrame] {
        let world = try PhysicsWorld(maxBodies: 2)
        _ = try world.createBox(position: [0, -0.5, 0], halfExtent: [10, 0.5, 50], motion: .stationary)
        let extent: SIMD3<Float> = [0.8, 0.2, 1.2]
        guard let origin = WorldPosition(meters: .zero) else { throw Failure.invalidFixture }
        var vehicle = try crossingVehicle()
        typealias Gate = IntersectionControl
        func gate() throws -> Gate {
            try Gate(movements: [.init(id: 1, kind: .lane, zones: 1)], capacity: 1, maximumWaitTicks: 60)
        }
        var link = try Gate.Link(upstream: gate(), departure: 1, downstream: gate(), receiving: 1)
        var first = [Gate.Permit]()
        var last = [Gate.Permit]()
        func samples(_ permits: [Gate.Permit], at z: Double, pose: PhysicsTransform) throws -> [Gate.ExitSample] {
            guard let exit = Gate.ExitPlane(movement: 1, point: [0, z], outward: [0, 1]) else { throw Failure.invalidFixture }
            // The square encloses the chassis under any pitch, yaw or roll.
            return try permits.map {
                try .init(permit: $0, exit: exit, center: [Double(pose.position.x), Double(pose.position.z)],
                          forward: [0, 1], halfLength: 1.5, halfWidth: 1.5)
            }
        }
        func state(_ pose: PhysicsTransform) throws -> EntitySimulation.State {
            guard let position = WorldPosition(meters: SIMD3<Double>(pose.position)),
                  let orientation = SceneRenderOrientation(xyzw: pose.rotation),
                  let render = SceneRenderPose(position: position, orientation: orientation) else { throw Failure.invalidFixture }
            let cell: UInt64 = pose.position.z < 3 ? 1 : (pose.position.z < 14 ? 2 : 3)
            return .init(pose: render, cell: cell, activation: .active)
        }
        let template = vehicle
        func decode(_ data: Data) throws -> (VehicleController, PhysicsWorld.BodyMotion, Gate.Link) {
            let length = VehicleController.checkpointBytes
            guard data.count > length else { throw Failure.invalidFixture }
            let saved = try template.restoring(data.prefix(length), vehicleID: 42, configurationID: 1, tick: 105)
            let position = saved.motion.transform.position
            guard abs(position.x) < 0.1, (0.5...1).contains(position.y), position.z > 4.5, position.z < 12.5,
                  saved.motion.linearVelocity.z > 0 else { throw Failure.invalidFixture }
            var pair = try Gate.Link(upstream: gate(), departure: 1, downstream: gate(), receiving: 1)
            let restored = try pair.restoreCheckpoint(data.dropFirst(length), linkID: 9, tick: 105,
                upstream: .init(), downstream: .init(waiting: [.init(agent: 42, movement: 1)]))
            guard restored.reservedBy == 42, restored.transferred == nil else { throw Failure.invalidFixture }
            return (saved.controller, saved.motion, pair)
        }
        let body: PhysicsBody
        let start: Int
        if case let .restore(directory) = slot {
            guard let data = try CheckpointStore(directory: directory).load() else { throw Failure.invalidFixture }
            let saved = try decode(data)
            vehicle = saved.0
            body = try world.createDynamicBox(restoring: saved.1, halfExtent: extent, mass: 1_000)
            link = saved.2
            start = 105
        } else {
            body = try world.createBox(position: [0, 0.8, 0], halfExtent: extent, motion: .dynamic, mass: 1_000)
            start = 0
        }
        let simulation = try EntitySimulation(capacity: 1, maximumCellsPerTick: 3, maximumCandidatesPerTick: 1,
                                              maximumMutationsPerTick: 1, maximumQueuedDestructions: 1)
        let entity = try simulation.create(state(world.transform(of: body)))
        let ids = EntitySimulation.PersistentIdentities<UInt64>(in: simulation)
        try ids.bind(42, to: entity)
        var memory = ResourcePressurePolicy(configuration: configuration)
        let ledger = ResourceResidencyBudget(limits: configuration.budgetLimits)
        var history = [CrossingFrame]()
        var detailTick: UInt64?
        var tailHeld = Set<UInt64>()
        for index in start..<480 {
            let tickID = UInt64(index) + 1
            let now = tickID * 1_000_000_000 / 60
            let before = try world.transform(of: body)
            guard let id = ids.id(for: entity), id == 42 else { throw Failure.unexpectedEntity }
            let report = try link.advance(tick: tickID,
                upstream: .init(green: [1], arrivals: index == 0 ? [.init(agent: id, movement: 1)] : [],
                                checking: samples(first, at: 3, pose: before)),
                downstream: .init(green: [1], obstructedZones: index < 240 ? 1 : 0,
                                  checking: samples(last, at: 14, pose: before)))
            first = report.upstream.active
            last = report.downstream.active
            let driving = !first.isEmpty || !last.isEmpty
            let input = driving ? WheelDrivetrain.Input(throttle: 1) : .disconnected
            let contacts = try vehicle.apply(in: world, chassis: body, seconds: 1.0 / 60, input: input,
                                              friction: 1, lateralResistance: 2_000)
            try world.step(seconds: 1.0 / 60)
            let pose = try world.transform(of: body)
            let next = try state(pose)
            guard contacts == 4, abs(pose.position.x) < 0.1,
                  index >= 240 || pose.position.z + 1.5 < 14 else { throw Failure.verificationFailed }
            if index == 239 {
                let speed = try world.velocity(at: pose.position, of: body)
                guard abs(speed.z) < 0.15, report.downstream.overdue == [id] else { throw Failure.verificationFailed }
                if reduce {
                    let data = try link.checkpoint(linkID: 9, tick: tickID)
                    var resumed = try Gate.Link(upstream: gate(), departure: 1, downstream: gate(), receiving: 1)
                    let status = try resumed.restoreCheckpoint(data, linkID: 9, tick: tickID, upstream: .init(),
                        downstream: .init(waiting: [.init(agent: id, movement: 1)]))
                    guard status.reservedBy == id, status.transferred == nil,
                          status.downstream.overdue == [id] else { throw Failure.verificationFailed }
                    link = resumed
                }
            }
            // Compare against the same pre-step position used for admission.
            let z = before.position.z
            guard first.map(\.agent) == (z <= 4.5 ? [id] : []),
                  last.map(\.agent) == (index >= 240 && z <= 15.5 ? [id] : []),
                  report.reservedBy == (z <= 15.5 ? id : nil) else { throw Failure.verificationFailed }
            if z > 3 && z <= 4.5 { tailHeld.insert(1) }
            if z > 14 && z <= 15.5 { tailHeld.insert(2) }
            let cpu: Double = reduce && deferred(index) ? 1.2 : 0.5
            let pressure = memory.evaluate(.init(residency: ledger.snapshot, systemPressure: nil,
                                                 monotonicTimeNanoseconds: now))
            guard let plan = policy.plan(pressure: pressure, cpuRatio: cpu, cpuSampledAtMonotonicNanoseconds: now,
                atMonotonicTimeNanoseconds: now, maximumSampleAgeNanoseconds: 0,
                activePhysics: 0, physicsAdmissionBytes: 0, streamingAdmissionBytes: 0) else { throw Failure.invalidFixture }
            var poses = [PhysicsTransform]()
            try simulation.tick(seconds: 1.0 / 60, activeCells: [1, 2, 3], origin: origin,
                                maximumAxisOffsetMeters: 50) { tick in
                guard tick.activeEntities.count == 1, tick.activeEntities.first?.entity == entity,
                      tick.activeEntities.first?.state == (try state(before)) else { throw Failure.unexpectedEntity }
                let selection = try tick.selectDetail(plan: plan, now: now, maximumOptional: 1,
                    nearDistance: 4, distantInterval: 6) { _ in
                    .init(id: id, critical: false, visible: true, distance: 3, predictedDistance: 3, lastDetailTick: detailTick)
                }
                if selection.optional == [id] {
                    poses = vehicle.wheels.map(\.localPose)
                    detailTick = tick.index
                }
                return [.set(entity, next)]
            }
            if tickID == 105, case let .record(directory) = slot {
                var bytes = try vehicle.checkpoint(motion: world.bodyMotion(of: body), vehicleID: id,
                                                   configurationID: 1, tick: tickID)
                bytes.append(try link.checkpoint(linkID: 9, tick: tickID))
                guard mkdir(directory.path, 0o700) == 0 else { throw Failure.invalidFixture }
                try CheckpointStore(directory: directory).save(bytes, validate: { _ = try decode($0) })
            }
            history.append(.init(chassis: pose, cell: next.cell, assigned: report.reservedBy,
                                 transferred: report.transferred, driving: driving, wheels: poses))
        }
        guard history.compactMap(\.transferred) == (start == 0 ? [42] : []), history.last?.cell == 3,
              history.last?.assigned == nil, tailHeld == (start == 0 ? [1, 2] : [2]),
              simulation.completedTicks == UInt64(480 - start)
        else { throw Failure.verificationFailed }
        return history
    }
}
