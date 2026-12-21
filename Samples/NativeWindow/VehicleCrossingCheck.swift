import AegisCore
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

    private static func deferred(_ index: Int) -> Bool {
        (30..<120).contains(index) || (240..<320).contains(index)
    }

    private static func driveCrossing(policy: OptionalWorkOrchestrator, configuration: ResourcePressurePolicy.Configuration,
                                      reduce: Bool) throws -> [CrossingFrame] {
        let world = try PhysicsWorld(maxBodies: 2)
        _ = try world.createBox(position: [0, -0.5, 0], halfExtent: [10, 0.5, 50], motion: .stationary)
        let body = try world.createBox(position: [0, 0.8, 0], halfExtent: [0.8, 0.2, 1.2], motion: .dynamic, mass: 1_000)
        guard let spring = WheelSuspension(restLength: 0.5, springRate: 25_000, damping: 4_000,
                                          maximumLoad: 9_000, friction: 1),
              let drive = WheelDrivetrain(radius: 0.35, inertia: 2, driveTorque: 400, brakeTorque: 1_200,
                                          slipStiffness: 1_000, maximumSteerRadians: 0.4),
              let origin = WorldPosition(meters: .zero) else { throw Failure.invalidFixture }
        let mounts: [SIMD3<Float>] = [[-0.7, 0, -0.9], [0.7, 0, -0.9], [-0.7, 0, 0.9], [0.7, 0, 0.9]]
        let wheels = mounts.compactMap {
            VehicleController.Wheel(mount: $0, suspension: spring, drivetrain: drive, steers: $0.z > 0, driven: true)
        }
        guard var vehicle = VehicleController(wheels: wheels) else { throw Failure.invalidFixture }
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
        for index in 0..<480 {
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
            history.append(.init(chassis: pose, cell: next.cell, assigned: report.reservedBy,
                                 transferred: report.transferred, driving: driving, wheels: poses))
        }
        guard history.compactMap(\.transferred) == [42], history.last?.cell == 3,
              history.last?.assigned == nil, tailHeld == [1, 2], simulation.completedTicks == 480
        else { throw Failure.verificationFailed }
        return history
    }
}
