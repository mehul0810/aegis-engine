import simd

/// Fit a narrow root-to-tip ribbon to caller-sampled surface stations.
/// Duplicate edge vertices get the same cross section at a shared station.
/// Sampling the host and selecting guide density are authoring decisions.
public struct FiberCard: Sendable {
    public struct Station: Sendable {
        public let center, normal: SIMD3<Float>

        public init?(center: SIMD3<Float>, normal: SIMD3<Float>) {
            guard (0..<3).allSatisfy({ (-10...10).contains(center[$0]) }),
                  (0.98...1.02).contains(simd_length_squared(normal)) else { return nil }
            self.center = center
            self.normal = simd_normalize(normal)
        }
    }

    private struct Row: Sendable {
        let center, normal, halfWidth: SIMD3<Float>
    }
    private let rows: [Row]
    public var count: Int { rows.count }

    public init?(stations: [Station], rootWidth: Float, lift: Float, taper: Float) {
        guard (2...64).contains(stations.count), (0.00006...0.010).contains(rootWidth),
              (0...0.012).contains(lift), (0.08...1).contains(taper),
              rootWidth * taper >= 0.000025 else { return nil }
        var result = [Row]()
        for i in stations.indices {
            let item = stations[i]
            if i > 0 {
                let delta = simd_distance(stations[i-1].center,item.center)
                guard (0.00005...0.08).contains(delta) else { return nil }
            }
            let before = stations[max(0,i-1)].center
            let after = stations[min(stations.count-1,i+1)].center
            let across = simd_cross(after-before,item.normal)
            guard simd_length_squared(across) > 1e-10 else { return nil }
            let direction = simd_normalize(across)
            if let prior = result.last, simd_dot(prior.halfWidth, direction) <= 0 { return nil }
            let t = Float(i) / Float(stations.count-1)
            let height = lift * (0.68 * sin(.pi*t) + 0.32*t)
            let width = rootWidth * (1 - (1-taper)*t)
            result.append(.init(center: item.center + height * item.normal,
                                normal: item.normal, halfWidth: direction * (0.5*width)))
        }
        rows = result
    }

    public func vertex(at station: Int, across: Float) -> SceneMesh.Vertex? {
        guard rows.indices.contains(station), (0...1).contains(across) else { return nil }
        let row = rows[station]
        let point = row.center + row.halfWidth * (2*across-1)
        return .init(position: point, normal: row.normal, uv: [across,Float(station)/Float(rows.count-1)])
    }
}
