import CoreFoundation
import CoreGraphics
import Foundation
import AegisCore
import ImageIO
import simd

/// Bounded offline importer for a small, static glTF 2.0 subset.
/// It emits one internal V5 multi-material mesh, not a general glTF runtime.
public enum GLTFStaticMeshCompilerError: Error, Equatable {
    case tooLarge
    case malformed
    case unsupported
    case invalidGeometry
}

public enum GLTFStaticMeshCompiler {
    public static let maximumInputBytes = 2 * 1024 * 1024
    public static let maximumBufferBytes = 1024 * 1024
    public static let maximumDecodedTextureBytes = 384 * 1024
    public static let maximumDecodedBaseColorBytes = maximumDecodedTextureBytes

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
    }

    private struct Material {
        let color: SIMD3<Float>
        let metallic: Float
        let roughness: Float
        let baseColor: Int?
        let metallicRoughnessMap: Int?
        let normalMap: Int?
    }

    private struct DecodedImage {
        let width: Int
        let height: Int
        let rgba: [UInt8]
    }

    private struct ImageTable {
        let images: [DecodedImage]
        let bufferViews: [Int]
    }

    /// Compile a self-contained JSON glTF containing one identity node and static triangle primitives.
    /// The buffer must be embedded base64. Supported textures also live in that buffer.
    /// The result is deterministic V5 JSON and is re-decoded before it is returned.
    public static func compile(_ source: Data) throws -> Data {
        try compileJSON(source, binaryChunk: nil, requiresBinaryChunk: false)
    }

    /// Compile the same bounded static subset from a GLB 2.0 container with one JSON chunk and one
    /// BIN chunk. The BIN chunk is not decompressed and may contain at most three
    /// zero padding bytes after the declared glTF buffer length.
    public static func compileGLB(_ source: Data) throws -> Data {
        let chunks = try readGLB(source)
        return try compileJSON(chunks.json, binaryChunk: chunks.binary, requiresBinaryChunk: true)
    }

    private static func compileJSON(_ source: Data, binaryChunk: Data?, requiresBinaryChunk: Bool) throws -> Data {
        guard source.count <= maximumInputBytes else { throw GLTFStaticMeshCompilerError.tooLarge }
        guard !source.isEmpty else { throw GLTFStaticMeshCompilerError.malformed }
        try JSONShape.validate(source)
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
        for key in ["extensionsUsed", "extensionsRequired"] {
            if let extensions = root[key] {
                guard let list = extensions as? [Any], list.isEmpty else { throw GLTFStaticMeshCompilerError.unsupported }
            }
        }

        guard try integer(root["scene"]) == 0,
              let scenes = root["scenes"] as? [Any], scenes.count == 1,
              let nodes = root["nodes"] as? [Any], nodes.count == 1 else {
            throw GLTFStaticMeshCompilerError.unsupported
        }
        let scene = try object(scenes[0], allowed: ["nodes"], required: ["nodes"])
        guard let roots = scene["nodes"] as? [Any], roots.count == 1, try integer(roots[0]) == 0 else {
            throw GLTFStaticMeshCompilerError.unsupported
        }
        let node = try object(nodes[0], allowed: ["mesh"], required: ["mesh"])
        guard try integer(node["mesh"]) == 0 else { throw GLTFStaticMeshCompilerError.unsupported }

        let buffer = try readBuffer(root["buffers"], binaryChunk: binaryChunk,
                                    requiresBinaryChunk: requiresBinaryChunk)
        let views = try readViews(root["bufferViews"], bufferCount: buffer.count)
        try validateBufferGaps(views, buffer: buffer)
        let accessors = try readAccessors(root["accessors"], viewCount: views.count)
        let rawImages = try imageEntries(root["images"])
        let samplers = try samplerMinFilters(root["samplers"])
        let textures = try readTextures(root["textures"], imageCount: rawImages.count, samplerCount: samplers.count)
        let materialTable = try readMaterials(root["materials"], textures: textures, samplers: samplers)
        let materials = materialTable.materials
        let hasNormalMaps = materials.contains { $0.normalMap != nil }
        let linearImages = Set(materials.compactMap(\.metallicRoughnessMap))
            .union(materials.compactMap(\.normalMap))
        guard linearImages.isDisjoint(with: materials.compactMap(\.baseColor)) else {
            throw GLTFStaticMeshCompilerError.unsupported
        }
        let images = try readImages(rawImages, linearImages: linearImages, views: views, buffer: buffer)
        guard materialTable.usedTextures.count == textures.count,
              Set(textures.map(\.image)).count == images.images.count else {
            throw GLTFStaticMeshCompilerError.unsupported
        }
        guard let sourceMeshes = root["meshes"] as? [Any], sourceMeshes.count == 1 else {
            throw GLTFStaticMeshCompilerError.unsupported
        }
        let mesh = try object(sourceMeshes[0], allowed: ["primitives"], required: ["primitives"])
        guard let primitives = mesh["primitives"] as? [Any], (1...16).contains(primitives.count) else {
            throw GLTFStaticMeshCompilerError.invalidGeometry
        }

        var outputVertices: [[Double]] = []
        outputVertices.reserveCapacity(SceneMesh.vertexLimit)
        var outputIndices: [Int] = []
        outputIndices.reserveCapacity(SceneMesh.indexLimit)
        var outputSubmeshes: [[String: Int]] = []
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
            let attributes = try object(primitive["attributes"], allowed: ["POSITION", "NORMAL", "TEXCOORD_0", "TANGENT"],
                                        required: ["POSITION", "NORMAL"])
            let positionIndex = try accessorIndex(attributes["POSITION"], count: accessors.count)
            let normalIndex = try accessorIndex(attributes["NORMAL"], count: accessors.count)
            let uvIndex = try attributes["TEXCOORD_0"].map { try accessorIndex($0, count: accessors.count) }
            let tangentIndex = try attributes["TANGENT"].map { try accessorIndex($0, count: accessors.count) }
            let indexAccessorNumber = try accessorIndex(primitive["indices"], count: accessors.count)
            let positionAccessor = accessors[positionIndex]
            let normalAccessor = accessors[normalIndex]
            let indexAccessor = accessors[indexAccessorNumber]
            let materialIndex = try accessorIndex(primitive["material"], count: materials.count)
            usedMaterials.insert(materialIndex)
            let material = materials[materialIndex]
            let usesUV = material.baseColor != nil || material.metallicRoughnessMap != nil || material.normalMap != nil
            guard !usesUV || uvIndex != nil,
                  tangentIndex == nil || hasNormalMaps,
                  material.normalMap == nil || tangentIndex != nil else {
                throw GLTFStaticMeshCompilerError.unsupported
            }
            guard (3...SceneMesh.vertexLimit).contains(positionAccessor.count),
                  normalAccessor.count == positionAccessor.count,
                  tangentIndex.map({ accessors[$0].count == positionAccessor.count }) ?? true,
                  uvIndex.map({ accessors[$0].count == positionAccessor.count }) ?? true,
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
            } else if hasNormalMaps {
                // V5 has one vertex layout for the whole mesh. Unmapped draws
                // require the field, but never use it for shading.
                tangents = normals.map { value in
                    let normal = SIMD3(value[0], value[1], value[2])
                    let axis: SIMD3<Float> = abs(normal.x) < 0.9 ? [1, 0, 0] : [0, 1, 0]
                    let tangent = simd_normalize(simd_cross(normal, axis))
                    return [tangent.x, tangent.y, tangent.z, 1]
                }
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
            let vertices: [[Double]] = positions.indices.map { i in
                let vertex = positions[i] + normals[i] + uvs[i]
                return (vertex + (tangents?[i] ?? [])).map(Double.init)
            }
            outputVertices.append(contentsOf: vertices)
            outputIndices.append(contentsOf: indices.map { Int($0) + vertexBase })
            outputSubmeshes.append(["indexStart": indexStart, "indexCount": indices.count,
                                    "material": materialIndex])
        }
        guard usedAccessors.count == accessors.count, usedMaterials.count == materials.count else {
            throw GLTFStaticMeshCompilerError.unsupported
        }
        let accessorViews = Set(usedAccessors.map { accessors[$0].view })
        let usedViews = accessorViews.union(images.bufferViews)
        guard usedViews.count == views.count else {
            throw GLTFStaticMeshCompilerError.unsupported
        }
        // V5 repeats the encoded image for every material that uses it.
        var remainingTexturePayload = StaticMeshPack.maximumBytes
        for material in materials {
            for slot in [material.baseColor, material.metallicRoughnessMap, material.normalMap].compactMap({ $0 }) {
                let encodedBytes = ((images.images[slot].rgba.count + 2) / 3) * 4
                guard encodedBytes <= remainingTexturePayload else { throw GLTFStaticMeshCompilerError.tooLarge }
                remainingTexturePayload -= encodedBytes
            }
        }
        let outputMaterials: [[String: Any]] = materials.enumerated().map { index, material in
            var packed: [String: Any] = [
                "id": index,
                "linearColor": [Double(material.color.x), Double(material.color.y), Double(material.color.z)],
                "metallicRoughness": ["metallic": Double(material.metallic),
                                      "roughness": Double(material.roughness)]
            ]
            if let slot = material.baseColor {
                let image = images.images[slot]
                packed["baseColor"] = ["width": image.width, "height": image.height,
                                       "srgbRGBA": Data(image.rgba).base64EncodedString()]
            }
            for (key, slot) in [("metallicRoughnessMap", material.metallicRoughnessMap),
                                ("normalMap", material.normalMap)] {
                if let slot {
                    let image = images.images[slot]
                    packed[key] = ["width": image.width, "height": image.height,
                                   "linearRGBA": Data(image.rgba).base64EncodedString()]
                }
            }
            return packed
        }
        let data: Data
        do {
            data = try JSONSerialization.data(withJSONObject: ["version": 5, "vertices": outputVertices,
                                                                "indices": outputIndices, "materials": outputMaterials,
                                                                "submeshes": outputSubmeshes],
                                              options: [.sortedKeys])
        } catch { throw GLTFStaticMeshCompilerError.invalidGeometry }
        guard data.count <= StaticMeshPack.maximumBytes else { throw GLTFStaticMeshCompilerError.tooLarge }
        do {
            let mesh = try StaticMeshPack.decode(data)
            guard mesh.vertices.count == vertexTotal, mesh.indices.count == indexTotal,
                  mesh.materials.count == materials.count, mesh.submeshes.count == primitives.count else {
                throw GLTFStaticMeshCompilerError.invalidGeometry
            }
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
            let accessor = try object(item, allowed: ["bufferView", "byteOffset", "componentType", "normalized", "count", "type"],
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
            return Accessor(view: view, offset: offset, componentType: componentType, count: count,
                            type: type, normalized: normalized)
        }
    }

    private static func readMaterials(_ value: Any?, textures: [Texture],
                                      samplers: [Int]) throws ->
        (materials: [Material], usedTextures: Set<Int>) {
        guard let raw = value as? [Any], (1...16).contains(raw.count) else {
            throw GLTFStaticMeshCompilerError.invalidGeometry
        }
        var usedTextures = Set<Int>()
        let materials = try raw.map { item in
            let material = try object(item, allowed: ["pbrMetallicRoughness", "normalTexture"], required: ["pbrMetallicRoughness"])
            let pbr = try object(material["pbrMetallicRoughness"],
                                 allowed: ["baseColorFactor", "metallicFactor", "roughnessFactor", "baseColorTexture",
                                           "metallicRoughnessTexture"],
                                 required: [])
            let colorValues = try pbr["baseColorFactor"].map { try numberVector($0, count: 4) } ?? [1, 1, 1, 1]
            let metallicValue = try pbr["metallicFactor"].map(number) ?? 1
            let roughnessValue = try pbr["roughnessFactor"].map(number) ?? 1
            guard colorValues.allSatisfy({ (0...1).contains($0) }), colorValues[3] == 1,
                  (0...1).contains(metallicValue), (0...1).contains(roughnessValue) else {
                throw GLTFStaticMeshCompilerError.unsupported
            }
            let mapped = pbr["metallicRoughnessTexture"] != nil || material["normalTexture"] != nil
            let minFilter = mapped ? 9987 : 9729
            func imageIndex(_ textureInfo: Any?, normal: Bool = false) throws -> Int? {
                guard let textureInfo else { return nil }
                let allowed: Set<String> = normal ? ["index", "texCoord", "scale"] : ["index", "texCoord"]
                let info = try object(textureInfo, allowed: allowed, required: ["index"])
                guard (try optionalInteger(info["texCoord"]) ?? 0) == 0,
                      (try info["scale"].map(number) ?? 1) == 1 else {
                    throw GLTFStaticMeshCompilerError.unsupported
                }
                let textureIndex = try accessorIndex(info["index"], count: textures.count)
                let texture = textures[textureIndex]
                guard samplers[texture.sampler] == minFilter else {
                    throw GLTFStaticMeshCompilerError.unsupported
                }
                usedTextures.insert(textureIndex)
                return texture.image
            }
            return try Material(color: [Float(colorValues[0]), Float(colorValues[1]), Float(colorValues[2])],
                                metallic: Float(metallicValue), roughness: Float(roughnessValue),
                                baseColor: imageIndex(pbr["baseColorTexture"]),
                                metallicRoughnessMap: imageIndex(pbr["metallicRoughnessTexture"]),
                                normalMap: imageIndex(material["normalTexture"], normal: true))
        }
        return (materials, usedTextures)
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

    private static func imageEntries(_ value: Any?) throws -> [Any] {
        guard let value else { return [] }
        guard let raw = value as? [Any], (1...16).contains(raw.count) else {
            throw GLTFStaticMeshCompilerError.invalidGeometry
        }
        return raw
    }

    private static func readImages(_ raw: [Any], linearImages: Set<Int>, views: [BufferView],
                                   buffer: Data) throws -> ImageTable {
        var decodedBytes = 0
        var images: [DecodedImage] = []
        var viewIndices: [Int] = []
        images.reserveCapacity(raw.count)
        viewIndices.reserveCapacity(raw.count)
        for (index, item) in raw.enumerated() {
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
            let data = buffer.subdata(in: view.offset..<end.partialValue)
            let decoded = try decodeImage(data, mimeType: mimeType, linear: linearImages.contains(index),
                                              remainingDecodedBytes: Self.maximumDecodedTextureBytes - decodedBytes)
            decodedBytes += decoded.rgba.count
            images.append(decoded)
            viewIndices.append(viewIndex)
        }
        return ImageTable(images: images, bufferViews: viewIndices)
    }

    private static func decodeImage(_ data: Data, mimeType: String, linear: Bool,
                                        remainingDecodedBytes: Int) throws -> DecodedImage {
        // Limit linear data to 8-bit truecolor PNGs. Core Graphics must copy the
        // samples without interpreting a display transfer function.
        if linear {
            guard mimeType == "image/png", data.count >= 26, data[24] == 8,
                  data[25] == 2 || data[25] == 6 else {
                throw GLTFStaticMeshCompilerError.unsupported
            }
        }
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options),
              let type = CGImageSourceGetType(source) as String? else {
            throw GLTFStaticMeshCompilerError.invalidGeometry
        }
        let expectedType = mimeType == "image/png" ? "public.png" : "public.jpeg"
        guard type == expectedType,
              (!linear || CGImageSourceGetCount(source) == 1),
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
              let colorSpace = CGColorSpace(name: linear ? CGColorSpace.linearSRGB : CGColorSpace.sRGB) else {
            throw GLTFStaticMeshCompilerError.invalidGeometry
        }
        let image: CGImage
        if linear {
            guard cgImage.bitsPerComponent == 8, cgImage.colorSpace?.model == .rgb,
                  let retagged = cgImage.copy(colorSpace: colorSpace) else {
                throw GLTFStaticMeshCompilerError.unsupported
            }
            image = retagged
        } else {
            image = cgImage
        }
        var rgba = [UInt8](repeating: 0, count: bytes.partialValue)
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
            .union(.byteOrder32Big)
        let drawn = rgba.withUnsafeMutableBytes { storage -> Bool in
            guard let context = CGContext(data: storage.baseAddress, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: colorSpace, bitmapInfo: bitmapInfo.rawValue) else { return false }
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { throw GLTFStaticMeshCompilerError.invalidGeometry }
        // This opaque pipeline intentionally does not accept alpha blending or masks.
        guard stride(from: 3, to: rgba.count, by: 4).allSatisfy({ rgba[$0] == 255 }) else {
            throw GLTFStaticMeshCompilerError.unsupported
        }
        return DecodedImage(width: width, height: height, rgba: rgba)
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

private enum JSONShape {
    static func validate(_ data: Data) throws {
        var depth = 0
        var tokens = 0
        var inString = false
        var escaped = false
        for byte in data {
            if inString {
                if escaped { escaped = false }
                else if byte == 0x5c { escaped = true }
                else if byte == 0x22 { inString = false }
                continue
            }
            switch byte {
            case 0x22: inString = true; tokens += 1
            case 0x7b, 0x5b:
                depth += 1
                tokens += 1
                guard depth <= 16 else { throw GLTFStaticMeshCompilerError.malformed }
            case 0x7d, 0x5d:
                depth -= 1
                guard depth >= 0 else { throw GLTFStaticMeshCompilerError.malformed }
            case 0x2c, 0x3a: tokens += 1
            default: break
            }
            guard tokens <= 100_000 else { throw GLTFStaticMeshCompilerError.tooLarge }
        }
        guard depth == 0, !inString, !escaped else { throw GLTFStaticMeshCompilerError.malformed }
    }
}
