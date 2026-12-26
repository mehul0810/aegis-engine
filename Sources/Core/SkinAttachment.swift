import simd

extension SkinBinding {
    /// Transfer the selected binding to one rigid joint across a bind-space
    /// plane. For example, keep a head's neck seam unchanged and attach the
    /// entire face above it to the same joint as the eyes and teeth. The
    /// caller supplies the plane and chooses the participating partitions.
    ///
    /// The negative half-space keeps its original weights. The next
    /// `transitionMetres` along `direction` blend smoothly. Reject a request
    /// for a fifth influence instead of discarding an authored joint.
    public func anchoring(to jointID: UInt32, from origin: SIMD3<Float>,
                          along direction: SIMD3<Float>, transitionMetres: Float) -> SkinBinding? {
        anchored(to: jointID, from: origin, along: direction, transitionMetres: transitionMetres, selection: nil)
    }

    /// Limit a rigid transition to the selected part of a shared mesh,
    /// for example the wrist between a forearm and articulated hand.
    /// Include any UV copies that need to remain coincident.
    public func anchoring(to jointID: UInt32, from origin: SIMD3<Float>,
                          along direction: SIMD3<Float>, transitionMetres: Float,
                          at vertices: Set<Int>) -> SkinBinding? {
        guard !vertices.isEmpty, vertices.count <= influences.count,
              vertices.allSatisfy(influences.indices.contains) else { return nil }
        return anchored(to: jointID, from: origin, along: direction,
                        transitionMetres: transitionMetres, selection: vertices)
    }

    private func anchored(to jointID: UInt32, from origin: SIMD3<Float>,
                          along direction: SIMD3<Float>, transitionMetres: Float,
                          selection: Set<Int>?) -> SkinBinding? {
        let length = simd_length(direction)
        guard length.isNormal, (0.001...2).contains(transitionMetres),
              origin.indices.allSatisfy({ (-1024...1024).contains(origin[$0]) }),
              let index = skeleton.joints.firstIndex(where: { $0.id == jointID }),
              let joint = UInt16(exactly: index),
              let rigid = Influences(jointIndices: [joint,0,0,0], weights: [1,0,0,0])
        else { return nil }
        let axis = direction / length
        var result = influences
        for (i, vertex) in mesh.vertices.enumerated() {
            if let selection, !selection.contains(i) { continue }
            let t = simd_dot(vertex.position - origin, axis) / transitionMetres
            if t <= 0 { continue }
            if t >= 1 {
                result[i] = rigid
                continue
            }
            let original = influences[i]
            var joints = original.jointIndices
            var weights = original.weights
            guard let lane = joints.indices.first(where: { joints[$0] == joint })
                ?? weights.indices.first(where: { weights[$0] == 0 }) else { return nil }
            let blend = t*t*(3 - 2*t)
            joints[lane] = joint
            weights *= 1 - blend
            weights[lane] += blend
            guard let row = Influences(jointIndices: joints, weights: weights) else { return nil }
            result[i] = row
        }
        return SkinBinding(skeleton: skeleton, mesh: mesh, influences: result)
    }

    /// Transfer stray joint weights inside a caller-authored selection,
    /// e.g. a jacket hem influenced by a passing wrist. Joint IDs are stable
    /// identifiers, vertex indices address this mesh (including UV copies).
    /// Other weights and vertices keep their original assignments.
    public func redirecting(_ jointIDs: Set<UInt32>, to destination: UInt32,
                            at vertices: Set<Int>) -> SkinBinding? {
        guard !vertices.isEmpty, vertices.count <= influences.count,
              !jointIDs.isEmpty, jointIDs.count < skeleton.joints.count,
              !jointIDs.contains(destination),
              let index = skeleton.joints.firstIndex(where: { $0.id == destination }),
              let target = UInt16(exactly: index) else { return nil }
        let sources = Set(skeleton.joints.indices.filter { jointIDs.contains(skeleton.joints[$0].id) })
        guard sources.count == jointIDs.count else { return nil }
        var result = influences
        for i in vertices {
            guard result.indices.contains(i) else { return nil }
            let row = influences[i]
            var indices = row.jointIndices
            var weights = row.weights
            var lane: Int?
            var combined = 0.0
            var changed = false
            for k in indices.indices where weights[k] > 0 {
                if sources.contains(Int(indices[k])) {
                    indices[k] = target
                    changed = true
                }
                guard indices[k] == target else { continue }
                lane = lane ?? k
                combined += Double(weights[k])
                weights[k] = 0
            }
            guard changed, let lane else { continue }
            // Normalized Float lanes may sum to just over one when coalesced.
            weights[lane] = min(1,Float(combined))
            guard let next = Influences(jointIndices: indices, weights: weights) else { return nil }
            result[i] = next
        }
        return SkinBinding(skeleton: skeleton, mesh: mesh, influences: result)
    }

    /// Reference positions in skeleton space for linear skinning, including
    /// every UV copy. This samples the supplied binding only. Apply any bind
    /// corrections first. The rigid dual-quaternion path has different math.
    public func linearPositions(for pose: Skeleton.Pose) -> [SIMD3<Double>]? {
        guard let matrices = palette(for: pose) else { return nil }
        return linearPositions(palette: matrices)
    }

    package func linearPositions(palette: [simd_float4x4]) -> [SIMD3<Double>]? {
        guard palette.count == skeleton.joints.count else { return nil }
        var result = [SIMD3<Double>]()
        result.reserveCapacity(mesh.vertices.count)
        for i in mesh.vertices.indices {
            guard let point = linearPosition(at: i, palette: palette) else { return nil }
            result.append(point)
        }
        return result
    }

    func linearPosition(at index: Int, palette: [simd_float4x4]) -> SIMD3<Double>? {
        guard mesh.vertices.indices.contains(index), palette.count == skeleton.joints.count else { return nil }
        let source = SIMD4<Float>(mesh.vertices[index].position, 1)
        let row = influences[index]
        var point = SIMD3<Double>.zero
        for lane in 0..<4 where row.weights[lane] > 0 {
            let moved = palette[Int(row.jointIndices[lane])] * source
            guard moved.x.isFinite, moved.y.isFinite, moved.z.isFinite else { return nil }
            point += SIMD3<Double>(Double(moved.x), Double(moved.y), Double(moved.z)) * Double(row.weights[lane])
        }
        return point
    }
}
