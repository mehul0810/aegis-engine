import AegisAssets
import AegisCore
import Foundation
import XCTest

final class StaticMeshBinaryPackTests: XCTestCase {
    func testBinaryRoundTripPreservesMaterialImageOwnershipAndIsDeterministic() throws {
        let mesh = try texturedMesh()
        let encoded = try StaticMeshBinaryPack.encode(mesh)
        XCTAssertLessThanOrEqual(encoded.count, StaticMeshBinaryPack.maximumBytes)
        XCTAssertEqual(Array(encoded.prefix(8)), Array("AEGISMSH".utf8))
        XCTAssertEqual(readUInt16(at: 8, from: encoded), StaticMeshBinaryPack.version)
        XCTAssertEqual(try StaticMeshBinaryPack.encode(mesh), encoded)
        XCTAssertEqual(try StaticMeshPack.decode(encoded), mesh)

        for version in [UInt16(1), 2] {
            let legacyVersion = legacyContainerVersion(version, from: encoded)
            XCTAssertEqual(try StaticMeshPack.decode(legacyVersion), mesh,
                           "The V3 decoder must retain V1 and V2 container compatibility.")
        }
    }

    func testBinaryRoundTripPreservesMixedOptionalTangentFrames() throws {
        let vertices = [
            SceneMesh.Vertex(position: [0, 0, 0], normal: [0, 0, 1], tangent: [1, 0, 0, 1]),
            SceneMesh.Vertex(position: [1, 0, 0], normal: [0, 0, 1]),
            SceneMesh.Vertex(position: [0, 1, 0], normal: [0, 0, 1], tangent: [1, 0, 0, 1]),
        ]
        let mesh = try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0, 1, 2],
                                           linearColor: [0.7, 0.6, 0.5]))
        let encoded = try StaticMeshBinaryPack.encode(mesh)
        XCTAssertEqual(readUInt16(at: 14, from: encoded), 2)
        XCTAssertEqual(try StaticMeshPack.decode(encoded), mesh)
    }

    func testBinaryV3PreservesLargeFiniteNormalScale() throws {
        let mesh = try texturedMesh(normalScale: .greatestFiniteMagnitude)
        let encoded = try StaticMeshBinaryPack.encode(mesh)
        XCTAssertEqual(readUInt16(at: 8, from: encoded), 3)
        XCTAssertEqual(try StaticMeshPack.decode(encoded), mesh)
    }

    func testLegacyV1ThroughV4JSONRemainReadableAndCanBeConvertedToBinary() throws {
        let legacy = try JSONSerialization.data(withJSONObject: [
            "version": 1,
            "vertices": [[0, 0, 0, 0, 0, 1], [1, 0, 0, 0, 0, 1], [0, 1, 0, 0, 0, 1]],
            "indices": [0, 1, 2],
            "linearColor": [0.3, 0.5, 0.7],
        ])
        let vertices = [[0, 0, 0, 0, 0, 1, 0, 0],
                        [1, 0, 0, 0, 0, 1, 1, 0],
                        [0, 1, 0, 0, 0, 1, 0, 1]]
        let color = ["width": 1, "height": 1,
                     "srgbRGBA": Data([220, 80, 30, 255]).base64EncodedString()] as [String: Any]
        let linear = ["width": 1, "height": 1,
                      "linearRGBA": Data([128, 128, 255, 255]).base64EncodedString()] as [String: Any]
        let common: [String: Any] = ["vertices": vertices, "indices": [0, 1, 2],
                                     "linearColor": [0.3, 0.5, 0.7]]
        let v2 = try JSONSerialization.data(withJSONObject:
            common.merging(["version": 2, "baseColor": color]) { _, new in new })
        let v3 = try JSONSerialization.data(withJSONObject:
            common.merging(["version": 3, "metallicRoughness": ["metallic": 0.25, "roughness": 0.75]]) {
                _, new in new
            })
        let tangentVertices = vertices.map { $0 + [1, 0, 0, 1] }
        let v4 = try JSONSerialization.data(withJSONObject: [
            "version": 4, "vertices": tangentVertices, "indices": [0, 1, 2],
            "linearColor": [0.3, 0.5, 0.7],
            "metallicRoughness": ["metallic": 0.25, "roughness": 0.75],
            "normalMap": linear,
        ])
        for legacyVersion in [legacy, v2, v3, v4] {
            let mesh = try StaticMeshPack.decode(legacyVersion)
            XCTAssertEqual(try StaticMeshPack.decode(StaticMeshBinaryPack.encode(mesh)), mesh)
            XCTAssertEqual(try StaticMeshPack.decode(legacyVersion), mesh)
        }
        XCTAssertNil(try StaticMeshPack.decode(legacy).metallicRoughness)
    }

    func testBinaryRejectsChecksumHeaderAndDirectoryCorruption() throws {
        let pack = try StaticMeshBinaryPack.encode(texturedMesh())
        var checksumDamage = pack
        checksumDamage[checksumDamage.count - 1] ^= 0x80
        XCTAssertThrowsError(try StaticMeshPack.decode(checksumDamage)) {
            XCTAssertEqual($0 as? StaticMeshPackError, .malformed)
        }

        var unsupported = pack
        write(UInt16(4), at: 8, in: &unsupported)
        XCTAssertThrowsError(try StaticMeshPack.decode(unsupported)) {
            XCTAssertEqual($0 as? StaticMeshPackError, .unsupportedVersion(4))
        }

        var badFlags = pack
        write(UInt16(2), at: 14, in: &badFlags)
        XCTAssertThrowsError(try StaticMeshPack.decode(badFlags)) {
            XCTAssertEqual($0 as? StaticMeshPackError, .malformed)
        }

        var reservedFlagCombination = pack
        write(UInt16(3), at: 14, in: &reservedFlagCombination)
        XCTAssertThrowsError(try StaticMeshPack.decode(reservedFlagCombination)) {
            XCTAssertEqual($0 as? StaticMeshPackError, .malformed)
        }

        var badOffset = pack
        write(UInt32(0), at: 36, in: &badOffset)
        repairChecksum(&badOffset)
        XCTAssertThrowsError(try StaticMeshPack.decode(badOffset)) {
            XCTAssertEqual($0 as? StaticMeshPackError, .malformed)
        }

        var oversizedCount = pack
        write(UInt32.max, at: 44, in: &oversizedCount)
        repairChecksum(&oversizedCount)
        XCTAssertThrowsError(try StaticMeshPack.decode(oversizedCount)) {
            XCTAssertEqual($0 as? StaticMeshPackError, .malformed)
        }
    }

    func testBinaryEncoderDeduplicatesSharedImagesAndEnforcesAggregateBudget() throws {
        let mapData = [UInt8](repeating: 255, count: 256 * 256 * 4)
        let map = try XCTUnwrap(SceneMesh.BaseColor(width: 256, height: 256, rgba: mapData))
        let vertices = [
            SceneMesh.Vertex(position: [0, 0, 0], normal: [0, 0, 1]),
            SceneMesh.Vertex(position: [1, 0, 0], normal: [0, 0, 1]),
            SceneMesh.Vertex(position: [0, 1, 0], normal: [0, 0, 1]),
            SceneMesh.Vertex(position: [1, 1, 0], normal: [0, 0, 1]),
        ]
        let submeshes = [
            try XCTUnwrap(SceneMesh.Submesh(indexRange: 0..<3, material: .init(rawValue: 1))),
            try XCTUnwrap(SceneMesh.Submesh(indexRange: 3..<6, material: .init(rawValue: 2))),
        ]
        let sharedMaterials = [
            try XCTUnwrap(SceneMesh.Material(handle: .init(rawValue: 1), linearColor: [1, 0, 0], baseColor: map)),
            try XCTUnwrap(SceneMesh.Material(handle: .init(rawValue: 2), linearColor: [0, 0, 1], baseColor: map)),
        ]
        let sharedMesh = try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0, 1, 2, 1, 3, 2],
                                                 materials: sharedMaterials, submeshes: submeshes))
        let sharedPack = try StaticMeshBinaryPack.encode(sharedMesh)
        XCTAssertEqual(readUInt32(at: 32 + 4 * 20 + 12, from: sharedPack), 1,
                       "Equal maps referenced by multiple materials should share one image record.")
        XCTAssertEqual(try StaticMeshPack.decode(sharedPack), sharedMesh)

        var secondMapData = [UInt8](repeating: 0, count: 1_024 * 1_024 * 4)
        for offset in stride(from: 0, to: secondMapData.count, by: 4) {
            secondMapData[offset + 1] = 255
            secondMapData[offset + 3] = 255
        }
        let secondMap = try XCTUnwrap(SceneMesh.BaseColor(width: 1_024, height: 1_024, rgba: secondMapData))
        let materials = [
            try XCTUnwrap(SceneMesh.Material(handle: .init(rawValue: 1), linearColor: [1, 0, 0], baseColor: map)),
            try XCTUnwrap(SceneMesh.Material(handle: .init(rawValue: 2), linearColor: [0, 0, 1], baseColor: secondMap)),
        ]
        let mesh = try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0, 1, 2, 1, 3, 2],
                                           materials: materials, submeshes: submeshes))
        XCTAssertThrowsError(try StaticMeshBinaryPack.encode(mesh)) {
            XCTAssertEqual($0 as? StaticMeshPackError, .tooLarge)
        }
    }

    func testExpandedImageBudgetsLoadFromBinaryAboveLegacyJSONLimit() throws {
        func linearTexture(_ width: Int, _ height: Int, _ rgba: [UInt8]) throws -> SceneMesh.LinearTexture {
            var pixels = [UInt8]()
            pixels.reserveCapacity(width * height * 4)
            for _ in 0..<(width * height) { pixels.append(contentsOf: rgba) }
            return try XCTUnwrap(SceneMesh.LinearTexture(width: width, height: height, rgba: pixels))
        }

        let material = try XCTUnwrap(SceneMesh.Material(
            handle: .init(rawValue: 1), linearColor: [1, 0, 0],
            baseColor: baseColorMap(width: 1_024, height: 1_024, pixel: [220, 80, 30, 255]),
            metallicRoughness: .init(metallic: 0.3, roughness: 0.7),
            metallicRoughnessMap: linearTexture(1_024, 1_024, [0, 180, 64, 255]),
            normalMap: linearTexture(1_024, 1_024, [128, 128, 255, 255])))
        let vertices = [
            SceneMesh.Vertex(position: [0, 0, 0], normal: [0, 0, 1], tangent: [1, 0, 0, 1]),
            SceneMesh.Vertex(position: [1, 0, 0], normal: [0, 0, 1], tangent: [1, 0, 0, 1]),
            SceneMesh.Vertex(position: [0, 1, 0], normal: [0, 0, 1], tangent: [1, 0, 0, 1]),
        ]
        let submesh = try XCTUnwrap(SceneMesh.Submesh(indexRange: 0..<3, material: .init(rawValue: 1)))
        let mesh = try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0, 1, 2],
                                           materials: [material], submeshes: [submesh]))
        let encoded = try StaticMeshBinaryPack.encode(mesh)
        XCTAssertGreaterThan(encoded.count, StaticMeshPack.maximumBytes)
        XCTAssertLessThanOrEqual(encoded.count, StaticMeshBinaryPack.maximumBytes)
        var oversizedV1 = encoded
        write(UInt16(1), at: 8, in: &oversizedV1)
        XCTAssertThrowsError(try StaticMeshPack.decode(oversizedV1)) {
            XCTAssertEqual($0 as? StaticMeshPackError, .tooLarge)
        }

        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("aegis-binary-pack-\(UUID().uuidString).agmesh")
        defer { try? FileManager.default.removeItem(at: file) }
        try encoded.write(to: file)
        XCTAssertEqual(try StaticMeshPack.read(from: file), mesh)
    }

    private func texturedMesh(normalScale: Float = 1) throws -> SceneMesh {
        let baseColor = try XCTUnwrap(SceneMesh.BaseColor(width: 1, height: 1,
                                                         rgba: [220, 80, 30, 255]))
        let materialData = try XCTUnwrap(SceneMesh.LinearTexture(width: 1, height: 1,
                                                                 rgba: [0, 192, 64, 255]))
        let normal = try XCTUnwrap(SceneMesh.LinearTexture(width: 1, height: 1,
                                                          rgba: [128, 128, 255, 255]))
        let material = try XCTUnwrap(SceneMesh.Material(
            handle: .init(rawValue: 7), linearColor: [0.8, 0.6, 0.4], baseColor: baseColor,
            metallicRoughness: .init(metallic: 0.25, roughness: 0.75),
            metallicRoughnessMap: materialData, normalMap: normal, normalScale: normalScale))
        let vertices = [
            SceneMesh.Vertex(position: [0, 0, 0], normal: [0, 0, 1], uv: [0, 0], tangent: [1, 0, 0, 1]),
            SceneMesh.Vertex(position: [1, 0, 0], normal: [0, 0, 1], uv: [1, 0], tangent: [1, 0, 0, 1]),
            SceneMesh.Vertex(position: [0, 1, 0], normal: [0, 0, 1], uv: [0, 1], tangent: [1, 0, 0, 1]),
        ]
        let submesh = try XCTUnwrap(SceneMesh.Submesh(indexRange: 0..<3, material: .init(rawValue: 7)))
        return try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0, 1, 2],
                                       materials: [material], submeshes: [submesh]))
    }

    private func baseColorMap(width: Int, height: Int, pixel: [UInt8]) throws -> SceneMesh.BaseColor {
        var pixels = [UInt8]()
        pixels.reserveCapacity(width * height * 4)
        for _ in 0..<(width * height) { pixels.append(contentsOf: pixel) }
        return try XCTUnwrap(SceneMesh.BaseColor(width: width, height: height, rgba: pixels))
    }

    private func write(_ value: UInt16, at offset: Int, in data: inout Data) {
        data[offset] = UInt8(truncatingIfNeeded: value)
        data[offset + 1] = UInt8(truncatingIfNeeded: value >> 8)
    }

    private func readUInt16(at offset: Int, from data: Data) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private func readUInt32(at offset: Int, from data: Data) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    private func write(_ value: UInt32, at offset: Int, in data: inout Data) {
        for byte in 0..<4 {
            data[offset + byte] = UInt8(truncatingIfNeeded: value >> (byte * 8))
        }
    }

    private func legacyContainerVersion(_ version: UInt16, from encoded: Data) -> Data {
        precondition(version == 1 || version == 2)
        var result = encoded
        let directoryOffset = 32
        let directoryEntrySize = 20
        let entryCount = Int(readUInt16(at: 12, from: encoded))
        guard let materialsEntry = (0..<entryCount).map({ directoryOffset + $0 * directoryEntrySize })
            .first(where: { readUInt16(at: $0, from: encoded) == 3 }) else {
            preconditionFailure("The fixture must include its material section.")
        }
        let materialOffset = Int(readUInt32(at: materialsEntry + 4, from: encoded))
        let materialLength = Int(readUInt32(at: materialsEntry + 8, from: encoded))
        let materialCount = Int(readUInt32(at: materialsEntry + 12, from: encoded))
        let scaleBytesToRemove = materialCount * 4
        let legacyMaterialLength = materialCount * 32
        let align: (Int) -> Int = { ($0 + 7) & ~7 }
        let oldAlignedEnd = align(materialOffset + materialLength)
        let newAlignedEnd = align(materialOffset + legacyMaterialLength)
        let bytesToRemove = oldAlignedEnd - newAlignedEnd
        for index in (0..<materialCount).reversed() {
            let scaleStart = materialOffset + index * 36 + 32
            result.removeSubrange(scaleStart..<(scaleStart + 4))
        }
        let legacyMaterialEnd = materialOffset + legacyMaterialLength
        let shiftedOldAlignedEnd = oldAlignedEnd - scaleBytesToRemove
        if legacyMaterialEnd < shiftedOldAlignedEnd {
            result.removeSubrange(legacyMaterialEnd..<shiftedOldAlignedEnd)
        }
        for index in 0..<entryCount {
            let entry = directoryOffset + index * directoryEntrySize
            let type = readUInt16(at: entry, from: encoded)
            let offset = Int(readUInt32(at: entry + 4, from: encoded))
            if type == 3 {
                write(UInt32(legacyMaterialLength), at: entry + 8, in: &result)
                write(UInt32(32), at: entry + 16, in: &result)
            } else if offset > materialOffset {
                write(UInt32(offset - bytesToRemove), at: entry + 4, in: &result)
            }
        }
        write(version, at: 8, in: &result)
        write(UInt32(result.count), at: 16, in: &result)
        repairChecksum(&result)
        return result
    }

    private func repairChecksum(_ data: inout Data) {
        let checksum = crc32(Array(data.dropFirst(32)))
        write(checksum, at: 28, in: &data)
    }

    private func crc32(_ bytes: [UInt8]) -> UInt32 {
        var value: UInt32 = 0xFFFF_FFFF
        for byte in bytes {
            value ^= UInt32(byte)
            for _ in 0..<8 {
                value = (value & 1) == 0 ? value >> 1 : (value >> 1) ^ 0xEDB8_8320
            }
        }
        return value ^ 0xFFFF_FFFF
    }
}
