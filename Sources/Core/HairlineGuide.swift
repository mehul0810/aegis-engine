import simd

/// Ordered author-supplied roots on the scalp. Increasing distance points
/// into the groom. Bake this once into the bind stream, not per pose.
public struct HairlineGuide: Sendable {
    public struct Root: Sendable {
        public let position, inward: SIMD3<Float>
        public init?(position: SIMD3<Float>, inward: SIMD3<Float>) {
            guard (0..<3).allSatisfy({ (-10...10).contains(position[$0]) }),
                  (0.0001...4).contains(simd_length_squared(inward)) else { return nil }
            self.position = position
            self.inward = simd_normalize(inward)
        }
    }

    private struct Segment: Sendable {
        let a, direction, tangent, inward: SIMD3<Float>
    }

    private let segments: [Segment]

    public init?(roots: [Root]) {
        guard (2...96).contains(roots.count) else { return nil }
        var lines = [Segment]()
        for (p, q) in zip(roots, roots.dropFirst()) {
            let d = q.position - p.position
            let length = simd_length_squared(d)
            guard (1e-10...0.01).contains(length), simd_dot(p.inward,q.inward) > -0.5 else { return nil }
            let n = p.inward + q.inward
            let projected = n - d * (simd_dot(d,n) / length)
            guard simd_length_squared(projected) > 1e-5 else { return nil }
            lines.append(.init(a: p.position, direction: d, tangent: d / length, inward: simd_normalize(projected)))
        }
        segments = lines
    }

    /// Signed, local distance. Exclude remote surfaces and the extensions
    /// of the two end points. A missing guide leaves the base finish intact.
    public func distance(at point: SIMD3<Float>) -> Float? {
        var closest: Float = 0.020 * 0.020
        var signed: Float?
        for (i, line) in segments.enumerated() {
            let d = point - line.a
            let projection = simd_dot(d,line.tangent)
            let u = max(0, min(1, projection))
            let local = d - line.direction*u
            let r = simd_length_squared(local)
            if r < closest {
                closest = r
                let beyond = (i == 0 && projection < 0) || (i == segments.count-1 && projection > 1.000001)
                signed = beyond ? nil : simd_dot(line.inward,local)
            }
        }
        return signed
    }
}
