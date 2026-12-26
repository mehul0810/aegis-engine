import simd

extension SkinBinding {
    /// Split selected interior edges once in the neutral mesh. Use this
    /// before authoring sparse deltas. Existing vertex indices stay put.
    /// Both endpoints must share weights and a smooth shading frame.
    /// Boundaries, hard edges and independent UV charts stay intact.
    /// Returns nil on an empty selection, a fold or a budget overrun.
    /// The caller may admit up to 256 additions and 2 mm of lift.
    public func refiningPatch(at selected: Set<Int>, maximumInsertions: Int,
                              maximumLiftMetres: Float, strength: Float,
                              trianglePolicy: SceneMesh.TrianglePolicy = .standard) -> Self? {
        let source = mesh.vertices
        guard (1...256).contains(maximumInsertions),
              (0...0.002).contains(maximumLiftMetres), (0...1).contains(strength),
              (2...source.count).contains(selected.count),
              selected.allSatisfy({ source.indices.contains($0) }),
              source.allSatisfy({ $0.tangent == nil }),
              let plan = TriangleRefinement(vertexCount: source.count, indices: mesh.indices)
        else { return nil }
        let limit = min(maximumInsertions, SceneMesh.vertexLimit - source.count,
                        (SceneMesh.indexLimit - mesh.indices.count)/6)
        guard limit > 0 else { return nil }
        let eligible = refinableEdges(plan)
        var vertices = source, rows = influences
        var midpoints = [UInt16?](repeating: nil, count: plan.edges.count)
        for (i, edge) in plan.edges.enumerated() where eligible[i] {
            let a = Int(edge.first), b = Int(edge.second)
            guard selected.contains(a), selected.contains(b), influences[a] == influences[b] else { continue }
            let u = source[a], v = source[b]
            let n = simd_normalize(u.normal), m = simd_normalize(v.normal)
            guard simd_dot(n,m) > 0.25 else { continue }
            guard vertices.count - source.count < limit else { return nil }

            // Project the midpoint onto both tangent planes and interpolate
            // toward their average. Limit lift on very long source edges.
            let middle = (u.position + v.position) * 0.5
            let d = v.position - u.position
            let offset = (m*simd_dot(d,m) - n*simd_dot(d,n)) * (0.25*strength)
            let position = lifted(middle, by: offset, limit: Double(maximumLiftMetres))
            let normal = SIMD3<Float>(simd_normalize(SIMD3<Double>(n+m)))
            midpoints[i] = UInt16(vertices.count)
            vertices.append(.init(position: position, normal: normal, uv: (u.uv+v.uv)*0.5))
            rows.append(influences[a])
        }
        guard vertices.count > source.count else { return nil }
        var indices = [UInt16](), submeshes = [SceneMesh.Submesh]()
        indices.reserveCapacity(mesh.indices.count + 6*(vertices.count-source.count))
        for submesh in mesh.submeshes {
            let start = indices.count
            for i in stride(from: submesh.indexRange.lowerBound, to: submesh.indexRange.upperBound, by: 3) {
                let a = mesh.indices[i], b = mesh.indices[i+1], c = mesh.indices[i+2]
                let e = plan.edgeIndices(start: i, vertexCount: source.count)
                let first = indices.count
                switch (midpoints[e.x], midpoints[e.y], midpoints[e.z]) {
                case let (ab?,bc?,ca?): indices += [a,ab,ca, ab,b,bc, ca,bc,c, ab,bc,ca]
                case let (ab?,bc?,nil): indices += [ab,b,bc, a,ab,bc, a,bc,c]
                case let (nil,bc?,ca?): indices += [bc,c,ca, b,bc,ca, b,ca,a]
                case let (ab?,nil,ca?): indices += [ca,a,ab, c,ca,ab, c,ab,b]
                case let (ab?,nil,nil): indices += [a,ab,c, ab,b,c]
                case let (nil,bc?,nil): indices += [b,bc,a, bc,c,a]
                case let (nil,nil,ca?): indices += [c,ca,b, ca,a,b]
                case (nil,nil,nil):
                    indices += [a,b,c]
                    continue
                }
                func area(_ x: UInt16, _ y: UInt16, _ z: UInt16) -> SIMD3<Double> {
                    let p = SIMD3<Double>(vertices[Int(x)].position)
                    return simd_cross(SIMD3<Double>(vertices[Int(y)].position)-p,
                                      SIMD3<Double>(vertices[Int(z)].position)-p)
                }
                let parent = area(a,b,c)
                for j in stride(from: first,to: indices.count,by: 3) {
                    guard simd_dot(parent,area(indices[j],indices[j+1],indices[j+2])) > 0 else { return nil }
                }
            }
            guard let range = SceneMesh.Submesh(indexRange: start..<indices.count, material: submesh.material)
            else { return nil }
            submeshes.append(range)
        }
        guard let result = SceneMesh(vertices: vertices, indices: indices, materials: mesh.materials,
                                     submeshes: submeshes, trianglePolicy: trianglePolicy)
        else { return nil }
        return Self(skeleton: skeleton, mesh: result, influences: rows)
    }

    private func refinableEdges(_ plan: TriangleRefinement) -> [Bool] {
        var eligible = plan.edges.map(\.smooth)
        // Another chart may attach to the exact same pair of positions
        // through different indices. Keep both copies straight.
        var first = [SIMD3<Float>:Int]()
        let positions = mesh.vertices.map { v -> Int in
            if let index = first[v.position] { return index }
            let index = first.count
            first[v.position] = index
            return index
        }
        var seen = [SIMD2<Int>:Int]()
        for (i, edge) in plan.edges.enumerated() {
            let a = positions[Int(edge.first)], b = positions[Int(edge.second)]
            let key = SIMD2(min(a,b),max(a,b))
            if let other = seen.updateValue(i,forKey: key) {
                eligible[i] = false
                eligible[other] = false
            }
        }
        // Smooth endpoint normals can conceal an actual geometric crease.
        var normals = [SIMD3<Double>?](repeating: nil,count: eligible.count)
        for i in stride(from: 0,to: mesh.indices.count,by: 3) {
            let edges = plan.edgeIndices(start: i,vertexCount: mesh.vertices.count)
            func p(_ slot: Int) -> SIMD3<Double> {
                SIMD3<Double>(mesh.vertices[Int(mesh.indices[slot])].position)
            }
            let normal = simd_normalize(simd_cross(p(i+1)-p(i),p(i+2)-p(i)))
            for k in 0..<3 where eligible[edges[k]] {
                let e = edges[k]
                if let previous = normals[e] {
                    eligible[e] = simd_dot(previous,normal) > 0.5
                } else {
                    normals[e] = normal
                }
            }
        }
        return eligible
    }

    private func lifted(_ middle: SIMD3<Float>, by offset: SIMD3<Float>, limit: Double) -> SIMD3<Float> {
        let base = SIMD3<Double>(middle), d = SIMD3<Double>(offset)
        let exact = base + d * min(1,limit/max(simd_length(d),1e-20))
        var p = SIMD3<Float>(exact)
        // Rounding a clamped point to Float can exceed the lift cap by
        // one ULP. Round outward components back toward the stored midpoint.
        for i in 0..<3 {
            if p[i] > middle[i], Double(p[i]) > exact[i] { p[i] = p[i].nextDown }
            if p[i] < middle[i], Double(p[i]) < exact[i] { p[i] = p[i].nextUp }
        }
        return simd_distance(SIMD3<Double>(p),base) <= limit ? p : middle
    }
}
