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
            let position = Self.boundedPosition(middle, by: SIMD3<Double>(offset), limit: Double(maximumLiftMetres))
            let normal = SIMD3<Float>(simd_normalize(SIMD3<Double>(n+m)))
            midpoints[i] = UInt16(vertices.count)
            vertices.append(.init(position: position, normal: normal, uv: (u.uv+v.uv)*0.5))
            rows.append(influences[a])
        }
        guard vertices.count > source.count else { return nil }
        return subdivided(plan, vertices: vertices, rows: rows, midpoints: midpoints,
                          trianglePolicy: trianglePolicy)
    }

    private func subdivided(_ plan: TriangleRefinement, vertices: [SceneMesh.Vertex], rows: [Influences],
                            midpoints: [UInt16?], trianglePolicy: SceneMesh.TrianglePolicy) -> Self? {
        let source = mesh.vertices
        var indices = [UInt16](), submeshes = [SceneMesh.Submesh]()
        indices.reserveCapacity(min(SceneMesh.indexLimit, mesh.indices.count + 6*(vertices.count-source.count)))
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

    static func boundedPosition(_ middle: SIMD3<Float>, by d: SIMD3<Double>, limit: Double) -> SIMD3<Float> {
        let base = SIMD3<Double>(middle)
        let exact = base + d * min(1,limit/max(simd_length(d),1e-20))
        var p = SIMD3<Float>(exact)
        // Rounding a clamped point to Float can exceed the travel cap by
        // one ULP. Round outward components back toward the stored origin.
        for i in 0..<3 {
            if p[i] > middle[i], Double(p[i]) > exact[i] { p[i] = p[i].nextDown }
            if p[i] < middle[i], Double(p[i]) < exact[i] { p[i] = p[i].nextUp }
        }
        return simd_distance(SIMD3<Double>(p),base) <= limit ? p : middle
    }
}

extension SkinBinding {
    /// Round the most curved smooth edges within 1–4 selected parts of a
    /// single neutral rig. Include both sides of every intended join.
    /// Identical edges in separate parts or UV charts split together
    /// while retaining their own material and texture coordinates.
    /// Use before authoring indexed targets. Existing vertices stay put.
    /// Reserve each edge atomically. Skip pairs that do not fit either
    /// part and return the fits in input order, or nil for invalid input,
    /// a fold, a failed mesh check or no usable edge.
    public static func refiningCurves(in patches: [(binding: Self, selected: Set<Int>)],
                                      maximumInsertionsPerPart budget: Int,
                                      maximumLiftMetres: Float, strength: Float,
                                      trianglePolicy: SceneMesh.TrianglePolicy = .standard) -> [Self]? {
        guard (1...4).contains(patches.count), (1...256).contains(budget),
              (0...0.002).contains(maximumLiftMetres), (0...1).contains(strength),
              let rig = patches.first?.binding.skeleton, rig.joints.count <= 256 else { return nil }
        var parts = [CurvePart]()
        for (skin, selected) in patches {
            let mesh = skin.mesh
            guard skin.skeleton.id == rig.id, skin.skeleton.joints == rig.joints,
                  selected.count <= mesh.vertices.count,
                  selected.allSatisfy({ mesh.vertices.indices.contains($0) }),
                  mesh.vertices.allSatisfy({ $0.tangent == nil }),
                  // A lift can enlarge a tiny parent enough that both
                  // children pass. Validate the parent under this policy too.
                  SceneMesh(vertices: mesh.vertices, indices: mesh.indices, materials: mesh.materials,
                            submeshes: mesh.submeshes, trianglePolicy: trianglePolicy) != nil,
                  let plan = TriangleRefinement(vertexCount: mesh.vertices.count, indices: mesh.indices)
            else { return nil }
            parts.append(.init(plan: plan, vertices: mesh.vertices, rows: skin.influences,
                               midpoints: Array(repeating: nil, count: plan.edges.count),
                               slots: min(budget, SceneMesh.vertexLimit - mesh.vertices.count),
                               triangles: (SceneMesh.indexLimit - mesh.indices.count) / 3))
        }
        var accepted = false
        for item in curveCandidates(parts, patches) {
            let a = item.first, b = item.second
            let samePart = a.part == b.part
            let sharedIndex = samePart && a.edge == b.edge
            // Each side needs one new triangle. A UV split also
            // needs two new vertices even within the same part.
            guard parts[a.part].slots >= (samePart && !sharedIndex ? 2 : 1), parts[b.part].slots > 0,
                  parts[a.part].triangles >= (samePart ? 2 : 1), parts[b.part].triangles > 0 else { continue }
            let u = parts[a.part].vertices[a.start], v = parts[a.part].vertices[a.end]
            let position = boundedPosition((u.position + v.position) * 0.5,
                                           by: SIMD3<Double>(item.deviation * strength), limit: Double(maximumLiftMetres))
            let sum = simd_normalize(u.normal) + simd_normalize(v.normal)
            let normal = SIMD3<Float>(simd_normalize(SIMD3<Double>(sum)))
            parts[a.part].append(a, position, normal)
            if !sharedIndex { parts[b.part].append(b, position, normal) }
            parts[a.part].triangles -= 1
            parts[b.part].triangles -= 1
            accepted = true
        }
        guard accepted else { return nil }
        var fits = [Self]()
        for (i, part) in parts.enumerated() {
            guard let fit = patches[i].binding.subdivided(part.plan, vertices: part.vertices, rows: part.rows,
                                                         midpoints: part.midpoints, trianglePolicy: trianglePolicy)
            else { return nil }
            fits.append(fit)
        }
        return fits
    }

    private struct EdgeSide {
        let part, edge, start, end: Int
        let faceNormal: SIMD3<Double>
    }

    private enum EdgeUse {
        case first(EdgeSide), pair(EdgeSide, EdgeSide), ambiguous
    }

    private struct CurvePart {
        let plan: TriangleRefinement
        var vertices: [SceneMesh.Vertex]
        var rows: [Influences]
        var midpoints: [UInt16?]
        var slots, triangles: Int

        mutating func append(_ side: EdgeSide, _ position: SIMD3<Float>, _ normal: SIMD3<Float>) {
            let uv = (vertices[side.start].uv + vertices[side.end].uv) * 0.5
            midpoints[side.edge] = UInt16(vertices.count)
            vertices.append(.init(position: position, normal: normal, uv: uv))
            rows.append(rows[side.start])
            slots -= 1
        }
    }

    private struct CurveCandidate {
        let first, second: EdgeSide
        let deviation: SIMD3<Float>
        let priority: Float
    }

    private static func curveCandidates(_ parts: [CurvePart],
        _ patches: [(binding: Self, selected: Set<Int>)]) -> [CurveCandidate] {
        // Count geometric incidence even on unselected faces. Otherwise a
        // selection could hide a third face at a nonmanifold join.
        var positions = [SIMD3<Float>: Int]()
        var uses = [SIMD2<Int>: EdgeUse]()
        for (p, part) in parts.enumerated() {
            let mesh = patches[p].binding.mesh
            let ids = mesh.vertices.map { v -> Int in
                if let existing = positions[v.position] { return existing }
                let next = positions.count
                positions[v.position] = next
                return next
            }
            for i in stride(from: 0, to: mesh.indices.count, by: 3) {
                let edges = part.plan.edgeIndices(start: i, vertexCount: mesh.vertices.count)
                func point(_ k: Int) -> SIMD3<Double> {
                    SIMD3<Double>(mesh.vertices[Int(mesh.indices[i + k])].position)
                }
                let n = simd_normalize(simd_cross(point(1) - point(0), point(2) - point(0)))
                for slot in 0..<3 {
                    let a = Int(mesh.indices[i + slot]), b = Int(mesh.indices[i + (slot + 1) % 3])
                    let key = SIMD2(min(ids[a], ids[b]), max(ids[a], ids[b]))
                    let side = EdgeSide(part: p, edge: edges[slot], start: a, end: b, faceNormal: n)
                    switch uses[key] {
                    case nil: uses[key] = .first(side)
                    case let .first(previous): uses[key] = .pair(previous, side)
                    default: uses[key] = .ambiguous
                    }
                }
            }
        }
        var candidates = [CurveCandidate]()
        for case let .pair(a, b) in uses.values {
            let left = parts[a.part], right = parts[b.part]
            let u = left.vertices[a.start], v = left.vertices[a.end]
            let r = right.vertices[b.end], s = right.vertices[b.start]
            guard patches[a.part].selected.contains(a.start), patches[a.part].selected.contains(a.end),
                  patches[b.part].selected.contains(b.start), patches[b.part].selected.contains(b.end),
                  u.position == r.position, v.position == s.position, u.normal == r.normal, v.normal == s.normal,
                  left.rows[a.start] == left.rows[a.end], left.rows[a.start] == right.rows[b.start],
                  left.rows[a.start] == right.rows[b.end], simd_dot(a.faceNormal, b.faceNormal) > 0.5 else { continue }
            let n = simd_normalize(u.normal), m = simd_normalize(v.normal)
            guard simd_dot(n, m) > 0.25 else { continue }
            // Evaluate a cubic at its midpoint. Its endpoint tangents
            // project the chord onto the two tangent planes.
            let chord = v.position - u.position
            let offset = (m * simd_dot(chord, m) - n * simd_dot(chord, n)) * 0.125
            let priority = simd_length_squared(offset)
            if priority > 0 {
                candidates.append(.init(first: a, second: b, deviation: offset, priority: priority))
            }
        }
        candidates.sort {
            if $0.priority != $1.priority { return $0.priority > $1.priority }
            if $0.first.part != $1.first.part { return $0.first.part < $1.first.part }
            return $0.first.edge < $1.first.edge
        }
        return candidates
    }
}
