import AegisCore
import simd

/// A neutral shape owns its visibility. Do not retain the entire skin or
/// its textures for this check. Vertex and index arrays share copy-on-write storage.
struct PortraitSkinVisibility: Sendable {
    let vertices: [SceneMesh.Vertex]
    let indices: [UInt16]
    let samples: [UInt8]
    var projectsLocalHorizon = false

    /// A single sign for the entire part keeps interpolation linear
    /// at a split. Unoccluded vertices are zero in either mode.
    func bindCoverage(at index: Int) -> Float {
        let coverage = Float(255 - samples[index]) / 255
        return projectsLocalHorizon ? -coverage : coverage
    }

    func matches(_ mesh: SceneMesh) -> Bool {
        vertices == mesh.vertices && indices == mesh.indices
    }
}

extension PortraitRig {
    /// Estimate a soft horizon for local lights in the folds of a baked
    /// surface. The estimate is azimuth independent. Use it for a recess
    /// surrounded on all sides, never to locate a specific occluder.
    /// A new bake restores the default indirect-only behavior.
    public func usingSkinVisibilityForLocalLights(_ enabled: Bool) -> Self? {
        guard !enabled || !skinVisibility.isEmpty else { return nil }
        var copy = self
        copy.skinVisibility = skinVisibility.mapValues { visibility in
            var updated = visibility
            updated.projectsLocalHorizon = enabled
            return updated
        }
        return copy
    }

    /// Estimate short-range occlusion once, before renderer creation. Use
    /// only for connected skin that stays together during animation, such
    /// as the partitions of one head. Supply the final neutral mesh in metres.
    /// Refused inputs leave the receiver unchanged. This replaces an earlier bake.
    public func bakingSkinVisibility(for parts: [(SceneRenderIdentifier, SkinBinding)],
                                     radiusMetres: Float, strength: Float,
                                     maximumPairs: Int) -> Self? {
        guard (1...4).contains(parts.count), (0.001...0.10).contains(radiusMetres),
              (0...1).contains(strength), (1...128_000_000).contains(maximumPairs),
              Set(parts.map { $0.0 }).count == parts.count,
              parts.allSatisfy({ regions[$0.0] == .face || regions[$0.0] == .exposedSkin })
        else { return nil }
        let samples = parts.reduce(0) { $0 + $1.1.mesh.vertices.count }
        let triangles = parts.reduce(0) { $0 + $1.1.mesh.indices.count/3 }
        guard samples * triangles <= maximumPairs else { return nil }

        let sorted = parts.sorted { $0.0.rawValue < $1.0.rawValue }
        var patches = [SkinDisk]()
        patches.reserveCapacity(triangles)
        for (_, part) in sorted {
            let mesh = part.mesh
            for i in stride(from: 0, to: mesh.indices.count, by: 3) {
                let a = mesh.vertices[Int(mesh.indices[i])]
                let b = mesh.vertices[Int(mesh.indices[i+1])]
                let c = mesh.vertices[Int(mesh.indices[i+2])]
                patches.append(SkinDisk(a,b,c))
            }
        }
        let radiusSquared = Double(radiusMetres) * Double(radiusMetres)
        var copy = self
        copy.skinVisibility = [:]
        for (id, part) in sorted {
            let mesh = part.mesh
            let codes = mesh.vertices.map { vertex -> UInt8 in
                let point = SIMD3<Double>(vertex.position)
                let normal = SIMD3<Double>(vertex.normal)
                var sum: Double = 0
                for disk in patches {
                    sum += disk.occlusion(at: point, normal: normal, radiusSquared: radiusSquared)
                }
                // Saturate overlapping patches smoothly. A uniform band
                // above the horizon occupies sin²(elevation) of a cosine
                // hemisphere. Use its apparent height for cavity contrast.
                let coverage = 1 - exp(-sum)
                let visibility = 1 - Double(strength) * sqrt(max(0,coverage))
                return UInt8((visibility * 255).rounded())
            }
            copy.skinVisibility[id] = PortraitSkinVisibility(vertices: mesh.vertices,
                                                            indices: mesh.indices, samples: codes)
        }
        return copy
    }
}

private struct SkinDisk {
    let origin, centerOffset, normal: SIMD3<Double>
    let areaOverPi: Double

    init(_ a: SceneMesh.Vertex, _ b: SceneMesh.Vertex, _ c: SceneMesh.Vertex) {
        // An absolute Float centroid can round off its own plane at
        // micrometre scale. Work in the triangle frame at mesh precision.
        origin = SIMD3<Double>(a.position)
        let u = SIMD3<Double>(b.position) - origin
        let v = SIMD3<Double>(c.position) - origin
        centerOffset = (u + v) / 3
        let cross = simd_cross(u,v)
        let length = simd_length(cross)
        let sign: Double = simd_dot(SIMD3<Double>(a.normal+b.normal+c.normal),cross) < 0 ? -1 : 1
        normal = length > 0 ? cross * (sign / length) : .zero
        areaOverPi = length / (2 * Double.pi)
    }

    func occlusion(at point: SIMD3<Double>, normal receivingNormal: SIMD3<Double>,
                   radiusSquared: Double) -> Double {
        let toPlane = origin - point
        let d = toPlane + centerOffset
        let d2 = simd_length_squared(d)
        guard d2 < radiusSquared, d2 > 1e-12 else { return 0 }
        let receiving = simd_dot(receivingNormal,d)
        let emitting = -simd_dot(normal,toPlane)
        guard receiving > 0, emitting > 0 else { return 0 }
        // Project a disk of equal area onto the receiver hemisphere.
        // The two cosines share the squared distance in their denominator.
        let weight = 1 - d2/radiusSquared
        return receiving * emitting / d2 * (areaOverPi / (d2 + areaOverPi)) * weight * weight
    }
}
