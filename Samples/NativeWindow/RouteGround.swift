import AegisCore
import AegisMetal
import simd

/// Two fixed tiles. The shallow trough meets the collision lane along its centre.
struct RouteGround {
    let tiles: [HeightfieldTile]
    let meshes: [SceneRenderMesh]

    init(base: WorldPosition) throws {
        func tile(x: Double, count: Int) throws -> HeightfieldTile {
            let step = Float(2) / Float(count)
            let heights = (-1...count + 1).flatMap { row in
                Array(repeating: abs(Float(row) * step - 1) * 0.125, count: count + 3)
            }
            guard let origin = base.offset(by: [x, -1.25, -6.75]),
                  let tile = HeightfieldTile(origin: origin, cellsX: count, cellsZ: count,
                      spacing: .init(repeating: step), haloHeights: heights) else { throw RenderError.resources }
            return tile
        }
        let coarse = try tile(x: 2, count: 4)
        guard let fine = try tile(x: 0, count: 8).transitioning(edge: .east, toCoarser: coarse)
        else { throw RenderError.resources }
        tiles = [fine, coarse]
        meshes = try tiles.enumerated().map { i, tile in
            guard let mesh = tile.mesh(linearColor: i == 0 ? [0.45, 0.35, 0.12] : [0.31, 0.24, 0.08],
                                       metallicRoughness: .init(metallic: 0, roughness: 0.8))
            else { throw RenderError.resources }
            return SceneRenderMesh(identifier: SceneRenderIdentifier(rawValue: UInt64(5 + i))!, mesh: mesh)
        }
        for row in 0...16 {
            let z = Double(row) / 8
            guard let a = fine.surface(localX: 2, localZ: z), let b = coarse.surface(localX: 0, localZ: z),
                  abs(a.localHeight - b.localHeight) <= 0.001 else { throw RenderError.resources }
        }
    }

    func instances(excluding: Int?) throws -> [SceneRenderInstance] {
        try tiles.indices.compactMap { i in
            if i == excluding { return nil }
            guard let pose = SceneRenderPose(position: tiles[i].origin, orientation: .identity),
                  let id = SceneRenderIdentifier(rawValue: UInt64(110 + i)) else { throw RenderError.resources }
            return SceneRenderInstance(identifier: id, entityIdentifier: id, meshIdentifier: meshes[i].identifier,
                                       previousPose: pose, currentPose: pose)
        }
    }

    /// Independent barycentric interpolation of the exact index buffer supplied to Metal.
    func check(_ hit: WorldPosition) throws {
        let i = hit.meters.x < tiles[1].origin.meters.x ? 0 : 1
        let tile = tiles[i], mesh = meshes[i].mesh
        let p = hit.meters - tile.origin.meters
        guard let sample = tile.surface(localX: p.x, localZ: p.z), abs(sample.localHeight - p.y) <= 0.001
        else { throw RenderError.badCommand("Ground query disagrees with lane ray") }
        func vertex(_ j: Int) -> SIMD3<Double> { .init(mesh.vertices[Int(mesh.indices[j])].position) }
        for j in stride(from: 0, to: mesh.indices.count, by: 3) {
            let a = vertex(j), b = vertex(j + 1) - a, c = vertex(j + 2) - a, q = p - a
            let det = b.x * c.z - b.z * c.x
            guard abs(det) > 1e-10 else { continue }
            let u = (q.x * c.z - q.z * c.x) / det, v = (b.x * q.z - b.z * q.x) / det
            if u >= 0, v >= 0, u + v <= 1, abs(a.y + u * b.y + v * c.y - sample.localHeight) <= 0.001 { return }
        }
        throw RenderError.badCommand("No matching ground triangle")
    }
}
