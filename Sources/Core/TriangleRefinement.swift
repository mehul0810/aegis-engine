/// Deterministic one-level indexed refinement. The original vertices keep their
/// IDs. Append one interpolated vertex per edge after sampling animation.
/// Every input index range maps to the same range multiplied by four.
public struct TriangleRefinement: Equatable, Sendable {
    public struct Edge: Equatable, Sendable {
        public let first: UInt16
        public let second: UInt16
        /// Only two oppositely oriented faces may bend a shared edge.
        public let smooth: Bool
    }
    public let edges: [Edge]
    public let indices: [UInt16]

    /// Split order is AB, BC, CA. The last child is the central face.
    /// Recover its three edge slots for a selective refinement.
    func edgeIndices(start: Int, vertexCount: Int) -> SIMD3<Int> {
        let first = 4*start + 9
        return SIMD3(Int(indices[first])-vertexCount,
                     Int(indices[first+1])-vertexCount,
                     Int(indices[first+2])-vertexCount)
    }

    public init?(vertexCount: Int, indices source: [UInt16]) {
        guard (3...SceneMesh.vertexLimit).contains(vertexCount),
              (3...SceneMesh.indexLimit).contains(source.count), source.count % 3 == 0,
              source.allSatisfy({ Int($0) < vertexCount }) else { return nil }
        var lookup = [UInt32: Int]()
        var edges = [Edge]()
        var uses = [Int]()
        var indices = [UInt16]()
        indices.reserveCapacity(source.count * 4)
        func split(_ a: UInt16, _ b: UInt16) -> UInt16 {
            let key = UInt32(min(a,b)) << 16 | UInt32(max(a,b))
            if let i = lookup[key] {
                uses[i] += 1
                let edge = edges[i]
                edges[i] = Edge(first: edge.first, second: edge.second,
                                smooth: uses[i] == 2 && edge.first == b)
                return UInt16(vertexCount + i)
            }
            let i = edges.count
            lookup[key] = i
            edges.append(Edge(first: a, second: b, smooth: false))
            uses.append(1)
            return UInt16(vertexCount + i)
        }
        for i in stride(from: 0, to: source.count, by: 3) {
            let a = source[i], b = source[i+1], c = source[i+2]
            guard a != b, b != c, a != c else { return nil }
            let ab = split(a,b), bc = split(b,c), ca = split(c,a)
            indices += [a,ab,ca, ab,b,bc, ca,bc,c, ab,bc,ca]
        }
        self.edges = edges
        self.indices = indices
    }
}
