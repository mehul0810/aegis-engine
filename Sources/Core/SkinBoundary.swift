import simd

extension SkinBinding {
    /// Relax a closed sleeve, collar or hem at fit time. Supply one index
    /// per position in cyclic order without repeating the first. For folded
    /// cloth, include up to three adjacent interior loops, from the edge
    /// inward. Each loop must have the same number of stations.
    /// Each pair forms an unbroken triangulated strip. The mesh may
    /// change tessellation on the far side of the final row.
    ///
    /// Coincident UV copies on this part move together. Keep the authored
    /// shading frames, UVs and weights. Stitch adjacent parts to the result.
    /// The displacement limit covers the entire operation.
    public func relaxingBoundary(_ loop: [Int], lining: [[Int]] = [],
                                 iterations: Int, strength: Float,
                                 maximumDisplacementMetres: Float,
                                 trianglePolicy: SceneMesh.TrianglePolicy = .standard) -> SkinBinding? {
        let width = loop.count, points = mesh.vertices
        guard (4...256).contains(width), lining.count <= 3, lining.allSatisfy({ $0.count == width }),
              (1...8).contains(iterations), (0...1).contains(strength),
              (0...0.025).contains(maximumDisplacementMetres) else { return nil }
        let selection = loop + lining.flatMap { $0 }
        guard selection.allSatisfy(points.indices.contains) else { return nil }

        // A near neighbour can belong to a different layer. Differently
        // weighted copies would split on the very next animated frame.
        var station = [SIMD3<Float>: Int]()
        let source = selection.map { points[$0].position }
        for (i, position) in source.enumerated() {
            guard station.updateValue(i, forKey: position) == nil else { return nil }
        }
        let nodes = points.map { station[$0.position] }
        for (i, node) in nodes.enumerated() {
            guard let node else { continue }
            let a = influences[i], b = influences[selection[node]]
            guard a.weights == b.weights, a.weights.indices.allSatisfy({
                a.weights[$0] == 0 || a.jointIndices[$0] == b.jointIndices[$0]
            }) else { return nil }
        }
        guard mesh.hasBoundary(nodes: nodes, width: width, source: source, station: station) else { return nil }

        var result = source
        for _ in 0..<iterations {
            // Simultaneous updates avoid bias from the start point or direction.
            result = result.indices.map { i in
                let row = i - i%width
                let a = result[row + (i+width-1)%width]
                let b = result[row + (i+1)%width]
                return result[i] + ((a-result[i]) + (b-result[i])) * 0.25
            }
        }
        for i in result.indices {
            result[i] = source[i] + (result[i]-source[i])*strength
            guard simd_distance(result[i],source[i]) <= maximumDisplacementMetres else { return nil }
        }
        var proposed = points
        for (i, node) in nodes.enumerated() {
            guard let node else { continue }
            let vertex = points[i]
            proposed[i] = .init(position: result[node], normal: vertex.normal, uv: vertex.uv, tangent: vertex.tangent)
        }
        guard mesh.preservesWinding(proposed),
              let edited = SceneMesh(vertices: proposed, indices: mesh.indices, materials: mesh.materials,
                                     submeshes: mesh.submeshes, trianglePolicy: trianglePolicy)
        else { return nil }
        return SkinBinding(skeleton: skeleton, mesh: edited, influences: influences)
    }
}

private extension SceneMesh {
    /// At a vertex, each oriented triangle links two neighbours. After
    /// welding UV copies this must form one open fan at the rim or one
    /// complete fan on a lining. Checking just the ring edges misses holes
    /// in the strip and components touching at a single vertex.
    func hasBoundary(nodes: [Int?], width: Int, source: [SIMD3<Float>],
                     station: [SIMD3<Float>: Int]) -> Bool {
        var fans = Array(repeating: [SIMD3<Float>: SIMD3<Float>](), count: source.count)
        for i in stride(from: 0, to: indices.count, by: 3) {
            for corner in 0..<3 {
                guard let node = nodes[Int(indices[i+corner])] else { continue }
                let a = vertices[Int(indices[i+(corner+1)%3])].position
                let b = vertices[Int(indices[i+(corner+2)%3])].position
                guard fans[node].updateValue(b, forKey: a) == nil else { return false }
            }
        }
        for i in source.indices {
            let row = i/width
            let a = source[row*width + (i+width-1)%width]
            let b = source[row*width + (i+1)%width]
            var fan = fans[i]
            // Inside a strip all intermediate neighbours lie on the adjacent
            // row. Beyond the last strip the mesh can have a different
            // density, including a triangle joining three rim vertices.
            func consume(from start: SIMD3<Float>, to end: SIMD3<Float>, through band: Int) -> Bool {
                let outside = band == source.count/width
                guard var p = fan.removeValue(forKey: start), outside || p != end else { return false }
                while p != end {
                    let neighbour = station[p].map { $0/width }
                    guard outside ? (neighbour == nil || neighbour == row) : neighbour == band,
                          let successor = fan.removeValue(forKey: p) else { return false }
                    p = successor
                }
                return true
            }
            if row == 0 {
                let (start, end) = fan[a] == nil ? (b,a) : (a,b)
                guard fan[end] == nil, consume(from: start, to: end, through: 1) else { return false }
            } else {
                guard let first = fan[a] else { return false }
                let direction = station[first].map({ $0/width }) == row-1 ? -1 : 1
                guard consume(from: a, to: b, through: row+direction),
                      consume(from: b, to: a, through: row-direction) else { return false }
            }
            guard fan.isEmpty else { return false }
        }
        return true
    }
}
