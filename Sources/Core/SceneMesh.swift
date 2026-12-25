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
        public static let maximumDimension = 1_024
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
        public static let maximumDimension = 1_024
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
    /// Stable opaque material families derived from validated pack data.
    public enum MaterialVariantV1: UInt8, CaseIterable, Sendable {
        case legacy = 0
        case legacyTextured = 1
        case metallicRoughness = 2
        case metallicRoughnessTextured = 3
        case mapped = 4
    }

    public struct Material: Equatable, Sendable {
        /// Emission and coating without explicit factors use a matte dielectric.
        public var resolvedMetallicRoughness: MetallicRoughness? {
            metallicRoughness ?? (emissiveFactor == .zero && clearcoatFactor == 0
                ? nil : MetallicRoughness(metallic: 0, roughness: 1))
        }

        public var variantV1: MaterialVariantV1 {
            if metallicRoughnessMap != nil || normalMap != nil { return .mapped }
            if resolvedMetallicRoughness != nil {
                return baseColor == nil ? .metallicRoughness : .metallicRoughnessTextured
            }
            return baseColor == nil ? .legacy : .legacyTextured
        }

        public let handle: MaterialHandle
        public let linearColor: SIMD3<Float>
        public let baseColor: BaseColor?
        public let metallicRoughness: MetallicRoughness?
        public let metallicRoughnessMap: LinearTexture?
        public let normalMap: LinearTexture?
        /// Linear glTF-style surface emission; this adds radiance but does not illuminate other surfaces.
        public let emissiveFactor: SIMD3<Float>
        /// Finite scalar applied to tangent-space normal X/Y before normalization.
        public let normalScale: Float
        /// glTF KHR_materials_clearcoat layer intensity. Textured clearcoat inputs are not supported.
        public let clearcoatFactor: Float
        /// glTF KHR_materials_clearcoat layer roughness.
        public let clearcoatRoughnessFactor: Float

        public init?(handle: MaterialHandle, linearColor: SIMD3<Float>, baseColor: BaseColor? = nil,
                     metallicRoughness: MetallicRoughness? = nil,
                     metallicRoughnessMap: LinearTexture? = nil, normalMap: LinearTexture? = nil,
                     normalScale: Float = 1) {
            self.init(handle: handle, linearColor: linearColor, baseColor: baseColor,
                      metallicRoughness: metallicRoughness, metallicRoughnessMap: metallicRoughnessMap,
                      normalMap: normalMap, normalScale: normalScale, emissiveFactor: .zero,
                      clearcoatFactor: 0, clearcoatRoughnessFactor: 0)
        }

        public init?(handle: MaterialHandle, linearColor: SIMD3<Float>, baseColor: BaseColor? = nil,
                     metallicRoughness: MetallicRoughness? = nil,
                     metallicRoughnessMap: LinearTexture? = nil, normalMap: LinearTexture? = nil,
                     normalScale: Float = 1, clearcoatFactor: Float,
                     clearcoatRoughnessFactor: Float) {
            self.init(handle: handle, linearColor: linearColor, baseColor: baseColor,
                      metallicRoughness: metallicRoughness, metallicRoughnessMap: metallicRoughnessMap,
                      normalMap: normalMap, normalScale: normalScale, emissiveFactor: .zero,
                      clearcoatFactor: clearcoatFactor, clearcoatRoughnessFactor: clearcoatRoughnessFactor)
        }

        public init?(handle: MaterialHandle, linearColor: SIMD3<Float>, baseColor: BaseColor? = nil,
                     metallicRoughness: MetallicRoughness? = nil,
                     metallicRoughnessMap: LinearTexture? = nil, normalMap: LinearTexture? = nil,
                     normalScale: Float = 1, emissiveFactor: SIMD3<Float>) {
            self.init(handle: handle, linearColor: linearColor, baseColor: baseColor,
                      metallicRoughness: metallicRoughness, metallicRoughnessMap: metallicRoughnessMap,
                      normalMap: normalMap, normalScale: normalScale, emissiveFactor: emissiveFactor,
                      clearcoatFactor: 0, clearcoatRoughnessFactor: 0)
        }

        public init?(handle: MaterialHandle, linearColor: SIMD3<Float>, baseColor: BaseColor? = nil,
                     metallicRoughness: MetallicRoughness? = nil,
                     metallicRoughnessMap: LinearTexture? = nil, normalMap: LinearTexture? = nil,
                     normalScale: Float = 1, emissiveFactor: SIMD3<Float>,
                     clearcoatFactor: Float, clearcoatRoughnessFactor: Float) {
            guard SceneMesh.every(linearColor, in: 0...1),
                  (metallicRoughnessMap == nil && normalMap == nil) || metallicRoughness != nil,
                  SceneMesh.every(emissiveFactor, in: 0...1),
                  normalScale.isFinite, normalMap != nil || normalScale == 1,
                  (0...1).contains(clearcoatFactor), (0...1).contains(clearcoatRoughnessFactor),
                  normalMap.map({ image in stride(from: 2, to: image.rgba.count, by: 4)
                      .allSatisfy { image.rgba[$0] >= 128 } }) ?? true else { return nil }
            self.handle = handle
            self.linearColor = linearColor
            self.baseColor = baseColor
            self.metallicRoughness = metallicRoughness
            self.metallicRoughnessMap = metallicRoughnessMap
            self.normalMap = normalMap
            self.emissiveFactor = emissiveFactor
            self.normalScale = normalScale
            self.clearcoatFactor = clearcoatFactor
            self.clearcoatRoughnessFactor = clearcoatRoughnessFactor
        }
    }

    /// A contiguous triangle range in the shared index buffer.
    public struct Submesh: Equatable, Sendable {
        public let indexRange: Range<Int>
        public let material: MaterialHandle

        public init?(indexRange: Range<Int>, material: MaterialHandle) {
            guard indexRange.lowerBound >= 0, indexRange.lowerBound.isMultiple(of: 3),
                  indexRange.upperBound > indexRange.lowerBound,
                  indexRange.count.isMultiple(of: 3) else { return nil }
            self.indexRange = indexRange
            self.material = material
        }
    }

    public static let vertexLimit = 4096
    public static let indexLimit = 12_288
    public static let materialLimit = 16
    public static let submeshLimit = 64

    public let vertices: [Vertex]
    public let indices: [UInt16]
    public let materials: [Material]
    public let submeshes: [Submesh]

    /// Logical bytes for this mesh's current-architecture element strides and decoded texture pixels.
    /// Excludes unused Array capacity, allocator overhead, temporary decode storage, and GPU resources.
    public var logicalByteCount: Int {
        let geometryBytes = vertices.count * MemoryLayout<Vertex>.stride
            + indices.count * MemoryLayout<UInt16>.stride
            + materials.count * MemoryLayout<Material>.stride
            + submeshes.count * MemoryLayout<Submesh>.stride
        let imageBytes = materials.reduce(0) { total, material in
            total + (material.baseColor?.rgba.count ?? 0)
                + (material.metallicRoughnessMap?.rgba.count ?? 0)
                + (material.normalMap?.rgba.count ?? 0)
        }
        return geometryBytes + imageBytes
    }

    // Source-compatible single-material accessors for existing engine and tool consumers.
    public var linearColor: SIMD3<Float> { materials[0].linearColor }
    public var baseColor: BaseColor? { materials[0].baseColor }
    public var metallicRoughness: MetallicRoughness? { materials[0].metallicRoughness }
    public var metallicRoughnessMap: LinearTexture? { materials[0].metallicRoughnessMap }
    public var normalMap: LinearTexture? { materials[0].normalMap }
    public var normalScale: Float { materials[0].normalScale }
    public var emissiveFactor: SIMD3<Float> { materials[0].emissiveFactor }
    public var clearcoatFactor: Float { materials[0].clearcoatFactor }
    public var clearcoatRoughnessFactor: Float { materials[0].clearcoatRoughnessFactor }
    public var hasNormalMap: Bool { materials.contains { $0.normalMap != nil } }
    public var hasMetallicRoughness: Bool { materials.contains { $0.metallicRoughness != nil } }
    /// True when at least one material needs the renderer's opaque metallic–roughness shading path.
    public var hasPBRShading: Bool {
        materials.contains {
            $0.metallicRoughness != nil || $0.emissiveFactor != .zero || $0.clearcoatFactor > 0
        }
    }

    /// Source-compatible initializer. It builds one material slot covering the entire index buffer.
    public init?(vertices: [Vertex], indices: [UInt16], linearColor: SIMD3<Float>, baseColor: BaseColor? = nil,
                 metallicRoughness: MetallicRoughness? = nil, metallicRoughnessMap: LinearTexture? = nil,
                 normalMap: LinearTexture? = nil, normalScale: Float = 1) {
        self.init(vertices: vertices, indices: indices, linearColor: linearColor, baseColor: baseColor,
                  metallicRoughness: metallicRoughness, metallicRoughnessMap: metallicRoughnessMap,
                  normalMap: normalMap, normalScale: normalScale, emissiveFactor: .zero,
                  clearcoatFactor: 0, clearcoatRoughnessFactor: 0)
    }

    public init?(vertices: [Vertex], indices: [UInt16], linearColor: SIMD3<Float>, baseColor: BaseColor? = nil,
                 metallicRoughness: MetallicRoughness? = nil, metallicRoughnessMap: LinearTexture? = nil,
                 normalMap: LinearTexture? = nil, normalScale: Float = 1,
                 clearcoatFactor: Float, clearcoatRoughnessFactor: Float) {
        self.init(vertices: vertices, indices: indices, linearColor: linearColor, baseColor: baseColor,
                  metallicRoughness: metallicRoughness, metallicRoughnessMap: metallicRoughnessMap,
                  normalMap: normalMap, normalScale: normalScale, emissiveFactor: .zero,
                  clearcoatFactor: clearcoatFactor, clearcoatRoughnessFactor: clearcoatRoughnessFactor)
    }

    public init?(vertices: [Vertex], indices: [UInt16], linearColor: SIMD3<Float>, baseColor: BaseColor? = nil,
                 metallicRoughness: MetallicRoughness? = nil, metallicRoughnessMap: LinearTexture? = nil,
                 normalMap: LinearTexture? = nil, normalScale: Float = 1,
                 emissiveFactor: SIMD3<Float>) {
        self.init(vertices: vertices, indices: indices, linearColor: linearColor, baseColor: baseColor,
                  metallicRoughness: metallicRoughness, metallicRoughnessMap: metallicRoughnessMap,
                  normalMap: normalMap, normalScale: normalScale, emissiveFactor: emissiveFactor,
                  clearcoatFactor: 0, clearcoatRoughnessFactor: 0)
    }

    public init?(vertices: [Vertex], indices: [UInt16], linearColor: SIMD3<Float>, baseColor: BaseColor? = nil,
                 metallicRoughness: MetallicRoughness? = nil, metallicRoughnessMap: LinearTexture? = nil,
                 normalMap: LinearTexture? = nil, normalScale: Float = 1,
                 emissiveFactor: SIMD3<Float>, clearcoatFactor: Float,
                 clearcoatRoughnessFactor: Float) {
        let handle = MaterialHandle(rawValue: 0)
        guard let material = Material(handle: handle, linearColor: linearColor, baseColor: baseColor,
                                      metallicRoughness: metallicRoughness,
                                      metallicRoughnessMap: metallicRoughnessMap, normalMap: normalMap,
                                      normalScale: normalScale, emissiveFactor: emissiveFactor,
                                      clearcoatFactor: clearcoatFactor,
                                      clearcoatRoughnessFactor: clearcoatRoughnessFactor),
              let submesh = Submesh(indexRange: 0..<indices.count, material: handle) else { return nil }
        self.init(vertices: vertices, indices: indices, materials: [material], submeshes: [submesh])
    }

    /// Validates a bounded shared geometry buffer and its complete material/submesh partition.
    public init?(vertices: [Vertex], indices: [UInt16], materials: [Material], submeshes: [Submesh]) {
        self.init(vertices: vertices, indices: indices, materials: materials,
                  submeshes: submeshes, trianglePolicy: .standard)
    }

    /// The standard contract remains the default. Articulated human face,
    /// eye, lash and hand geometry can opt in when the importer recognizes
    /// its validated fine-detail asset contract.
    public enum TrianglePolicy: Sendable {
        case standard
        case fineDetail
    }

    public init?(vertices: [Vertex], indices: [UInt16], materials: [Material], submeshes: [Submesh],
                 trianglePolicy: TrianglePolicy) {
        guard (3...Self.vertexLimit).contains(vertices.count),
              (3...Self.indexLimit).contains(indices.count), indices.count.isMultiple(of: 3),
              (1...Self.materialLimit).contains(materials.count),
              (1...Self.submeshLimit).contains(submeshes.count),
              indices.allSatisfy({ Int($0) < vertices.count }) else { return nil }

        var byHandle: [MaterialHandle: Material] = [:]
        for material in materials {
            guard byHandle[material.handle] == nil else { return nil }
            byHandle[material.handle] = material
        }
        let needsTangents = materials.contains { $0.normalMap != nil }
        guard vertices.allSatisfy({ vertex in
            Self.every(vertex.position, in: -1024...1024)
                && (0...1).contains(vertex.uv.x) && (0...1).contains(vertex.uv.y)
                && Self.every(vertex.normal, in: -1...1)
                && (0.98...1.02).contains(simd_length_squared(vertex.normal))
                && (vertex.tangent.map { tangent in
                    let direction = SIMD3<Float>(tangent.x, tangent.y, tangent.z)
                    return Self.every(direction, in: -1...1)
                        && (0.98...1.02).contains(simd_length_squared(direction))
                        && abs(simd_dot(direction, vertex.normal)) <= 0.02
                        && (tangent.w == -1 || tangent.w == 1)
                } ?? !needsTangents)
        }) else { return nil }

        var nextIndex = 0
        var usedHandles = Set<MaterialHandle>()
        for submesh in submeshes {
            guard submesh.indexRange.lowerBound == nextIndex, submesh.indexRange.upperBound <= indices.count,
                  let material = byHandle[submesh.material] else { return nil }
            let range = submesh.indexRange
            for i in stride(from: range.lowerBound, to: range.upperBound, by: 3) {
                let ia = Int(indices[i]), ib = Int(indices[i + 1]), ic = Int(indices[i + 2])
                if material.normalMap != nil {
                    let handedness = vertices[ia].tangent!.w
                    guard vertices[ib].tangent!.w == handedness, vertices[ic].tangent!.w == handedness else {
                        return nil
                    }
                }
                let a = vertices[ia].position, b = vertices[ib].position, c = vertices[ic].position
                switch trianglePolicy {
                case .standard:
                    guard simd_length_squared(simd_cross(b - a, c - a)) > 1e-10 else { return nil }
                case .fineDetail:
                    // Scale the quality limit to the longest edge. Use Double
                    // for the area/edge ratio, retaining explicit physical
                    // and numerical floors, index and coordinate bounds.
                    let u = SIMD3<Double>(b) - SIMD3<Double>(a)
                    let v = SIMD3<Double>(c) - SIMD3<Double>(a)
                    let w = SIMD3<Double>(c) - SIMD3<Double>(b)
                    let edge2 = max(simd_length_squared(u), max(simd_length_squared(v), simd_length_squared(w)))
                    let area2 = simd_length_squared(simd_cross(u, v))
                    guard edge2.isFinite, edge2 >= 1e-10, area2.isFinite,
                          area2 > edge2 * edge2 * 1e-12 else { return nil }
                }
            }
            usedHandles.insert(submesh.material)
            nextIndex = range.upperBound
        }
        guard nextIndex == indices.count, usedHandles.count == materials.count else { return nil }
        self.vertices = vertices
        self.indices = indices
        self.materials = materials
        self.submeshes = submeshes
    }

    private static func every(_ v: SIMD3<Float>, in range: ClosedRange<Float>) -> Bool {
        range.contains(v.x) && range.contains(v.y) && range.contains(v.z)
    }
}
