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

    /// Refit one station of an authored ribbon to the procedural lash bed.
    /// Supply the same neutral root for both edges and every station, from
    /// 0 (attachment) to 1 (tip). Bind the result to the head as .eyelashes.
    /// The strip retains the root's lateral position and uses the nearer lid.
    public func fitLash(root: SIMD3<Float>, station: Float, positiveEdge: Bool) -> SceneMesh.Vertex? {
        guard (0...1).contains(station) else { return nil }
        let center = eye(for: root.x), positive = center == positiveEye
        let local = root-center
        let u = (positive ? local.x : -local.x)/lidHalfWidth
        let phase = (u/lashSpan + 0.79)/1.66
        guard (0..<1).contains(phase),
              let margins = lidMargins(positive: positive,across: u,pose: .neutral)
        else { return nil }
        // A narrow opening can put a root near both lids in Y. Consider
        // depth as well, testing the admissible box before ranking by distance.
        func distance(upper: Bool) -> Float {
            let bed = lashRoot(positive: positive,upper: upper,across: u,
                               height: upper ? margins.x : margins.y,closure: 0)
            let d = local-bed
            guard abs(d.y) <= 0.003, abs(d.z) <= 0.004 else { return .infinity }
            return d.y*d.y + d.z*d.z
        }
        let a = distance(upper: true), b = distance(upper: false)
        guard a.isFinite || b.isFinite else { return nil }
        let upper = a < b
        let uv = SIMD2<Float>(0.5*phase + (upper ? 0 : 0.5),
                              0.48*station + (positiveEdge ? 0.5 : 0))
        return lashVertex(positive: positive,uv: uv,pose: .neutral)
    }

    private func lashRoot(positive: Bool, upper: Bool, across u: Float,
                          height y: Float, closure: Float) -> SIMD3<Float> {
        let x = (positive ? u : -u)*lidHalfWidth
        let z = lidDepth(x*x+y*y,shut: closure)
              + lidOffset(positive: positive,upper: upper,across: u/lidSpan,closure: closure)
        return [x,y+(upper ? 0.00021 : -0.00021),z+0.00009]
    }

    private var lashSpan: Float {
        // Keep even the outer roots on the calibrated lid strip.
        min(1, lashLimit/0.87)
    }

    func lashVertex(positive: Bool, uv: SIMD2<Float>, pose: PortraitExpression) -> SceneMesh.Vertex? {
        guard (0...1).contains(uv.x), (0...1).contains(uv.y) else { return nil }
        let top = uv.x < 0.5
        let side: Float = positive ? 1 : -1
        let direction: Float = top ? 1 : -1
        let edge: Float = uv.y < 0.5 ? -1 : 1
        let t = (uv.y - (edge > 0 ? 0.5 : 0)) / 0.48
        let phase = (uv.x - (top ? 0 : 0.5))*2
        let u = (phase*1.66 - 0.79)*lashSpan
        guard let margins = lidMargins(positive: positive, across: u, pose: pose) else { return nil }
        let close = pose.closure(positive: positive)
        let root = lashRoot(positive: positive,upper: top,across: u,
                            height: top ? margins.x : margins.y,closure: close)
        let variation = sin(phase*193.7 + side*4.15)
        let group = phase*73.2 + side*2.49
        let comb = 0.5 + 0.5*cos(group)
        let length: Float = (top ? 0.0069 : 0.0036) * (0.76 + 0.13*variation + 0.19*comb)
        let reach = length * (0.43 + 0.57*sin(.pi*phase*0.83))
        let width = (top ? Float(0.000065) : 0.000043) * (1-0.82*t)
        // The tips gather into small fans. Keep the root on the rim and
        // ease the curl out through a blink rather than crossing the lower row.
        let gather = (0.032 + 0.048*t) * sin(group)
        let sweep = side * (0.22 + 0.61*u + 0.09*variation - gather)
        let curl = 0.09 + 0.61*t + 0.095*variation + 0.10*comb
        let angle = direction*curl - close * (top ? 0.85 : 0.14)
        let tangent = simd_normalize(SIMD3<Float>(sweep,sin(angle),cos(angle)))
        let center = positive ? positiveEye : negativeEye
        let point = center + root + tangent*(reach*t) + SIMD3<Float>(edge*width,0,0)
        let normal = simd_normalize(SIMD3<Float>(0,cos(angle),-sin(angle)))
        return .init(position: point, normal: normal, uv: uv)
    }
}
