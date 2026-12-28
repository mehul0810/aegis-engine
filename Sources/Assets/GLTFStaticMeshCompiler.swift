import CoreFoundation
import CoreGraphics
import Foundation
import AegisCore
import ImageIO
import simd

/// Bounded offline importer for a small, static glTF 2.0 subset.
/// It emits a legacy-compatible V6 mesh unless nonzero emission requires V7.
public enum GLTFStaticMeshCompilerError: Error, Equatable {
    case tooLarge
    case malformed
    case unsupported
    case invalidGeometry
}

private struct LinearMaterialImageCacheKey: Hashable {
    let imageIndex: Int
}

public enum GLTFStaticMeshCompiler {
    public static let maximumInputBytes = 24 * 1024 * 1024
    public static let maximumBufferBytes = 16 * 1024 * 1024
    public static let maximumDecodedBaseColorBytes = 4 * 1024 * 1024
    public static let maximumDecodedMaterialDataBytes = 8 * 1024 * 1024
    /// Higher budget constants for AAA production static glTF/GLB assets (256 MiB input, 4K textures).
    public static let productionMaximumInputBytes = 256 * 1024 * 1024
    public static let productionMaximumBufferBytes = 192 * 1024 * 1024
    public static let productionMaximumDecodedTextureBytes = 64 * 1024 * 1024
    /// Source-compatible alias for the base-color budget; linear textures have a separate budget.
    @available(*, deprecated, message: "Use maximumDecodedBaseColorBytes and maximumDecodedMaterialDataBytes.")
    public static let maximumDecodedTextureBytes = maximumDecodedBaseColorBytes

    private struct BufferView {
        let offset: Int
        let length: Int
        let stride: Int?
        let target: Int?
    }

    private struct Accessor {
        let view: Int
        let offset: Int
        let componentType: Int
        let count: Int
        let type: String
        let normalized: Bool
        let positionBounds: (minimum: [Float], maximum: [Float])?
    }

    private struct Material: Equatable {
        let color: SIMD3<Float>
        let metallic: Float
        let roughness: Float
        let baseColor: SceneMesh.BaseColor?
        let metallicRoughnessMap: SceneMesh.LinearTexture?
        let normalMap: SceneMesh.LinearTexture?
        let normalScale: Float
        let emissiveFactor: SIMD3<Float>
        let clearcoatFactor: Float
        let clearcoatRoughnessFactor: Float
    }

    private struct EmbeddedImage {
        let data: Data
        let mimeType: String
    }

    private struct ImageTable {
        let images: [EmbeddedImage]
        let bufferViews: [Int]
    }

    /// Compile a self-contained JSON glTF containing one identity node and static triangle primitives.
    /// Buffers and supported images must be embedded. Opaque base-color images and linear
    /// metallic-roughness and tangent-space normal maps, bounded emissive factors, and scalar
    /// KHR_materials_clearcoat inputs are supported; mapped clearcoat, other extensions,
    /// emissive textures, animation and transforms are rejected. The result is deterministic
    /// JSON, using V8 only when nonzero clearcoat needs the added fields, and is re-decoded before return.
    public static func compile(_ source: Data) throws -> Data {
        try encodeJSON(compileMesh(source, isGLB: false))
    }

    /// Compile the same bounded static subset from a GLB 2.0 container with one JSON chunk and one
    /// BIN chunk. The BIN chunk is not decompressed and may contain at most three
    /// zero padding bytes after the declared glTF buffer length.
    public static func compileGLB(_ source: Data) throws -> Data {
        try encodeJSON(compileMesh(source, isGLB: true))
    }

    /// Compile the supported glTF subset directly into the bounded binary runtime container.
    public static func compileBinary(_ source: Data) throws -> Data {
        try StaticMeshBinaryPack.encode(compileMesh(source, isGLB: false))
    }

    /// Compile the supported GLB subset directly into the bounded binary runtime container.
    public static func compileGLBBinary(_ source: Data) throws -> Data {
        try StaticMeshBinaryPack.encode(compileMesh(source, isGLB: true))
    }

    /// Optional offline level. The ordinary compiler never drops geometry.
    package static func compilePlanarLOD(_ source: Data, isGLB: Bool, binaryOutput: Bool) throws -> Data {
        let mesh = try StaticMeshPlanarLOD.reduce(compileMesh(source, isGLB: isGLB))
        return try binaryOutput ? StaticMeshBinaryPack.encode(mesh) : encodeJSON(mesh)
    }

    /// Data slices can retain a nonzero collection start index. Parser offsets are byte offsets
    /// relative to the input, so copy only after enforcing the file budget and reset indices to zero.
    private static func normalizedInput(_ source: Data) throws -> Data {
        guard source.count <= maximumInputBytes else { throw GLTFStaticMeshCompilerError.tooLarge }
        guard !source.isEmpty else { throw GLTFStaticMeshCompilerError.malformed }
        return source.withUnsafeBytes { bytes in
            guard let baseAddress = bytes.baseAddress else { return Data() }
            return Data(bytes: baseAddress, count: bytes.count)
        }
    }

    /// Single-material, embedded RGBA8 PNG cutout. Never accepted by opaque pack readers.
    public static func compileMask(_ source: Data) throws -> Data {
        let (mesh, alpha) = try importMesh(normalizedInput(source), binaryChunk: nil,
                                            requiresBinaryChunk: false, maskOnly: true)
        guard case let .mask(cutoff, factor) = alpha else { throw GLTFStaticMeshCompilerError.unsupported }
        return try StaticMaskPack.encode(mesh, cutoff: cutoff, factor: factor)
    }

    private static func compileMesh(_ source: Data, isGLB: Bool) throws -> SceneMesh {
        let input = try normalizedInput(source)
        if isGLB {
            let chunks = try readGLB(input)
            return try importMesh(chunks.json, binaryChunk: chunks.binary, requiresBinaryChunk: true, maskOnly: false).0
        }
        return try importMesh(input, binaryChunk: nil, requiresBinaryChunk: false, maskOnly: false).0
    }

    private static func importMesh(_ source: Data, binaryChunk: Data?, requiresBinaryChunk: Bool,
                                   maskOnly: Bool) throws -> (SceneMesh, StaticMaterialAlphaV1) {
        guard source.count <= maximumInputBytes else { throw GLTFStaticMeshCompilerError.tooLarge }
        guard !source.isEmpty else { throw GLTFStaticMeshCompilerError.malformed }
        do {
            try AssetJSONShape.validate(source)
        } catch AssetJSONShapeError.tooManyTokens {
            throw GLTFStaticMeshCompilerError.tooLarge
        } catch {
            throw GLTFStaticMeshCompilerError.malformed
        }
        let root: [String: Any]
        do {
            guard let object = try JSONSerialization.jsonObject(with: source) as? [String: Any] else {
                throw GLTFStaticMeshCompilerError.malformed
            }
            root = object
        } catch let error as GLTFStaticMeshCompilerError { throw error }
        catch { throw GLTFStaticMeshCompilerError.malformed }

        _ = try object(root, allowed: ["asset", "scene", "scenes", "nodes", "meshes", "buffers", "bufferViews",
                                       "accessors", "materials", "images", "textures", "samplers",
                                       "extensionsUsed", "extensionsRequired"],
                       required: ["asset", "scene", "scenes", "nodes", "meshes", "buffers", "bufferViews",
                                  "accessors", "materials"])
        let asset = try object(root["asset"], allowed: ["version", "generator"], required: ["version"])
        guard asset["version"] as? String == "2.0" else { throw GLTFStaticMeshCompilerError.unsupported }
        if let generator = asset["generator"], !(generator is String) { throw GLTFStaticMeshCompilerError.malformed }
        func extensionNames(_ key: String) throws -> Set<String> {
            guard let value = root[key] else { return [] }
            guard let list = value as? [String], Set(list).count == list.count else {
                throw GLTFStaticMeshCompilerError.unsupported
            }
            return Set(list)
        }
        let extensionsUsed = try extensionNames("extensionsUsed")
        let extensionsRequired = try extensionNames("extensionsRequired")
        let supportedExtensions: Set<String> = ["KHR_materials_clearcoat"]
        guard extensionsUsed.isSubset(of: supportedExtensions),
              extensionsRequired.isSubset(of: extensionsUsed) else {
            throw GLTFStaticMeshCompilerError.unsupported
        }

        guard try integer(root["scene"]) == 0,
              let scenes = root["scenes"] as? [Any], scenes.count == 1,
              let nodes = root["nodes"] as? [Any], nodes.count == 1 else {
            throw GLTFStaticMeshCompilerError.unsupported
        }
        let scene = try namedObject(scenes[0], allowed: ["nodes"], required: ["nodes"])
        guard let roots = scene["nodes"] as? [Any], roots.count == 1, try integer(roots[0]) == 0 else {
            throw GLTFStaticMeshCompilerError.unsupported
        }
        let node = try namedObject(nodes[0], allowed: ["mesh"], required: ["mesh"])
        guard try integer(node["mesh"]) == 0 else { throw GLTFStaticMeshCompilerError.unsupported }

        let buffer = try readBuffer(root["buffers"], binaryChunk: binaryChunk,
                                    requiresBinaryChunk: requiresBinaryChunk)
        let views = try readViews(root["bufferViews"], bufferCount: buffer.count)
        try validateBufferGaps(views, buffer: buffer)
        let accessors = try readAccessors(root["accessors"], viewCount: views.count)
        let images = try readImages(root["images"], views: views, buffer: buffer)
        let samplers = try samplerMinFilters(root["samplers"])
        let textureSources = try readTextures(root["textures"], imageCount: images.images.count,
                                              samplerCount: samplers.count)
        let materialTable = try readMaterials(root["materials"], textureSources: textureSources,
                                              samplers: samplers, images: images.images,
                                              declaredExtensions: extensionsUsed, maskOnly: maskOnly)
        let hasClearcoat = materialTable.materials.contains {
            $0.clearcoatFactor != 0 || $0.clearcoatRoughnessFactor != 0
        }
        guard !hasClearcoat || extensionsUsed.contains("KHR_materials_clearcoat") else {
            throw GLTFStaticMeshCompilerError.unsupported
        }
        let sourceMaterials = materialTable.materials
        let canonicalTable = Self.canonicalizeMaterials(sourceMaterials)
        let materials = canonicalTable.materials
        let sourceToCanonicalMaterial = canonicalTable.sourceToCanonical
        let requiresTangents = materials.contains { $0.normalMap != nil }
        guard materialTable.usedTextures.count == textureSources.count,
              Set(textureSources.map(\.image)).count == images.images.count else {
            throw GLTFStaticMeshCompilerError.unsupported
        }
        guard let sourceMeshes = root["meshes"] as? [Any], sourceMeshes.count == 1 else {
            throw GLTFStaticMeshCompilerError.unsupported
        }
        let mesh = try namedObject(sourceMeshes[0], allowed: ["primitives"], required: ["primitives"])
        guard let primitives = mesh["primitives"] as? [Any], (1...16).contains(primitives.count) else {
            throw GLTFStaticMeshCompilerError.invalidGeometry
        }

        var outputVertices: [[Double]] = []
        outputVertices.reserveCapacity(SceneMesh.vertexLimit)
        var outputIndices: [Int] = []
        outputIndices.reserveCapacity(SceneMesh.indexLimit)
        var outputSubmeshes: [SceneMesh.Submesh] = []
        outputSubmeshes.reserveCapacity(primitives.count)
        var usedAccessors = Set<Int>()
        var usedMaterials = Set<Int>()
        var vertexTotal = 0
        var indexTotal = 0
        for rawPrimitive in primitives {
            let primitive = try object(rawPrimitive, allowed: ["attributes", "indices", "material", "mode"],
                                       required: ["attributes", "indices", "material"])
            if let mode = primitive["mode"], try integer(mode) != 4 {
                throw GLTFStaticMeshCompilerError.unsupported
            }
            let attributes = try object(primitive["attributes"],
                                        allowed: ["POSITION", "NORMAL", "TEXCOORD_0", "TANGENT"],
                                        required: ["POSITION", "NORMAL"])
            let positionIndex = try accessorIndex(attributes["POSITION"], count: accessors.count)
            let normalIndex = try accessorIndex(attributes["NORMAL"], count: accessors.count)
            let uvIndex = try attributes["TEXCOORD_0"].map { try accessorIndex($0, count: accessors.count) }
            let tangentIndex = try attributes["TANGENT"].map { try accessorIndex($0, count: accessors.count) }
            let indexAccessorNumber = try accessorIndex(primitive["indices"], count: accessors.count)
            let positionAccessor = accessors[positionIndex]
            let normalAccessor = accessors[normalIndex]
            let indexAccessor = accessors[indexAccessorNumber]
            let sourceMaterialIndex = try accessorIndex(primitive["material"], count: sourceMaterials.count)
            usedMaterials.insert(sourceMaterialIndex)
            let materialIndex = sourceToCanonicalMaterial[sourceMaterialIndex]
            let material = materials[materialIndex]
            guard (material.baseColor == nil && material.metallicRoughnessMap == nil && material.normalMap == nil)
                    || uvIndex != nil else {
                throw GLTFStaticMeshCompilerError.unsupported
            }
            guard (material.normalMap == nil || tangentIndex != nil),
                  (tangentIndex == nil || requiresTangents) else {
                throw GLTFStaticMeshCompilerError.unsupported
            }
            guard normalAccessor.positionBounds == nil, indexAccessor.positionBounds == nil,
                  uvIndex.map({ accessors[$0].positionBounds == nil }) ?? true,
                  tangentIndex.map({ accessors[$0].positionBounds == nil }) ?? true else {
                throw GLTFStaticMeshCompilerError.unsupported
            }
            guard (3...SceneMesh.vertexLimit).contains(positionAccessor.count),
                  normalAccessor.count == positionAccessor.count,
                  uvIndex.map({ accessors[$0].count == positionAccessor.count }) ?? true,
                  tangentIndex.map({ accessors[$0].count == positionAccessor.count }) ?? true,
                  (3...SceneMesh.indexLimit).contains(indexAccessor.count), indexAccessor.count.isMultiple(of: 3)
            else { throw GLTFStaticMeshCompilerError.invalidGeometry }
            let vertexBase = vertexTotal
            let indexStart = indexTotal
            let nextVertexTotal = vertexTotal.addingReportingOverflow(positionAccessor.count)
            let nextIndexTotal = indexTotal.addingReportingOverflow(indexAccessor.count)
            guard !nextVertexTotal.overflow, nextVertexTotal.partialValue <= SceneMesh.vertexLimit,
                  !nextIndexTotal.overflow, nextIndexTotal.partialValue <= SceneMesh.indexLimit else {
                throw GLTFStaticMeshCompilerError.invalidGeometry
            }
            vertexTotal = nextVertexTotal.partialValue
            indexTotal = nextIndexTotal.partialValue
            usedAccessors.insert(positionIndex)
            usedAccessors.insert(normalIndex)
            let positions = try readVectors(positionAccessor, expectedType: "VEC3", componentType: 5126,
                                            valueRange: -1024...1024, unitNormal: false, views: views, buffer: buffer)
            if let bounds = positionAccessor.positionBounds {
                // Compare in the accessor's Float32 domain, before any coordinate conversion.
                for axis in 0..<3 {
                    var low = positions[0][axis]
                    var high = low
                    for position in positions.dropFirst() {
                        low = min(low, position[axis])
                        high = max(high, position[axis])
                    }
                    guard low == bounds.minimum[axis], high == bounds.maximum[axis] else {
                        throw GLTFStaticMeshCompilerError.invalidGeometry
                    }
                }
            }
            let normals = try readVectors(normalAccessor, expectedType: "VEC3", componentType: 5126,
                                          valueRange: -1...1, unitNormal: true, views: views, buffer: buffer)
            let uvs: [[Float]]
            if let uvIndex {
                usedAccessors.insert(uvIndex)
                uvs = try readVectors(accessors[uvIndex], expectedType: "VEC2", componentType: 5126,
                                      valueRange: 0...1, unitNormal: false, views: views, buffer: buffer)
            } else {
                uvs = Array(repeating: [0, 0], count: positions.count)
            }
            let tangents: [[Float]]?
            if let tangentIndex {
                usedAccessors.insert(tangentIndex)
                tangents = try readVectors(accessors[tangentIndex], expectedType: "VEC4", componentType: 5126,
                                           valueRange: -1...1, unitNormal: false, views: views, buffer: buffer)
            } else if requiresTangents {
                // Unmapped primitives still need a valid vertex frame because SceneMesh stores one
                // shared vertex layout. Their placeholder frame is never sampled by a mapped material.
                tangents = normals.map(Self.fallbackTangent)
            } else {
                tangents = nil
            }
            usedAccessors.insert(indexAccessorNumber)
            let indices = try readIndices(indexAccessor, views: views, buffer: buffer)
            guard indices.count >= 3, indices.count.isMultiple(of: 3),
                  indices.allSatisfy({ Int($0) < positions.count }) else {
                throw GLTFStaticMeshCompilerError.invalidGeometry
            }
            for triangle in stride(from: 0, to: indices.count, by: 3) {
                let a = positions[Int(indices[triangle])]
                let b = positions[Int(indices[triangle + 1])]
                let c = positions[Int(indices[triangle + 2])]
                let u = (b[0] - a[0], b[1] - a[1], b[2] - a[2])
                let v = (c[0] - a[0], c[1] - a[1], c[2] - a[2])
                let x = u.1 * v.2 - u.2 * v.1
                let y = u.2 * v.0 - u.0 * v.2
                let z = u.0 * v.1 - u.1 * v.0
                guard x * x + y * y + z * z > 1e-10 else { throw GLTFStaticMeshCompilerError.invalidGeometry }
            }
            var vertices: [[Double]] = []
            vertices.reserveCapacity(positions.count)
            for index in positions.indices {
                var vertex = [positions[index][0], positions[index][1], positions[index][2],
                              normals[index][0], normals[index][1], normals[index][2],
                              uvs[index][0], uvs[index][1]].map(Double.init)
                if requiresTangents {
                    guard let tangents else { throw GLTFStaticMeshCompilerError.invalidGeometry }
                    vertex.append(contentsOf: tangents[index].map(Double.init))
                }
                vertices.append(vertex)
            }
            outputVertices.append(contentsOf: vertices)
            outputIndices.append(contentsOf: indices.map { Int($0) + vertexBase })
            guard let submesh = SceneMesh.Submesh(indexRange: indexStart..<(indexStart + indices.count),
                                                  material: .init(rawValue: UInt16(materialIndex))) else {
                throw GLTFStaticMeshCompilerError.invalidGeometry
            }
            outputSubmeshes.append(submesh)
        }
        guard usedAccessors.count == accessors.count, usedMaterials.count == sourceMaterials.count else {
            throw GLTFStaticMeshCompilerError.unsupported
        }
        let accessorViews = Set(usedAccessors.map { accessors[$0].view })
        let usedViews = accessorViews.union(images.bufferViews)
        guard usedViews.count == views.count else {
            throw GLTFStaticMeshCompilerError.unsupported
        }
        let vertices = outputVertices.map { item -> SceneMesh.Vertex in
            let tangent: SIMD4<Float>? = requiresTangents
                ? [Float(item[8]), Float(item[9]), Float(item[10]), Float(item[11])] : nil
            return SceneMesh.Vertex(position: [Float(item[0]), Float(item[1]), Float(item[2])],
                                    normal: [Float(item[3]), Float(item[4]), Float(item[5])],
                                    uv: [Float(item[6]), Float(item[7])], tangent: tangent)
        }
        let outputMaterials = try materials.enumerated().map { index, material -> SceneMesh.Material in
            guard let factors = SceneMesh.MetallicRoughness(metallic: material.metallic,
                                                            roughness: material.roughness),
                  let result = SceneMesh.Material(handle: .init(rawValue: UInt16(index)),
                                                  linearColor: material.color,
                                                  baseColor: material.baseColor,
                                                  metallicRoughness: factors,
                                                  metallicRoughnessMap: material.metallicRoughnessMap,
                                                  normalMap: material.normalMap,
                                                  normalScale: material.normalScale,
                                                  emissiveFactor: material.emissiveFactor,
                                                  clearcoatFactor: material.clearcoatFactor,
                                                  clearcoatRoughnessFactor: material.clearcoatRoughnessFactor) else {
                throw GLTFStaticMeshCompilerError.invalidGeometry
            }
            return result
        }
        guard let mesh = SceneMesh(vertices: vertices, indices: outputIndices.map(UInt16.init),
                                   materials: outputMaterials, submeshes: outputSubmeshes),
              mesh.vertices.count == vertexTotal, mesh.indices.count == indexTotal,
              mesh.materials.count == materials.count, mesh.submeshes.count == primitives.count else {
            throw GLTFStaticMeshCompilerError.invalidGeometry
        }
        return (mesh, materialTable.alpha)
    }

    /// Packs equivalent cooked materials once, keeping IDs stable by source material table order.
    /// Submeshes use the returned source-to-canonical map; material data selects V6–V8 as needed.
    private static func canonicalizeMaterials(_ source: [Material]) ->
        (materials: [Material], sourceToCanonical: [Int]) {
        var materials: [Material] = []
        var sourceToCanonical: [Int] = []
        materials.reserveCapacity(source.count)
        sourceToCanonical.reserveCapacity(source.count)
        for material in source {
            if let existing = materials.firstIndex(of: material) {
                sourceToCanonical.append(existing)
            } else {
                sourceToCanonical.append(materials.count)
                materials.append(material)
            }
        }
        return (materials, sourceToCanonical)
    }

    private static func encodeJSON(_ mesh: SceneMesh) throws -> Data {
        // Bound expanded image strings before allocating per-material Base64 copies. Keep this
        // representation-specific check out of the direct binary compile path.
        var encodedTextureBytes = 0

        func includeTexture(width: Int, height: Int, byteCount: Int) throws {
            guard (1...256).contains(width), (1...256).contains(height) else {
                throw GLTFStaticMeshCompilerError.tooLarge
            }
            let roundedBytes = byteCount.addingReportingOverflow(2)
            guard !roundedBytes.overflow else { throw GLTFStaticMeshCompilerError.tooLarge }
            let encodedBytes = (roundedBytes.partialValue / 3).multipliedReportingOverflow(by: 4)
            guard !encodedBytes.overflow else { throw GLTFStaticMeshCompilerError.tooLarge }
            let total = encodedTextureBytes.addingReportingOverflow(encodedBytes.partialValue)
            guard !total.overflow, total.partialValue <= StaticMeshPack.maximumBytes else {
                throw GLTFStaticMeshCompilerError.tooLarge
            }
            encodedTextureBytes = total.partialValue
        }

        for material in mesh.materials {
            if let image = material.baseColor {
                try includeTexture(width: image.width, height: image.height, byteCount: image.rgba.count)
            }
            if let image = material.metallicRoughnessMap {
                try includeTexture(width: image.width, height: image.height, byteCount: image.rgba.count)
            }
            if let image = material.normalMap {
                try includeTexture(width: image.width, height: image.height, byteCount: image.rgba.count)
            }
        }
        let vertices: [[Double]] = mesh.vertices.map { vertex in
            var row = [vertex.position.x, vertex.position.y, vertex.position.z,
                       vertex.normal.x, vertex.normal.y, vertex.normal.z, vertex.uv.x, vertex.uv.y]
                .map(Double.init)
            if let tangent = vertex.tangent {
                row.append(contentsOf: [tangent.x, tangent.y, tangent.z, tangent.w].map(Double.init))
            }
            return row
        }
        let materials = try mesh.materials.map { material -> [String: Any] in
            guard let factors = material.metallicRoughness else {
                throw GLTFStaticMeshCompilerError.invalidGeometry
            }
            var packed: [String: Any] = [
                "id": Int(material.handle.rawValue),
                "linearColor": [Double(material.linearColor.x), Double(material.linearColor.y),
                                Double(material.linearColor.z)],
                "metallicRoughness": ["metallic": Double(factors.metallic),
                                      "roughness": Double(factors.roughness)]
            ]
            if material.normalScale != 1 {
                packed["normalScale"] = Double(material.normalScale)
            }
            if material.emissiveFactor != .zero {
                packed["emissiveFactor"] = [Double(material.emissiveFactor.x),
                                             Double(material.emissiveFactor.y),
                                             Double(material.emissiveFactor.z)]
            }
            if material.clearcoatFactor != 0 {
                packed["clearcoatFactor"] = Double(material.clearcoatFactor)
            }
            if material.clearcoatRoughnessFactor != 0 {
                packed["clearcoatRoughnessFactor"] = Double(material.clearcoatRoughnessFactor)
            }
            if let image = material.baseColor {
                packed["baseColor"] = ["width": image.width, "height": image.height,
                                       "srgbRGBA": Data(image.rgba).base64EncodedString()]
            }
            if let image = material.metallicRoughnessMap {
                packed["metallicRoughnessMap"] = ["width": image.width, "height": image.height,
                                                  "linearRGBA": Data(image.rgba).base64EncodedString()]
            }
            if let image = material.normalMap {
                packed["normalMap"] = ["width": image.width, "height": image.height,
                                       "linearRGBA": Data(image.rgba).base64EncodedString()]
            }
            return packed
        }
        let submeshes = mesh.submeshes.map { submesh in
            ["indexStart": submesh.indexRange.lowerBound, "indexCount": submesh.indexRange.count,
             "material": Int(submesh.material.rawValue)]
        }
        let hasClearcoat = mesh.materials.contains {
            $0.clearcoatFactor != 0 || $0.clearcoatRoughnessFactor != 0
        }
        let hasEmission = mesh.materials.contains { $0.emissiveFactor != .zero }
        let formatVersion = hasClearcoat ? 8 : (hasEmission ? 7 : 6)
        let data: Data
        do {
            data = try JSONSerialization.data(withJSONObject: ["version": formatVersion, "vertices": vertices,
                                                                "indices": mesh.indices.map(Int.init),
                                                                "materials": materials, "submeshes": submeshes],
                                              options: [.sortedKeys])
        } catch { throw GLTFStaticMeshCompilerError.invalidGeometry }
        guard data.count <= StaticMeshPack.maximumBytes else { throw GLTFStaticMeshCompilerError.tooLarge }
        do {
            let decoded = try StaticMeshPack.decode(data)
            guard decoded == mesh else { throw GLTFStaticMeshCompilerError.invalidGeometry }
        } catch { throw GLTFStaticMeshCompilerError.invalidGeometry }
        return data
    }

    private static func readBuffer(_ value: Any?, binaryChunk: Data?, requiresBinaryChunk: Bool) throws -> Data {
        guard let buffers = value as? [Any], buffers.count == 1 else { throw GLTFStaticMeshCompilerError.unsupported }
        let allowed = requiresBinaryChunk ? ["byteLength"] : ["uri", "byteLength"]
        let required = requiresBinaryChunk ? ["byteLength"] : ["uri", "byteLength"]
        let buffer = try object(buffers[0], allowed: Set(allowed), required: Set(required))
        let length = try integer(buffer["byteLength"])
        guard (1...maximumBufferBytes).contains(length) else {
            throw GLTFStaticMeshCompilerError.invalidGeometry
        }
        if requiresBinaryChunk {
            guard let binaryChunk, binaryChunk.count >= length else {
                throw GLTFStaticMeshCompilerError.invalidGeometry
            }
            let padding = binaryChunk.count - length
            guard (0...3).contains(padding),
                  binaryChunk[length...].allSatisfy({ $0 == 0 }) else {
                throw GLTFStaticMeshCompilerError.invalidGeometry
            }
            return Data(binaryChunk.prefix(length))
        }
        guard let uri = buffer["uri"] as? String else { throw GLTFStaticMeshCompilerError.malformed }
        let prefixes = ["data:application/octet-stream;base64,", "data:application/gltf-buffer;base64,"]
        guard let prefix = prefixes.first(where: { uri.hasPrefix($0) }) else {
            throw GLTFStaticMeshCompilerError.unsupported
        }
        let encoded = String(uri.dropFirst(prefix.count))
        guard encoded.utf8.count <= ((maximumBufferBytes + 2) / 3) * 4,
              let data = Data(base64Encoded: encoded, options: []), data.count == length else {
            throw GLTFStaticMeshCompilerError.invalidGeometry
        }
        return data
    }

    private struct GLBChunks {
        let json: Data
        let binary: Data
    }

    private static func readGLB(_ source: Data) throws -> GLBChunks {
        guard source.count <= maximumInputBytes else { throw GLTFStaticMeshCompilerError.tooLarge }
        guard source.count >= 20,
              try uint32LE(source, at: 0) == 0x4654_6C67,
              try uint32LE(source, at: 4) == 2 else { throw GLTFStaticMeshCompilerError.malformed }
        let declaredLength = try uint32LE(source, at: 8)
        guard UInt64(declaredLength) == UInt64(source.count) else { throw GLTFStaticMeshCompilerError.malformed }

        let jsonLength = Int(try uint32LE(source, at: 12))
        let jsonType = try uint32LE(source, at: 16)
        guard jsonType == 0x4E4F_534A, jsonLength > 0, jsonLength.isMultiple(of: 4) else {
            throw GLTFStaticMeshCompilerError.malformed
        }
        let jsonStart = 20
        let jsonEnd = jsonStart.addingReportingOverflow(jsonLength)
        guard !jsonEnd.overflow, jsonEnd.partialValue <= source.count else {
            throw GLTFStaticMeshCompilerError.malformed
        }
        let json = source.subdata(in: jsonStart..<jsonEnd.partialValue)
        var cursor = jsonEnd.partialValue
        guard source.count - cursor >= 8 else { throw GLTFStaticMeshCompilerError.malformed }
        let binaryLength = Int(try uint32LE(source, at: cursor))
        let binaryType = try uint32LE(source, at: cursor + 4)
        guard binaryType == 0x004E_4942,
              binaryLength.isMultiple(of: 4), binaryLength <= maximumBufferBytes + 3 else {
            throw GLTFStaticMeshCompilerError.unsupported
        }
        let binaryStart = cursor + 8
        let binaryEnd = binaryStart.addingReportingOverflow(binaryLength)
        guard !binaryEnd.overflow, binaryEnd.partialValue == source.count else {
            throw GLTFStaticMeshCompilerError.malformed
        }
        let binary = source.subdata(in: binaryStart..<binaryEnd.partialValue)
        cursor = binaryEnd.partialValue
        guard cursor == source.count else { throw GLTFStaticMeshCompilerError.malformed }
        return GLBChunks(json: json, binary: binary)
    }

    private static func uint32LE(_ data: Data, at offset: Int) throws -> UInt32 {
        guard offset >= 0, offset <= data.count - 4 else { throw GLTFStaticMeshCompilerError.malformed }
        return UInt32(data[offset]) | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16) | (UInt32(data[offset + 3]) << 24)
    }

    private static func readViews(_ value: Any?, bufferCount: Int) throws -> [BufferView] {
        guard let raw = value as? [Any], (1...128).contains(raw.count) else {
            throw GLTFStaticMeshCompilerError.invalidGeometry
        }
        return try raw.map { item in
            let view = try object(item, allowed: ["buffer", "byteOffset", "byteLength", "byteStride", "target"],
                                  required: ["buffer", "byteLength"])
            guard try integer(view["buffer"]) == 0, bufferCount > 0 else { throw GLTFStaticMeshCompilerError.unsupported }
            let offset = try optionalInteger(view["byteOffset"]) ?? 0
            let length = try integer(view["byteLength"])
            guard offset >= 0, length > 0 else { throw GLTFStaticMeshCompilerError.invalidGeometry }
            if let target = view["target"] {
                guard [34962, 34963].contains(try integer(target)) else { throw GLTFStaticMeshCompilerError.unsupported }
            }
            let stride = try optionalInteger(view["byteStride"])
            if let stride {
                guard (4...252).contains(stride), stride.isMultiple(of: 4) else {
                    throw GLTFStaticMeshCompilerError.unsupported
                }
            }
            let target = try optionalInteger(view["target"])
            let end = offset.addingReportingOverflow(length)
            guard !end.overflow, end.partialValue <= bufferCount else { throw GLTFStaticMeshCompilerError.invalidGeometry }
            return BufferView(offset: offset, length: length, stride: stride, target: target)
        }
    }

    private static func readAccessors(_ value: Any?, viewCount: Int) throws -> [Accessor] {
        guard let raw = value as? [Any], (1...128).contains(raw.count) else {
            throw GLTFStaticMeshCompilerError.invalidGeometry
        }
        return try raw.map { item in
            let accessor = try object(item, allowed: ["bufferView", "byteOffset", "componentType", "normalized", "count", "type", "min", "max"],
                                      required: ["bufferView", "componentType", "count", "type"])
            let view = try integer(accessor["bufferView"])
            let offset = try optionalInteger(accessor["byteOffset"]) ?? 0
            let componentType = try integer(accessor["componentType"])
            let count = try integer(accessor["count"])
            guard (0..<viewCount).contains(view), offset >= 0, count > 0 else {
                throw GLTFStaticMeshCompilerError.invalidGeometry
            }
            let normalized = try optionalBoolean(accessor["normalized"]) ?? false
            let type = try stringValue(accessor["type"])
            let bounds: ([Float], [Float])?
            switch (accessor["min"], accessor["max"]) {
            case (nil, nil):
                bounds = nil
            case let (minimum?, maximum?):
                bounds = (try numberVector(minimum, count: 3).map(Float.init),
                          try numberVector(maximum, count: 3).map(Float.init))
            default:
                throw GLTFStaticMeshCompilerError.invalidGeometry
            }
            return Accessor(view: view, offset: offset, componentType: componentType, count: count,
                            type: type, normalized: normalized, positionBounds: bounds)
        }
    }

    private static func readMaterials(_ value: Any?, textureSources: [Texture], samplers: [Int],
                                      images: [EmbeddedImage], declaredExtensions: Set<String>, maskOnly: Bool) throws ->
        (materials: [Material], usedTextures: Set<Int>, alpha: StaticMaterialAlphaV1) {
        guard let raw = value as? [Any], (1...16).contains(raw.count) else {
            throw GLTFStaticMeshCompilerError.invalidGeometry
        }
        guard !maskOnly || raw.count == 1 else { throw GLTFStaticMeshCompilerError.unsupported }
        var alpha = StaticMaterialAlphaV1.opaque
        var usedTextures = Set<Int>()
        var baseColorCache: [Int: SceneMesh.BaseColor] = [:]
        var materialDataCache: [LinearMaterialImageCacheKey: SceneMesh.LinearTexture] = [:]
        var decodedBaseColorBytes = 0
        var decodedMaterialDataBytes = 0
        let materials = try raw.map { item in
            guard let fields = item as? [String: Any] else { throw GLTFStaticMeshCompilerError.unsupported }
            let base = try baseColorParametersV1(fields)
            if maskOnly {
                guard case .mask = base.alpha else { throw GLTFStaticMeshCompilerError.unsupported }
                alpha = base.alpha
            } else if base.alpha != .opaque {
                throw StaticMaterialAlphaError.maskPackUnavailable
            }
            let material = try namedObject(fields, allowed: ["pbrMetallicRoughness", "normalTexture", "emissiveFactor",
                                                        "extensions", "alphaMode", "alphaCutoff"],
                                      required: ["pbrMetallicRoughness"])
            let extensions = try material["extensions"].map {
                try object($0, allowed: ["KHR_materials_clearcoat"], required: [])
            } ?? [:]
            if extensions["KHR_materials_clearcoat"] != nil,
               !declaredExtensions.contains("KHR_materials_clearcoat") {
                throw GLTFStaticMeshCompilerError.unsupported
            }
            let rawClearcoat = try extensions["KHR_materials_clearcoat"].map {
                try object($0, allowed: ["clearcoatFactor", "clearcoatRoughnessFactor"], required: [])
            } ?? [:]
            let clearcoatValue = try rawClearcoat["clearcoatFactor"].map(number) ?? 0
            let clearcoatRoughnessValue = try rawClearcoat["clearcoatRoughnessFactor"].map(number) ?? 0
            guard (0...1).contains(clearcoatValue), (0...1).contains(clearcoatRoughnessValue) else {
                throw GLTFStaticMeshCompilerError.unsupported
            }
            let rawEmission = try material["emissiveFactor"].map { try numberVector($0, count: 3) }
                ?? [0, 0, 0]
            guard rawEmission.allSatisfy({ (0...1).contains($0) }) else {
                throw GLTFStaticMeshCompilerError.unsupported
            }
            let emissiveFactor = SIMD3(Float(rawEmission[0]), Float(rawEmission[1]), Float(rawEmission[2]))
            let pbr = try object(material["pbrMetallicRoughness"],
                                 allowed: ["baseColorFactor", "metallicFactor", "roughnessFactor", "baseColorTexture",
                                           "metallicRoughnessTexture"],
                                 required: [])
            if maskOnly {
                guard pbr["baseColorTexture"] != nil, pbr["metallicRoughnessTexture"] == nil,
                      material["normalTexture"] == nil else { throw GLTFStaticMeshCompilerError.unsupported }
            }
            let metallicValue = try pbr["metallicFactor"].map(number) ?? 1
            let roughnessValue = try pbr["roughnessFactor"].map(number) ?? 1
            guard (0...1).contains(metallicValue), (0...1).contains(roughnessValue) else {
                throw GLTFStaticMeshCompilerError.unsupported
            }
            let minFilter = (pbr["metallicRoughnessTexture"] != nil || material["normalTexture"] != nil) ? 9987 : 9729
            let baseColor: SceneMesh.BaseColor?
            if let textureInfo = pbr["baseColorTexture"] {
                let info = try object(textureInfo, allowed: ["index", "texCoord"], required: ["index"])
                guard (try optionalInteger(info["texCoord"]) ?? 0) == 0 else {
                    throw GLTFStaticMeshCompilerError.unsupported
                }
                let textureIndex = try accessorIndex(info["index"], count: textureSources.count)
                let texture = textureSources[textureIndex]
                guard samplers[texture.sampler] == minFilter,
                      !materialDataCache.keys.contains(where: { $0.imageIndex == texture.image }) else {
                    throw GLTFStaticMeshCompilerError.unsupported
                }
                let imageIndex = texture.image
                usedTextures.insert(textureIndex)
                if let cached = baseColorCache[imageIndex] {
                    baseColor = cached
                } else {
                    let image = images[imageIndex]
                    let decoded = try decodeBaseColor(
                        image.data, mimeType: image.mimeType, maskOnly: maskOnly,
                        remainingDecodedBytes: Self.maximumDecodedBaseColorBytes - decodedBaseColorBytes
                    )
                    let total = decodedBaseColorBytes.addingReportingOverflow(decoded.rgba.count)
                    guard !total.overflow, total.partialValue <= Self.maximumDecodedBaseColorBytes else {
                        throw GLTFStaticMeshCompilerError.tooLarge
                    }
                    decodedBaseColorBytes = total.partialValue
                    baseColorCache[imageIndex] = decoded
                    baseColor = decoded
                }
            } else {
                baseColor = nil
            }
            let metallicRoughnessMap: SceneMesh.LinearTexture?
            if let textureInfo = pbr["metallicRoughnessTexture"] {
                let info = try object(textureInfo, allowed: ["index", "texCoord"], required: ["index"])
                guard (try optionalInteger(info["texCoord"]) ?? 0) == 0 else {
                    throw GLTFStaticMeshCompilerError.unsupported
                }
                let textureIndex = try accessorIndex(info["index"], count: textureSources.count)
                let texture = textureSources[textureIndex]
                guard samplers[texture.sampler] == minFilter, baseColorCache[texture.image] == nil else {
                    throw GLTFStaticMeshCompilerError.unsupported
                }
                let imageIndex = texture.image
                usedTextures.insert(textureIndex)
                let cacheKey = LinearMaterialImageCacheKey(imageIndex: imageIndex)
                if let cached = materialDataCache[cacheKey] {
                    metallicRoughnessMap = cached
                } else {
                    let image = images[imageIndex]
                    let decoded = try decodeLinearTexture(
                        image.data, mimeType: image.mimeType,
                        remainingDecodedBytes: Self.maximumDecodedMaterialDataBytes - decodedMaterialDataBytes
                    )
                    let total = decodedMaterialDataBytes.addingReportingOverflow(decoded.rgba.count)
                    guard !total.overflow, total.partialValue <= Self.maximumDecodedMaterialDataBytes else {
                        throw GLTFStaticMeshCompilerError.tooLarge
                    }
                    decodedMaterialDataBytes = total.partialValue
                    materialDataCache[cacheKey] = decoded
                    metallicRoughnessMap = decoded
                }
            } else {
                metallicRoughnessMap = nil
            }
            let normalMap: SceneMesh.LinearTexture?
            var normalScale: Float = 1
            if let textureInfo = material["normalTexture"] {
                let info = try object(textureInfo, allowed: ["index", "texCoord", "scale"], required: ["index"])
                let scale = try info["scale"].map(number) ?? 1
                let packedScale = Float(scale)
                guard (try optionalInteger(info["texCoord"]) ?? 0) == 0,
                      scale.isFinite, packedScale.isFinite else {
                    throw GLTFStaticMeshCompilerError.unsupported
                }
                normalScale = packedScale
                let textureIndex = try accessorIndex(info["index"], count: textureSources.count)
                let texture = textureSources[textureIndex]
                guard samplers[texture.sampler] == minFilter, baseColorCache[texture.image] == nil else {
                    throw GLTFStaticMeshCompilerError.unsupported
                }
                let imageIndex = texture.image
                usedTextures.insert(textureIndex)
                let cacheKey = LinearMaterialImageCacheKey(imageIndex: imageIndex)
                if let cached = materialDataCache[cacheKey] {
                    normalMap = cached
                } else {
                    let image = images[imageIndex]
                    let decoded = try decodeLinearTexture(
                        image.data, mimeType: image.mimeType,
                        remainingDecodedBytes: Self.maximumDecodedMaterialDataBytes - decodedMaterialDataBytes
                    )
                    let total = decodedMaterialDataBytes.addingReportingOverflow(decoded.rgba.count)
                    guard !total.overflow, total.partialValue <= Self.maximumDecodedMaterialDataBytes else {
                        throw GLTFStaticMeshCompilerError.tooLarge
                    }
                    decodedMaterialDataBytes = total.partialValue
                    materialDataCache[cacheKey] = decoded
                    normalMap = decoded
                }
            } else {
                normalMap = nil
            }
            return Material(color: base.color,
                            metallic: Float(metallicValue), roughness: Float(roughnessValue),
                            baseColor: baseColor, metallicRoughnessMap: metallicRoughnessMap,
                            normalMap: normalMap, normalScale: normalScale,
                            emissiveFactor: emissiveFactor,
                            clearcoatFactor: Float(clearcoatValue),
                            clearcoatRoughnessFactor: Float(clearcoatRoughnessValue))
        }
        return (materials, usedTextures, alpha)
    }

    static func baseColorParametersV1(_ material: [String: Any]) throws -> (color: SIMD3<Float>, alpha: StaticMaterialAlphaV1) {
        let pbr = try material["pbrMetallicRoughness"].map {
            guard let object = $0 as? [String: Any] else { throw GLTFStaticMeshCompilerError.malformed }
            return object
        }
        let values = try pbr?["baseColorFactor"].map { try numberVector($0, count: 4) } ?? [1, 1, 1, 1]
        let alpha = try StaticMaterialAlphaV1(mode: material["alphaMode"].map(stringValue),
                                              cutoff: material["alphaCutoff"].map(number), factor: values[3])
        guard values.prefix(3).allSatisfy({ (0...1).contains($0) }) else {
            throw GLTFStaticMeshCompilerError.unsupported
        }
        return ([Float(values[0]), Float(values[1]), Float(values[2])], alpha)
    }

    private struct Texture {
        let image: Int
        let sampler: Int
    }

    private static func readTextures(_ value: Any?, imageCount: Int, samplerCount: Int) throws -> [Texture] {
        guard let value else {
            guard imageCount == 0, samplerCount == 0 else { throw GLTFStaticMeshCompilerError.unsupported }
            return []
        }
        guard let raw = value as? [Any], (1...16).contains(raw.count), imageCount > 0,
              (1...16).contains(samplerCount) else { throw GLTFStaticMeshCompilerError.invalidGeometry }
        return try raw.map { item in
            let texture = try object(item, allowed: ["source", "sampler"], required: ["source", "sampler"])
            let image = try accessorIndex(texture["source"], count: imageCount)
            let samplerIndex = try accessorIndex(texture["sampler"], count: samplerCount)
            return Texture(image: image, sampler: samplerIndex)
        }
    }

    private static func samplerMinFilters(_ value: Any?) throws -> [Int] {
        guard let value else { return [] }
        guard let array = value as? [Any], array.count <= 16 else { throw GLTFStaticMeshCompilerError.invalidGeometry }
        return try array.map { item in
            let sampler = try object(item, allowed: ["magFilter", "minFilter", "wrapS", "wrapT"], required: [])
            let minFilter = try optionalInteger(sampler["minFilter"]) ?? 9729
            guard (try optionalInteger(sampler["magFilter"]) ?? 9729) == 9729,
                  minFilter == 9729 || minFilter == 9987,
                  (try optionalInteger(sampler["wrapS"]) ?? 10497) == 33071,
                  (try optionalInteger(sampler["wrapT"]) ?? 10497) == 33071 else {
                throw GLTFStaticMeshCompilerError.unsupported
            }
            return minFilter
        }
    }

    private static func readImages(_ value: Any?, views: [BufferView], buffer: Data) throws -> ImageTable {
        guard let value else { return ImageTable(images: [], bufferViews: []) }
        guard let raw = value as? [Any], (1...16).contains(raw.count) else {
            throw GLTFStaticMeshCompilerError.invalidGeometry
        }
        var encodedBytes = 0
        var images: [EmbeddedImage] = []
        var viewIndices: [Int] = []
        images.reserveCapacity(raw.count)
        viewIndices.reserveCapacity(raw.count)
        for item in raw {
            let image = try object(item, allowed: ["bufferView", "mimeType"], required: ["bufferView", "mimeType"])
            let viewIndex = try accessorIndex(image["bufferView"], count: views.count)
            let mimeType = try stringValue(image["mimeType"])
            guard mimeType == "image/png" || mimeType == "image/jpeg" else {
                throw GLTFStaticMeshCompilerError.unsupported
            }
            let view = views[viewIndex]
            guard view.target == nil, view.stride == nil else { throw GLTFStaticMeshCompilerError.unsupported }
            let end = view.offset.addingReportingOverflow(view.length)
            guard !end.overflow, end.partialValue <= buffer.count else {
                throw GLTFStaticMeshCompilerError.invalidGeometry
            }
            let total = encodedBytes.addingReportingOverflow(view.length)
            guard !total.overflow, total.partialValue <= maximumBufferBytes else {
                throw GLTFStaticMeshCompilerError.tooLarge
            }
            encodedBytes = total.partialValue
            let data = buffer.subdata(in: view.offset..<end.partialValue)
            images.append(EmbeddedImage(data: data, mimeType: mimeType))
            viewIndices.append(viewIndex)
        }
        return ImageTable(images: images, bufferViews: viewIndices)
    }

    private static func decodeBaseColor(_ data: Data, mimeType: String, maskOnly: Bool,
                                        remainingDecodedBytes: Int) throws -> SceneMesh.BaseColor {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options),
              let type = CGImageSourceGetType(source) as String? else {
            throw GLTFStaticMeshCompilerError.invalidGeometry
        }
        let expectedType = mimeType == "image/png" ? "public.png" : "public.jpeg"
        guard type == expectedType,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
              let rawWidth = properties[kCGImagePropertyPixelWidth] as? NSNumber,
              let rawHeight = properties[kCGImagePropertyPixelHeight] as? NSNumber else {
            throw GLTFStaticMeshCompilerError.invalidGeometry
        }
        let width = rawWidth.intValue, height = rawHeight.intValue
        guard (1...SceneMesh.BaseColor.maximumDimension).contains(width),
              (1...SceneMesh.BaseColor.maximumDimension).contains(height) else {
            throw GLTFStaticMeshCompilerError.invalidGeometry
        }
        let pixels = width.multipliedReportingOverflow(by: height)
        let bytes = pixels.partialValue.multipliedReportingOverflow(by: 4)
        guard !pixels.overflow, !bytes.overflow, bytes.partialValue <= remainingDecodedBytes else {
            throw GLTFStaticMeshCompilerError.tooLarge
        }
        guard let cgImage = CGImageSourceCreateImageAtIndex(source, 0, options),
              cgImage.width == width, cgImage.height == height,
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else {
            throw GLTFStaticMeshCompilerError.invalidGeometry
        }
        if maskOnly {
            // glTF base color is sRGB regardless of embedded profiles. Read the
            // original channels, never draw them into a premultiplied context.
            guard mimeType == "image/png", data.count >= 26, data[24] == 8, data[25] == 6,
                  CGImageSourceGetCount(source) == 1, cgImage.colorSpace?.model == .rgb,
                  cgImage.alphaInfo == .last || cgImage.alphaInfo == .first,
                  let pixels = linearRGBA8Pixels(from: cgImage, width: width, height: height),
                  let base = SceneMesh.BaseColor(width: width, height: height, rgba: pixels) else {
                throw GLTFStaticMeshCompilerError.unsupported
            }
            return base
        }
        var rgba = [UInt8](repeating: 0, count: bytes.partialValue)
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
            .union(.byteOrder32Big)
        let drawn = rgba.withUnsafeMutableBytes { storage -> Bool in
            guard let context = CGContext(data: storage.baseAddress, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: colorSpace, bitmapInfo: bitmapInfo.rawValue) else { return false }
            context.interpolationQuality = .none
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { throw GLTFStaticMeshCompilerError.invalidGeometry }
        // This opaque pipeline intentionally does not accept alpha blending or masks.
        guard stride(from: 3, to: rgba.count, by: 4).allSatisfy({ rgba[$0] == 255 }),
              let result = SceneMesh.BaseColor(width: width, height: height, rgba: rgba) else {
            throw GLTFStaticMeshCompilerError.unsupported
        }
        return result
    }

    private static func decodeLinearTexture(_ data: Data, mimeType: String,
                                            remainingDecodedBytes: Int) throws -> SceneMesh.LinearTexture {
        guard mimeType == "image/png", data.count >= 26, data[24] == 8,
              data[25] == 2 || data[25] == 6 else {
            throw GLTFStaticMeshCompilerError.unsupported
        }
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options),
              let type = CGImageSourceGetType(source) as String? else {
            throw GLTFStaticMeshCompilerError.invalidGeometry
        }
        let expectedType = mimeType == "image/png" ? "public.png" : "public.jpeg"
        guard type == expectedType, CGImageSourceGetCount(source) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
              let rawWidth = properties[kCGImagePropertyPixelWidth] as? NSNumber,
              let rawHeight = properties[kCGImagePropertyPixelHeight] as? NSNumber else {
            throw GLTFStaticMeshCompilerError.invalidGeometry
        }
        let width = rawWidth.intValue, height = rawHeight.intValue
        guard (1...SceneMesh.LinearTexture.maximumDimension).contains(width),
              (1...SceneMesh.LinearTexture.maximumDimension).contains(height) else {
            throw GLTFStaticMeshCompilerError.invalidGeometry
        }
        let pixels = width.multipliedReportingOverflow(by: height)
        let byteCount = pixels.partialValue.multipliedReportingOverflow(by: 4)
        guard !pixels.overflow, !byteCount.overflow, byteCount.partialValue <= remainingDecodedBytes else {
            throw GLTFStaticMeshCompilerError.tooLarge
        }
        guard let cgImage = CGImageSourceCreateImageAtIndex(source, 0, options),
              cgImage.width == width, cgImage.height == height, !cgImage.isMask,
              cgImage.bitsPerComponent == 8,
              let sourceColorSpace = cgImage.colorSpace,
              sourceColorSpace.model == .rgb, sourceColorSpace.numberOfComponents == 3,
              let rgba = linearRGBA8Pixels(from: cgImage, width: width, height: height) else {
            throw GLTFStaticMeshCompilerError.unsupported
        }
        // Read bounded decoded samples directly. Drawing through a Core Graphics context
        // can premultiply alpha or apply a color transform, both of which alter data channels.
        guard stride(from: 3, to: rgba.count, by: 4).allSatisfy({ rgba[$0] == 255 }) else {
            throw GLTFStaticMeshCompilerError.unsupported
        }
        guard let result = SceneMesh.LinearTexture(width: width, height: height, rgba: rgba) else {
            throw GLTFStaticMeshCompilerError.invalidGeometry
        }
        return result
    }

    private static func linearRGBA8Pixels(from image: CGImage, width: Int, height: Int) -> [UInt8]? {
        guard let providerData = image.dataProvider?.data as Data? else { return nil }
        let bytesPerPixel = image.bitsPerPixel / 8
        guard image.bitsPerComponent == 8, bytesPerPixel == 3 || bytesPerPixel == 4 else { return nil }
        let minimumRowBytes = width.multipliedReportingOverflow(by: bytesPerPixel)
        let providerByteCount = image.bytesPerRow.multipliedReportingOverflow(by: height)
        guard !minimumRowBytes.overflow, image.bytesPerRow >= minimumRowBytes.partialValue,
              !providerByteCount.overflow, providerData.count >= providerByteCount.partialValue else { return nil }

        let alphaInfo = image.alphaInfo
        if bytesPerPixel == 3, alphaInfo != .none { return nil }
        if bytesPerPixel == 4, image.bitmapInfo.contains(.byteOrder32Little) { return nil }

        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            let sourceRow = y * image.bytesPerRow
            for x in 0..<width {
                let source = sourceRow + x * bytesPerPixel
                let destination = (y * width + x) * 4
                let redOffset: Int
                let alphaOffset: Int?
                switch alphaInfo {
                case .none, .noneSkipLast:
                    redOffset = 0
                    alphaOffset = nil
                case .noneSkipFirst:
                    redOffset = 1
                    alphaOffset = nil
                case .last:
                    redOffset = 0
                    alphaOffset = 3
                case .first:
                    redOffset = 1
                    alphaOffset = 0
                case .premultipliedLast:
                    redOffset = 0
                    alphaOffset = 3
                case .premultipliedFirst:
                    redOffset = 1
                    alphaOffset = 0
                default:
                    return nil
                }
                guard redOffset + 2 < bytesPerPixel else { return nil }
                let alpha = alphaOffset.map { providerData[source + $0] } ?? 255
                if alphaInfo == .premultipliedFirst || alphaInfo == .premultipliedLast {
                    // Unpremultiplying 8-bit channels loses information for partial alpha.
                    // Opaque premultiplied samples are byte-identical and safe to copy.
                    guard alpha == 255 else { return nil }
                }
                rgba[destination] = providerData[source + redOffset]
                rgba[destination + 1] = providerData[source + redOffset + 1]
                rgba[destination + 2] = providerData[source + redOffset + 2]
                rgba[destination + 3] = alpha
            }
        }
        return rgba
    }

    private static func readVectors(_ accessor: Accessor, expectedType: String, componentType: Int,
                                    valueRange: ClosedRange<Float>, unitNormal: Bool,
                                    views: [BufferView], buffer: Data) throws -> [[Float]] {
        guard accessor.componentType == componentType, accessor.type == expectedType, !accessor.normalized,
              accessor.count <= SceneMesh.vertexLimit else {
            throw GLTFStaticMeshCompilerError.unsupported
        }
        let componentCount: Int
        switch expectedType {
        case "VEC2": componentCount = 2
        case "VEC3": componentCount = 3
        case "VEC4": componentCount = 4
        default: throw GLTFStaticMeshCompilerError.unsupported
        }
        let elementBytes = componentCount * MemoryLayout<UInt32>.size
        let start = try layout(accessor, elementBytes: elementBytes, componentBytes: 4, views: views,
                               vertexAttribute: true)
        let view = views[accessor.view]
        guard view.target == nil || view.target == 34962 else { throw GLTFStaticMeshCompilerError.unsupported }
        let stride = view.stride ?? elementBytes
        var vectors: [[Float]] = []
        vectors.reserveCapacity(accessor.count)
        for index in 0..<accessor.count {
            let step = index.multipliedReportingOverflow(by: stride)
            guard !step.overflow else { throw GLTFStaticMeshCompilerError.invalidGeometry }
            let offset = start.addingReportingOverflow(step.partialValue)
            guard !offset.overflow else { throw GLTFStaticMeshCompilerError.invalidGeometry }
            var vector: [Float] = []
            vector.reserveCapacity(componentCount)
            for component in 0..<componentCount {
                let byteOffset = offset.partialValue + component * 4
                let bits = UInt32(buffer[byteOffset]) | (UInt32(buffer[byteOffset + 1]) << 8)
                    | (UInt32(buffer[byteOffset + 2]) << 16) | (UInt32(buffer[byteOffset + 3]) << 24)
                let value = Float(bitPattern: bits)
                guard value.isFinite, valueRange.contains(value) else {
                    throw GLTFStaticMeshCompilerError.invalidGeometry
                }
                vector.append(value)
            }
            if unitNormal {
                let lengthSquared = vector[0] * vector[0] + vector[1] * vector[1] + vector[2] * vector[2]
                guard (0.98...1.02).contains(lengthSquared) else {
                    throw GLTFStaticMeshCompilerError.invalidGeometry
                }
            }
            vectors.append(vector)
        }
        return vectors
    }

    private static func fallbackTangent(_ normal: [Float]) -> [Float] {
        let direction = SIMD3<Float>(normal[0], normal[1], normal[2])
        let axis: SIMD3<Float> = abs(direction.x) < 0.9 ? [1, 0, 0] : [0, 1, 0]
        let tangent = simd_normalize(simd_cross(direction, axis))
        return [tangent.x, tangent.y, tangent.z, 1]
    }

    private static func readIndices(_ accessor: Accessor, views: [BufferView], buffer: Data) throws -> [UInt16] {
        guard accessor.type == "SCALAR", !accessor.normalized,
              [5121, 5123, 5125].contains(accessor.componentType),
              accessor.count <= SceneMesh.indexLimit else {
            throw GLTFStaticMeshCompilerError.unsupported
        }
        let componentBytes = accessor.componentType == 5121 ? 1 : (accessor.componentType == 5123 ? 2 : 4)
        let start = try layout(accessor, elementBytes: componentBytes, componentBytes: componentBytes,
                               views: views, vertexAttribute: false)
        let view = views[accessor.view]
        guard view.stride == nil, view.target == nil || view.target == 34963 else {
            throw GLTFStaticMeshCompilerError.unsupported
        }
        var result: [UInt16] = []
        result.reserveCapacity(accessor.count)
        for index in 0..<accessor.count {
            let byteOffset = start + index * componentBytes
            let value: UInt32
            switch componentBytes {
            case 1: value = UInt32(buffer[byteOffset])
            case 2: value = UInt32(buffer[byteOffset]) | (UInt32(buffer[byteOffset + 1]) << 8)
            default:
                value = UInt32(buffer[byteOffset]) | (UInt32(buffer[byteOffset + 1]) << 8)
                    | (UInt32(buffer[byteOffset + 2]) << 16) | (UInt32(buffer[byteOffset + 3]) << 24)
            }
            guard value <= UInt32(UInt16.max) else { throw GLTFStaticMeshCompilerError.invalidGeometry }
            result.append(UInt16(value))
        }
        return result
    }

    private static func layout(_ accessor: Accessor, elementBytes: Int, componentBytes: Int,
                               views: [BufferView], vertexAttribute: Bool) throws -> Int {
        let view = views[accessor.view]
        let startInView = accessor.offset.addingReportingOverflow(0)
        guard !startInView.overflow, accessor.offset % componentBytes == 0 else {
            throw GLTFStaticMeshCompilerError.invalidGeometry
        }
        let stride = view.stride ?? elementBytes
        guard stride >= elementBytes, stride <= 252,
              (!vertexAttribute || view.stride == nil || stride.isMultiple(of: 4)) else {
            throw GLTFStaticMeshCompilerError.unsupported
        }
        let span = (accessor.count - 1).multipliedReportingOverflow(by: stride)
        guard !span.overflow else { throw GLTFStaticMeshCompilerError.invalidGeometry }
        let end = span.partialValue.addingReportingOverflow(elementBytes)
        guard !end.overflow else { throw GLTFStaticMeshCompilerError.invalidGeometry }
        let relativeEnd = accessor.offset.addingReportingOverflow(end.partialValue)
        guard !relativeEnd.overflow, relativeEnd.partialValue <= view.length else {
            throw GLTFStaticMeshCompilerError.invalidGeometry
        }
        let absolute = view.offset.addingReportingOverflow(accessor.offset)
        guard !absolute.overflow, absolute.partialValue % componentBytes == 0 else {
            throw GLTFStaticMeshCompilerError.invalidGeometry
        }
        let absoluteEnd = absolute.partialValue.addingReportingOverflow(end.partialValue)
        guard !absoluteEnd.overflow, absoluteEnd.partialValue <= bufferLimit(views: views) else {
            throw GLTFStaticMeshCompilerError.invalidGeometry
        }
        return absolute.partialValue
    }

    private static func bufferLimit(views: [BufferView]) -> Int {
        views.map { $0.offset + $0.length }.max() ?? 0
    }

    private static func validateBufferGaps(_ views: [BufferView], buffer: Data) throws {
        let sorted = views.sorted { $0.offset < $1.offset }
        var cursor = 0
        for view in sorted {
            if view.offset > cursor {
                for offset in cursor..<view.offset where buffer[offset] != 0 {
                    throw GLTFStaticMeshCompilerError.unsupported
                }
            }
            cursor = max(cursor, view.offset + view.length)
        }
        if cursor < buffer.count {
            for offset in cursor..<buffer.count where buffer[offset] != 0 {
                throw GLTFStaticMeshCompilerError.unsupported
            }
        }
    }

    private static func accessorIndex(_ value: Any?, count: Int) throws -> Int {
        let index = try integer(value)
        guard (0..<count).contains(index) else { throw GLTFStaticMeshCompilerError.invalidGeometry }
        return index
    }

    // Exporter labels are never identities, paths, diagnostics or pack data.
    private static func namedObject(_ value: Any?, allowed: Set<String>, required: Set<String>) throws -> [String: Any] {
        var fields = try object(value, allowed: allowed.union(["name"]), required: required)
        if let label = fields.removeValue(forKey: "name") {
            guard let text = label as? String, text.utf8.count <= 255,
                  !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
                throw GLTFStaticMeshCompilerError.malformed
            }
        }
        return fields
    }

    private static func object(_ value: Any?, allowed: Set<String>, required: Set<String>) throws -> [String: Any] {
        guard let object = value as? [String: Any], Set(object.keys).isSubset(of: allowed),
              required.isSubset(of: Set(object.keys)) else { throw GLTFStaticMeshCompilerError.unsupported }
        return object
    }

    private static func integer(_ value: Any?) throws -> Int {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
            throw GLTFStaticMeshCompilerError.malformed
        }
        let double = number.doubleValue
        guard double.isFinite, double.rounded(.towardZero) == double,
              double >= 0, double < Double(Int.max) else { throw GLTFStaticMeshCompilerError.malformed }
        return Int(double)
    }

    private static func optionalInteger(_ value: Any?) throws -> Int? {
        guard let value else { return nil }
        return try integer(value)
    }

    private static func optionalBoolean(_ value: Any?) throws -> Bool? {
        guard let value else { return nil }
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
            throw GLTFStaticMeshCompilerError.malformed
        }
        return number.boolValue
    }

    private static func stringValue(_ value: Any?) throws -> String {
        guard let value = value as? String else { throw GLTFStaticMeshCompilerError.malformed }
        return value
    }

    private static func number(_ value: Any) throws -> Double {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
            throw GLTFStaticMeshCompilerError.malformed
        }
        let double = number.doubleValue
        guard double.isFinite else { throw GLTFStaticMeshCompilerError.invalidGeometry }
        return double
    }

    private static func numberVector(_ value: Any, count: Int) throws -> [Double] {
        guard let items = value as? [Any], items.count == count else { throw GLTFStaticMeshCompilerError.malformed }
        return try items.map(number)
    }
}
