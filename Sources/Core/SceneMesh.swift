import simd

/// One static, decorative mesh. Coordinates in meters, in the scene's X/Y/Z coordinate system.
/// The public initializer enforces the renderer's bounds even when a caller bypasses the asset decoder.
public struct SceneMesh: Equatable, Sendable {
    public struct Vertex: Equatable, Sendable {
        public let position: SIMD3<Float>
        public let normal: SIMD3<Float>
        public let uv: SIMD2<Float>

        public init(position: SIMD3<Float>, normal: SIMD3<Float>, uv: SIMD2<Float> = .zero) {
            self.position = position
            self.normal = normal
            self.uv = uv
        }
    }

    /// Single-mip, tightly packed sRGB RGBA8. The opaque pass ignores alpha.
    public struct BaseColor: Equatable, Sendable {
        public static let maximumDimension = 256
        public let width: Int
        public let height: Int
        public let rgba: [UInt8]

        public init?(width: Int, height: Int, rgba: [UInt8]) {
            guard (1...Self.maximumDimension).contains(width), (1...Self.maximumDimension).contains(height),
                  rgba.count == width * height * 4 else { return nil }
            self.width = width
            self.height = height
            self.rgba = rgba
        }
    }

    /// Scalar metallic–roughness inputs. Values are linear, finite and in 0...1.
    /// A non-nil material opts this mesh into the experimental direct-light BRDF.
    public struct MetallicRoughness: Equatable, Sendable {
        public let metallic: Float
        public let roughness: Float

        public init?(metallic: Float, roughness: Float) {
            guard (0...1).contains(metallic), (0...1).contains(roughness) else { return nil }
            self.metallic = metallic
            self.roughness = roughness
        }
    }

    public static let vertexLimit = 4096
    public static let indexLimit = 12_288
    public let vertices: [Vertex]
    public let indices: [UInt16]
    public let linearColor: SIMD3<Float>
    public let baseColor: BaseColor?
    public let metallicRoughness: MetallicRoughness?

    public init?(vertices: [Vertex], indices: [UInt16], linearColor: SIMD3<Float>, baseColor: BaseColor? = nil,
                 metallicRoughness: MetallicRoughness? = nil) {
        guard (3...Self.vertexLimit).contains(vertices.count),
              (3...Self.indexLimit).contains(indices.count), indices.count.isMultiple(of: 3),
              Self.every(linearColor, in: 0...1),
              vertices.allSatisfy({ v in
                  Self.every(v.position, in: -1024...1024)
                      && (0...1).contains(v.uv.x) && (0...1).contains(v.uv.y)
                      && Self.every(v.normal, in: -1...1) && (0.98...1.02).contains(simd_length_squared(v.normal))
              }), indices.allSatisfy({ Int($0) < vertices.count })
        else { return nil }
        for i in stride(from: 0, to: indices.count, by: 3) {
            let a = vertices[Int(indices[i])].position
            let b = vertices[Int(indices[i + 1])].position
            let c = vertices[Int(indices[i + 2])].position
            guard simd_length_squared(simd_cross(b - a, c - a)) > 1e-10 else { return nil }
        }
        self.vertices = vertices
        self.indices = indices
        self.linearColor = linearColor
        self.baseColor = baseColor
        self.metallicRoughness = metallicRoughness
    }

    private static func every(_ v: SIMD3<Float>, in range: ClosedRange<Float>) -> Bool {
        range.contains(v.x) && range.contains(v.y) && range.contains(v.z)
    }
}
