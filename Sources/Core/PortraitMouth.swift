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
                // Return both sides behind the teeth to close the view at
                // oblique angles. The jaw hinge has a fixed lever arm, so
                // keep clearance for its sweep even on a narrow arch.
                patch.grid(columns: 32, rows: 5, band: 0) { u, v in
                    let angle = (u-0.5) * Float.pi
                    let y = -0.036 + 0.054*v
                    let retreat = min(1, max(0, (-y-0.002)/0.032))
                    let front = -0.019 - 0.011*retreat
                    return [0.0246*sin(angle), y, front - (0.035 + 0.006/scale)*cos(angle)]
                }
            }
            patch.grid(columns: 28, rows: 4, band: 1) { u, v in
                let x = 2*u - 1
                let z: Float = upper ? -0.0042 : -0.0086
                let y = side * (0.0042 + 0.009*(upper ? v : 1-v))
                return [0.021*x, y, z - 0.014*x*x - 0.005*y*y*1000]
            }
            // Front incisors have a broad, flatter biting edge. Reduce
            // the lateral crowns and form an off-centre canine cusp. Vary
            // the two halves without ever leaving each crown's interval.
            let spans: [Float] = upper ? [0, 0.0079, 0.0139, 0.0183, 0.0215]
                                       : [0, 0.0054, 0.0108, 0.0162, 0.0208]
            for sign: Float in [-1, 1] {
                for i in 0..<4 {
                    let middle = (spans[i] + spans[i+1]) * 0.5
                    let half = (spans[i+1] - spans[i]) * 0.499
                    let width = half * (0.997 - 0.003 * sign)
                    let rise: Float = upper ? [0,0.00086,0.00036,0.00121][i]
                                            : [0,0.00014,0.00031,0.00094][i]
                    let tilt: Float = [0.00012,-0.00018,0.00008,-0.00011][i]
                    patch.grid(columns: 11, rows: 6, band: 2) { u, v in
                        let arcU = 2*u-1, h = upper ? v : 1-v
                        let t = sin(arcU * (Float.pi * 0.5))
                        let distal = t*sign
                        let bevel = t*t*t*t
                        let neck = max(0, (h-0.47)/0.53)
                        let radius = width * (0.991 - 0.16*neck*neck - 0.033*pow(1-h,6))
                        let x = middle*sign + radius*t + (1-t*t)*tilt*h
                        let relief: Float
                        if i == 2 {
                            let cusp = distal + 0.15
                            relief = 0.0016*(sqrt(cusp*cusp+0.06)-0.24)
                        } else {
                            let round: Float = i == 0 ? 0.00039 : 0.00078
                            relief = bevel*round*(1+0.36*distal) + 0.00013*t*t
                        }
                        let start: Float = upper ? -0.00085 : -0.0012
                        let crown = rise + relief*(1-h) + tilt*sign + t*tilt
                        let y = start + side * (0.010*h + crown)
                        let arc: Float = upper ? -0.002 : -0.006
                        let roll = 2*h-1
                        // Roll the edges around the sides of the crown.
                        // A flat strip leaves a dark gap in side views.
                        let shoulder = arcU*arcU*arcU*arcU
                        let z = arc - 34*x*x - 0.00162*shoulder - 0.00118*roll*roll
                            - 0.00044*t*t + 0.00018*distal + tilt*0.6
                        return [x,y,z]
                    }
                }
            }
        case .tongue:
            // A continuous tongue dorsum with a rounded tip. The rear
            // rolls into the shaded cavity rather than ending on a plane
            // that slices through the visible surface as the jaw opens.
            patch.grid(columns: 38, rows: 23, band: 3) { u, v in
                let x = 2*u-1, t = 2*v-1
                let groove = 0.00078 * exp(-29*x*x) * (1-0.72*t*t)
                let y = -0.0048 + 0.0091*t - 0.0031*x*x - groove
                let depth = 0.0126 + 0.013*x*x + 0.013*t*t + 0.002*t
                return [0.018*x*sqrt(1-0.43*t*t),y,-depth-groove]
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
                // Normalizing in Float can round an axial component above
                // one. Keep the mesh's strict unit-component contract.
                let normal = SIMD3<Float>(simd_normalize(SIMD3<Double>(simd_cross(x,y))))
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
