import AegisCore
import AegisMetal
import simd
import Metal
import Foundation

/// Same-frame readbacks of the lab at rest and across a cell boundary. Keep the
/// sphere and camera fixed so only the simulated box can change the pixels.
@MainActor
func verifyInteractionMetal(capture: Bool, captureCabin: Bool, captureGrip: Bool, captureDoor: Bool) throws {
    let width = 640, height = 360, rowBytes = width * 4
    let id = SnapshotLabScene.viewID
    let simulation = try InteractionSimulation()
    let tripScene = try VehicleTripScene(doors: captureDoor)
    let limits = try HomeScene.limits()
    let renderer = try SceneSnapshotRenderer(color: .bgra8Unorm_srgb,
                                             meshes: SnapshotLabScene.makeMeshes() + tripScene.meshes,
                                             budget: limits.rendererBudget, sharedBudget: limits.sharedBudget)
    let targets = try SceneSnapshotRenderTargetSet(device: renderer.device, colorPixelFormat: .bgra8Unorm_srgb,
                                                   width: width, height: height, allocationBudgetBytes: limits.maximumTargetAllocationBytes,
                                                   residencyBudget: limits.targetBudget)
    guard let readback = renderer.device.makeBuffer(length: rowBytes * height, options: .storageModeShared)
    else { throw SceneSnapshotRendererError.resourceAllocation }

    func snapshot() throws -> RenderSceneSnapshot {
        guard let value = SnapshotLabScene.makeSnapshot(aspectRatio: Float(width) / Float(height),
            frameIdentifier: simulation.tickCount, elapsedSeconds: 0, interactivePose: simulation.pose)
        else { throw SnapshotLabSceneError.invalidFixture }
        return value
    }

    func draw(_ scene: RenderSceneSnapshot, index: SceneSnapshotCameraIndex?, expectIndex: Bool,
              expectedInstances: Int = 3, culling: Bool = true) throws -> [UInt32] {
        let frame = try renderer.beginFrame()
        defer { frame.abandon() }
        let stats = try renderer.encodeScheduled(snapshot: scene, viewIdentifier: id, renderTargets: targets,
            pass: targets.makeRenderPassDescriptor(), frame: frame, cameraFrustumCullingEnabled: culling, cameraIndex: index)
        guard stats.usedCameraIndex == expectIndex, stats.submittedInstances == expectedInstances else {
            print("Submission mismatch", stats, expectedInstances)
            throw InteractionSimulation.Failure.verificationFailed
        }
        try frame.withBlitCommandEncoder { blit in
            blit.copy(from: targets.colorTexture, sourceSlice: 0, sourceLevel: 0,
                sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0), sourceSize: MTLSize(width: width, height: height, depth: 1),
                to: readback, destinationOffset: 0, destinationBytesPerRow: rowBytes,
                destinationBytesPerImage: rowBytes * height)
        }
        try frame.submit()
        try frame.waitUntilCompleted()
        guard frame.status == .completed else { throw InteractionSimulation.Failure.verificationFailed }
        return Array(UnsafeBufferPointer(start: readback.contents().assumingMemoryBound(to: UInt32.self),
                                         count: width * height))
    }

    let initial = try snapshot()
    guard let index = renderer.makeCameraIndex(snapshot: initial, viewIdentifier: id)
    else { throw SnapshotLabSceneError.invalidFixture }
    let first = try draw(initial, index: nil, expectIndex: false)
    guard try draw(initial, index: index, expectIndex: true) == first else {
        throw InteractionSimulation.Failure.verificationFailed
    }
    for tick in 0..<30 { try simulation.step(launch: tick == 0) }
    let moved = try snapshot()
    let second = try draw(moved, index: nil, expectIndex: false)
    guard simulation.cell == 2, try draw(moved, index: index, expectIndex: false) == second,
          let replacement = renderer.makeCameraIndex(snapshot: moved, viewIdentifier: id),
          try draw(moved, index: replacement, expectIndex: true) == second else {
        throw InteractionSimulation.Failure.verificationFailed
    }
    let changed = first.indices.filter { first[$0] != second[$0] }
    guard changed.count > 100, changed.allSatisfy({ $0 % width > width / 2 }) else {
        throw InteractionSimulation.Failure.verificationFailed
    }
    guard let pedestrian = SnapshotLabScene.makeSnapshot(aspectRatio: Float(width) / Float(height),
        frameIdentifier: simulation.tickCount, elapsedSeconds: Double(simulation.tickCount) / 60,
        interactivePose: simulation.pose, pedestrianPosition: simulation.pedestrianPosition,
        pedestrianWalking: simulation.pedestrianWalking,
                    pedestrianYaw: simulation.pedestrianYaw) else { throw SnapshotLabSceneError.invalidFixture }
    // Retain the same sphere rotation as the base snapshot for a matched readback.
    guard let matched = SnapshotLabScene.makeSnapshot(aspectRatio: Float(width) / Float(height),
        frameIdentifier: simulation.tickCount, elapsedSeconds: Double(simulation.tickCount) / 60,
        interactivePose: simulation.pose) else { throw SnapshotLabSceneError.invalidFixture }
    let without = try draw(matched, index: nil, expectIndex: false)
    let with = try draw(pedestrian, index: nil, expectIndex: false, expectedInstances: 9)
    let pedestrianPixels = with.indices.filter { with[$0] != without[$0] }
    guard pedestrianPixels.count > 100, pedestrianPixels.contains(where: { $0 % width < width / 2 }) else {
        throw InteractionSimulation.Failure.verificationFailed
    }
    let trace = try SnapshotInteractionLab.driveReplay(controller: false)
    var captures = [(String, Data)]()
    var revealFiles = [(String, Data)]()
    func render(_ state: VehicleTrip.State, tick: Int, car: Bool = true, walker: Bool = true, cabin: Bool = false, driver: Bool = true,
                neutral: Bool = false, fixRim: Bool = false, glass: Bool = true, inspectionYaw: Float? = nil, inspectionBlend: Float? = nil) throws -> [UInt32] {
        guard let scene = tripScene.snapshot(state, aspect: Float(width) / Float(height),
                frame: UInt64(tick), cabin: cabin, showCar: car, showWalker: walker,
                showDriver: driver, neutral: neutral, fixRim: fixRim, showGlass: glass, inspectionYaw: inspectionYaw, inspectionBlend: inspectionBlend) else {
            throw SnapshotLabSceneError.invalidFixture
        }
        // Two wheel instances fall outside the passenger frustum.
        // Compare against the complete submission at the same camera.
        let pixels = try draw(scene, index: nil, expectIndex: false,
                              expectedInstances: scene.instances.count - (cabin ? 2 : 0))
        if cabin {
            guard try draw(scene, index: nil, expectIndex: false,
                           expectedInstances: scene.instances.count, culling: false) == pixels else {
                throw InteractionSimulation.Failure.verificationFailed
            }
        }
        return pixels
    }
    if captureDoor {
        let route = try SnapshotInteractionLab.driveReplay(controller: false, doors: true, reportPlant: true)
        guard let transfer = route.firstIndex(where: { $0.driving }), transfer >= VehicleTrip.Door.ticks + CoupeBoarding.ticks,
              let last = route.lastIndex(where: { $0.driving })
        else { throw SnapshotLabSceneError.invalidFixture }
        revealFiles = try verifyBoardingMotion(tripScene, route: route, transfer: transfer)
        let zero = WorldPosition(meters: .zero)!
        var previous = [UInt64: SIMD3<Float>]()
        var forward = [Int: SIMD3<Float>]()
        var peak = [UInt64: Float]()
        var reverseSamples = 0
        var stanceMesh: SceneRenderIdentifier?
        for (i,state) in route.enumerated() {
            guard let scene = tripScene.snapshot(state, aspect: Float(width)/Float(height), frame: UInt64(i+1)),
                  scene.instances.count <= 32 else { throw SnapshotLabSceneError.invalidFixture }
            for id: UInt64 in [400,500] {
                let matches = scene.instances.filter { $0.identifier.rawValue == id }
                guard matches.count == 1, let point = matches[0].currentPose.position.relative(
                    to: zero, maximumAxisOffsetMeters: 128) else { throw SnapshotLabSceneError.invalidFixture }
                let distance = simd_distance(point, previous[id] ?? point)
                peak[id] = max(peak[id] ?? 0, distance)
                previous[id] = point
                if let t = state.boardingTick {
                    if id == 400, abs(t-CoupeBoarding.approach) <= 1 {
                        let mesh = matches[0].meshIdentifier
                        guard stanceMesh == nil || stanceMesh == mesh else {
                            throw InteractionSimulation.Failure.verificationFailed
                        }
                        stanceMesh = mesh
                    }
                    let key = Int(id)*1000 + t
                    if state.door.closing {
                        guard let original = forward[key], simd_distance(original, point) <= 0.005
                        else { throw InteractionSimulation.Failure.verificationFailed }
                        reverseSamples += 1
                    } else { forward[key] = point }
                }
            }
        }
        print("Boarding continuity", peak[400] ?? -1, peak[500] ?? -1, "return_samples", reverseSamples)
        guard stanceMesh != nil, reverseSamples == 380, let root = peak[400], root <= 0.07, let head = peak[500], head <= 0.10
        else { throw InteractionSimulation.Failure.verificationFailed }
        for (name,index) in [("enter-lower",transfer-CoupeBoarding.ticks+76),
                             ("enter-pivot",transfer-CoupeBoarding.ticks+104),
                             ("exit-pivot",last+1-104), ("exit-lower",last+1-76),
                             ("enter-plant",transfer-CoupeBoarding.ticks+96),
                             ("enter-seat",transfer-CoupeBoarding.ticks+110),
                             ("exit-seat",last+1-110), ("exit-plant",last+1-96)] {
            let state = route[index]
            let side: Float? = name.hasSuffix("-plant") || name.hasSuffix("-seat") ? 0.72 : nil
            let pixels = try render(state, tick: index+1, inspectionYaw: side)
            guard try render(state, tick: index+1, inspectionYaw: side) == pixels else {
                throw InteractionSimulation.Failure.verificationFailed
            }
            // Freeze root, camera, head and lighting. Vary only the body
            // vertex blend, independently from the actor-removal control.
            if name == "enter-plant" || name == "exit-plant" {
                let lower = try render(state, tick: index+1, inspectionYaw: side, inspectionBlend: 0)
                let upper = try render(state, tick: index+1, inspectionYaw: side, inspectionBlend: 1)
                let left = zip(lower,pixels).filter { $0 != $1 }.count
                let right = zip(upper,pixels).filter { $0 != $1 }.count
                print("Vertex blend",name,"lower",left,"upper",right)
                guard left > 0, right > 0, lower != upper else { throw InteractionSimulation.Failure.verificationFailed }
                captures.append((name+"-lower",lower.withUnsafeBytes { Data($0) }))
                captures.append((name+"-upper",upper.withUnsafeBytes { Data($0) }))
            }
            let empty = try render(state, tick: index+1, walker: false, driver: false, inspectionYaw: side)
            let changed = zip(pixels,empty).filter { $0 != $1 }.count
            print("Body frame", name, "changed", changed, "tick", index+1, "baseline", name+"-control.bgra")
            guard changed > 100 else { throw InteractionSimulation.Failure.verificationFailed }
            captures.append((name,pixels.withUnsafeBytes { Data($0) }))
            captures.append((name+"-control",empty.withUnsafeBytes { Data($0) }))
        }
        for (name, delta) in [("closed", -VehicleTrip.Door.ticks), ("opening", -VehicleTrip.Door.ticks/2),
                              ("open", -1), ("seated", 0)] {
            let index = transfer + delta - (delta == 0 ? 0 : CoupeBoarding.ticks)
            var control = route[index]
            let pixels = try render(control, tick: index+1)
            guard try render(control, tick: index+1) == pixels else { throw InteractionSimulation.Failure.verificationFailed }
            control.door = .init()
            let closed = try render(control, tick: index+1)
            let changed = zip(pixels, closed).filter { $0 != $1 }.count
            print("Door frame", name, "changed", changed, "tick", index+1, "baseline", name+"-control.bgra")
            guard name == "closed" ? changed == 0 : changed > 100 else {
                throw InteractionSimulation.Failure.verificationFailed
            }
            captures.append((name, pixels.withUnsafeBytes { Data($0) }))
            captures.append((name+"-control", closed.withUnsafeBytes { Data($0) }))
        }
    }
    let study = try SnapshotInteractionLab.driveReplay(controller: false, releaseStudy: true)
    guard let first = study.firstIndex(where: { $0.release == 1 }), first > 0,
          first + 2*CoupeDriver.releaseTicks <= study.count else { throw SnapshotLabSceneError.invalidFixture }
    let count = CoupeDriver.releaseTicks
    var initialGrip = [UInt32]()
    for (name, offset, threshold) in [("held",0,0), ("opening",CoupeDriver.openingTicks,100),
                                     ("released",count,500), ("recovered",2*count,0)] {
        let tick = first + offset
        let state = study[tick-1]
        let pixels = try render(state, tick: tick, cabin: true)
        let held = try render(state, tick: tick, cabin: true, neutral: true)
        let delta = zip(pixels, held).filter { $0 != $1 }.count
        if offset == 0 { initialGrip = pixels }
        if offset == 2 * count, pixels != initialGrip {
            throw InteractionSimulation.Failure.verificationFailed
        }
        print("Grip frame", name, "changed", delta)
        guard threshold == 0 ? delta == 0 : delta > threshold,
              try render(state, tick: tick, cabin: true) == pixels else {
            throw InteractionSimulation.Failure.verificationFailed
        }
        if captureGrip { captures.append((name, pixels.withUnsafeBytes { Data($0) })) }
    }
    for tick in [30, 190, trace.count] {
        let state = trace[tick - 1]
        guard state.driving == (tick == 190) else { throw InteractionSimulation.Failure.verificationFailed }
        let full = try render(state, tick: tick)
        let car = try zip(full, render(state, tick: tick, car: false)).filter { $0 != $1 }.count
        let walker = try zip(full, render(state, tick: tick, walker: false)).filter { $0 != $1 }.count
        print("Drive frame", tick, "car_pixels", car, "walker_pixels", walker)
        let repeated = try render(state, tick: tick)
        guard car > 1_000, state.driving ? walker == 0 : walker > 100, repeated == full else {
            print("repeat delta",zip(full,repeated).filter { $0 != $1 }.count)
            throw InteractionSimulation.Failure.verificationFailed
        }
        let exterior = try zip(full, render(state, tick: tick, driver: false)).filter { $0 != $1 }.count
        guard state.driving ? exterior > 20 : exterior == 0 else {
            print("Driver visibility mismatch", tick, exterior)
            throw InteractionSimulation.Failure.verificationFailed
        }
        if state.driving {
            let inside = try render(state, tick: tick, cabin: true)
            let empty = try render(state, tick: tick, cabin: true, driver: false)
            let straight = try render(state, tick: tick, cabin: true, neutral: true)
            let arms = try zip(inside, render(state, tick: tick, cabin: true, neutral: true, fixRim: true)).filter { $0 != $1 }.count
            let glazing = try zip(full, render(state, tick: tick, glass: false)).filter { $0 != $1 }.count
            let seated = zip(inside, empty).filter { $0 != $1 }.count
            let steering = zip(inside, straight).filter { $0 != $1 }.count
            print("Driver pixels", exterior, "cabin", seated, "steering", steering,
                  "arms", arms, "glass", glazing, "logical_bytes", renderer.logicalResourceByteCount)
            guard seated > 1000, steering > 200, arms > 200, glazing > 100, try render(state, tick: tick, cabin: true) == inside else {
                throw InteractionSimulation.Failure.verificationFailed
            }
            if captureCabin {
                for (name, pixels) in [("turn", inside), ("neutral", straight), ("empty", empty)] {
                    captures.append((name, pixels.withUnsafeBytes { Data($0) }))
                }
            }
        }
        if capture { captures.append(("tick-\(tick)", full.withUnsafeBytes { Data($0) })) }
    }
    if !captures.isEmpty {
        let directory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(captureDoor ? "aegis-door-captures" : captureGrip ? "aegis-grip-captures" : captureCabin ? "aegis-cabin-captures" : "aegis-drive-captures")
        guard mkdir(directory.path, 0o700) == 0 else { throw RenderError.badCommand("Capture folder must be new") }
        for (name, bytes) in revealFiles {
            try bytes.write(to: directory.appendingPathComponent(name), options: .withoutOverwriting)
        }
        for (name, bytes) in captures {
            try bytes.write(to: directory.appendingPathComponent(name + ".bgra"), options: .withoutOverwriting)
        }
    }
    print("Snapshot interaction Metal check passed. Changed pixels: \(changed.count)")
}
