import simd

extension PortraitAnatomy {
    /// A bounded interior for an existing, openable lip seam. The caller
    /// supplies a straight pigment chart with four horizontal bands from
    /// low to high V (cavity, gum, enamel, tongue). No pack or rig mutation.
    /// The jaw and tongue are separate so a rounded vowel need not expose
    /// the same teeth or tongue position as a spread vowel.
    public func mouthSurface(_ region: Region, material: SceneMesh.Material) -> SceneMesh? {
        mouthSurface(region, material: material, insetMetres: 0, additionalSideInsetMetres: 0)
    }

    /// Recess the entire oral assembly behind the lip seam. The second
    /// measurement is the additional setback at one mouth half-width.
    /// Use the same fit for both arches and the tongue. Check clearance on
    /// the posed head: these inputs describe no collision geometry.
    public func mouthSurface(_ region: Region, material: SceneMesh.Material,
                             insetMetres: Float, additionalSideInsetMetres: Float) -> SceneMesh? {
        let width = mouthHalfWidth
        guard (0...0.22*width).contains(insetMetres),
              (0...0.16*width).contains(additionalSideInsetMetres) else { return nil }
        let scale = width / 0.022
        var patch = OralPatch(center: mouth - [0,0,insetMetres], scale: scale,
                              sideInset: additionalSideInsetMetres/scale)
        switch region {
        case .upperTeeth, .lowerTeeth:
            let upper = region == .upperTeeth
            let side: Float = upper ? 1 : -1
            if upper {
                // Return both sides behind the teeth to close the view at
                // oblique angles. The jaw hinge has a fixed lever arm, so
                // keep clearance for its sweep even on a narrow arch.
                patch.grid(columns: 26, rows: 4, band: 0) { u, v in
                    let angle = (u-0.5) * Float.pi
                    // Reserve vertical travel for the lifted side of an
                    // asymmetric smile, independent of the overall scale.
                    let y = -0.036 + 0.054*v + max(0,4*v-3)*0.004/scale
                    let retreat = min(1, max(0, (-y-0.002)/0.032))
                    let front = -0.019 - 0.011*retreat
                    // Corner travel includes a fixed metre offset. Allow
                    // the wall to back a smile even on a narrow arch.
                    let raised = max(0, min(1,4*v-2))
                    // Flare only the raised corners for oblique views.
                    // The setback controls must leave X and Y unchanged.
                    let half = 0.0246 + 0.006/scale + raised*(0.0045 + 0.0018/scale)
                    // Roll the leading ends back inside the cheek even
                    // without an authored setback. Preserve the rear depth.
                    let lateral = sin(angle)
                    let depth = front - (0.035 + 0.006/scale)*cos(angle)
                    return [half*lateral, y, depth - (0.0015/scale)*lateral*lateral]
                }
            }
            patch.grid(columns: 24, rows: 3, band: 1) { u, v in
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
                    let half = (spans[i+1] - spans[i]) * 0.49965
                    let rise: Float = upper ? [0,0.00086,0.00036,0.00121][i]
                                            : [0,0.00014,0.00031,0.00094][i]
                    let tilt: Float = [0.00012,-0.00018,0.00008,-0.00011][i]
                    patch.grid(columns: 11, rows: 7, band: 2) { u, v in
                        let arcU = 2*u-1, along = upper ? v : 1-v
                        // Spend the first two rows on the rolled cutting edge.
                        // Shoulders nearly touch. Only the tip and neck taper.
                        let h = along * (0.2 + 0.8*along)
                        let tip = max(0, 1-h/0.11)
                        let t = sin(arcU * (Float.pi * 0.5))
                        let distal = t*sign
                        let bevel = t*t*t*t
                        let neck = max(0, (h-0.47)/0.53)
                        let taper = (0.098 + 0.043*distal)*tip*tip
                        let radius = half * (1 - 0.16*neck*neck - taper)
                        let x = middle*sign + radius*t + (1-t*t)*tilt*h
                        let relief: Float
                        if i == 2 {
                            let cusp = distal + 0.15
                            relief = 0.0016*(sqrt(cusp*cusp+0.06)-0.24)
                        } else {
                            let round: Float = i == 0 ? 0.00058 : 0.00087
                            relief = bevel*round*(1+0.40*distal) + 0.00019*t*t
                        }
                        let start: Float = upper ? -0.00085 : -0.0012
                        let crown = rise + relief*(1-h) + tilt*sign + t*tilt
                        let y = start + side * (0.010*h + crown)
                        let arc: Float = upper ? -0.002 : -0.006
                        // Match depth at the same arch height across adjacent
                        // shoulders, even when the cutting edges are staggered.
                        let roll = (y-start)*side*200 - 0.92
                        let shoulder = arcU*arcU*arcU*arcU
                        let twist = (0.00027*distal + tilt*0.8)*(1-t*t)
                        let z = arc - 34*x*x - 0.00112*shoulder - 0.00098*roll*roll
                            - 0.00047*t*t - 0.00062*tip*tip + twist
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
        guard patch.vertices.allSatisfy({ Self.containsBindPosition($0.position) }),
              let submesh = SceneMesh.Submesh(indexRange: 0..<patch.indices.count, material: material.handle)
        else { return nil }
        return SceneMesh(vertices: patch.vertices, indices: patch.indices, materials: [material],
                         submeshes: [submesh], trianglePolicy: .fineDetail)
    }
}

private struct OralPatch {
    let center: SIMD3<Float>
    let scale, sideInset: Float
    var vertices = [SceneMesh.Vertex]()
    var indices = [UInt16]()

    mutating func grid(columns: Int, rows: Int, band: Int,
                       point sample: (Float, Float) -> SIMD3<Float>) {
        // Curve both positions and shading normals around the same arch.
        func point(_ u: Float, _ v: Float) -> SIMD3<Float> {
            var p = sample(u,v)
            let x = p.x/0.022
            p.z -= sideInset*x*x
            return p
        }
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
