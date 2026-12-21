extension SceneMesh {
    /// Align up to 32 independently indexed poses of one authored triangle
    /// stream. The caller owns semantic triangle and corner correspondence.
    /// Preserve a split if any pose needs it, including hard normal seams.
    public static func alignedVertexFrames(_ frames: [Self]) -> [Self]? {
        guard (2...32).contains(frames.count), let first = frames.first,
              frames.allSatisfy({ $0.submeshes == first.submeshes &&
                  $0.indices.count == first.indices.count && !$0.hasNormalMap }) else { return nil }
        var indices = first.indices
        var representatives = [Int]()
        for frame in frames {
            var shared = [UInt32: UInt16]()
            representatives.removeAll(keepingCapacity: true)
            for corner in indices.indices {
                let index = frame.indices[corner]
                guard frame.vertices[Int(index)].uv == first.vertices[Int(first.indices[corner])].uv else { return nil }
                let key = UInt32(indices[corner]) << 16 | UInt32(index)
                if let previous = shared[key] {
                    indices[corner] = previous
                } else {
                    guard representatives.count < vertexLimit else { return nil }
                    let next = UInt16(representatives.count)
                    shared[key] = next
                    indices[corner] = next
                    representatives.append(corner)
                }
            }
        }
        var result = [Self]()
        for frame in frames {
            let vertices = representatives.map { frame.vertices[Int(frame.indices[$0])] }
            guard let mesh = Self(vertices: vertices, indices: indices, materials: frame.materials,
                                  submeshes: frame.submeshes) else { return nil }
            result.append(mesh)
        }
        return result
    }
}
