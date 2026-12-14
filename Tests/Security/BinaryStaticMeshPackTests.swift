import AegisAssets
import AegisCore
import Foundation
import CryptoKit
import XCTest

final class BinaryStaticMeshPackTests: XCTestCase {
    @MainActor
    func testIndexedCookedMeshReplay() async throws {
        let mesh = try fixture(textureSize: 64)
        let bytes = try StaticMeshPack.encodeBinary(mesh)
        let compressed = try (bytes as NSData).compressed(using: .lzfse) as Data
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try bytes.write(to: root.appendingPathComponent("standalone"))
        let archive = bytes + compressed
        try archive.write(to: root.appendingPathComponent("archive"))
        var configuration = try XCTUnwrap(EngineJobSystemConfiguration(
            maximumConcurrentJobs: 1, maximumQueuedJobs: 4,
            maximumOutstandingMemoryBytes: 1 << 20, reservedUserInitiatedQueueSlots: 1))
        configuration.prioritizesQoS = true
        let jobs = EngineJobSystem(configuration: configuration)
        let store = try AssetFileStore(root: root, entries: [
            .init(identifier: 1, relativePath: "standalone", byteCount: bytes.count, sha256: digest),
            .init(identifier: 2, relativePath: "archive", byteCount: bytes.count, sha256: digest,
                  archiveRange: .init(offset: Int64(bytes.count), storedByteCount: compressed.count,
                                      archiveByteCount: Int64(archive.count), encoding: .lzfse(storedSHA256: SHA256.hash(data: compressed))))
        ], jobs: jobs)
        for id: UInt64 in [1, 2] {
            var reads = [UInt64](), parses = [UInt64]()
            var over = 0
            for sample in -2..<60 {
                let start = DispatchTime.now().uptimeNanoseconds
                let data = try await store.read(id, qos: .userInitiated)
                let loaded = DispatchTime.now().uptimeNanoseconds
                let decoded = try StaticMeshPack.decode(data)
                let end = DispatchTime.now().uptimeNanoseconds
                XCTAssertEqual(decoded, mesh)
                if sample >= 0 {
                    reads.append((loaded - start) / 1000)
                    parses.append((end - loaded) / 1000)
                    if end - start > 16_670_000 { over += 1 }
                }
            }
            reads.sort()
            parses.sort()
            print("Cooked replay id=\(id) bytes=\(bytes.count) compressed=\(compressed.count) " +
                  "readUS=\(reads[56])/\(reads[59]) parseUS=\(parses[56])/\(parses[59]) " +
                  "over=\(over) reservedPeak=\(jobs.metrics.peakReservedMemoryBytes)")
        }
        _ = await jobs.shutdown()
        XCTAssertEqual(jobs.metrics.reservedMemoryBytes, 0)
        XCTAssertLessThanOrEqual(jobs.metrics.peakReservedMemoryBytes, 1 << 20)
    }

    private func fixture(textureSize: Int = 1, normalScale: Float = 1,
                         emissiveFactor: SIMD3<Float> = .zero) throws -> SceneMesh {
        let pixels = Array(repeating: UInt8(128), count: textureSize * textureSize * 4)
        let base = try XCTUnwrap(SceneMesh.BaseColor(width: textureSize, height: textureSize, rgba: pixels))
        let linear = try XCTUnwrap(SceneMesh.LinearTexture(width: textureSize, height: textureSize, rgba: pixels))
        let factors = try XCTUnwrap(SceneMesh.MetallicRoughness(metallic: 0.9, roughness: 0.3))
        let mapped = try XCTUnwrap(SceneMesh.Material(handle: .init(rawValue: 42), linearColor: [1, 0.2, 0],
                                                      baseColor: base, metallicRoughness: factors,
                                                      metallicRoughnessMap: linear, normalMap: linear,
                                                      normalScale: normalScale,
                                                      emissiveFactor: emissiveFactor))
        let plain = try XCTUnwrap(SceneMesh.Material(handle: .init(rawValue: 4), linearColor: [0.1, 0.4, 0.9]))
        let vertices = [
            SceneMesh.Vertex(position: [0, 0, 0], normal: [0, 0, 1], tangent: [1, 0, 0, -1]),
            SceneMesh.Vertex(position: [1, 0, 0], normal: [0, 0, 1], uv: [1, 0], tangent: [1, 0, 0, -1]),
            SceneMesh.Vertex(position: [1, 1, 0], normal: [0, 0, 1], uv: [1, 1], tangent: [1, 0, 0, -1]),
            SceneMesh.Vertex(position: [0, 1, 0], normal: [0, 0, 1], uv: [0, 1], tangent: [1, 0, 0, 1])
        ]
        let first = try XCTUnwrap(SceneMesh.Submesh(indexRange: 0..<3, material: mapped.handle))
        let second = try XCTUnwrap(SceneMesh.Submesh(indexRange: 3..<6, material: plain.handle))
        return try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0, 1, 2, 0, 2, 3],
                                       materials: [mapped, plain], submeshes: [first, second]))
    }

    func testBinaryRoundTripsAllMaterialChannelsAndFileLoading() throws {
        let mesh = try fixture()
        let data = try StaticMeshPack.encodeBinary(mesh)
        XCTAssertEqual(data, try StaticMeshPack.encodeBinary(mesh))
        XCTAssertEqual(Array(data.prefix(18)),
                       Array("AEGMSHBN".utf8) + [1, 0, 4, 0, 6, 0, 2, 0, 2, 0])
        XCTAssertEqual(try StaticMeshPack.decode(data), mesh)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let output = directory.appendingPathComponent("fixture.meshbin")
        try data.write(to: output)
        XCTAssertEqual(try StaticMeshPack.read(from: output), mesh)
    }

    func testVersionTwoPreservesNonDefaultNormalScale() throws {
        let mesh = try fixture(normalScale: 3.5)
        let data = try StaticMeshPack.encodeBinary(mesh)
        XCTAssertEqual(UInt16(data[8]) | (UInt16(data[9]) << 8), 2)
        XCTAssertEqual(try StaticMeshPack.decode(data), mesh)
    }

    func testVersionThreePreservesEmissiveFactorAndNormalStrength() throws {
        let mesh = try fixture(normalScale: 2.5, emissiveFactor: [0.1, 0.4, 0.9])
        let data = try StaticMeshPack.encodeBinary(mesh)
        XCTAssertEqual(UInt16(data[8]) | (UInt16(data[9]) << 8), 3)
        XCTAssertEqual(try StaticMeshPack.decode(data), mesh)
    }

    func testTruncatedAndOverBudgetBinaryAreRejected() throws {
        let data = try StaticMeshPack.encodeBinary(fixture())
        for size in 0..<data.count {
            XCTAssertThrowsError(try StaticMeshPack.decode(Data(data.prefix(size))), "Accepted \(size) bytes")
        }
        XCTAssertThrowsError(try StaticMeshPack.decode(data + Data([0]))) {
            XCTAssertEqual($0 as? StaticMeshPackError, .malformed)
        }
        XCTAssertThrowsError(try StaticMeshPack.encodeBinary(fixture(textureSize: 256))) {
            XCTAssertEqual($0 as? StaticMeshPackError, .tooLarge)
        }
    }

    func testRejectsUnsupportedVersionCountsIndicesAndTextureSizes() throws {
        let encoded = try StaticMeshPack.encodeBinary(fixture())
        let firstIndex = 18 + 4 * 48
        let firstMaterial = firstIndex + 6 * 2 + 2 * 6
        for (offset, replacement, error) in [
            (8, 5, StaticMeshPackError.unsupportedVersion(5)),
            (10, 0, .invalidMesh),
            (firstIndex, 9, .invalidMesh),
            (firstMaterial + 2, 16, .invalidMesh),
            (firstMaterial + 16 + 8, 0, .invalidMesh)
        ] {
            var changed = encoded
            changed[offset] = UInt8(replacement)
            XCTAssertThrowsError(try StaticMeshPack.decode(changed)) {
                XCTAssertEqual($0 as? StaticMeshPackError, error)
            }
        }
    }
}
