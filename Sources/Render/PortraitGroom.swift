import AegisCore
import simd

/// A comb chart, independent of the pigment and opacity UVs. Prepare it
/// once on the final neutral partition. No per-frame searches or uploads.
public struct PortraitGroom: Sendable {
    /// A triangle must use one treatment. Split its vertices at transitions.
    public enum Surface: UInt8, Sendable {
        case scalp = 1, lock, ribbon
    }

    public struct Sample: Sendable {
        public let surface: Surface
        public let acrossMetres, alongMetres: Float

        /// Constant across-coordinates follow one fibre. A collapsed
        /// patch retains the diffuse bed without an invented highlight.
        public init?(surface: Surface, acrossMetres: Float, alongMetres: Float) {
            guard (-2...2).contains(acrossMetres), (-2...2).contains(alongMetres) else { return nil }
            self.surface = surface
            self.acrossMetres = acrossMetres
            self.alongMetres = alongMetres
        }
    }

    private let vertices: [SceneMesh.Vertex]
    private let indices: [UInt16]
    let samples: [Sample]
    private(set) var edges: [SIMD2<UInt16>]?

    public init?(binding: SkinBinding, samples: [Sample]) {
        let mesh = binding.mesh
        guard samples.count == mesh.vertices.count else { return nil }
        for i in stride(from: 0, to: mesh.indices.count, by: 3) {
            let surface = samples[Int(mesh.indices[i])].surface
            guard samples[Int(mesh.indices[i+1])].surface == surface,
                  samples[Int(mesh.indices[i+2])].surface == surface else { return nil }
        }
        vertices = mesh.vertices
        indices = mesh.indices
        self.samples = samples
    }

    /// Opt into smooth highlights along the edges of a fitted lock.
    /// Each line of equal across coordinates must be a chain of edges
    /// with strictly increasing along coordinates. Split at branches.
    public func followingLockEdges() -> Self? {
        guard samples.contains(where: { $0.surface == .lock }) else { return nil }
        var neighbours = samples.indices.map { SIMD2<UInt16>(repeating: UInt16($0)) }
        func join(_ a: UInt16, _ b: UInt16) -> Bool {
            let start = Int(a), end = Int(b)
            let x = samples[start].alongMetres, y = samples[end].alongMetres
            guard x != y else { return false }
            let first = x < y ? start : end, last = x < y ? end : start
            let next = Int(neighbours[first].y), prior = Int(neighbours[last].x)
            guard (next == first || next == last), (prior == last || prior == first) else { return false }
            neighbours[first].y = UInt16(last)
            neighbours[last].x = UInt16(first)
            return true
        }
        for i in stride(from: 0, to: indices.count, by: 3) {
            let a = indices[i], b = indices[i + 1], c = indices[i + 2]
            guard samples[Int(a)].surface == .lock else { continue }
            let u = samples[Int(a)].acrossMetres, v = samples[Int(b)].acrossMetres
            let w = samples[Int(c)].acrossMetres
            if u == v {
                guard u != w, join(a, b) else { return nil }
            } else if v == w {
                guard join(b, c) else { return nil }
            } else {
                guard w == u, join(c, a) else { return nil }
            }
        }
        func chord(_ i: Int) -> SIMD3<Float> {
            let pair = neighbours[i]
            return vertices[Int(pair.y)].position - vertices[Int(pair.x)].position
        }
        for i in samples.indices where samples[i].surface == .lock {
            guard simd_length_squared(chord(i)) >= 1e-10 else { return nil }
        }
        // Adjacent lines can be ordered individually but run against
        // each other. Interpolating their directions would cancel them.
        for i in stride(from: 0, to: indices.count, by: 3) where samples[Int(indices[i])].surface == .lock {
            let a = chord(Int(indices[i])), b = chord(Int(indices[i + 1])), c = chord(Int(indices[i + 2]))
            guard simd_dot(a, b) > 0, simd_dot(b, c) > 0, simd_dot(c, a) > 0 else { return nil }
        }
        var result = self
        result.edges = neighbours
        return result
    }

    func matches(_ mesh: SceneMesh) -> Bool {
        vertices == mesh.vertices && indices == mesh.indices
    }
}

extension PortraitRig {
    /// Supply every hair partition on this actor, in neutral mesh order.
    /// The optional linear RGB fraction is the light still reaching skin
    /// under dense roots. Omit it to preserve the existing hairline finish.
    public func fittingGroom(_ charts: [SceneRenderIdentifier: PortraitGroom],
                             rootTransmission: SIMD3<Float>? = nil) -> Self? {
        guard !charts.isEmpty, charts.count == regions.values.filter({ $0 == .hair }).count,
              charts.keys.allSatisfy({ regions[$0] == .hair }) else { return nil }
        if let tint = rootTransmission {
            guard hairline != nil, regions.values.contains(.face),
                  (0..<3).allSatisfy({ (0...1).contains(tint[$0]) }) else { return nil }
        }
        var fit = self
        fit.groom = charts
        fit.rootTransmission = rootTransmission
        return fit
    }
}
