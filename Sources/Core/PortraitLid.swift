import simd

extension PortraitAnatomy {
    struct TearLine: Equatable, Sendable {
        static let rows = 8
        private let points, normals: [SIMD2<Float>]

        init(height: Float, radius: Float) {
            // Lay a circular arc on a chord tilted toward the lip of the
            // lid. Its upper end stays at the seam. Close the back behind
            // the lash bed. A 1:2 slope and the return depth enclose the
            // fixed root at both limits. Half the chord is under 0.21 mm.
            let slope: Float = 0.5
            let scale = sqrt(1+slope*slope)
            let along = SIMD2<Float>(1,-slope)/scale
            let front = SIMD2<Float>(slope,1)/scale
            let half = 0.5*height*scale
            let base = sqrt(radius*radius - half*half)
            let ring: [SIMD2<Float>] = (0..<Self.rows).map { row in
                let theta = Float(row) * (2 * .pi / Float(Self.rows))
                let distance = half*sin(theta)
                let chord = along*(distance-half)
                if row > Self.rows/4 && row < 3*Self.rows/4 {
                    return chord + [0, 0.85*height*cos(theta)]
                }
                return chord - front*(sqrt(radius*radius - distance*distance) - base)
            }
            // A normal pointing at the circle centre would face inside
            // the return at each lip. Bisect the adjacent edges once at fit.
            let outward: [SIMD2<Float>] = ring.indices.map { i in
                let edge = ring[(i+1)%Self.rows] - ring[i]
                return simd_normalize(SIMD2<Float>(-edge.y,edge.x))
            }
            points = ring
            normals = ring.indices.map { i in
                simd_normalize(outward[i] + outward[(i+Self.rows-1)%Self.rows])
            }
        }

        func section(v: Float) -> (offset: SIMD2<Float>, normal: SIMD2<Float>) {
            let row = (v-0.5)*Float(Self.rows*2)
            let i = Int(row)%Self.rows, j = (i+1)%Self.rows
            let t = row - floor(row)
            return (points[i] + (points[j]-points[i])*t, normals[i] + (normals[j]-normals[i])*t)
        }

        // Blend back into the original section before the medial fold,
        // the matching end caps and full lid contact. Spread the fade
        // across at least eight intervals to avoid a normal turning away
        // from the connecting triangle at the tightest curvature.
        func weight(along: Float, closure: Float) -> Float {
            func ease(_ x: Float) -> Float {
                let t = max(0, min(1, x))
                return t*t*(3-2*t)
            }
            return ease((0.71-abs(along))/0.36) * ease((1-closure)/0.55)
        }
    }

    var lidSpan: Float { min(0.958, 0.96*globeRadius/lidHalfWidth) }
    var lashLimit: Float { lidSpan * 0.92 }

    /// Two closed-section strips per eye. The upper lash bed uses the first
    /// half of the chart, the lower meniscus the second. Both follow the same
    /// margins as the face. The caller binds them rigidly to the head joint.
    public func lidSurface(material: SceneMesh.Material) -> SceneMesh? {
        var vertices = [SceneMesh.Vertex]()
        var indices = [UInt16]()
        // Reserve additional stations in the curved inner fold. Four
        // strips with caps still fit a single 4,096-triangle part.
        let steps = medialFoldHeight > 0 ? 60 : 48, rows = TearLine.rows
        for positive in [false,true] {
            for upper in [true,false] {
                let base = vertices.count
                for i in 0...steps {
                    let u = medialFoldHeight > 0 && i < 24
                        ? Float(i)/96 : Float(i-(steps-48))/48
                    for j in 0..<rows {
                        let v = Float(j)/Float(rows)*0.5 + (upper ? 0 : 0.5)
                        guard let vertex = lidVertex(positive: positive, uv: [u,v],
                                                     pose: .neutral) else { return nil }
                        vertices.append(vertex)
                        if i > 0 {
                            let a = UInt16(base+(i-1)*rows+j)
                            let b = UInt16(base+(i-1)*rows+(j+1)%rows)
                            let c = a + UInt16(rows), d = b + UInt16(rows)
                            indices += positive ? [a,c,b, b,c,d] : [a,b,c, b,d,c]
                        }
                    }
                }
                // Close the two rings with opposite winding. Reuse their
                // existing stations so both caps follow interruptions exactly.
                for end in [false,true] {
                    let first = UInt16(base + (end ? steps*rows : 0))
                    for j in 1..<(rows-1) {
                        let b = first + UInt16(j), c = b+1
                        indices += positive != end ? [first,b,c] : [first,c,b]
                    }
                }
            }
        }
        guard let submesh = SceneMesh.Submesh(indexRange: 0..<indices.count, material: material.handle)
        else { return nil }
        return SceneMesh(vertices: vertices, indices: indices, materials: [material], submeshes: [submesh],
                         trianglePolicy: .fineDetail)
    }

    func lidVertex(positive: Bool, uv: SIMD2<Float>, pose: PortraitExpression) -> SceneMesh.Vertex? {
        guard (0...1).contains(uv.x), (0...1).contains(uv.y) else { return nil }
        let along = uv.x*2-1
        let u = along * lidSpan
        // The strip stops short of the globe's tangent. Bring the two
        // margins together outside the lash roots without moving the
        // attachment stations past the calibrated shell.
        let beyond = max(0, (abs(u)-lashLimit)/(lidSpan-lashLimit))
        let corner = min(1, beyond*beyond*(3-2*beyond))
        let aperture = u + (along-u)*corner
        guard let margins = lidMargins(positive: positive, across: aperture, pose: pose) else { return nil }
        let upper = uv.y < 0.5
        let theta = uv.y * (4 * Float.pi)
        let x = (positive ? u : -u) * lidHalfWidth
        let y = upper ? margins.x : margins.y
        let radius = (upper ? Float(0.00032) : 0.00022) * (1 - 0.40 * u*u)
        let size = radius * (1 - 0.57*corner)
        let closure = pose.closure(positive: positive)
        let z = lidDepth(x*x+y*y, shut: closure)
              + lidOffset(positive: positive,upper: upper,across: along,closure: closure)
        let center = positive ? positiveEye : negativeEye
        // Lift the inside of the lower rim while keeping the outer
        // attachment fixed. Scale the normal by the inverse stretch.
        let t = (along + 0.856)/0.144
        let mask = max(0,1-t*t)
        let rise = upper ? 0 : min(medialFoldHeight*mask*mask,0.72*(margins.x-margins.y))
        let vertical = size + 0.5*rise, forward = size + 0.28*rise
        // A reciprocal-length approximation on tiny axial vectors can
        // exceed one by an ulp. Keep the strict mesh component bounds.
        let angle = rise == 0 ? theta : atan2(sin(theta)*forward,cos(theta)*vertical)
        let normal = SIMD3<Float>(0,sin(angle),cos(angle))
        let shift = upper ? size : -size + 0.5*rise
        let offset = SIMD3<Float>(x,y+shift+vertical*sin(theta),z+0.00008+forward*cos(theta))
        if !upper, let tearLine {
            let weight = tearLine.weight(along: along, closure: closure)
            if weight > 0 {
                let line = tearLine.section(v: uv.y)
                let target = SIMD3<Float>(x, y+line.offset.x, z+0.00008+line.offset.y)
                let point = offset + (target-offset)*weight
                let direction = SIMD2<Float>(normal.y,normal.z)*(1-weight) + line.normal*weight
                let tilt = atan2(direction.x, direction.y)
                return .init(position: center+point, normal: [0,sin(tilt),cos(tilt)], uv: uv)
            }
        }
        return .init(position: center+offset, normal: normal, uv: uv)
    }
}
