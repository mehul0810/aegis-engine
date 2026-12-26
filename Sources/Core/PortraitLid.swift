import simd

extension PortraitAnatomy {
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
        let steps = medialFoldHeight > 0 ? 60 : 48, rows = 8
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
        return .init(position: center+offset, normal: normal, uv: uv)
    }
}
