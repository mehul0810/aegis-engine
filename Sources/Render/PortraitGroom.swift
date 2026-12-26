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
