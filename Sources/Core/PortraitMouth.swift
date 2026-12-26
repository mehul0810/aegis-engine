import simd

extension PortraitAnatomy {
    /// A bounded interior for an existing, openable lip seam. The caller
    /// supplies a straight pigment chart with four horizontal bands from
    /// low to high V (cavity, gum, enamel, tongue). No pack or rig mutation.
    /// The jaw and tongue are separate so a rounded vowel need not expose
    /// the same teeth or tongue position as a spread vowel.
    public func mouthSurface(_ region: Region, material: SceneMesh.Material) -> SceneMesh? {
        let width = mouthHalfWidth
        let scale = width / 0.022
        var patch = OralPatch(center: mouth, scale: scale)
        switch region {
        case .upperTeeth, .lowerTeeth:
            let upper = region == .upperTeeth
            let side: Float = upper ? 1 : -1
            if upper {
                // A recessed, concave backing hides the rear of a hollow head.
                patch.grid(columns: 24, rows: 6, band: 0) { u, v in
                    let x = 2*u - 1
                    return [0.026*x, -0.027 + 0.041*v, -0.023 - 0.009*x*x]
                }
            }
            patch.grid(columns: 24, rows: 5, band: 1) { u, v in
                let x = 2*u - 1
                let z: Float = upper ? -0.0042 : -0.0086
                let y = side * (0.0042 + 0.009*(upper ? v : 1-v))
                return [0.021*x, y, z - 0.014*x*x - 0.005*y*y*1000]
            }
            // Rounded incisal edges and a shallow dental arch. Deliberately
            // vary the lateral and central widths and the lower overbite.
            let spans: [Float] = upper ? [0, 0.0072, 0.0132, 0.018, 0.0215]
                                       : [0, 0.0057, 0.0113, 0.0165, 0.0208]
            for sign: Float in [-1, 1] {
                for i in 0..<4 {
                    let middle = (spans[i] + spans[i+1]) * 0.5
                    let half = (spans[i+1] - spans[i]) * 0.499
                    patch.grid(columns: 9, rows: 7, band: 2) { u, v in
                        let t = 2*u-1, h = upper ? v : 1-v
                        let round = t*t*t*t
                        let sideSlope = 0.00014 * sign * (i == 1 ? 1 : -1)
                        // Taper the tilt to zero at each tooth's two borders.
                        // Moving an entire row can cross the next crown.
                        let tilt = h*sideSlope*(1-t*t)
                        let x = middle*sign + half*t*(0.978 + 0.022*sin(.pi*h)) + tilt
                        let start: Float = upper ? -0.00085 : -0.0012
                        let edge: Float = i == 2 ? 0.0017*t*t : 0.00081*round + 0.00028*t*t
                        let crown = edge + [Float(0),0.00078,0.00043,0.00168][i] + sign * 0.00012
                        let y = start + side * (0.010*h + crown + t*sideSlope)
                        let arc: Float = upper ? -0.002 : -0.006
                        let z = arc - 34*x*x - 0.00079*round - 0.0014*pow(2*h-1, 2)
                            - 0.00064*t*t + 0.00018*sign*t
                        return [x,y,z]
                    }
                }
            }
        case .tongue:
            patch.grid(columns: 38, rows: 23, band: 3) { u, v in
                let x = 2*u-1, t = 2*v-1
                let groove = 0.001 * exp(-24*x*x)
                let y = -0.0043 + 0.009*t - 0.0022*x*x - groove
                let z = -0.0115 - 0.012*x*x - 0.011*t*t - 0.0007*exp(-20*x*x)
                return [0.018*x*sqrt(1-0.43*t*t),y,z]
            }
        default: return nil
        }
        guard let submesh = SceneMesh.Submesh(indexRange: 0..<patch.indices.count, material: material.handle)
        else { return nil }
        return SceneMesh(vertices: patch.vertices, indices: patch.indices, materials: [material],
                         submeshes: [submesh], trianglePolicy: .fineDetail)
    }
}

private struct OralPatch {
    let center: SIMD3<Float>
    let scale: Float
    var vertices = [SceneMesh.Vertex]()
    var indices = [UInt16]()

    mutating func grid(columns: Int, rows: Int, band: Int,
                       point: (Float, Float) -> SIMD3<Float>) {
        let start = vertices.count, stride = columns+1
        for j in 0...rows {
            for i in 0...columns {
                let u = Float(i)/Float(columns), v = Float(j)/Float(rows)
                let x = point(min(1, u+0.01),v) - point(max(0, u-0.01),v)
                let y = point(u,min(1,v+0.01)) - point(u,max(0,v-0.01))
                let normal = simd_normalize(simd_cross(x,y))
                let uv = SIMD2<Float>(u, (Float(band)+0.08+0.84*v)/4)
                vertices.append(.init(position: center + point(u,v)*scale, normal: normal, uv: uv))
                if j > 0 && i > 0 {
                    let b = UInt16(start + j*stride + i)
                    let a = b - UInt16(stride)
                    indices += [a-1,a,b, a-1,b,b-1]
                }
            }
        }
    }
}
