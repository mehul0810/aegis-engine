import simd

/// Immutable bounded static geometry with a mesh-local material table.
/// Positions and authored asset data are validated before render resources allocate.
public struct SceneMesh: Equatable, Sendable {
    /// Stable within one mesh; multiple submeshes may reuse the same handle.
    public struct MaterialHandle: RawRepresentable, Hashable, Sendable {
        public let rawValue: UInt16
        public init(rawValue: UInt16) { self.rawValue = rawValue }
    }

    public struct Vertex: Equatable, Sendable {
        public let position: SIMD3<Float>
        public let normal: SIMD3<Float>
        public let uv: SIMD2<Float>
        /// Optional unit tangent XYZ and handedness W (−1 or +1), required by any assigned normal map.
        public let tangent: SIMD4<Float>?

        public init(position: SIMD3<Float>, normal: SIMD3<Float>, uv: SIMD2<Float> = .zero,
                    tangent: SIMD4<Float>? = nil) {
            self.position = position
            self.normal = normal
            self.uv = uv
            self.tangent = tangent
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

    /// Single-mip, tightly packed linear RGBA8 material data, not sRGB color.
    public struct LinearTexture: Equatable, Sendable {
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
    public struct MetallicRoughness: Equatable, Sendable {
        public let metallic: Float
        public let roughness: Float

        public init?(metallic: Float, roughness: Float) {
            guard (0...1).contains(metallic), (0...1).contains(roughness) else { return nil }
            self.metallic = metallic
            self.roughness = roughness
        }
    }

    /// Reusable material data owned by this mesh's bounded table.
    public struct Material: Equatable, Sendable {
        public let handle: MaterialHandle
        public let linearColor: SIMD3<Float>
        public let baseColor: BaseColor?
        public let metallicRoughness: MetallicRoughness?
        public let metallicRoughnessMap: LinearTexture?
        public let normalMap: LinearTexture?

        public init?(handle: MaterialHandle, linearColor: SIMD3<Float>, baseColor: BaseColor? = nil,
                     metallicRoughness: MetallicRoughness? = nil,
                     metallicRoughnessMap: LinearTexture? = nil, normalMap: LinearTexture? = nil) {
            guard SceneMesh.every(linearColor, in: 0...1),
                  (metallicRoughnessMap == nil && normalMap == nil) || metallicRoughness != nil,
                  normalMap.map({ image in stride(from: 2, to: image.rgba.count, by: 4)
                      .allSatisfy { image.rgba[$0] >= 128 } }) ?? true else { return nil }
            self.handle = handle
            self.linearColor = linearColor
            self.baseColor = baseColor
            self.metallicRoughness = metallicRoughness
            self.metallicRoughnessMap = metallicRoughnessMap
            self.normalMap = normalMap
        }
    }

 