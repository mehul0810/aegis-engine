import AegisAssets
import AegisCore
import AegisMetal
import AegisPlatform
import Foundation
import simd

@MainActor
final class HomeScene {
    typealias ID = SceneRenderIdentifier
    var meshes = [SceneRenderMesh]()
    let walk: HomeWalk
    private let shell, front, left, right: [ID]
    private var waves = [[ID]]()
    private var figures = [[ID]]()
    private let panes: [SceneGlazing] = [
        (-7.98,-3.16,0.0),(-7.62,1.76,3.4),(3.46,7.72,0),(3.46,7.72,3.4)
    ].map { (x: (Double,Double,Double)) in
        SceneGlazing(minimum: WorldPosition(meters: [x.0,x.2+0.8,5.045])!,
                     maximum: WorldPosition(meters: [x.1,x.2+2.71,5.045])!,
                     absorption: 0.18,upper: [0.46,0.67,0.88],lower: [0.12,0.19,0.09])!
    }
    private let blockers: [SceneSunBlocker]
    private let solids: [HomeSolid]

    init() throws {
        var house = HomeBuilder()
        house.house()
        var garden = HomeBuilder()
        garden.garden()
        for base: Float in [0,3.4] {
            for i in 0..<17 {
                let h = base + Float(i+1)*0.2
                house.box(.oak, [6.8,h-0.1,3-(Float(i)+0.5)*6/17], [1.6,0.2,6/17])
            }
        }
        blockers = house.blockers
        solids = house.cameraBlocks + garden.cameraBlocks + panes.map {
            HomeSolid(low: HomePoint($0.minimum.meters), high: HomePoint($0.maximum.meters))
        }
        walk = try HomeWalk(solids: house.solids + garden.solids)
        shell = try house.append(to: &meshes,sheltered: true) + garden.append(to: &meshes)
        for step in 0..<8 {
            var pool = HomeBuilder()
            pool.poolSurface(phase: Float(step)*(.pi/4))
            waves.append(try pool.append(to: &meshes))
        }
        var entry = HomeBuilder()
        entry.box(.walnut,[0,1.4,5],[2,2.8,0.08])
        entry.box(.brass,[0.83,1.23,4.92],[0.04,0.52,0.08])
        entry.box(.brass,[0.83,1.23,5.08],[0.052,0.68,0.09])
        entry.box(.steel,[0,0.011,5.04],[2,0.022,0.2])
        for i in 1..<8 {
            entry.box(.charcoal,[-1+Float(i)*0.25,1.4,5.042],[0.007,2.8,0.004])
        }
        front = try entry.append(to: &meshes)
        func panel(_ side: Float) -> HomeBuilder {
            var builder = HomeBuilder()
            for x: Float in [0.025,1.38,2.77] {
                builder.box(.charcoal,[x*side,1.4,-5],[0.05,2.8,0.084])
            }
            for y: Float in [0.035,2.765] {
                builder.box(.charcoal,[1.4*side,y,-5],[2.8,0.07,0.084])
            }
            builder.box(.brass,[0.094*side,1.2,-4.93],[0.032,0.48,0.08])
            return builder
        }
        left = try panel(-1).append(to: &meshes)
        right = try panel(1).append(to: &meshes)
        for female in [false,true] {
            for pose in 0..<21 {
                var actor = HomeBuilder()
                let index = (pose-1)%8
                actor.person(at: .zero, yaw: 0, female: female, phase: Float(index)*(.pi/4),
                             walking: (1...8).contains(pose), swimming: (9...16).contains(pose),
                             greeting: pose > 16)
                figures.append(try actor.append(to: &meshes))
            }
        }
    }

    func limits() throws -> NativeSceneSnapshotWorkingSet {
        let mib = 1_048_576
        guard let renderer = SceneSnapshotRendererBudget(maximumMeshes: 128, maximumInstances: 64,
            maximumResourceBytes: 64*mib, maximumTextures: 2048, maximumDrawCalls: 256,
            maximumRainStreaks: 2048, allowsGlazing: true),
              let budget = ResourceResidencyBudgetLimits(maximumDecodePeakEstimatedBytes: 0,
                maximumStagingEstimatedBytes: 0, maximumResidentEstimatedBytes: 320*mib,
                maximumInFlightRetirementEstimatedBytes: 0, maximumTotalEstimatedBytes: 320*mib,
                maximumTotalLogicalBytes: 64*mib, maximumLiveLeaseCount: 4)
        else { throw SnapshotLabSceneError.invalidFixture }
        return try .init(rendererBudget: renderer, maximumTargetAllocationBytes: 128*mib,
            maximumTargetResidencyBytes: 256*mib, sharedBudget: ResourceResidencyBudget(limits: budget))
    }

    private func camera() -> (SceneCameraPose,Bool) {
        let s = walk.state
        let rot = simd_quatf(angle: -s.yaw, axis: [0,1,0]) * simd_quatf(angle: s.pitch, axis: [1,0,0])
        let eye = s.player + HomePoint(0,s.swimming ? 0.27 : 1.59,0)
        var position = eye
        if s.thirdPerson {
            for i in 1...32 {
                let q = eye + rot.act([0,0,Float(i)*0.085])
                guard q.y < max(eye.y, s.player.y+2.85), q.y > s.player.y+0.18,
                      !solids.contains(where: { $0.intersects(q,radius: 0.14,height: 0.14) }),
                      !(abs(q.z-5)<0.17 && !s.front && q.y < 3 && abs(q.x)<1.2),
                      !(abs(q.z+5)<0.17 && (!s.rear || abs(q.x)>1.25) && q.y < 3 && abs(q.x)<2.8) else { break }
                position = q
            }
        }
        return (.init(position: WorldPosition(meters: SIMD3<Double>(position))!,
                      orientation: SceneRenderOrientation(xyzw: rot.vector)!),simd_distance(position,eye)>0.64)
    }

    func snapshot(_ aspect: Float, _ frame: UInt64, shadows: Bool = true, windows: Bool = true) -> RenderSceneSnapshot? {
        let viewID = SnapshotLabScene.viewID
        let s = walk.state
        let (eye,showPlayer) = camera()
        let night = s.weather == 2, rain = s.weather == 1
        guard let projection = ScenePerspectiveProjection(verticalFieldOfViewRadians: 1.03, aspectRatio: aspect,
                nearPlaneMeters: 0.07, farPlaneMeters: 120),
              let sun = SceneRenderDirectionalLight(directionTowardLight: [-0.63,0.58,0.51],
                linearColor: night ? [0.48,0.65,1] : [1,0.89,0.73], intensity: night ? 0.18 : rain ? 1.1 : 3.2),
              let view = SceneRenderView(identifier: viewID, previousCameraPose: eye, currentCameraPose: eye,
                projection: projection, worldOrigin: WorldPosition(meters: .zero)!, maximumAxisOffsetMeters: 128,
                directionalLight: sun),
              let sky = SceneAtmosphere(linearHazeColor: night ? [0.018,0.031,0.08] :
                rain ? [0.31,0.36,0.42] : [0.48,0.69,0.91], extinctionPerMeter: rain ? 0.025 : 0.006,
                wetness: rain ? 1 : 0, reflectsWetSurfaces: rain, usesHazeBackground: true, usesWetnessMask: true),
              let glazing = SceneGlazing(minimum: WorldPosition(meters: [-2.8,0,-5])!,
                maximum: WorldPosition(meters: [2.8,2.8,-5])!, openingFraction: s.rear ? 0.5 : 0,
                absorption: 0.06, upper: [0.49,0.61,0.72], lower: [0.07,0.049,0.042]),
              let budget = SceneRenderSnapshotBudget(maximumViews: 1, maximumInstances: 64, maximumLogicalBytes: 65536)
        else { return nil }
        var instances = [SceneRenderInstance]()
        func add(_ ids: [ID], _ p: HomePoint = .zero, _ yaw: Float = 0) {
            let pose = SceneRenderPose(position: WorldPosition(meters: SIMD3<Double>(p))!,
                orientation: SceneRenderOrientation(xyzw: simd_quatf(angle: -yaw,axis: [0,1,0]).vector)!)!
            for id in ids {
                instances.append(.init(identifier: id,entityIdentifier: id,meshIdentifier: id,
                                       previousPose: pose,currentPose: pose))
            }
        }
        add(shell)
        add(front,[s.front ? -2.08 : 0,0,0])
        add(left,[s.rear ? -1.4 : 0,0,0])
        add(right,[s.rear ? 1.4 : 0,0,0])
        let tick = walk.ticks
        add(waves[(tick/8)%8])
        if showPlayer {
            let pose = s.swimming ? 9+(tick/6)%8 : walk.moving ? 1+Int(walk.distance*5)%8 : 0
            add(figures[(s.female ? 21 : 0)+pose],s.player,s.yaw)
        }
        let pose = walk.wave>0 ? 17+(tick/6)%4 : walk.strolling ? 1+(tick/9)%8 : 0
        add(figures[(s.female ? 0 : 21)+pose],walk.partner,walk.partnerYaw)
        let points: [SIMD3<Double>] = [[-4.4,2.15,-1.8],[2.8,2.6,-1.4],[0,2.55,3],[0,5.9,0],[0,2.75,-5.6],[-1.35,1.6,5.72],[1.35,1.6,5.72],[-4.2,5.8,4.1],[5.8,5.9,4.3],[-5.3,2.2,4.0],[3.3,0.72,7.1],[-3.3,0.72,7.1]]
        let lights = points.enumerated().map { index,p in
            SceneLocalLight(identifier: ID(rawValue: UInt64(600+index))!, position: WorldPosition(meters:p)!,
                linearColor: [1,0.63,0.34], intensity: night ? (index > 9 ? 4 : 12) : (index >= 5 ? 4.5 : 9), rangeMeters: 6)!
        }
        let field = SceneRainVolume(minimum: WorldPosition(meters: [-10,0,-15])!,
            maximum: WorldPosition(meters: [10,8,-7.1])!, phase: Float(tick%30)/30,
            intensity: 0.92, streaks: 2048, driftMeters: [0.72,-0.14])
        var shadowsForView = blockers
        func cast(_ position: HomePoint) {
            let low = position + HomePoint(-0.16,0.03,-0.13)
            let high = position + HomePoint(0.16,1.53,0.13)
            if let box = SceneSunBlocker(minimum: WorldPosition(meters: SIMD3<Double>(low))!,
                                         maximum: WorldPosition(meters: SIMD3<Double>(high))!) {
                shadowsForView.append(box)
            }
        }
        cast(walk.partner)
        if showPlayer && !s.swimming { cast(s.player) }
        return RenderSceneSnapshot(frameIdentifier: frame, interpolationAlpha: 1, views: [view],
            instances: instances,budget: budget, localLights: s.lamps ? SceneLocalLightSet(lights) : nil,
            atmospheres: [viewID:sky],rain: rain && eye.position.meters.z < -5 ? field : nil,glazing: glazing,bouncePanels: [],
            sunBlockers: shadows ? shadowsForView : [],rasterPanes: windows ? panes : [])
    }

    static func run(_ arguments: [String]) throws {
        guard arguments.isEmpty || (arguments.count == 2 && ["--record","--restore"].contains(arguments[0])
            && !arguments[1].isEmpty && !arguments[1].hasPrefix("-")) else { throw DemoArgumentsError.usage }
        let scene = try HomeScene()
        let directory = arguments.last.map { URL(fileURLWithPath: $0,isDirectory: true) }
        if let directory, arguments.first == "--restore" {
            try scene.walk.restore(from: CheckpointStore(directory: directory))
        }
        if let directory, arguments.first == "--record", FileManager.default.fileExists(atPath: directory.path) {
            throw CheckpointStore.Failure.unavailable
        }
        if let directory, arguments.first == "--record" { scene.walk.enableRecording(directory) }
        let input = NativeSceneInput(), overlay = NativeSceneOverlay()
        if let failure = NativeSceneSnapshotApp.runReportingStartupFailure(meshes: scene.meshes,
            viewIdentifier: SnapshotLabScene.viewID, title: "AEGIS · Courtyard House", workingSet: try scene.limits(),
            input: input, overlay: overlay, snapshotProvider: { aspect,frame,time in
                let walk = scene.walk
                do { try walk.update(input.drain(), time: time) }
                catch {
                    overlay.present(.init(heading: "Input unavailable",hint: "Reopen the house to restart."))
                    return nil
                }
                overlay.present(.init(heading: walk.state.goal,
                    hint: "WASD move · Arrows look · Space run · C view · G swap · L local lights · T sky · R reset  " + walk.saveMessage,
                    caption: walk.interaction.map { "E   " + $0 } ?? walk.companionActivity))
                return scene.snapshot(aspect,frame)
            }) {
            presentNativeHostStartupFailure(failure)
            throw failure
        }
    }
}
