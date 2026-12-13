import AegisCore
import Foundation

/// Bounded little-endian runtime container for one immutable static mesh.
/// The section layout is versioned separately from the legacy V1–V8 JSON formats.
public enum StaticMeshBinaryPack {
    public static let version: UInt16 = 5
    public static let maximumBytes = 16 * 1024 * 1024
    static let fileSignature = Array("AEGISMSH".utf8)

    private static let versionOneMaximumBytes = 1024 * 1024
    private static let headerSize = 32
    private static let directoryOffset = 32
    private static let directoryEntrySize = 20
    private static let sectionCount = 6
    private static let bodyOffset = headerSize + directoryEntrySize * sectionCount
    private static let noImage = UInt16.max
    private static let maximumBaseColorBytes = 4 * 1024 * 1024
    private static let maximumLinearImageBytes = 8 * 1024 * 1024

    private struct FormatLimits {
        let maximumBytes: Int
        let maximumDimension: Int
        let maximumBaseColorBytes: Int
        let maximumLinearImageBytes: Int
    }

    private static let versionOneLimits = FormatLimits(maximumBytes: versionOneMaximumBytes,
                                                       maximumDimension: 256,
                                                       maximumBaseColorBytes: 384 * 1024,
                                                       maximumLinearImageBytes: 384 * 1024)
    private static let versionTwoLimits = FormatLimits(maximumBytes: maximumBytes,
                                                       maximumDimension: 1_024,
                                                       maximumBaseColorBytes: maximumBaseColorBytes,
                                                       maximumLinearImageBytes: maximumLinearImageBytes)
    private static let versionThreeLimits = versionTwoLimits
    private static let versionFourLimits = versionTwoLimits
    private static let versionFiveLimits = versionTwoLimits

    static func maximumInputBytes(forVersion version: UInt16) -> Int? {
        switch version {
        case 1: versionOneLimits.maximumBytes
        case 2: versionTwoLimits.maximumBytes
        case 3: versionThreeLimits.maximumBytes
        case 4: versionFourLimits.maximumBytes
        case Self.version: versionFiveLimits.maximumBytes
        default: nil
        }
    }

    private static func formatLimits(forVersion version: UInt16) -> FormatLimits? {
        switch version {
        case 1: versionOneLimits
        case 2: versionTwoLimits
        case 3: versionThreeLimits
        case 4: versionFourLimits
        case Self.version: versionFiveLimits
        default: nil
        }
    }
    private static let crcTable: [UInt32] = (0..<256).map { index in
        var value = UInt32(index)
        for _ in 0..<8 {
            value = (value & 1) == 0 ? value >> 1 : (value >> 1) ^ 0xEDB8_8320
        }
        return value
    }

    private enum SectionType: UInt16, CaseIterable {
        case vertices = 1
        case indices
        case materials
        case submeshes
        case images
        case imageData

        var recordSize: UInt32 {
            switch self {
            case .vertices: 48
            case .indices: 2
            case .materials: 48
            case .submeshes: 12
            case .images: 16
            case .imageData: 1
            }
        }

        func recordSize(forVersion version: UInt16) -> UInt32 {
            guard self == .materials else { return recordSize }
            if version < 3 { return 32 }
            if version < 4 { return 36 }
            if version < 5 { return 48 }
            return 56
        }

        var maximumCount: UInt32 {
            switch self {
            case .vertices: UInt32(SceneMesh.vertexLimit)
            case .indices: UInt32(SceneMesh.indexLimit)
            case .materials: UInt32(SceneMesh.materialLimit)
            case .submeshes: UInt32(SceneMesh.submeshLimit)
            case .images: UInt32(SceneMesh.materialLimit * 3)
            case .imageData: UInt32(maximumBaseColorBytes + maximumLinearImageBytes)
            }
        }
    }

    private enum ImageKind: UInt8, Hashable {
        case baseColor = 1
        case metallicRoughness = 2
        case normal = 3
    }

    private struct ImageKey: Hashable {
        let kind: ImageKind
        let width: Int
        let height: Int
        let rgba: [UInt8]
    }

    private struct Section {
        let type: SectionType
        let count: UInt32
        let bytes: Data
    }

    private struct DirectoryEntry {
        let type: SectionType
        let offset: Int
        let length: Int
        let count: Int
    }

    private struct ImageRecord {
        let kind: ImageKind
        let width: Int
        let height: Int
        let payloadOffset: Int
        let payloadLength: Int
    }

    private enum DecodedImage {
        case baseColor(SceneMesh.BaseColor)
        case metallicRoughness(SceneMesh.LinearTexture)
        case normal(SceneMesh.LinearTexture)

        var kind: ImageKind {
            switch self {
            case .baseColor: .baseColor
            case .metallicRoughness: .metallicRoughness
            case .normal: .normal
            }
        }
    }

    private struct Reader {
        let bytes: [UInt8]

        func contains(_ offset: Int, length: Int) -> Bool {
            offset >= 0 && length >= 0 && length <= bytes.count && offset <= bytes.count - length
        }

        func u16(_ offset: Int) -> UInt16? {
            guard contains(offset, length: 2) else { return nil }
            return UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
        }

        func u32(_ offset: Int) -> UInt32? {
            guard contains(offset, length: 4) else { return nil }
            return UInt32(bytes[offset])
                | (UInt32(bytes[offset + 1]) << 8)
                | (UInt32(bytes[offset + 2]) << 16)
                | (UInt32(bytes[offset + 3]) << 24)
        }

        func f32(_ offset: Int) -> Float? {
            guard let bits = u32(offset) else { return nil }
            return Float(bitPattern: bits)
        }

        func isZero(_ range: Range<Int>) -> Bool {
            guard range.lowerBound >= 0, range.upperBound >= range.lowerBound,
                  range.upperBound <= bytes.count else { return false }
            return range.allSatisfy { bytes[$0] == 0 }
        }
    }

    /// Encodes a validated mesh using fixed-width section records and raw bounded RGBA8 images.
    /// CRC-32 detects accidental corruption; it is not an authenticity or trust mechanism.
    public static func encode(_ mesh: SceneMesh) throws -> Data {
        guard SceneMesh(vertices: mesh.vertices, indices: mesh.indices,
                        materials: mesh.materials, submeshes: mesh.submeshes) != nil else {
            throw StaticMeshPackError.invalidMesh
        }
        let hasClearcoat = mesh.materials.contains {
            $0.clearcoatFactor != 0 || $0.clearcoatRoughnessFactor != 0
        }
        let hasEmission = mesh.materials.contains { $0.emissiveFactor != .zero }
        let formatVersion: UInt16 = hasClearcoat ? 5 : (hasEmission ? 4 : 3)
        let tangentPresence = mesh.vertices.map { $0.tangent != nil }
        let hasAnyTangents = tangentPresence.contains(true)
        let hasAllTangents = tangentPresence.allSatisfy { $0 }
        // Header mode 2 uses tangent.w == 0 as an absent per-vertex marker.
        let tangentMode: UInt16 = hasAllTangents ? 1 : (hasAnyTangents ? 2 : 0)

        var imageRecords = [ImageRecord]()
        imageRecords.reserveCapacity(mesh.materials.count * 3)
        var imageData = Data()
        var imageIndices = [ImageKey: UInt16]()
        var baseColorBytes = 0
        var linearImageBytes = 0
        var materialReferences = [(UInt16, UInt16, UInt16)]()
        materialReferences.reserveCapacity(mesh.materials.count)

        func addImage(_ kind: ImageKind, width: Int, height: Int, rgba: [UInt8]) throws -> UInt16 {
            guard width > 0, width <= SceneMesh.BaseColor.maximumDimension,
                  height > 0, height <= SceneMesh.BaseColor.maximumDimension,
                  rgba.count == width * height * 4 else {
                throw StaticMeshPackError.invalidMesh
            }
            let key = ImageKey(kind: kind, width: width, height: height, rgba: rgba)
            if let existing = imageIndices[key] { return existing }
            guard imageRecords.count < SceneMesh.materialLimit * 3,
                  imageData.count <= Int(UInt32.max) - rgba.count else {
                throw StaticMeshPackError.invalidMesh
            }
            switch kind {
            case .baseColor:
                baseColorBytes += rgba.count
                guard baseColorBytes <= maximumBaseColorBytes else { throw StaticMeshPackError.tooLarge }
            case .metallicRoughness, .normal:
                linearImageBytes += rgba.count
                guard linearImageBytes <= maximumLinearImageBytes else { throw StaticMeshPackError.tooLarge }
            }
            let reference = UInt16(imageRecords.count)
            imageRecords.append(ImageRecord(kind: kind, width: width, height: height,
                                            payloadOffset: imageData.count, payloadLength: rgba.count))
            imageData.append(contentsOf: rgba)
            imageIndices[key] = reference
            return reference
        }

        for material in mesh.materials {
            let base = try material.baseColor.map {
                try addImage(.baseColor, width: $0.width, height: $0.height, rgba: $0.rgba)
            } ?? noImage
            let metallicRoughness = try material.metallicRoughnessMap.map {
                try addImage(.metallicRoughness, width: $0.width, height: $0.height, rgba: $0.rgba)
            } ?? noImage
            let normal = try material.normalMap.map {
                try addImage(.normal, width: $0.width, height: $0.height, rgba: $0.rgba)
            } ?? noImage
            materialReferences.append((base, metallicRoughness, normal))
        }

        var vertexBytes = Data()
        for vertex in mesh.vertices {
            for value in [vertex.position.x, vertex.position.y, vertex.position.z,
                          vertex.normal.x, vertex.normal.y, vertex.normal.z,
                          vertex.uv.x, vertex.uv.y] {
                append(value, to: &vertexBytes)
            }
            if let tangent = vertex.tangent {
                append(tangent.x, to: &vertexBytes)
                append(tangent.y, to: &vertexBytes)
                append(tangent.z, to: &vertexBytes)
                append(tangent.w, to: &vertexBytes)
            } else {
                for _ in 0..<4 { append(Float.zero, to: &vertexBytes) }
            }
        }

        var indexBytes = Data()
        for index in mesh.indices { append(index, to: &indexBytes) }

        var materialBytes = Data()
        for (index, material) in mesh.materials.enumerated() {
            append(material.handle.rawValue, to: &materialBytes)
            append(material.metallicRoughness == nil ? UInt16(0) : UInt16(1), to: &materialBytes)
            append(material.linearColor.x, to: &materialBytes)
            append(material.linearColor.y, to: &materialBytes)
            append(material.linearColor.z, to: &materialBytes)
            append(material.metallicRoughness?.metallic ?? 0, to: &materialBytes)
            append(material.metallicRoughness?.roughness ?? 0, to: &materialBytes)
            append(materialReferences[index].0, to: &materialBytes)
            append(materialReferences[index].1, to: &materialBytes)
            append(materialReferences[index].2, to: &materialBytes)
            append(UInt16.zero, to: &materialBytes)
            append(material.normalScale, to: &materialBytes)
            if formatVersion >= 4 {
                append(material.emissiveFactor.x, to: &materialBytes)
                append(material.emissiveFactor.y, to: &materialBytes)
                append(material.emissiveFactor.z, to: &materialBytes)
            }
            if formatVersion >= 5 {
                append(material.clearcoatFactor, to: &materialBytes)
                append(material.clearcoatRoughnessFactor, to: &materialBytes)
            }
        }

        var submeshBytes = Data()
        for submesh in mesh.submeshes {
            append(UInt32(submesh.indexRange.lowerBound), to: &submeshBytes)
            append(UInt32(submesh.indexRange.count), to: &submeshBytes)
            append(submesh.material.rawValue, to: &submeshBytes)
            append(UInt16.zero, to: &submeshBytes)
        }

        var imageTableBytes = Data()
        for image in imageRecords {
            imageTableBytes.append(image.kind.rawValue)
            imageTableBytes.append(0)
            append(UInt16(image.width), to: &imageTableBytes)
            append(UInt16(image.height), to: &imageTableBytes)
            append(UInt16.zero, to: &imageTableBytes)
            append(UInt32(image.payloadOffset), to: &imageTableBytes)
            append(UInt32(image.payloadLength), to: &imageTableBytes)
        }

        let sections = [
            Section(type: .vertices, count: UInt32(mesh.vertices.count), bytes: vertexBytes),
            Section(type: .indices, count: UInt32(mesh.indices.count), bytes: indexBytes),
            Section(type: .materials, count: UInt32(mesh.materials.count), bytes: materialBytes),
            Section(type: .submeshes, count: UInt32(mesh.submeshes.count), bytes: submeshBytes),
            Section(type: .images, count: UInt32(imageRecords.count), bytes: imageTableBytes),
            Section(type: .imageData, count: UInt32(imageData.count), bytes: imageData),
        ]

        var directory = Data()
        var body = Data()
        var cursor = bodyOffset
        for section in sections {
            let aligned = align(cursor)
            body.append(contentsOf: repeatElement(UInt8.zero, count: aligned - cursor))
            cursor = aligned
            append(section.type.rawValue, to: &directory)
            append(UInt16.zero, to: &directory)
            append(UInt32(cursor), to: &directory)
            append(UInt32(section.bytes.count), to: &directory)
            append(section.count, to: &directory)
            append(section.type.recordSize(forVersion: formatVersion), to: &directory)
            body.append(section.bytes)
            cursor += section.bytes.count
        }
        let totalBytes = bodyOffset + body.count
        guard directory.count == directoryEntrySize * sectionCount,
              totalBytes <= maximumBytes, totalBytes <= Int(UInt32.max) else {
            throw StaticMeshPackError.tooLarge
        }

        var output = Data()
        output.reserveCapacity(totalBytes)
        output.append(contentsOf: fileSignature)
        append(formatVersion, to: &output)
        append(UInt16(headerSize), to: &output)
        append(UInt16(sectionCount), to: &output)
        append(tangentMode, to: &output)
        append(UInt32(totalBytes), to: &output)
        append(UInt32(directoryOffset), to: &output)
        append(UInt16(directoryEntrySize), to: &output)
        append(UInt16.zero, to: &output)
        append(UInt32.zero, to: &output)
        output.append(directory)
        output.append(body)
        guard output.count == totalBytes else { throw StaticMeshPackError.malformed }
        let checksum = crc32(output.dropFirst(headerSize))
        output.replaceSubrange(28..<32, with: bytes(checksum))
        return output
    }

    static func recognizes(_ data: Data) -> Bool {
        data.count >= fileSignature.count && data.prefix(fileSignature.count).elementsEqual(fileSignature)
    }

    static func decode(_ data: Data) throws -> SceneMesh {
        guard data.count >= headerSize else { throw StaticMeshPackError.malformed }
        guard data.prefix(fileSignature.count).elementsEqual(fileSignature) else {
            throw StaticMeshPackError.malformed
        }
        let inputVersion = data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> UInt16 in
            UInt16(bytes[8]) | (UInt16(bytes[9]) << 8)
        }
        guard let limits = formatLimits(forVersion: inputVersion) else {
            throw StaticMeshPackError.unsupportedVersion(Int(inputVersion))
        }
        guard data.count <= limits.maximumBytes else { throw StaticMeshPackError.tooLarge }
        let reader = Reader(bytes: Array(data))
        let bytes = reader.bytes
        guard let rawVersion = reader.u16(8), let rawHeaderSize = reader.u16(10),
              let rawSectionCount = reader.u16(12), let flags = reader.u16(14),
              let totalBytes = reader.u32(16), let rawDirectoryOffset = reader.u32(20),
              let rawEntrySize = reader.u16(24), let reserved = reader.u16(26),
              let checksum = reader.u32(28) else { throw StaticMeshPackError.malformed }
        guard (1...version).contains(rawVersion) else {
            throw StaticMeshPackError.unsupportedVersion(Int(rawVersion))
        }
        guard rawHeaderSize == headerSize, rawSectionCount == sectionCount,
              flags <= 2, totalBytes == data.count,
              rawDirectoryOffset == directoryOffset, rawEntrySize == directoryEntrySize,
              reserved == 0,
              crc32(bytes.dropFirst(headerSize)) == checksum else {
            throw StaticMeshPackError.malformed
        }

        let directoryEnd = directoryOffset + directoryEntrySize * sectionCount
        guard directoryEnd <= bytes.count else { throw StaticMeshPackError.malformed }
        var entries = [DirectoryEntry]()
        entries.reserveCapacity(sectionCount)
        var previousEnd = directoryEnd
        for index in 0..<sectionCount {
            let start = directoryOffset + index * directoryEntrySize
            guard let rawType = reader.u16(start), let sectionFlags = reader.u16(start + 2),
                  let rawOffset = reader.u32(start + 4), let rawLength = reader.u32(start + 8),
                  let rawCount = reader.u32(start + 12), let rawRecordSize = reader.u32(start + 16),
                  let type = SectionType(rawValue: rawType), type.rawValue == UInt16(index + 1),
                  sectionFlags == 0, rawRecordSize == type.recordSize(forVersion: inputVersion),
                  rawCount <= (type == .imageData
                      ? UInt32(limits.maximumBaseColorBytes + limits.maximumLinearImageBytes)
                      : type.maximumCount) else { throw StaticMeshPackError.malformed }
            let count = Int(rawCount)
            let length = Int(rawLength)
            let recordSize = Int(type.recordSize(forVersion: inputVersion))
            guard count <= Int.max / recordSize,
                  length == count * recordSize else { throw StaticMeshPackError.malformed }
            let offset = Int(rawOffset)
            let expectedOffset = align(previousEnd)
            guard offset == expectedOffset, reader.isZero(previousEnd..<offset),
                  reader.contains(offset, length: length) else { throw StaticMeshPackError.malformed }
            entries.append(DirectoryEntry(type: type, offset: offset, length: length, count: count))
            previousEnd = offset + length
        }
        guard previousEnd == bytes.count,
              let vertexEntry = entries.first(where: { $0.type == .vertices }),
              let indexEntry = entries.first(where: { $0.type == .indices }),
              let materialEntry = entries.first(where: { $0.type == .materials }),
              let submeshEntry = entries.first(where: { $0.type == .submeshes }),
              let imageEntry = entries.first(where: { $0.type == .images }),
              let imageDataEntry = entries.first(where: { $0.type == .imageData }),
              (3...SceneMesh.vertexLimit).contains(vertexEntry.count),
              (3...SceneMesh.indexLimit).contains(indexEntry.count), indexEntry.count.isMultiple(of: 3),
              (1...SceneMesh.materialLimit).contains(materialEntry.count),
              (1...SceneMesh.submeshLimit).contains(submeshEntry.count) else {
            throw StaticMeshPackError.invalidMesh
        }

        var decodedImages = [DecodedImage]()
        decodedImages.reserveCapacity(imageEntry.count)
        var nextImageOffset = 0
        var baseColorBytes = 0
        var linearImageBytes = 0
        for index in 0..<imageEntry.count {
            let start = imageEntry.offset + index * Int(SectionType.images.recordSize)
            guard let kind = ImageKind(rawValue: bytes[start]), bytes[start + 1] == 0,
                  let widthValue = reader.u16(start + 2), let heightValue = reader.u16(start + 4),
                  let imageReserved = reader.u16(start + 6), let payloadOffset = reader.u32(start + 8),
                  let payloadLength = reader.u32(start + 12), imageReserved == 0,
                  (1...limits.maximumDimension).contains(Int(widthValue)),
                  (1...limits.maximumDimension).contains(Int(heightValue)) else {
                throw StaticMeshPackError.malformed
            }
            let width = Int(widthValue)
            let height = Int(heightValue)
            let requiredLength = width * height * 4
            guard Int(payloadOffset) == nextImageOffset, Int(payloadLength) == requiredLength,
                  nextImageOffset <= imageDataEntry.length - requiredLength else {
                throw StaticMeshPackError.malformed
            }
            let payloadStart = imageDataEntry.offset + nextImageOffset
            switch kind {
            case .baseColor:
                let (nextTotal, overflow) = baseColorBytes.addingReportingOverflow(requiredLength)
                guard !overflow, nextTotal <= limits.maximumBaseColorBytes else {
                    throw StaticMeshPackError.invalidMesh
                }
                baseColorBytes = nextTotal
            case .metallicRoughness, .normal:
                let (nextTotal, overflow) = linearImageBytes.addingReportingOverflow(requiredLength)
                guard !overflow, nextTotal <= limits.maximumLinearImageBytes else {
                    throw StaticMeshPackError.invalidMesh
                }
                linearImageBytes = nextTotal
            }
            let rgba = Array(bytes[payloadStart..<(payloadStart + requiredLength)])
            switch kind {
            case .baseColor:
                guard
                      let image = SceneMesh.BaseColor(width: width, height: height, rgba: rgba) else {
                    throw StaticMeshPackError.invalidMesh
                }
                decodedImages.append(.baseColor(image))
            case .metallicRoughness:
                guard let image = SceneMesh.LinearTexture(width: width, height: height, rgba: rgba) else {
                    throw StaticMeshPackError.invalidMesh
                }
                decodedImages.append(.metallicRoughness(image))
            case .normal:
                guard let image = SceneMesh.LinearTexture(width: width, height: height, rgba: rgba) else {
                    throw StaticMeshPackError.invalidMesh
                }
                decodedImages.append(.normal(image))
            }
            nextImageOffset += requiredLength
        }
        guard nextImageOffset == imageDataEntry.length else { throw StaticMeshPackError.malformed }

        var materials = [SceneMesh.Material]()
        materials.reserveCapacity(materialEntry.count)
        var referencedImages = Set<Int>()
        for index in 0..<materialEntry.count {
            let materialRecordSize = Int(SectionType.materials.recordSize(forVersion: inputVersion))
            let start = materialEntry.offset + index * materialRecordSize
            guard let id = reader.u16(start), let materialFlags = reader.u16(start + 2),
                  materialFlags & ~UInt16(1) == 0,
                  let r = reader.f32(start + 4), let g = reader.f32(start + 8),
                  let b = reader.f32(start + 12), let metallic = reader.f32(start + 16),
                  let roughness = reader.f32(start + 20), let baseReference = reader.u16(start + 24),
                  let dataReference = reader.u16(start + 26), let normalReference = reader.u16(start + 28),
                  let materialReserved = reader.u16(start + 30), materialReserved == 0 else {
                throw StaticMeshPackError.malformed
            }
            let normalScale: Float
            if inputVersion >= 3 {
                guard let decodedScale = reader.f32(start + 32) else { throw StaticMeshPackError.malformed }
                normalScale = decodedScale
            } else {
                normalScale = 1
            }
            let emissiveFactor: SIMD3<Float>
            if inputVersion >= 4 {
                guard let r = reader.f32(start + 36), let g = reader.f32(start + 40),
                      let b = reader.f32(start + 44) else { throw StaticMeshPackError.malformed }
                emissiveFactor = [r, g, b]
            } else {
                emissiveFactor = .zero
            }
            let clearcoatFactor: Float
            let clearcoatRoughnessFactor: Float
            if inputVersion >= 5 {
                guard let decodedFactor = reader.f32(start + 48),
                      let decodedRoughness = reader.f32(start + 52) else {
                    throw StaticMeshPackError.malformed
                }
                clearcoatFactor = decodedFactor
                clearcoatRoughnessFactor = decodedRoughness
            } else {
                clearcoatFactor = 0
                clearcoatRoughnessFactor = 0
            }
            let hasFactors = materialFlags & 1 != 0
            guard hasFactors || (metallic.bitPattern == 0 && roughness.bitPattern == 0) else {
                throw StaticMeshPackError.malformed
            }
            let factors: SceneMesh.MetallicRoughness?
            if hasFactors {
                guard let parsed = SceneMesh.MetallicRoughness(metallic: metallic, roughness: roughness) else {
                    throw StaticMeshPackError.invalidMesh
                }
                factors = parsed
            } else {
                factors = nil
            }

            func resolve(_ reference: UInt16, as expected: ImageKind) throws -> DecodedImage? {
                guard reference != noImage else { return nil }
                let imageIndex = Int(reference)
                guard imageIndex < decodedImages.count,
                      decodedImages[imageIndex].kind == expected else { throw StaticMeshPackError.invalidMesh }
                referencedImages.insert(imageIndex)
                return decodedImages[imageIndex]
            }
            let baseColor: SceneMesh.BaseColor?
            if let resolved = try resolve(baseReference, as: .baseColor) {
                guard case let .baseColor(image) = resolved else { throw StaticMeshPackError.invalidMesh }
                baseColor = image
            } else { baseColor = nil }
            let metallicRoughnessMap: SceneMesh.LinearTexture?
            if let resolved = try resolve(dataReference, as: .metallicRoughness) {
                guard case let .metallicRoughness(image) = resolved else { throw StaticMeshPackError.invalidMesh }
                metallicRoughnessMap = image
            } else { metallicRoughnessMap = nil }
            let normalMap: SceneMesh.LinearTexture?
            if let resolved = try resolve(normalReference, as: .normal) {
                guard case let .normal(image) = resolved else { throw StaticMeshPackError.invalidMesh }
                normalMap = image
            } else { normalMap = nil }
            guard let material = SceneMesh.Material(
                handle: .init(rawValue: id), linearColor: [r, g, b], baseColor: baseColor,
                metallicRoughness: factors, metallicRoughnessMap: metallicRoughnessMap,
                normalMap: normalMap, normalScale: normalScale,
                emissiveFactor: emissiveFactor, clearcoatFactor: clearcoatFactor,
                clearcoatRoughnessFactor: clearcoatRoughnessFactor) else {
                throw StaticMeshPackError.invalidMesh
            }
            materials.append(material)
        }
        guard referencedImages.count == decodedImages.count else { throw StaticMeshPackError.invalidMesh }

        var vertices = [SceneMesh.Vertex]()
        vertices.reserveCapacity(vertexEntry.count)
        var foundMissingTangent = false
        var foundPresentTangent = false
        for index in 0..<vertexEntry.count {
            let start = vertexEntry.offset + index * Int(SectionType.vertices.recordSize)
            guard let px = reader.f32(start), let py = reader.f32(start + 4),
                  let pz = reader.f32(start + 8), let nx = reader.f32(start + 12),
                  let ny = reader.f32(start + 16), let nz = reader.f32(start + 20),
                  let u = reader.f32(start + 24), let v = reader.f32(start + 28),
                  let tx = reader.f32(start + 32), let ty = reader.f32(start + 36),
                  let tz = reader.f32(start + 40), let tw = reader.f32(start + 44) else {
                throw StaticMeshPackError.malformed
            }
            let tangent: SIMD4<Float>?
            if flags == 1 || (flags == 2 && tw != 0) {
                tangent = [tx, ty, tz, tw]
            } else {
                guard tx.bitPattern == 0, ty.bitPattern == 0,
                      tz.bitPattern == 0, tw.bitPattern == 0 else { throw StaticMeshPackError.malformed }
                tangent = nil
            }
            if tangent == nil { foundMissingTangent = true } else { foundPresentTangent = true }
            vertices.append(SceneMesh.Vertex(position: [px, py, pz], normal: [nx, ny, nz],
                                              uv: [u, v], tangent: tangent))
        }
        guard flags != 2 || (foundMissingTangent && foundPresentTangent) else {
            throw StaticMeshPackError.malformed
        }

        var indices = [UInt16]()
        indices.reserveCapacity(indexEntry.count)
        for index in 0..<indexEntry.count {
            guard let value = reader.u16(indexEntry.offset + index * 2) else {
                throw StaticMeshPackError.malformed
            }
            indices.append(value)
        }

        var submeshes = [SceneMesh.Submesh]()
        submeshes.reserveCapacity(submeshEntry.count)
        for index in 0..<submeshEntry.count {
            let start = submeshEntry.offset + index * Int(SectionType.submeshes.recordSize)
            guard let rawIndexStart = reader.u32(start), let rawIndexCount = reader.u32(start + 4),
                  let material = reader.u16(start + 8), let submeshReserved = reader.u16(start + 10),
                  submeshReserved == 0, rawIndexStart <= UInt32(indexEntry.count),
                  rawIndexCount > 0, rawIndexCount <= UInt32(indexEntry.count) - rawIndexStart,
                  let submesh = SceneMesh.Submesh(
                    indexRange: Int(rawIndexStart)..<(Int(rawIndexStart) + Int(rawIndexCount)),
                    material: .init(rawValue: material)) else { throw StaticMeshPackError.invalidMesh }
            submeshes.append(submesh)
        }
        guard let mesh = SceneMesh(vertices: vertices, indices: indices,
                                   materials: materials, submeshes: submeshes) else {
            throw StaticMeshPackError.invalidMesh
        }
        return mesh
    }

    private static func align(_ value: Int) -> Int {
        (value + 7) & ~7
    }

    private static func append(_ value: UInt16, to data: inout Data) {
        data.append(UInt8(truncatingIfNeeded: value))
        data.append(UInt8(truncatingIfNeeded: value >> 8))
    }

    private static func append(_ value: UInt32, to data: inout Data) {
        data.append(UInt8(truncatingIfNeeded: value))
        data.append(UInt8(truncatingIfNeeded: value >> 8))
        data.append(UInt8(truncatingIfNeeded: value >> 16))
        data.append(UInt8(truncatingIfNeeded: value >> 24))
    }

    private static func append(_ value: Float, to data: inout Data) {
        append(value.bitPattern, to: &data)
    }

    private static func bytes(_ value: UInt32) -> [UInt8] {
        [UInt8(truncatingIfNeeded: value), UInt8(truncatingIfNeeded: value >> 8),
         UInt8(truncatingIfNeeded: value >> 16), UInt8(truncatingIfNeeded: value >> 24)]
    }

    private static func crc32<Bytes: Sequence>(_ bytes: Bytes) -> UInt32 where Bytes.Element == UInt8 {
        var value: UInt32 = 0xFFFF_FFFF
        for byte in bytes {
            let index = Int((value ^ UInt32(byte)) & 0xFF)
            value = (value >> 8) ^ crcTable[index]
        }
        return value ^ 0xFFFF_FFFF
    }
}
