import AegisCore
import AegisMetal
import simd

/// Reuse the residential lab's original fastback and walking poses.
@MainActor
struct VehicleTripScene {
    typealias ID = SceneRenderIdentifier
    private(set) var meshes = [SceneRenderMesh]()
    private let road, body, sky, glass, steeringWheel: [ID]
    private var doorBody = [ID]()
    private var seated = [(parts: [ID], head: HomeHeadAttachment, rotation: simd_quatf)]()
    private var wheels = [[ID]]()
    private var figures = [(parts: [ID], head: HomeHeadAttachment)]()
    private var path = [CoupeBoarding.Frame]()
    private var bends = [(parts: [ID], head: HomeHeadAttachment, pose: CoupeBoarding)]()
    private let portrait: ID

    init(doors: Bool = false) throws {
        var vault = HomeBuilder()
        vault.daylightVault()
        sky = try vault.append(to: &meshes)
        var lot = HomeBuilder()
        // A skirt closes the shallow gap between the retaining wall and the
        // lower rim of the distant sky when looking across the short axis.
        lot.box(.grass, [0, -0.14, 15], [96, 0.2, 116])
        lot.box(.asphalt, [0, -0.5, 15], [30, 1, 62])
        for wall in VehicleTrip.walls { lot.box(.concrete, wall.center, wall.size) }
        for x: Float in [-3, 3] {
            for z in stride(from: -12, through: 42, by: 6) {
                lot.box(.cream, [x, 0.002, Float(z)], [0.1, 0.004, 3])
            }
        }
        for side: Float in [-1, 1] {
            for i in 0..<10 {
                let z = Float(i * 6 - 12)
                lot.box(.cream, [side * 9, 0.002, z], [7, 0.004, 0.16])
            }
        }
        for z: Float in [-3, 28] {
            lot.box(.cream, [0, 0.002, z], [6, 0.004, 0.14])
        }
        road = try lot.append(to: &meshes)
        var shell = HomeBuilder()
        shell.parkedCoupe(glassOnly: false, includeWheels: false, part: doors ? .fixed : .whole)
        shell.cabin(includeSteeringWheel: false, splitDoor: doors)
        body = try shell.append(to: &meshes)
        var windows = HomeBuilder()
        windows.parkedCoupe(glassOnly: true, part: doors ? .fixed : .whole)
        glass = try windows.append(to: &meshes)
        guard glass.count == 1 else { throw SnapshotLabSceneError.invalidFixture }
        meshes[meshes.count - 1].surface = .glazing(absorption: 0.32)
        if doors {
            guard let free = CoupeDriver(stop: 0, release: CoupeDriver.releaseTicks) else {
                throw SnapshotLabSceneError.invalidFixture
            }
            guard let track = CoupeBoarding.track() else { throw SnapshotLabSceneError.invalidFixture }
            let first = meshes.count
            path = track.frames
            for pose in track.poses {
                var figure = HomeBuilder()
                let head = figure.person(female: false, phase: 0, walking: false, swimming: false,
                                         greeting: false, driver: free, boarding: pose)
                bends.append((try figure.append(to: &meshes), head, pose))
            }
            guard meshes.count-first == bends.count,
                  let aligned = SceneMesh.alignedVertexFrames(meshes[first...].map(\.mesh)) else {
                throw SnapshotLabSceneError.invalidFixture
            }
            for (i,mesh) in aligned.enumerated() {
                let target = i+1 < aligned.count ? meshes[first+i+1].identifier : nil
                meshes[first+i] = SceneRenderMesh(identifier: meshes[first+i].identifier,
                                                  mesh: mesh, vertexTarget: target)
            }
            var panel = HomeBuilder()
            panel.parkedCoupe(glassOnly: false, includeWheels: false, part: .driverDoor)
            panel.doorTrim(side: -1, moving: true)
            doorBody = try panel.append(to: &meshes)
        }
        var rim = HomeBuilder()
        rim.steeringWheel(parked: false)
        steeringWheel = try rim.append(to: &meshes)
        for index in 0..<(CoupeDriver.stops.count + CoupeDriver.releaseTicks) {
            let release = max(0, index - CoupeDriver.stops.count + 1)
            let stop = release == 0 ? index + CoupeDriver.stops.lowerBound : 0
            guard let driver = CoupeDriver(stop: stop, release: release) else { throw SnapshotLabSceneError.invalidFixture }
            var figure = HomeBuilder()
            let head = figure.person(female: false, phase: 0, walking: false, swimming: false,
                                     greeting: false, driver: driver)
            seated.append((try figure.append(to: &meshes), head, driver.rotation))
        }
        for side: Float in [-1, 1] {
            var wheel = HomeBuilder()
            wheel.coupeWheel(side: side, z: 0, pivot: [side * 0.8, 0.35, 0])
            wheels.append(try wheel.append(to: &meshes))
        }
        portrait = try HomeScene.appendPortrait("male-portrait", to: &meshes)
        for i in 0...8 {
            var figure = HomeBuilder()
            let head = figure.person(female: false, phase: Float(i - 1) * (.pi / 4),
                                     walking: i > 0, swimming: false, greeting: false)
            figures.append((try figure.append(to: &meshes), head))
        }
    }

    func snapshot(_ state: VehicleTrip.State, aspect: Float, frame: UInt64,
                  cabin: Bool = false, showCar: Bool = true, showWalker: Bool = true,
                  showDriver: Bool = true, neutral: Bool = false,
                  fixRim: Bool = false, showGlass: Bool = true, inspectionYaw: Float? = nil, inspectionBlend: Float? = nil,
                  inspectionFocus: SIMD3<Float>? = nil) -> RenderSceneSnapshot? {
        let up = SIMD3<Float>(0, 1, 0)
        let turn = simd_quatf(angle: inspectionYaw ?? state.yaw, axis: up)
        let car = state.car.transform
        let chassisRotation = simd_quatf(vector: car.rotation)
        let origin = car.position - chassisRotation.act(up * 0.75)
        let eye = cabin ? origin + chassisRotation.act([0.54, 1.14, -0.24])
                        : (inspectionFocus ?? state.focus) + turn.act([-4.0, 2.0, -4.75])
        let look = cabin ? chassisRotation * simd_quatf(angle: 1.84, axis: up)
            * simd_quatf(angle: -0.23, axis: [1, 0, 0]) : turn * simd_quatf(angle: Float.pi + 0.70, axis: up)
            * simd_quatf(angle: -0.18, axis: [1, 0, 0])
        guard let position = WorldPosition(meters: SIMD3<Double>(eye)),
              let orientation = SceneRenderOrientation(xyzw: look.vector),
              let projection = ScenePerspectiveProjection(verticalFieldOfViewRadians: cabin ? 1.05 : 0.93, aspectRatio: aspect,
                                                          nearPlaneMeters: 0.1, farPlaneMeters: 100) else { return nil }
        let camera = SceneCameraPose(position: position, orientation: orientation)
        guard let view = SceneRenderView(identifier: SnapshotLabScene.viewID,
            previousCameraPose: camera, currentCameraPose: camera, projection: projection,
            worldOrigin: WorldPosition(meters: .zero)!, maximumAxisOffsetMeters: 128,
            directionalLight: SceneRenderDirectionalLight(directionTowardLight: [0.45, 0.85, -0.55],
                                                          linearColor: [1, 0.94, 0.86], intensity: 3)!)
        else { return nil }
        var instances = [SceneRenderInstance]()
        func add(_ ids: [ID], _ base: UInt64, _ center: SIMD3<Float>, _ rotation: simd_quatf, scale: Float = 1, blend: Float = 0) -> Bool {
            guard let world = WorldPosition(meters: SIMD3<Double>(center)),
                  let facing = SceneRenderOrientation(xyzw: rotation.vector),
                  let pose = SceneRenderPose(position: world, orientation: facing,
                                             scale: SIMD3(repeating: scale)) else { return false }
            for (index, id) in ids.enumerated() {
                let instance = SceneRenderInstance(identifier: ID(rawValue: base + UInt64(index))!,
                    entityIdentifier: ID(rawValue: base)!, meshIdentifier: id, previousPose: pose, currentPose: pose)
                guard let blended = instance.blendingVertices(by: blend) else { return false }
                instances.append(blended)
            }
            return true
        }
        let identity = simd_quatf(angle: 0, axis: up)
        guard add(road, 100, .zero, identity), add(sky, 150, [eye.x, 0, eye.z], identity) else { return nil }
        if showCar {
            let q = chassisRotation
            let poseIndex = state.release > 0 ? CoupeDriver.stops.count + state.release - 1
                : state.steering - CoupeDriver.stops.lowerBound
            let driver = seated[neutral ? -CoupeDriver.stops.lowerBound : poseIndex]
            let rim = fixRim ? seated[state.steering - CoupeDriver.stops.lowerBound].rotation : driver.rotation
            guard add(body, 200, origin, q), cabin || !showGlass || add(glass, 220, origin, q),
                  add(steeringWheel, 230, origin + q.act(CoupeDriver.hub), q * rim) else { return nil }
            if !doorBody.isEmpty {
                let hinge = VehicleTrip.Door.hinge
                let joint = q * simd_quatf(angle: state.door.angle, axis: up)
                let base = origin + q.act(hinge) - joint.act(hinge)
                guard add(doorBody, 240, base, joint) else { return nil }
            }
            if state.driving && showDriver && state.boardingTick == nil {
                let facing = q * CoupeDriver.facing
                let base = origin + q.act(CoupeDriver.origin)
                guard add(driver.parts, 400, base, facing),
                      add([portrait], 500, base + facing.act(driver.head.socket), facing,
                          scale: driver.head.scale) else { return nil }
            }
            for (i, hub) in state.hubs.enumerated() {
                guard add(wheels[i % 2], UInt64(300 + i * 10), car.position + q.act(hub.position),
                          q * simd_quatf(vector: hub.rotation)) else { return nil }
            }
        }
        var shadowFeet = state.feet
        if let tick = state.boardingTick {
            guard !bends.isEmpty else { return nil }
            var weight: Float = 0
            let parts: [ID], head: HomeHeadAttachment
            let base: SIMD3<Float>, facing: simd_quatf, gaze: simd_quatf
            if tick < CoupeBoarding.approach {
                let start = state.feet ?? origin + chassisRotation.act(VehicleTrip.landing)
                let end = origin + chassisRotation.act(CoupeBoarding.stance)
                let progress = CoupeBoarding.ease(tick, CoupeBoarding.approach)
                base = start + (end-start)*progress
                facing = simd_slerp(simd_quatf(angle: state.facing, axis: up),
                                    chassisRotation * simd_quatf(angle: .pi/2, axis: up), progress)
                if tick < CoupeBoarding.approach-4 {
                    let phase = Int(simd_distance(start, base)*5) % 8
                    (parts,head) = figures[phase+1]
                } else {
                    // Finish the step in the planted stance. The resting
                    // walker has its weight shifted onto the other leg.
                    (parts,head) = (bends[0].parts,bends[0].head)
                }
                gaze = facing * simd_quatf(angle: head.turn, axis: up)
            } else if tick < CoupeBoarding.reach {
                let index = tick - CoupeBoarding.approach
                let bend = bends[path[index].sample]
                let next = bends[min(path[index].sample+1,bends.count-1)]
                weight = path[index].weight
                parts = bend.parts
                head = HomeHeadAttachment(socket: path[index].mix(bend.head.socket,next.head.socket),
                                          turn: 0, scale: bend.head.scale)
                base = origin + chassisRotation.act(path[index].root)
                facing = chassisRotation * simd_quatf(angle: path[index].yaw, axis: up)
                gaze = facing * simd_slerp(bend.pose.lean, next.pose.lean, weight)
            } else {
                let grip = seated[CoupeDriver.stops.count + CoupeBoarding.ticks - tick - 1]
                (parts,head) = (grip.parts,grip.head)
                base = origin + chassisRotation.act(CoupeDriver.origin)
                facing = chassisRotation * CoupeDriver.facing
                gaze = facing
            }
            shadowFeet = tick < CoupeBoarding.reach ? base : nil
            if showWalker || showDriver {
                guard add(parts, 400, base, facing, blend: inspectionBlend ?? weight),
                      add([portrait], 500, base + facing.act(head.socket), gaze, scale: head.scale) else { return nil }
            }
        } else if showWalker, let feet = state.feet {
            let figure = figures[state.gait]
            let q = simd_quatf(angle: state.facing, axis: up)
            guard add(figure.parts, 400, feet, q),
                  add([portrait], 500, feet + q.act(figure.head.socket),
                      q * simd_quatf(angle: figure.head.turn, axis: up), scale: figure.head.scale) else { return nil }
        }
        // Keep lighting and proxies fixed in the matched mesh-removal controls.
        var blockers = [SceneSunBlocker]()
        func shadow(_ center: SIMD3<Float>, half: SIMD3<Float>) {
            if let lo = WorldPosition(meters: SIMD3<Double>(center - half)),
               let hi = WorldPosition(meters: SIMD3<Double>(center + half)),
               let box = SceneSunBlocker(minimum: lo, maximum: hi) { blockers.append(box) }
        }
        let chassis = state.car.transform
        let q = simd_quatf(vector: chassis.rotation)
        for z: Float in [-1.5, -0.5, 0.5, 1.5] {
            shadow(chassis.position + q.act([0, -0.25, z]), half: [0.76, 0.34, 0.58])
        }
        if let feet = shadowFeet { shadow(feet + [0, 0.79, 0], half: [0.16, 0.76, 0.13]) }
        guard let light = SceneAtmosphere.Skylight(zenith: [0.241, 0.312, 0.425], ground: [0.096, 0.071, 0.049]),
              let air = SceneAtmosphere(linearHazeColor: [0.48, 0.69, 0.91], extinctionPerMeter: 0.001,
                                        wetness: 0, reflectsWetSurfaces: false, usesHazeBackground: true,
                                        usesWetnessMask: false, skylight: light) else { return nil }
        let budget = SceneRenderSnapshotBudget(maximumViews: 1, maximumInstances: 32, maximumLogicalBytes: 65536)!
        return RenderSceneSnapshot(frameIdentifier: frame, interpolationAlpha: 1, views: [view],
                                   instances: instances, budget: budget, localLights: nil,
                                   atmospheres: [SnapshotLabScene.viewID: air], rain: nil, glazing: nil,
                                   bouncePanels: [], sunBlockers: blockers)
    }
}
