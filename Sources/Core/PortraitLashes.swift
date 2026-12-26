import simd

extension PortraitAnatomy {
    /// Two tapered clusters per anchor. The parameter chart stores the
    /// attachment and side of each ribbon. A constant fiber material is
    /// sufficient. The eyelid, rather than the globe, owns these roots.
    public func lashSurface(material: SceneMesh.Material,
                            upperPairs: Int = 42, lowerPairs: Int = 23) -> SceneMesh? {
        guard (1...56).contains(upperPairs), (1...30).contains(lowerPairs) else { return nil }
        var vertices = [SceneMesh.Vertex]()
        var indices = [UInt16]()
        for positive in [false,true] {
            for top in [false,true] {
                let pairs = top ? upperPairs : lowerPairs
                for k in 0..<pairs {
                    let phase: Float = positive ? 1.3 : 3.1
                    let jitter = sin(9.13 * Float(k) + phase)*0.19
                    for bias: Float in [-0.14,0.14] {
                        let s = (Float(k) + 0.5 + jitter + bias) / Float(pairs)
                        let u = 0.5 * s + (top ? 0 : 0.5)
                        let base = UInt16(vertices.count)
                        for station in 0...4 {
                            for edge in 0...1 {
                                let v = Float(station) * 0.12 + Float(edge) * 0.5
                                guard let point = lashVertex(positive: positive, uv: [u,v], pose: .neutral)
                                else { return nil }
                                vertices.append(point)
                            }
                            if station > 0 {
                                let a = base + UInt16(2*station)
                                indices += [a-2,a-1,a,a,a-1,a+1]
                            }
                        }
                    }
                }
            }
        }
        guard let submesh = SceneMesh.Submesh(indexRange: 0..<indices.count, material: material.handle)
        else { return nil }
        return SceneMesh(vertices: vertices, indices: indices, materials: [material], submeshes: [submesh],
                         trianglePolicy: .fineDetail)
    }

    func lashVertex(positive: Bool, uv: SIMD2<Float>, pose: PortraitExpression) -> SceneMesh.Vertex? {
        guard (0...1).contains(uv.x), (0...1).contains(uv.y) else { return nil }
        let top = uv.x < 0.5
        let side: Float = positive ? 1 : -1
        let direction: Float = top ? 1 : -1
        let edge: Float = uv.y < 0.5 ? -1 : 1
        let t = (uv.y - (edge > 0 ? 0.5 : 0)) / 0.48
        let phase = (uv.x - (top ? 0 : 0.5))*2
        // Keep even the outer roots on the calibrated lid strip.
        let span = min(1, (0.96 * globeRadius / lidHalfWidth) / 0.89)
        let u = (phase*1.66 - 0.79)*span
        guard let margins = lidMargins(positive: positive, across: u, pose: pose) else { return nil }
        let x = side*u*lidHalfWidth, y = top ? margins.x : margins.y
        let close = pose.closure(positive: positive)
        let z = lidDepth(x*x+y*y, shut: close)
        let variation = sin(phase*193.7 + side*4.15)
        let comb = 0.48 + 0.52*sin(phase*61.7 + side)
        let length: Float = (top ? 0.0062 : 0.0030) * (0.81 + 0.17*variation + 0.10*comb)
        let reach = length * (0.48 + 0.52*sin(.pi*phase*0.84))
        let width = (top ? Float(0.000070) : 0.000042) * (1-0.82*t)
        let sweep = side * (0.22 + 0.42*u + 0.14*comb + 0.12*variation)
        let angle = direction * (0.17 + 0.54*t + 0.11*variation) - close * (top ? 0.92 : 0.12)
        let tangent = simd_normalize(SIMD3<Float>(sweep,sin(angle),cos(angle)))
        let root = SIMD3<Float>(x,y+direction*0.00021,z+0.00009)
        let center = positive ? positiveEye : negativeEye
        let point = center + root + tangent*(reach*t) + SIMD3<Float>(edge*width,0,0)
        let normal = simd_normalize(SIMD3<Float>(0,cos(angle),-sin(angle)))
        return .init(position: point, normal: normal, uv: uv)
    }
}
