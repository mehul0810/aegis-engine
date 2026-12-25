import AegisCore
import Foundation

/// Little-endian static mesh layout, independent of Swift memory layout.
enum BinaryStaticMeshPack {
    static let signature = Array("AEGMSHBN".utf8)
    /// V2 adds normal strength, V3 emissive factors, and V4 clearcoat factors.
    private static let version: UInt16 = 4
    private static let headerBytes = 18
    private static let vertexBytes = 48
    private static let indexBytes = 2
    private static let submeshBytes = 6
    private static let versionOneMaterialBytes = 16
    private static let versionTwoMaterialBytes = 20
    private static let versionThreeMaterialBytes = 32
    private static let versionFourMaterialBytes = 40

    static func encode(_ mesh: SceneMesh, trianglePolicy: SceneMesh.TrianglePolicy = .standard) throws -> Data {
        // A fine-detail mesh may have been constructed outside the pack reader.
        // Never emit a payload the selected reader would reject for geometry.
        guard SceneMesh(vertices: mesh.vertices, indices: mesh.indices, materials: mesh.materials,
                        submeshes: mesh.submeshes, trianglePolicy: trianglePolicy) != nil else {
            throw StaticMeshPackError.invalidMesh
        }
        let hasEmission = mesh.materials.contains { $0.emissiveFactor != .zero }
        let hasClearcoat = mesh.materials.contains {
            $0.clearcoatFactor != 0 || $0.clearcoatRoughnessFactor != 0
        }
        let formatVersion: UInt16 = hasClearcoat ? 4 : (hasEmission ? 3
            : (mesh.materials.allSatisfy { $0.normalScale == 1 } ? 1 : 2))
        let fixed = fixedSize(vertices: mesh.vertices.count, indices: mesh.indices.count,
                              submeshes: mesh.submeshes.count, materials: mesh.materials.count,
                              version: formatVersion)
        var total = fixed
        for material in mesh.materials {
            if material.metallicRoughness != nil { total += 8 }
            for bytes in [material.baseColor?.rgba.count, material.metallicRoughnessMap?.rgba.count,
                          material.normalMap?.rgba.count].compactMap({ $0 }) {
                total += 4 + bytes
            }
            guard total <= StaticMeshPack.maximumBytes else { throw StaticMeshPackError.tooLarge }
        }

        var output = Data()
        output.reserveCapacity(total)
        output.append(contentsOf: signature)
        output.appendLE(formatVersion)
        output.appendLE(UInt16(mesh.vertices.count))
        output.appendLE(UInt16(mesh.indices.count))
        output.appendLE(UInt16(mesh.submeshes.count))
        output.appendLE(UInt16(mesh.materials.count))

        for vertex in mesh.vertices {
            output.appendVector(vertex.position)
            output.appendVector(vertex.normal)
            output.appendFloat(vertex.uv.x)
            output.appendFloat(vertex.uv.y)
            let tangent = vertex.tangent ?? .zero
            output.appendVector(SIMD3(tangent.x, tangent.y, tangent.z))
            output.appendFloat(tangent.w)
        }
        for index in mesh.indices { output.appendLE(index) }
        for submesh in mesh.submeshes {
            output.appendLE(UInt16(submesh.indexRange.lowerBound))
            output.appendLE(UInt16(submesh.indexRange.count))
            output.appendLE(submesh.material.rawValue)
        }
        for material in mesh.materials {
            output.appendLE(material.handle.rawValue)
            var flags: UInt16 = 0
            if material.metallicRoughness != nil { flags |= 1 }
            if material.baseColor != nil { flags |= 2 }
            if material.metallicRoughnessMap != nil { flags |= 4 }
            if material.normalMap != nil { flags |= 8 }
            output.appendLE(flags)
            output.appendVector(material.linearColor)
            if formatVersion >= 2 { output.appendFloat(material.normalScale) }
            if formatVersion >= 3 { output.appendVector(material.emissiveFactor) }
            if formatVersion >= 4 {
                output.appendFloat(material.clearcoatFactor)
                output.appendFloat(material.clearcoatRoughnessFactor)
            }
            if let factors = material.metallicRoughness {
                output.appendFloat(factors.metallic)
                output.appendFloat(factors.roughness)
            }
            if let image = material.baseColor {
                output.appendImage(image.width, image.height, image.rgba)
            }
            if let image = material.metallicRoughnessMap {
                output.appendImage(image.width, image.height, image.rgba)
            }
            if let image = material.normalMap {
                output.appendImage(image.width, image.height, image.rgba)
            }
        }
        return output
    }

    static func decode(_ data: Data) throws -> SceneMesh {
        try decode(data, trianglePolicy: .standard)
    }

    static func decode(_ data: Data, trianglePolicy: SceneMesh.TrianglePolicy) throws -> SceneMesh {
        try data.withUnsafeBytes { bytes in
            var reader = Reader(bytes: bytes, offset: signature.count)
            let candidateVersion: UInt16 = try reader.read()
            guard (1...version).contains(candidateVersion) else {
                throw StaticMeshPackError.unsupportedVersion(Int(candidateVersion))
            }
            let vertexCount = try reader.count()
            let indexCount = try reader.count()
            let submeshCount = try reader.count()
            let materialCount = try reader.count()
            guard (3...SceneMesh.vertexLimit).contains(vertexCount),
                  (3...SceneMesh.indexLimit).contains(indexCount), indexCount.isMultiple(of: 3),
                  (1...SceneMesh.submeshLimit).contains(submeshCount),
                  (1...SceneMesh.materialLimit).contains(materialCount) else { throw StaticMeshPackError.invalidMesh }
            guard data.count >= fixedSize(vertices: vertexCount, indices: indexCount,
                                          submeshes: submeshCount, materials: materialCount,
                                          version: candidateVersion) else {
                throw StaticMeshPackError.malformed
            }
            var vertices: [SceneMesh.Vertex] = []
            vertices.reserveCapacity(vertexCount)
            for _ in 0..<vertexCount {
                let position = try reader.vector()
                let normal = try reader.vector()
                let uv = try SIMD2(reader.float(), reader.float())
                let tangentXYZ = try reader.vector()
                let tangentSign = try reader.float()
                if tangentSign == 0, tangentXYZ != .zero { throw StaticMeshPackError.invalidMesh }
                let tangent = SIMD4(tangentXYZ.x, tangentXYZ.y, tangentXYZ.z, tangentSign)
                vertices.append(.init(position: position, normal: normal, uv: uv,
                                      tangent: tangentSign == 0 ? nil : tangent))
            }
            var indices: [UInt16] = []
            indices.reserveCapacity(indexCount)
            for _ in 0..<indexCount { indices.append(try reader.read()) }

            var submeshes: [SceneMesh.Submesh] = []
            for _ in 0..<submeshCount {
                let start = try reader.count()
                let count = try reader.count()
                let handle: UInt16 = try reader.read()
                guard start <= indexCount, count <= indexCount - start,
                      let submesh = SceneMesh.Submesh(indexRange: start..<(start + count),
                                                      material: .init(rawValue: handle)) else {
                    throw StaticMeshPackError.invalidMesh
                }
                submeshes.append(submesh)
            }
            var materials: [SceneMesh.Material] = []
            for _ in 0..<materialCount { materials.append(try reader.material(version: candidateVersion)) }
            guard reader.offset == data.count else { throw StaticMeshPackError.malformed }
            guard let mesh = SceneMesh(vertices: vertices, indices: indices, materials: materials,
                                       submeshes: submeshes, trianglePolicy: trianglePolicy) else {
                throw StaticMeshPackError.invalidMesh
            }
            return mesh
        }
    }

    private static func fixedSize(vertices: Int, indices: Int, submeshes: Int, materials: Int,
                                  version: UInt16) -> Int {
        let geometry = vertices * vertexBytes + indices * indexBytes
        let materialBytes: Int
        switch version {
        case 1: materialBytes = versionOneMaterialBytes
        case 2: materialBytes = versionTwoMaterialBytes
        case 3: materialBytes = versionThreeMaterialBytes
        case 4: materialBytes = versionFourMaterialBytes
        default: materialBytes = versionFourMaterialBytes
        }
        let tables = submeshes * submeshBytes + materials * materialBytes
        return headerBytes + geometry + tables
    }

    private struct Reader {
        let bytes: UnsafeRawBufferPointer
        var offset: Int

        mutating func read<T: FixedWidthInteger>() throws -> T {
            let width = MemoryLayout<T>.size
            guard width <= bytes.count - offset else { throw StaticMeshPackError.malformed }
            let result = bytes.loadUnaligned(fromByteOffset: offset, as: T.self)
            offset += width
            return T(littleEndian: result)
        }

        mutating func count() throws -> Int { Int(try read() as UInt16) }
        mutating func float() throws -> Float { Float(bitPattern: try read()) }
        mutating func vector() throws -> SIMD3<Float> { try SIMD3(float(), float(), float()) }

        mutating func image(maximumDimension: Int) throws -> (Int, Int, [UInt8]) {
            let width = try count()
            let height = try count()
            guard (1...maximumDimension).contains(width), (1...maximumDimension).contains(height) else {
                throw StaticMeshPackError.invalidMesh
            }
            let size = width * height * 4
            guard size <= bytes.count - offset else { throw StaticMeshPackError.malformed }
            let pixels = Array(bytes[offset..<(offset + size)])
            offset += size
            return (width, height, pixels)
        }

        mutating func linearTexture() throws -> SceneMesh.LinearTexture {
            let (width, height, pixels) = try image(maximumDimension: SceneMesh.LinearTexture.maximumDimension)
            guard let result = SceneMesh.LinearTexture(width: width, height: height, rgba: pixels) else {
                throw StaticMeshPackError.invalidMesh
            }
            return result
        }

        mutating func material(version: UInt16) throws -> SceneMesh.Material {
            let handle: UInt16 = try read()
            let flags: UInt16 = try read()
            guard flags < 16 else { throw StaticMeshPackError.invalidMesh }
            let color = try vector()
            let normalScale = version >= 2 ? try float() : 1
            let emissiveFactor = version >= 3 ? try vector() : .zero
            let clearcoatFactor = version >= 4 ? try float() : 0
            let clearcoatRoughnessFactor = version >= 4 ? try float() : 0
            var factors: SceneMesh.MetallicRoughness?
            if flags & 1 != 0 {
                factors = try SceneMesh.MetallicRoughness(metallic: float(), roughness: float())
                guard factors != nil else { throw StaticMeshPackError.invalidMesh }
            }
            var baseColor: SceneMesh.BaseColor?
            if flags & 2 != 0 {
                let (width, height, pixels) = try image(maximumDimension: SceneMesh.BaseColor.maximumDimension)
                baseColor = SceneMesh.BaseColor(width: width, height: height, rgba: pixels)
                guard baseColor != nil else { throw StaticMeshPackError.invalidMesh }
            }
            let metallicRoughnessMap = flags & 4 != 0 ? try linearTexture() : nil
            let normalMap = flags & 8 != 0 ? try linearTexture() : nil
            guard let result = SceneMesh.Material(handle: .init(rawValue: handle), linearColor: color,
                                                  baseColor: baseColor, metallicRoughness: factors,
                                                  metallicRoughnessMap: metallicRoughnessMap, normalMap: normalMap,
                                                  normalScale: normalScale, emissiveFactor: emissiveFactor,
                                                  clearcoatFactor: clearcoatFactor,
                                                  clearcoatRoughnessFactor: clearcoatRoughnessFactor)
            else { throw StaticMeshPackError.invalidMesh }
            return result
        }
    }
}

private extension Data {
    mutating func appendLE<T: FixedWidthInteger>(_ number: T) {
        var value = number.littleEndian
        Swift.withUnsafeBytes(of: &value) { append(contentsOf: $0) }
    }

    mutating func appendFloat(_ value: Float) { appendLE(value.bitPattern) }

    mutating func appendVector(_ value: SIMD3<Float>) {
        appendFloat(value.x)
        appendFloat(value.y)
        appendFloat(value.z)
    }

    mutating func appendImage(_ width: Int, _ height: Int, _ pixels: [UInt8]) {
        appendLE(UInt16(width))
        appendLE(UInt16(height))
        append(contentsOf: pixels)
    }
}
