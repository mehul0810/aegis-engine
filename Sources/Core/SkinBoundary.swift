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
        guard (0...1).contains(strength),
              let strip = boundaryStrip(loop, lining, iterations, maximumDisplacementMetres) else { return nil }
        let width = loop.count, source = strip.source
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
        return replacing(strip, positions: result, minimumAreaFraction: 0, trianglePolicy: trianglePolicy)
    }

    /// Smooth the fabric folded back from a finished seam, keeping the rim
    /// fixed. Supply one to three interior rows as for relaxingBoundary.
    /// Displacements are parallel to a bind-space axis. With acrossFold
    /// zero, follow each row. At one, include all immediate neighbours
    /// equally. The fit shortens individual moves to avoid flattening a
    /// triangle. Each optional station weight (0...1) scales the fitted
    /// displacement on one lining point and all its UV copies. Recheck
    /// clearances and attachment under animation.
    public func smoothingFacing(at rim: [Int], lining: [[Int]], along axis: SIMD3<Float>,
                                acrossFold: Float, iterations: Int,
                                maximumDisplacementMetres: Float, stationWeights: [Int: Float] = [:],
                                trianglePolicy: SceneMesh.TrianglePolicy = .standard) -> SkinBinding? {
        let length = simd_length(SIMD3<Double>(axis))
        guard !lining.isEmpty, length.isFinite, length > 1e-6, (0...1).contains(acrossFold),
              let strip = boundaryStrip(rim, lining, iterations, maximumDisplacementMetres),
              // A fold may widen a thin face. The original needs the same admission policy.
              SceneMesh(vertices: mesh.vertices, indices: mesh.indices, materials: mesh.materials,
                        submeshes: mesh.submeshes, trianglePolicy: trianglePolicy) != nil else { return nil }
        guard stationWeights.count <= strip.source.count - rim.count else { return nil }
        var weights = [Int: Double]()
        for (vertex, factor) in stationWeights {
            guard (0...1).contains(factor), strip.nodes.indices.contains(vertex),
                  let node = strip.nodes[vertex], node >= rim.count,
                  weights.updateValue(Double(factor), forKey: node) == nil else { return nil }
        }
        let direction = SIMD3<Double>(axis) / length
        let result = mesh.smoothedFacing(strip, width: rim.count, direction: direction,
                                         spread: Double(acrossFold), passes: iterations,
                                         budget: Double(maximumDisplacementMetres), weights: weights)
        return replacing(strip, positions: result, minimumAreaFraction: 0.30, trianglePolicy: trianglePolicy)
    }

    private func boundaryStrip(_ loop: [Int], _ lining: [[Int]], _ iterations: Int,
                               _ maximumDisplacementMetres: Float) -> BoundaryStrip? {
        let width = loop.count, points = mesh.vertices
        guard (4...256).contains(width), lining.count <= 3, lining.allSatisfy({ $0.count == width }),
              (1...8).contains(iterations),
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
        return BoundaryStrip(source: source, nodes: nodes)
    }

    private func replacing(_ strip: BoundaryStrip, positions result: [SIMD3<Float>],
                           minimumAreaFraction: Double,
                           trianglePolicy: SceneMesh.TrianglePolicy) -> SkinBinding? {
        let points = mesh.vertices, nodes = strip.nodes
        var proposed = points
        for (i, node) in nodes.enumerated() {
            guard let node else { continue }
            let vertex = points[i]
            proposed[i] = .init(position: result[node], normal: vertex.normal, uv: vertex.uv, tangent: vertex.tangent)
        }
        guard mesh.preservesWinding(proposed, minimumAreaFraction: minimumAreaFraction),
              let edited = SceneMesh(vertices: proposed, indices: mesh.indices, materials: mesh.materials,
                                     submeshes: mesh.submeshes, trianglePolicy: trianglePolicy)
        else { return nil }
        return SkinBinding(skeleton: skeleton, mesh: edited, influences: influences)
    }
}

private struct BoundaryStrip {
    let source: [SIMD3<Float>]
    let nodes: [Int?]
}

private extension SceneMesh {
    /// Every move lies along the same axis. Cross products of two moves
    /// vanish, so the signed projected area is affine in all displacements.
    /// Cache its slope for each corner. One vertex update only needs its fan.
    func smoothedFacing(_ strip: BoundaryStrip, width: Int, direction: SIMD3<Double>,
                        spread: Double, passes: Int, budget: Double, weights: [Int: Double]) -> [SIMD3<Float>] {
        struct Corner {
            let face: Int
            let slope: Double
            let neighbour: Int
        }
        let points = vertices.map { SIMD3<Double>($0.position) }
        let source = strip.source.map { SIMD3<Double>($0) }
        var fans = Array(repeating: [Corner](), count: source.count)
        var area = [Double](repeating: 1, count: indices.count/3)
        for f in area.indices {
            for k in 0..<3 {
                let vertex = Int(indices[3*f+k])
                guard let i = strip.nodes[vertex], i >= width else { continue }
                let j = Int(indices[3*f+(k+1)%3]), h = Int(indices[3*f+(k+2)%3])
                let a = points[vertex], b = points[j], c = points[h]
                let n = simd_cross(b-a,c-a)
                let slope = simd_dot(n,simd_cross(direction,b-c)) / simd_length_squared(n)
                fans[i].append(Corner(face: f, slope: slope, neighbour: j))
            }
        }

        // Resolve competing area limits in mesh order, independent of ring
        // start, winding and which UV copy the caller supplied. Alternate
        // direction between passes to share the remaining room.
        var order = [Int](), seen = Set<Int>()
        for case let i? in strip.nodes where i >= width && seen.insert(i).inserted {
            order.append(i)
        }
        var offsets = [Double](repeating: 0, count: source.count)
        var steps = offsets
        for _ in 0..<passes {
            for i in order {
                let row = i - i%width
                let a = row + (i+width-1)%width, b = row + (i+1)%width
                let along = 0.5 * (simd_dot((source[a]-source[i]) + (source[b]-source[i]),direction)
                                   + (offsets[a]+offsets[b])) - offsets[i]
                // A validated closed fan visits each neighbour exactly once.
                var all = 0.0
                for corner in fans[i] {
                    let j = corner.neighbour
                    let offset = strip.nodes[j].map { offsets[$0] } ?? 0
                    all += simd_dot(points[j]-source[i],direction) + offset - offsets[i]
                }
                all /= Double(fans[i].count)
                let target = offsets[i] + 0.75 * (along + spread*(all-along))
                steps[i] = max(-budget,min(budget,target)) - offsets[i]
            }
            for i in order {
                var step = steps[i]
                for corner in fans[i] where area[corner.face] + corner.slope * step < 0.32 {
                    if corner.slope * step < 0 {
                        step = max(0,area[corner.face]-0.32) / -corner.slope
                    }
                }
                for corner in fans[i] { area[corner.face] += corner.slope * step }
                offsets[i] += step
            }
            order.reverse()
        }
        return source.indices.map { i in
            // Keep the unweighted result as the reference for painting.
            // The area check in replacing also covers the weighted mesh.
            let offset = offsets[i] * (weights[i] ?? 1)
            guard offset != 0 else { return strip.source[i] }
            return SkinBinding.boundedPosition(strip.source[i], by: direction * offset, limit: budget)
        }
    }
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
