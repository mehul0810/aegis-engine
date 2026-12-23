import AegisCore
import simd

/// Package-only, bounded CPU cross-check for opt-in trace diagnostics. This is
/// not the runtime visibility or physics implementation. Triangles follow
/// the reference renderer's instance, submesh and index ordering.
package struct SceneTracePrimaryAudit {
    package struct Hit: Equatable {
        package let ordinal: Int
        package let position: SIMD3<Double>
        package let distance: Double
        package let face: SIMD3<Double>
        package let isSkin: Bool
        package let nextCandidateSeparation: Double
    }
    package enum Query: Equatable {
        case miss
        case ambiguous
        case hit(Hit)
    }
    private struct Triangle {
        let a, b, c: SIMD3<Double>
        let isSkin: Bool
    }
    private let triangles: [Triangle]
    package var triangleCount: Int { triangles.count }

    package init(meshes: [SceneRenderMesh], snapshot: RenderSceneSnapshot, view: SceneRenderView) throws {
        guard meshes.count <= 64, snapshot.instances.count <= 64, snapshot.views.contains(view) else {
            throw SceneSnapshotRendererError.invalidBudget
        }
        var registry: [SceneRenderIdentifier: SceneRenderMesh] = [:]
        for mesh in meshes {
            guard registry.updateValue(mesh, forKey: mesh.identifier) == nil else {
                throw SceneSnapshotRendererError.duplicateMeshIdentifier(mesh.identifier.rawValue)
            }
        }
        var output: [Triangle] = []
        let limit = min(view.maximumAxisOffsetMeters, 65_536)
        func inside(_ point: SIMD3<Double>) -> Bool {
            point.x.isFinite && point.y.isFinite && point.z.isFinite &&
                max(abs(point.x), max(abs(point.y), abs(point.z))) <= limit
        }
        for instance in snapshot.instances.sorted(by: { $0.identifier.rawValue < $1.identifier.rawValue })
        where instance.isVisible(in: view) {
            guard instance.vertexBlend == 0, let input = registry[instance.meshIdentifier],
                  let pose = instance.pose(at: snapshot.interpolationAlpha),
                  let translation = pose.localPosition(relativeTo: view.worldOrigin,
                      maximumAxisOffsetMeters: view.maximumAxisOffsetMeters) else {
                throw SceneSnapshotRendererError.invalidPose
            }
            let skin: Bool
            switch input.surface {
            case .standard: skin = false
            case .skin: skin = true
            case .glazing: throw SceneSnapshotRendererError.invalidView
            }
            let rotation = simd_quatf(vector: pose.orientation.xyzw)
            func position(_ index: UInt16) -> SIMD3<Double> {
                let vertex = input.mesh.vertices[Int(index)].position
                return SIMD3<Double>(translation + rotation.act(pose.scale * vertex))
            }
            for part in input.mesh.submeshes {
                for index in stride(from: part.indexRange.lowerBound, to: part.indexRange.upperBound, by: 3) {
                    guard output.count < 32_768 else { throw SceneSnapshotRendererError.invalidBudget }
                    let a = position(input.mesh.indices[index]), b = position(input.mesh.indices[index+1])
                    let c = position(input.mesh.indices[index+2])
                    guard inside(a), inside(b), inside(c),
                          simd_length_squared(simd_cross(b-a, c-a)) > 1e-16 else {
                        throw SceneSnapshotRendererError.invalidPose
                    }
                    output.append(Triangle(a: a, b: b, c: c, isSkin: skin))
                }
            }
        }
        guard !output.isEmpty else { throw SceneSnapshotRendererError.invalidView }
        triangles = output
    }

    /// Distances are in metres along a normalized ray. Exclude boundary and
    /// near-coincident hits rather than selecting an arbitrary triangle.
    package func nearest(origin: SIMD3<Double>, direction: SIMD3<Double>, near: Double, far: Double,
                         excludingOrdinal: Int? = nil) throws -> Query {
        guard origin.x.isFinite, origin.y.isFinite, origin.z.isFinite,
              direction.x.isFinite, direction.y.isFinite, direction.z.isFinite,
              near.isFinite, far.isFinite, near >= 0, far > near,
              excludingOrdinal.map({ (1...triangles.count).contains($0) }) ?? true else {
            throw SceneSnapshotRendererError.invalidView
        }
        let length = simd_length(direction)
        guard length.isFinite, length > 1e-12 else { throw SceneSnapshotRendererError.invalidView }
        let ray = direction / length
        var best = far, second = Double.infinity, uncertain = Double.infinity
        var bestIndex: Int?, bestMargin = 0.0
        for (index, triangle) in triangles.enumerated() where index + 1 != excludingOrdinal {
            let e1 = triangle.b - triangle.a, e2 = triangle.c - triangle.a
            let h = simd_cross(ray, e2), det = simd_dot(e1, h)
            if abs(det) < 1e-12 { continue }
            let s = origin - triangle.a, u = simd_dot(s, h) / det
            if u < -0.02 || u > 1.02 { continue }
            let q = simd_cross(s, e1), v = simd_dot(ray, q) / det
            if v < -0.02 || u + v > 1.02 { continue }
            let distance = simd_dot(e2, q) / det
            if distance < near - 0.002 || distance > far + 0.002 { continue }
            if abs(distance - near) <= 0.002 || abs(distance - far) <= 0.002 ||
                u <= 0.02 || v <= 0.02 || 1-u-v <= 0.02 {
                uncertain = min(uncertain, distance)
                continue
            }
            if distance < near || distance >= far { continue }
            if distance < best {
                if bestIndex != nil { second = min(second, best) }
                best = distance
                bestIndex = index
                bestMargin = min(u, min(v, 1-u-v))
            } else { second = min(second, distance) }
        }
        guard let index = bestIndex else { return uncertain.isFinite ? .ambiguous : .miss }
        if min(second, uncertain) - best <= 0.002 || bestMargin <= 0.02 { return .ambiguous }
        let triangle = triangles[index]
        let normal = simd_normalize(simd_cross(triangle.b-triangle.a, triangle.c-triangle.a))
        return .hit(Hit(ordinal: index + 1, position: origin + ray * best, distance: best,
                        face: normal, isSkin: triangle.isSkin,
                        nextCandidateSeparation: min(second, uncertain) - best))
    }

    /// Check only a unique CPU hit: matching depth by itself is not identity.
    package static func corresponds(_ hit: Hit, guide: SIMD4<Float>, rasterDepth: Float,
                                    eye: SIMD3<Double>, forward: SIMD3<Double>,
                                    near: Double, far: Double) -> Bool {
        guard guide.x.isFinite, guide.y.isFinite, guide.z.isFinite, guide.w == Float(hit.ordinal),
              rasterDepth.isFinite, rasterDepth >= 0, rasterDepth < 1,
              near.isFinite, far.isFinite, near > 0, far > near,
              simd_length(SIMD3<Double>(Double(guide.x), Double(guide.y), Double(guide.z)) - hit.position) <= 0.01 else { return false }
        let depth = simd_dot(hit.position - eye, forward)
        guard depth >= near, depth <= far, hit.distance > 0 else { return false }
        let projected = far / (far - near) * (1 - near / depth)
        guard projected.isFinite, abs(Double(rasterDepth) - projected) <= 1e-5 else { return false }
        // A fixed normalized-depth tolerance spans more metres at distance.
        // Reject if any later CPU candidate could fit in that depth interval.
        let highDepth = min(1.0, Double(rasterDepth) + 1e-5)
        let farthest = near * far / (far - highDepth * (far - near))
        let forwardFraction = depth / hit.distance
        guard farthest.isFinite, forwardFraction > 0 else { return false }
        let uncertainty = max(0, farthest - depth) / forwardFraction
        return hit.nextCandidateSeparation > uncertainty + 0.002
    }
}
