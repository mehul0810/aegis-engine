import AegisCore
import AegisMetal
import AegisPhysics
import Foundation
import simd

extension RoomRoute {
    static func interior(_ rotated: Bool) throws -> StreetInterior {
        guard let value = StreetInterior(bounds: Bounds([-3, -3], [3, 3]), facing: rotated ? .highX : .highZ,
                                         doorCenter: 0, doorWidth: 2) else { throw RenderError.resources }
        return value
    }

    static func walls(_ room: StreetInterior, world: PhysicsWorld, offset: SIMD3<Float>) throws {
        for wall in room.walls {
            let center = (wall.upper + wall.lower) / 2, half = (wall.upper - wall.lower) / 2
            _ = try world.createBox(position: [center.x, 1.5, center.y] - offset,
                                    halfExtent: [half.x, 1.5, half.y], motion: .stationary)
        }
    }

    /// Intersect the authored front triangles at camera height, independent
    /// of the analytic room used by the navigation and collision owners.
    static func frontContains(_ mesh: SceneMesh, x: Float) -> Bool {
        for i in stride(from: 0, to: mesh.indices.count, by: 3) {
            func point(_ j: Int) -> SIMD3<Float> { mesh.vertices[Int(mesh.indices[j])].position }
            let a = point(i), b = point(i + 1), c = point(i + 2)
            guard a.z == 3, b.z == 3, c.z == 3 else { continue }
            let u = b - a, v = c - a, q = SIMD3<Float>(x, 1.45, 3) - a
            let det = simd_cross(u, v).z
            guard abs(det) > 0.00001 else { continue }
            let s = simd_cross(q, v).z / det, t = simd_cross(u, q).z / det
            if s >= 0, t >= 0, s + t <= 1 { return true }
        }
        return false
    }

    func traverse(_ mesh: SceneMesh) async throws {
        for rotated in [false, true] {
            let room = try Self.interior(rotated)
            let normal: SIMD3<Float> = rotated ? [1, 0, 0] : [0, 0, 1]
            let tangent: SIMD3<Float> = rotated ? [0, 0, -1] : [1, 0, 0]
            for shifted in [false, true] {
                let offset: SIMD3<Float> = shifted ? [4, 0, -4] : .zero
                let world = try PhysicsWorld(maxBodies: 8)
                try Self.walls(room, world: world, offset: offset)
                for lateral: Float in [0, -2, 2] {
                    let blocked = lateral != 0
                    let origin = normal * 5 + tangent * lateral + [0, 1.45, 0]
                    let hit = try world.raycast(from: origin - offset, displacement: normal * -4)
                    let cells = [5, 4, 2.88, 2, 1] as [Float]
                    let walkable = cells.map { distance in
                        let p = normal * distance + tangent * lateral
                        return !room.walls.contains { $0.contains([p.x, p.z], margin: 0.25) }
                    }
                    guard let tile = WalkabilityTile(version: 1, width: cells.count, height: 1, walkable: walkable),
                          Self.frontContains(mesh, x: lateral) == blocked,
                          (hit != nil) == blocked, abs((hit?.distance ?? 2) - 2) < 0.001,
                          (tile.route(from: [0, 0], to: [4, 0], maximumExpansions: 5) == .unreachable) == blocked
                    else { throw RenderError.badCommand("Doorway geometry mismatch") }
                    if !blocked {
                        guard case .path(let path) = tile.route(from: [0, 0], to: [4, 0], maximumExpansions: 5),
                              path.count == 5 else { throw RenderError.resources }
                    }
                }
                var previous: Data?
                for distance: Double in [7, 4, 2.88, 1] {
                    let frame = try await draw(scene(distance: distance, rotated: rotated, shifted: shifted), display: true)
                    guard previous != frame else { throw RenderError.badCommand("Stationary doorway view") }
                    if distance == 7 {
                        let center = (180 * 640 + 320) * 4
                        guard frame[center..<(center + 3)] != frame[(center + 624)..<(center + 627)]
                        else { throw RenderError.badCommand("Wall and entrance indistinguishable") }
                    }
                    previous = frame
                }
            }
        }
        print("Room traversal two orientations, two origins, twelve paired rays and paths")
    }
}
