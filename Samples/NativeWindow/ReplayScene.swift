import AegisCore
import AegisMetal
import Foundation

/// A value snapshot, with no mesh leases or live simulation references.
struct ReplayScene {
    let box: SceneRenderPose
    let pedestrian: SIMD2<Float>
    let walking: Bool
    let yaw: Float
    let sector: UInt64
    let origin: SIMD3<Float>
    let reached: Bool

    private static let baseFloor = SceneRenderIdentifier(rawValue: 301)!
    private static let secondSector = SceneRenderIdentifier(rawValue: 302)!
    private static let waiting = SceneRenderIdentifier(rawValue: 303)!
    private static let complete = SceneRenderIdentifier(rawValue: 304)!

    @MainActor
    static func prepare(_ meshes: inout [SceneRenderMesh], assets: RouteResidency, runtime: EngineRuntime) async throws {
        // ContinuityRoute installs sector zero in place of the original floor.
        let second = try await assets.candidate(1, corrupt: false, runtime: runtime)
        guard let floor = meshes.first, let cube = SnapshotLabScene.makeBox() else { throw RenderError.resources }
        meshes.append(.init(identifier: baseFloor, mesh: floor.mesh))
        meshes.append(.init(identifier: secondSector, mesh: second.mesh))
        for (id, color) in [(waiting, SIMD3<Float>(0.9, 0.45, 0.05)), (complete, SIMD3<Float>(0.06, 0.85, 0.2))] {
            guard let marker = SceneMesh(vertices: cube.vertices, indices: cube.indices, linearColor: color)
            else { throw RenderError.resources }
            meshes.append(.init(identifier: id, mesh: marker))
        }
    }

    enum Control: String, CaseIterable {
        case movement, physics, ai, streaming, objective
        var tick: Int {
            switch self {
            case .physics: 14
            case .movement: 30
            default: 60
            }
        }
    }

    @MainActor
    func snapshot(tick: Int, cut: Bool, initial: Self, control: Control? = nil) throws -> RenderSceneSnapshot {
        var xyz = box.position.meters
        if control == .movement { xyz.x = initial.box.position.meters.x }
        if control == .physics { xyz.y = initial.box.position.meters.y }
        let actor = control == .ai ? initial : self
        guard let location = WorldPosition(meters: xyz),
              let pose = SceneRenderPose(position: location, orientation: box.orientation, scale: box.scale),
              let scene = SnapshotLabScene.makeSnapshot(aspectRatio: 640.0 / 360, frameIdentifier: UInt64(tick),
                elapsedSeconds: Double(tick) / 60, interactivePose: pose, pedestrianPosition: actor.pedestrian,
                pedestrianWalking: actor.walking, pedestrianYaw: actor.yaw),
              let view = scene.views.first, let floor = scene.instances.first,
              let eye = view.currentCameraPose.position.offset(by: [cut ? 0.5 : 0, 0, 0]),
              let ground = WorldPosition(meters: [0, -0.01, 0]),
              let tile = WorldPosition(meters: SIMD3<Double>(origin)),
              let lamp = WorldPosition(meters: [3.7, 1.6, -5.75]),
              let budget = SceneRenderSnapshotBudget(maximumViews: 1, maximumInstances: 11, maximumLogicalBytes: 65536)
        else { throw RenderError.resources }
        let camera = SceneCameraPose(position: eye, orientation: view.currentCameraPose.orientation)
        guard let adjusted = SceneRenderView(identifier: view.identifier, previousCameraPose: camera,
            currentCameraPose: camera, projection: view.projection, worldOrigin: view.worldOrigin,
            maximumAxisOffsetMeters: 128, directionalLight: view.directionalLight) else { throw RenderError.resources }
        var items = Array(scene.instances.dropFirst())
        func add(_ id: UInt64, _ mesh: SceneRenderIdentifier, _ point: WorldPosition, _ scale: SIMD3<Float>) throws {
            guard let pose = SceneRenderPose(position: point, orientation: .identity, scale: scale),
                  let identifier = SceneRenderIdentifier(rawValue: id) else { throw RenderError.resources }
            items.append(.init(identifier: identifier, entityIdentifier: identifier, meshIdentifier: mesh,
                               previousPose: pose, currentPose: pose))
        }
        try add(401, Self.baseFloor, ground, [1, 1, 1])
        // The authored floor is 8 m wide. The interaction route uses 2 m cells.
        try add(402, (sector == 1) != (control == .streaming) ? Self.secondSector : floor.meshIdentifier,
                tile, [0.25, 1, 1])
        try add(403, reached != (control == .objective) ? Self.complete : Self.waiting, lamp, [0.32, 0.32, 0.32])
        guard let result = RenderSceneSnapshot(frameIdentifier: UInt64(tick), interpolationAlpha: 1,
            views: [adjusted], instances: items, budget: budget) else { throw RenderError.resources }
        return result
    }

    @MainActor
    static func verify(_ scenes: [Self], route: ContinuityRoute, scratch: ReplayReadback) async throws -> [String: Int] {
        guard scenes.count == 60, let first = scenes.first, let last = scenes.last,
              first.sector == 0, last.sector == 1, !first.reached, last.reached,
              last.pedestrian != first.pedestrian else { throw RenderError.resources }
        var counts = [String: Int]()
        for control in Control.allCases {
            let tick = control.tick
            let normal = try scenes[tick - 1].snapshot(tick: tick, cut: false, initial: first)
            let altered = try scenes[tick - 1].snapshot(tick: tick, cut: false, initial: first, control: control)
            let a = try await route.draw(normal, display: false, replay: scratch)
            let b = try await route.draw(altered, display: false, replay: scratch)
            guard a.count == 640 * 360 * 4, a.count == b.count,
                  try await route.draw(normal, display: false, replay: scratch) == a else { throw RenderError.resources }
            var changed = 0
            for i in stride(from: 0, to: a.count, by: 4) {
                let left = i / 4 % 640 < 320
                guard left == (control == .ai) else { continue }
                if control == .objective {
                    if a[i+1] > a[i+2], b[i+1] < b[i+2] { changed += 1 }
                } else if a[i] != b[i] || a[i+1] != b[i+1] || a[i+2] != b[i+2] { changed += 1 }
            }
            guard changed > 100 else { throw RenderError.resources }
            counts[control.rawValue] = changed
        }
        return counts
    }
}
