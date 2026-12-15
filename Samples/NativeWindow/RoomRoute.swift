import AegisAssets
import AegisCore
import AegisMetal
import CryptoKit
import Foundation
import Metal
import simd

/// The room asset, coordinate frame and controls belong to this sample.
@MainActor
final class RoomRoute {
    let host: ContinuityRoute
    static let meshID = SceneRenderIdentifier(rawValue: 700)!
    static let base = ContinuityRoute.base
    var ready: (any MTLEvent)?

    init(host: ContinuityRoute) { self.host = host }

    func scene(distance: Double = 7, rotated: Bool = false, shifted: Bool = false,
               intensity: Float = 2, tint: SIMD3<Float> = [1, 0.94, 0.86], atmosphere: SceneAtmosphere? = nil) throws -> RenderSceneSnapshot {
        let direction = rotated ? SIMD3<Double>(1, 0, 0) : [0, 0, 1]
        let orientation = rotated ? SceneRenderOrientation(xyzw: [0, 0.70710677, 0, 0.70710677])! : .identity
        guard let eye = Self.base.offset(by: direction * distance + [0, 1.45, 0]),
              let origin = Self.base.offset(by: shifted ? [4, 0, -4] : .zero),
              let room = SceneRenderPose(position: Self.base, orientation: orientation),
              let projection = ScenePerspectiveProjection(verticalFieldOfViewRadians: 1.0472,
                  aspectRatio: 16.0 / 9, nearPlaneMeters: 0.1, farPlaneMeters: 64),
              let sun = SceneRenderDirectionalLight(directionTowardLight: [0.5, 0.7, 0.5],
                  linearColor: tint, intensity: intensity) else { throw RenderError.resources }
        let camera = SceneCameraPose(position: eye, orientation: orientation)
        let instance = SceneRenderInstance(identifier: Self.meshID, entityIdentifier: Self.meshID,
            meshIdentifier: Self.meshID, previousPose: room, currentPose: room)
        guard let view = SceneRenderView(identifier: SnapshotLabScene.viewID, previousCameraPose: camera,
            currentCameraPose: camera, projection: projection, worldOrigin: origin, maximumAxisOffsetMeters: 32,
            directionalLight: sun),
              let result = RenderSceneSnapshot(frameIdentifier: 1, interpolationAlpha: 1,
                views: [view], instances: [instance], budget: .init(maximumViews: 1, maximumInstances: 1,
                maximumLogicalBytes: 4096)!, localLights: nil, atmospheres: atmosphere.map { [view.identifier: $0] } ?? [:])
        else { throw RenderError.resources }
        return result
    }

    func draw(_ scene: RenderSceneSnapshot, display: Bool = false) async throws -> Data {
        try await host.draw(scene, display: display && host.window != nil, scheduled: ready != nil, ready: ready)
    }

    func install(_ mesh: SceneMesh) throws {
        guard mesh.vertices.count == 192, mesh.indices.count == 288, mesh.materials.count == 3,
              mesh.submeshes.map({ $0.indexRange.count }) == [180, 72, 36] else { throw StaticMeshPackError.invalidMesh }
        let colors: [SIMD3<Float>] = [[0.32, 0.13, 0.065], [0.04, 0.13, 0.11], [0.03, 0.07, 0.10]]
        for i in colors.indices {
            let material = mesh.materials[i]
            guard material.handle.rawValue == UInt16(i), mesh.submeshes[i].material == material.handle,
                  simd_distance(material.linearColor, colors[i]) < 0.00001,
                  material.metallicRoughness == .init(metallic: 0, roughness: 0.7)
            else { throw StaticMeshPackError.invalidMesh }
        }
        host.renderer = try SceneSnapshotRenderer(device: host.renderer.device, color: .bgra8Unorm_srgb,
            meshes: [.init(identifier: Self.meshID, mesh: mesh)], sharedBudget: host.assets.ledger)
    }

    func run(pack: URL) async throws {
        let original = host.renderer
        defer { host.renderer = original }
        let mesh = try StaticMeshPack.read(from: pack, decodeBudget: host.assets.ledger, estimatedDecodePeakBytes: 4 << 20)
        try install(mesh)
        let first = try await draw(scene(), display: true)
        let loaded = host.renderer
        do {
            try install(StaticMeshPack.decode(Data("{".utf8)))
            throw RenderError.resources
        } catch StaticMeshPackError.malformed { }
        guard loaded === host.renderer, try await draw(scene()) == first,
              try await draw(scene(distance: 5)) != first else { throw RenderError.badCommand("Room reimport") }
        print("Room retained after malformed reload", SHA256.hash(data: first))
        try await detect(reference: first)
        try await traverse(mesh)
        try sectorRestore()
        try await physics(mesh)
        try await doorwayLight()
        try await probes()
        try await lookup()
        try await visibility(mesh, reference: first)
        try await mirror(mesh)
        try await shelter()
        if ProcessInfo.processInfo.environment["AEGIS_ROOM_WEATHER"] == "1" { try await weatherReplay(room: mesh) }
    }
}
