import simd

extension PortraitAnatomy {
    /// Two closed-section strips per eye. The upper lash bed uses the first
    /// half of the chart, the lower meniscus the second. Both follow the same
    /// margins as the face. The caller binds them rigidly to the head joint.
    public func lidSurface(material: SceneMesh.Material) -> SceneMesh? {
        var vertices = [SceneMesh.Vertex]()
        var indices = [UInt16]()
        let steps = 48, rows = 8
        for positive in [false,true] {
            for upper in [true,false] {
                let base = vertices.count
                for i in 0...steps {
                    for j in 0..<rows {
                        let v = Float(j)/Float(rows)*0.5 + (upper ? 0 : 0.5)
                        guard let vertex = lidVertex(positive: positive, uv: [Float(i)/Float(steps),v],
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
            }
        }
        guard let submesh = SceneMesh.Submesh(indexRange: 0..<indices.count, material: material.handle)
        else { return nil }
        return SceneMesh(vertices: vertices, indices: indices, materials: [material], submeshes: [submesh],
                         trianglePolicy: .fineDetail)
    }

    func lidVertex(positive: Bool, uv: SIMD2<Float>, pose: PortraitExpression) -> SceneMesh.Vertex? {
        guard (0...1).contains(uv.x), (0...1).contains(uv.y) else { return nil }
        let u = (uv.x*2-1) * min(0.958, 0.96*globeRadius/lidHalfWidth)
        guard let margins = lidMargins(positive: positive, across: u, pose: pose) else { return nil }
        let upper = uv.y < 0.5
        let theta = uv.y * (4 * Float.pi)
        let x = (positive ? u : -u) * lidHalfWidth
        let y = upper ? margins.x : margins.y
        let size = (upper ? Float(0.00032) : 0.00022) * (1 - 0.40 * u*u)
        let z = lidDepth(x*x+y*y, shut: pose.closure(positive: positive))
        let center = positive ? positiveEye : negativeEye
        let normal = SIMD3<Float>(0,sin(theta),cos(theta))
        let offset = SIMD3<Float>(x,y+(upper ? size : -size),z+0.00008) + size*normal
        return .init(position: center+offset, normal: normal, uv: uv)
    }
}
