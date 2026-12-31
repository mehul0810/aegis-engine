import AegisCore
import simd

/// The fitted ACL3 cook places four pairs per brow hair on the final face
/// triangles. A nonlinear sculpt at the hair itself can sink through the
/// plane between three moved skin vertices. Recover the cook's coordinates
/// once per model and carry each pair with its own patch on every edit.
struct CharacterBrowFit {
    typealias V = SIMD3<Float>
    private struct Anchor {
        let a, b, c: V
        let s, t: Float
    }
    private let anchors: [Anchor]
    var count: Int { anchors.count }
    private static let pairs = 480 * 4

    // In centimetres. Same profile as the fitted cook in character-portrait.py.
    private static func lift(_ pair: Int) -> Float {
        let u = Float(pair % 4) / 3
        return 0.039 * sin(.pi * u) + 0.038 * u
    }

    init?(_ model: CharacterLabAsset) {
        let strips = model.bindings.map { $0.1.mesh }.filter {
            $0.materials[0].handle.rawValue == 6 && !CharacterLabAsset.isScalp($0)
        }
        // Legacy heads have an extra atlas card and different root offsets.
        guard strips.count == 1, let hair = strips.first, hair.vertices.count == Self.pairs * 2,
              hair.indices.count == 480 * 18 else { return nil }
        for i in stride(from: 0, to: hair.indices.count, by: 6) {
            let a = UInt16(i / 18 * 8 + (i % 18) / 3)
            guard hair.indices[i..<(i+6)].elementsEqual([a,a+1,a+2,a+2,a+1,a+3]) else { return nil }
        }
        let points = (0..<Self.pairs).map { i in
            let a = hair.vertices[i*2], b = hair.vertices[i*2+1]
            return (a.position + b.position) * 0.5 - a.normal * Self.lift(i)
        }
        let order = points.indices.sorted { points[$0].x < points[$1].x }
        var hits = [Anchor?](repeating: nil, count: Self.pairs)
        let epsilon: Float = 0.0001
        var budget = 256_000
        for (_, part) in model.bindings where part.mesh.materials[0].handle.rawValue == 0 {
            let mesh = part.mesh
            for k in stride(from: 0, to: mesh.indices.count, by: 3) {
                let a = mesh.vertices[Int(mesh.indices[k])].position
                let b = mesh.vertices[Int(mesh.indices[k+1])].position
                let c = mesh.vertices[Int(mesh.indices[k+2])].position
                let lo = simd_min(a, simd_min(b,c)) - epsilon
                let hi = simd_max(a, simd_max(b,c)) + epsilon
                let ab = b-a, ac = c-a, n = simd_cross(ab,ac)
                let area = simd_length_squared(n)
                guard area > 1e-14, hi.y >= model.joints[11].y else { continue }
                var l = 0, r = order.count
                while l < r {
                    let m = (l+r)/2
                    if points[order[m]].x < lo.x { l = m+1 } else { r = m }
                }
                for i in order[l...] {
                    let p = points[i]
                    if p.x > hi.x { break }
                    guard budget > 0 else { return nil }
                    budget -= 1
                    guard hits[i] == nil, p.y >= lo.y, p.y <= hi.y, p.z >= lo.z, p.z <= hi.z,
                          simd_dot(n, hair.vertices[i*2].normal) > 0.999 * sqrt(area) else { continue }
                    let s = simd_dot(simd_cross(p-a, ac), n) / area
                    let t = simd_dot(simd_cross(ab, p-a), n) / area
                    guard min(s,t,1-s-t) >= -0.001,
                          simd_length_squared(p - (a + s*ab + t*ac)) <= epsilon*epsilon else { continue }
                    hits[i] = Anchor(a: a, b: b, c: c, s: s, t: t)
                }
            }
        }
        anchors = hits.compactMap { $0 }
        guard anchors.count == Self.pairs else { return nil }
    }

    func fitted(_ mesh: SceneMesh, move: (V) -> V) throws -> [SceneMesh.Vertex] {
        var result = mesh.vertices
        guard result.count == anchors.count * 2 else { throw CharacterLabAsset.Failure.invalidPack }
        for (i, patch) in anchors.enumerated() {
            let a = move(patch.a), ab = move(patch.b) - a, ac = move(patch.c) - a
            let n = simd_cross(ab, ac)
            guard simd_length_squared(n) > 1e-14 else { throw CharacterLabAsset.Failure.invalidPack }
            let normal = simd_normalize(n)
            let centre = a + patch.s*ab + patch.t*ac + normal * Self.lift(i)
            let left = result[2*i], right = result[2*i+1]
            let half = simd_quatf(from: left.normal, to: normal).act((right.position - left.position) * 0.5)
            result[2*i] = .init(position: centre - half, normal: normal, uv: left.uv)
            result[2*i+1] = .init(position: centre + half, normal: normal, uv: right.uv)
        }
        return result
    }
}
