import simd

/// One static, decorative mesh. Coordinates in meters, in the scene's X/Y/Z coordinate system.
/// The public initializer enforces the renderer's bounds even when a caller bypasses the asset decoder.
public struct SceneMesh: Equatable, Sendable {
    public struct Vertex: Equatable, Sendable {
        public let position: SIMD3<Float>
        public let normal: SIMD3<Float>

        public init(position: SIMD3<Float>, normal: SIMD3<Float>) {
            self.position = position
            self.normal = normal
        }
    }

    public static let vertexLimit = 4096
    public static let indexLimit = 12_288
    public let vertices: [Vertex]
    public let indices: [UInt16]
    public let linearColor: SIMD3<Float>

    public init?(vertices: [Vertex], indices: [UInt16], linearColor: SIMD3<Float>) {
        guard (3...Self.vertexLimit).contains(vertices.count),
              (3...Self.indexLimit).contains(indices.count), indices.count.isMultiple(of: 3),
              Self.every(linearColor, in: 0...1),
              vertices.allSatisfy({ v in
                  Self.every(v.position, in: -1024...1024)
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
    }

    private static func every(_ v: SIMD3<Float>, in range: ClosedRange<Float>) -> Bool {
        range.contains(v.x) && range.contains(v.y) && range.contains(v.z)
    }
}
