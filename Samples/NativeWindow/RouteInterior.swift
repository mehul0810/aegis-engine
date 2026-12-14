import AegisCore
import AegisMetal
import simd

/// Sample-authored wall and return panel. Both use the same painted lower trim.
enum RouteInterior {
    static func meshes(alternate: Bool, coat: Float = 1) throws -> [SceneRenderMesh] {
        let trim = SceneMesh.MaterialHandle(rawValue: 1)
        let face = SceneMesh.MaterialHandle(rawValue: 2)
        guard let paint = SceneMesh.Material(handle: trim, linearColor: [1, 1, 1],
            baseColor: .init(width: 1, height: 1, rgba: [134, 158, 157, 255]),
            metallicRoughness: .init(metallic: 0, roughness: 0.8)),
              let lower = SceneMesh.Submesh(indexRange: 0..<6, material: trim),
              let upper = SceneMesh.Submesh(indexRange: 6..<12, material: face) else { throw RenderError.resources }
        return try (0...1).map { i in
            let direction: SIMD3<Float> = i == 0 ? [1, 0, 0] : [0.6, 0, 0.8]
            let normal: SIMD3<Float> = [-direction.z, 0, direction.x]
            var vertices: [SceneMesh.Vertex] = []
            for y: Float in [0, 0.9, 5] {
                for x: Float in [0, i == 0 ? 10 : 5] {
                    vertices.append(.init(position: direction * x + [0, y, 0], normal: normal))
                }
            }
            let color: SIMD3<Float> = i == 0 ? (alternate ? [0.43, 0.19, 0.09] : [0.13, 0.26, 0.45]) : [0.5, 0.4, 0.25]
            guard let material = SceneMesh.Material(handle: face, linearColor: color,
                    metallicRoughness: .init(metallic: i == 0 ? 0 : 1, roughness: 0.36),
                    clearcoatFactor: i == 0 ? coat : 0, clearcoatRoughnessFactor: 0.45),
                  let mesh = SceneMesh(vertices: vertices, indices: [0,1,2, 2,1,3, 2,3,4, 4,3,5],
                    materials: [paint, material], submeshes: [lower, upper]) else { throw RenderError.resources }
            return SceneRenderMesh(identifier: SceneRenderIdentifier(rawValue: UInt64(40 + i))!, mesh: mesh)
        }
    }

    static func instances(base: WorldPosition) throws -> [SceneRenderInstance] {
        try (0...1).map { i in
            guard let position = base.offset(by: [i == 0 ? -6 : 4, -1.25, -9]),
                  let pose = SceneRenderPose(position: position, orientation: .identity),
                  let id = SceneRenderIdentifier(rawValue: UInt64(140 + i)) else { throw RenderError.resources }
            return SceneRenderInstance(identifier: id, entityIdentifier: id,
                meshIdentifier: SceneRenderIdentifier(rawValue: UInt64(40 + i))!, previousPose: pose, currentPose: pose)
        }
    }

    static func panel(_ raw: UInt64, in scene: RenderSceneSnapshot) throws -> RenderSceneSnapshot {
        let instances = scene.instances.filter { $0.meshIdentifier.rawValue == raw }
        guard instances.count == 1, let result = RenderSceneSnapshot(frameIdentifier: scene.frameIdentifier,
            interpolationAlpha: 1, views: scene.views, instances: instances,
            budget: SceneRenderSnapshotBudget(maximumViews: 1, maximumInstances: 1, maximumLogicalBytes: 65536)!)
        else { throw RenderError.resources }
        return result
    }
}

extension RouteInterior {
    enum Emitters { case all, point, spot, overflow }

    static func lights(base: WorldPosition, mode: Emitters) throws -> SceneLocalLightSet {
        let lights = try (0...32).reversed().compactMap { i -> SceneLocalLight? in
            let spot = !i.isMultiple(of: 2)
            if (mode == .point && spot) || (mode == .spot && !spot) { return nil }
            guard let cone = SceneSpotCone(direction: [0, -0.4, -1], innerCosine: 0.85, outerCosine: 0.45),
                  let position = base.offset(by: [Double(i % 8) - 3.5, Double(i / 8) - 0.5, -5]),
                  let light = SceneLocalLight(identifier: .init(rawValue: UInt64(200 + i))!, position: position,
                    linearColor: spot ? [1, 0.38, 0.25] : [0.25, 0.55, 1], intensity: 0.32, rangeMeters: 7,
                    visibilityMask: i == 32 && mode != .overflow ? 2 : 1, spotCone: spot ? cone : nil)
            else { throw RenderError.resources }
            return light
        }
        guard let result = SceneLocalLightSet(lights) else { throw RenderError.resources }
        return result
    }
}
