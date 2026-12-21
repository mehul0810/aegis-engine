@testable import AegisAssets
import AegisCore
import Foundation
import XCTest

final class StaticMeshPackTests: XCTestCase {
    func testPayloadRejectsSizeChangesAfterPreflight() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let bytes = Data(repeating: 42, count: 131_073)
        try bytes.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        func read(_ size: Int, _ limit: Int) throws -> Data {
            try StaticMeshPack.readPayload(file.fileDescriptor, fileSize: size, readLimit: limit)
        }
        XCTAssertEqual(try read(bytes.count, bytes.count), bytes)
        XCTAssertThrowsError(try read(bytes.count + 1, bytes.count + 1)) {
            XCTAssertEqual($0 as? StaticMeshPackError, .malformed)
        }
        XCTAssertThrowsError(try read(bytes.count - 1, bytes.count)) {
            XCTAssertEqual($0 as? StaticMeshPackError, .malformed)
        }
        XCTAssertThrowsError(try read(bytes.count - 1, bytes.count - 1)) {
            XCTAssertEqual(($0 as? StaticMeshPackReadError)?.actualBytes, bytes.count)
        }
        XCTAssertThrowsError(try read(Int.max, Int.max))
    }

    func testBudgetedFileDecodeRejectsBeforeOpenAndReleasesOnAllPaths() throws {
        let budget = ResourceResidencyBudget(limits: try XCTUnwrap(.init(
            maximumDecodePeakEstimatedBytes: 128, maximumStagingEstimatedBytes: 0,
            maximumResidentEstimatedBytes: 0, maximumInFlightRetirementEstimatedBytes: 0,
            maximumTotalEstimatedBytes: 128, maximumTotalLogicalBytes: 0, maximumLiveLeaseCount: 2)))
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("aegis-budgeted-decode-\(UUID().uuidString).mesh")
        defer { try? FileManager.default.removeItem(at: file) }
        let retained = try budget.admit(try XCTUnwrap(.init(logicalByteCount: 0, estimatedByteCount: 80)),
                                        to: .decodePeak)
        XCTAssertThrowsError(try StaticMeshPack.read(from: file, decodeBudget: budget,
                                                      estimatedDecodePeakBytes: 64)) {
            XCTAssertEqual($0 as? ResourceResidencyBudgetError,
                           .phaseBudgetExceeded(phase: .decodePeak, requiredEstimatedByteCount: 144, limit: 128))
        }
        XCTAssertEqual(budget.snapshot.decodePeak.estimatedByteCount, 80)
        XCTAssertTrue(budget.release(retained))

        XCTAssertThrowsError(try StaticMeshPack.read(from: file, decodeBudget: budget,
                                                      estimatedDecodePeakBytes: 0)) {
            XCTAssertEqual($0 as? StaticMeshPackDecodeBudgetError, .invalidEstimate)
        }
        XCTAssertThrowsError(try StaticMeshPack.read(from: file, decodeBudget: budget,
                                                      estimatedDecodePeakBytes: 64))
        XCTAssertEqual(budget.snapshot.liveLeaseCount, 0)
        try Data("malformed".utf8).write(to: file)
        XCTAssertThrowsError(try StaticMeshPack.read(from: file, decodeBudget: budget,
                                                      estimatedDecodePeakBytes: 64)) {
            XCTAssertEqual($0 as? StaticMeshPackError, .malformed)
        }
        XCTAssertEqual(budget.snapshot.liveLeaseCount, 0)
        try bytes().write(to: file)
        let mesh = try StaticMeshPack.read(from: file, decodeBudget: budget, estimatedDecodePeakBytes: 64)
        XCTAssertEqual(mesh.vertices.count, 3)
        XCTAssertEqual(budget.snapshot.decodePeak.peakEstimatedByteCount, 80)
        XCTAssertEqual(budget.snapshot.currentEstimatedByteCount, 0)
        XCTAssertEqual(budget.snapshot.liveLeaseCount, 0)
    }

    func testOptionalDecodeChecksPeakAndFreshnessBeforeReadingAndStillEnforcesLedger() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let peak = 4 << 20
        let budget = ResourceResidencyBudget(limits: try XCTUnwrap(.init(
            maximumDecodePeakEstimatedBytes: peak, maximumStagingEstimatedBytes: 0,
            maximumResidentEstimatedBytes: 4096, maximumInFlightRetirementEstimatedBytes: 0,
            maximumTotalEstimatedBytes: peak, maximumTotalLogicalBytes: 4096, maximumLiveLeaseCount: 2)))
        var policy = ResourcePressurePolicy(configuration: try XCTUnwrap(.init(
            budgetLimits: budget.limits, engineEstimateThresholds: XCTUnwrap(.init(
                lowWaterBytes: 100, warningBytes: 200, criticalBytes: 300)),
            maximumOptionalAdmissionEstimatedBytes: UInt64(peak), maximumResidencyReductionEstimatedBytes: 4096,
            minimumRecoverySamples: 2, recoveryCooldownNanoseconds: 1)))
        let grant = policy.evaluate(.init(residency: budget.snapshot, systemPressure: .normal,
                                          monotonicTimeNanoseconds: 10))
        func load(_ decision: ResourcePressurePolicy.Decision, _ now: UInt64) throws -> StaticMeshPack.ResidentMesh? {
            try StaticMeshPack.readOptionalResident(from: file, budget: budget, estimatedDecodePeakBytes: peak,
                estimatedResidentBytes: 4096, pressure: decision, atMonotonicTimeNanoseconds: now,
                maximumSampleAgeNanoseconds: 5)
        }
        // No file yet. Stale, future, insufficient and critical grants must not touch it.
        XCTAssertNil(try load(grant, 9))
        XCTAssertNil(try load(grant, 16))
        XCTAssertNil(try load(grant.limitingOptionalAdmission(to: UInt64(peak - 1)), 10))
        let critical = policy.evaluate(.init(residency: budget.snapshot, systemPressure: .critical,
                                             monotonicTimeNanoseconds: 11))
        XCTAssertNil(try load(critical, 11))
        XCTAssertEqual(budget.snapshot.peakLiveLeaseCount, 0)
        let held = try budget.admit(XCTUnwrap(.init(logicalByteCount: 0, estimatedByteCount: 1)), to: .resident)
        XCTAssertThrowsError(try load(grant, 15)) {
            XCTAssertEqual($0 as? ResourceResidencyBudgetError,
                           .totalEstimatedBudgetExceeded(requiredEstimatedByteCount: peak + 1, limit: peak))
        }
        XCTAssertTrue(budget.release(held))
        try Data("bad".utf8).write(to: file)
        XCTAssertThrowsError(try load(grant, 15)) { XCTAssertEqual($0 as? StaticMeshPackError, .malformed) }
        XCTAssertEqual(budget.snapshot.liveLeaseCount, 0)
        try bytes().write(to: file)
        XCTAssertEqual(try load(grant, 15)?.mesh.vertices.count, 3)
        XCTAssertEqual(budget.snapshot.liveLeaseCount, 0)
    }

    func testResidentMeshUsesOneLeaseAndDenialPreservesThePriorOwner() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let peak = 4 << 20
        let budget = ResourceResidencyBudget(limits: try XCTUnwrap(.init(
            maximumDecodePeakEstimatedBytes: peak, maximumStagingEstimatedBytes: 0,
            maximumResidentEstimatedBytes: 4096, maximumInFlightRetirementEstimatedBytes: 0,
            maximumTotalEstimatedBytes: peak + 4096, maximumTotalLogicalBytes: 4096, maximumLiveLeaseCount: 2)))
        func load(_ bytes: Int = 4096) throws -> StaticMeshPack.ResidentMesh {
            try StaticMeshPack.readResident(from: file, budget: budget,
                                            estimatedDecodePeakBytes: peak, estimatedResidentBytes: bytes)
        }
        for invalid in [0, -1, peak + 1] {
            XCTAssertThrowsError(try load(invalid)) {
                XCTAssertEqual($0 as? StaticMeshPackDecodeBudgetError, .invalidEstimate)
            }
        }
        XCTAssertEqual(budget.snapshot.peakLiveLeaseCount, 0)
        // No file exists yet. Preflight must reject before trying to open it.
        let full = try budget.admit(try XCTUnwrap(.init(logicalByteCount: 0, estimatedByteCount: peak)),
                                    to: .decodePeak)
        XCTAssertThrowsError(try load()) {
            XCTAssertEqual($0 as? ResourceResidencyBudgetError,
                           .phaseBudgetExceeded(phase: .decodePeak, requiredEstimatedByteCount: 2 * peak, limit: peak))
        }
        XCTAssertTrue(budget.release(full))
        XCTAssertThrowsError(try load()) {
            XCTAssertEqual(($0 as? POSIXError)?.code, .ENOENT)
        }
        XCTAssertEqual(budget.snapshot.liveLeaseCount, 0)
        let data = try bytes()
        try data.write(to: file)
        XCTAssertThrowsError(try load(1)) {
            XCTAssertEqual($0 as? StaticMeshPackDecodeBudgetError, .invalidEstimate)
        }
        XCTAssertEqual(budget.snapshot.liveLeaseCount, 0)
        var active: StaticMeshPack.ResidentMesh? = try load()
        var retained = active
        active = nil
        XCTAssertEqual(budget.snapshot.peakLiveLeaseCount, 1)
        XCTAssertEqual(budget.snapshot.peakEstimatedByteCount, peak)
        XCTAssertEqual(budget.snapshot.resident.logicalByteCount, retained?.mesh.logicalByteCount)
        XCTAssertThrowsError(try load()) {
            XCTAssertEqual($0 as? ResourceResidencyBudgetError,
                           .phaseBudgetExceeded(phase: .resident, requiredEstimatedByteCount: 8192, limit: 4096))
        }
        try Data("{".utf8).write(to: file)
        XCTAssertThrowsError(try load()) {
            XCTAssertEqual($0 as? StaticMeshPackError, .malformed)
        }
        XCTAssertEqual(budget.snapshot.liveLeaseCount, 1)
        XCTAssertEqual(budget.snapshot.currentEstimatedByteCount, 4096)
        XCTAssertEqual(budget.snapshot.decodePeak.estimatedByteCount, 0)
        XCTAssertEqual(retained?.mesh, try StaticMeshPack.decode(data))
        retained = nil
        XCTAssertEqual(budget.snapshot.liveLeaseCount, 0)
        try data.write(to: file)
        let replacement = try load()
        withExtendedLifetime(replacement) {
            XCTAssertEqual(budget.snapshot.resident.estimatedByteCount, 4096)
        }
        XCTAssertEqual(budget.snapshot.peakEstimatedByteCount, peak + 4096)
    }

    func testRejectsEveryTruncatedPrefixOfValidVersionedJSONMesh() throws {
        let valid = try bytes()
        XCTAssertLessThanOrEqual(valid.count, StaticMeshPack.maximumBytes)
        XCTAssertNoThrow(try StaticMeshPack.decode(valid))

        for byteCount in 0..<valid.count {
            XCTAssertThrowsError(try StaticMeshPack.decode(Data(valid.prefix(byteCount))),
                                 "Accepted truncated synthetic mesh input at byte count \(byteCount)")
        }
    }

    func testBoundedIndexedMesh() throws {
        let mesh = try StaticMeshPack.decode(bytes())
        XCTAssertEqual(mesh.vertices.count, 3)
        XCTAssertEqual(mesh.indices, [0, 1, 2])
        XCTAssertEqual(mesh.linearColor, [0.3, 0.5, 0.7])
    }

    func testRejectsInvalidIndexNormalTriangleAndVersion() throws {
        let bad: [[String: Any]] = [
            ["indices": [0, 1, 3]], ["indices": [0, 1, 1]], ["indices": [0, 1]],
            ["linearColor": [0, 1, 9]],
            ["vertices": [[0,0,0,0,0,0], [1,0,0,0,1,0], [0,0,1,0,1,0]]],
            ["vertices": [[1025,0,0,0,1,0], [1,0,0,0,1,0], [0,0,1,0,1,0]]],
        ]
        for mutation in bad {
            XCTAssertThrowsError(try StaticMeshPack.decode(bytes(mutation))) {
                XCTAssertEqual($0 as? StaticMeshPackError, .invalidMesh)
            }
        }
        XCTAssertThrowsError(try StaticMeshPack.decode(bytes(["version": 9]))) {
            XCTAssertEqual($0 as? StaticMeshPackError, .unsupportedVersion(9))
        }
        XCTAssertThrowsError(try StaticMeshPack.decode(Data(count: StaticMeshPack.maximumBytes + 1))) {
            XCTAssertEqual($0 as? StaticMeshPackError, .tooLarge)
        }
    }

    func testLegacyJSONTextureDimensionRemainsLimitedTo256Pixels() throws {
        let rgba = Data(repeating: 127, count: 257 * 4).base64EncodedString()
        let color: [String: Any] = ["width": 257, "height": 1, "srgbRGBA": rgba]
        let legacyV2 = [
            "version": 2,
            "vertices": [[0, 0, 0, 0, 0, 1, 0, 0], [1, 0, 0, 0, 0, 1, 1, 0],
                          [0, 1, 0, 0, 0, 1, 0, 1]],
            "indices": [0, 1, 2],
            "linearColor": [1, 1, 1],
            "baseColor": color,
        ] as [String: Any]
        let legacyData = try JSONSerialization.data(withJSONObject: legacyV2)
        XCTAssertLessThan(legacyData.count, StaticMeshPack.maximumBytes)
        XCTAssertThrowsError(try StaticMeshPack.decode(legacyData)) {
            XCTAssertEqual($0 as? StaticMeshPackError, .invalidMesh)
        }

        var multiMaterial = multiMaterialFixture()
        var materials = try XCTUnwrap(multiMaterial["materials"] as? [[String: Any]])
        materials[0]["baseColor"] = color
        multiMaterial["materials"] = materials
        let multiMaterialData = try JSONSerialization.data(withJSONObject: multiMaterial)
        XCTAssertLessThan(multiMaterialData.count, StaticMeshPack.maximumBytes)
        XCTAssertThrowsError(try StaticMeshPack.decode(multiMaterialData)) {
            XCTAssertEqual($0 as? StaticMeshPackError, .invalidMesh)
        }
    }

    func testFileReaderAppliesLegacyJSONLimitBeforeReadingTheWholeFile() throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("aegis-oversized-json-\(UUID().uuidString).mesh")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data(repeating: 0x20, count: StaticMeshPack.maximumBytes + 1).write(to: file)

        XCTAssertThrowsError(try StaticMeshPack.read(from: file)) {
            XCTAssertEqual($0 as? StaticMeshPackError, .tooLarge)
        }
    }

    func testRejectsOverLimitLegacyJSONCollectionsAndNesting() throws {
        let base: [String: Any] = [
            "version": 1,
            "vertices": [[0, 0, 0, 0, 0, 1], [1, 0, 0, 0, 0, 1], [0, 1, 0, 0, 0, 1]],
            "indices": [0, 1, 2],
            "linearColor": [0.3, 0.5, 0.7],
        ]
        var tooManyVertices = base
        var oversizedVertexRows: [Any] = Array(repeating: [0, 0, 0, 0, 0, 1],
                                               count: SceneMesh.vertexLimit)
        oversizedVertexRows.append("not a vertex row")
        tooManyVertices["vertices"] = oversizedVertexRows
        var tooWideVertex = base
        tooWideVertex["vertices"] = [[0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 1, "not a component"]]
        var tooManyIndices = base
        var oversizedIndices: [Any] = Array(repeating: 0, count: SceneMesh.indexLimit)
        oversizedIndices.append("not an index")
        tooManyIndices["indices"] = oversizedIndices
        var tooWideColor = base
        tooWideColor["linearColor"] = [0, 0, 0, "not a color component"]

        var tooManyMaterials = multiMaterialFixture()
        var oversizedMaterials: [Any] = Array(
            repeating: ["id": 7, "linearColor": [1, 1, 1]], count: SceneMesh.materialLimit
        )
        oversizedMaterials.append("not a material")
        tooManyMaterials["materials"] = oversizedMaterials
        var tooManySubmeshes = multiMaterialFixture()
        var oversizedSubmeshes: [Any] = Array(
            repeating: ["indexStart": 0, "indexCount": 3, "material": 7],
            count: SceneMesh.submeshLimit
        )
        oversizedSubmeshes.append("not a submesh")
        tooManySubmeshes["submeshes"] = oversizedSubmeshes

        var nested = String(decoding: try bytes(), as: UTF8.self)
        nested.removeLast()
        nested += ",\"ignored\":" + String(repeating: "[", count: 17)
            + "0" + String(repeating: "]", count: 17) + "}"

        let collectionPayloads = try [
            JSONSerialization.data(withJSONObject: tooManyVertices),
            JSONSerialization.data(withJSONObject: tooWideVertex),
            JSONSerialization.data(withJSONObject: tooManyIndices),
            JSONSerialization.data(withJSONObject: tooWideColor),
            JSONSerialization.data(withJSONObject: tooManyMaterials),
            JSONSerialization.data(withJSONObject: tooManySubmeshes),
        ]
        for payload in collectionPayloads {
            XCTAssertLessThanOrEqual(payload.count, StaticMeshPack.maximumBytes)
            XCTAssertThrowsError(try StaticMeshPack.decode(payload)) {
                XCTAssertEqual($0 as? StaticMeshPackError, .invalidMesh)
            }
        }
        let excessiveNesting = Data(nested.utf8)
        XCTAssertLessThanOrEqual(excessiveNesting.count, StaticMeshPack.maximumBytes)
        XCTAssertThrowsError(try StaticMeshPack.decode(excessiveNesting)) {
            XCTAssertEqual($0 as? StaticMeshPackError, .malformed)
        }
    }

    func testPreflightReadsUnicodeJSONStructureWithoutChangingEncodingSupport() throws {
        let original = try bytes()
        var source = String(decoding: original, as: UTF8.self)
        source.removeLast()
        source += ",\"ignored\":\"Ģ\"}"
        let expected = try StaticMeshPack.decode(original)
        let encodings: [(String.Encoding, [UInt8])] = [
            (.utf8, [0xEF, 0xBB, 0xBF]),
            (.utf16LittleEndian, [0xFF, 0xFE]),
            (.utf16BigEndian, [0xFE, 0xFF]),
            (.utf16LittleEndian, []),
            (.utf16BigEndian, []),
        ]
        for (encoding, byteOrderMark) in encodings {
            let text = try XCTUnwrap(source.data(using: encoding))
            let encoded = Data(byteOrderMark) + text
            do {
                let decoded = try StaticMeshPack.decode(encoded)
                XCTAssertEqual(decoded, expected)
            } catch {
                XCTFail("JSON encoding \(encoding.rawValue), BOM \(byteOrderMark): \(error)")
            }
        }

        var deepSource = String(decoding: original, as: UTF8.self)
        deepSource.removeLast()
        deepSource += ",\"ignored\":\"Ģ\",\"deep\":" + String(repeating: "[", count: 17)
            + "0" + String(repeating: "]", count: 17) + ",\"end\":\"Ģ\"}"
        let deepUTF16 = Data([0xFF, 0xFE]) + Data(try XCTUnwrap(deepSource.data(using: .utf16LittleEndian)))
        XCTAssertThrowsError(try StaticMeshPack.decode(deepUTF16)) {
            XCTAssertEqual($0 as? StaticMeshPackError, .malformed)
        }
    }

    func testLegacyJSONTokenBudgetIsBelowTheByteCap() throws {
        var source = String(decoding: try bytes(), as: UTF8.self)
        source.removeLast()
        source += ",\"ignored\":[" + Array(repeating: "0", count: 100_050).joined(separator: ",") + "]}"
        let data = Data(source.utf8)
        XCTAssertLessThan(data.count, StaticMeshPack.maximumBytes)
        XCTAssertThrowsError(try StaticMeshPack.decode(data)) {
            XCTAssertEqual($0 as? StaticMeshPackError, .malformed)
        }
    }

    func testMaximumSupportedMeshCollectionsFitTheJSONPreflightBudget() throws {
        let vertices: [[Float]] = (0..<SceneMesh.vertexLimit).map { index in
            switch index % 3 {
            case 0: return [-1, 0, 0, 0, 0, 1, 0, 0, 1, 0, 0, 1]
            case 1: return [1, 0, 0, 0, 0, 1, 1, 0, 1, 0, 0, 1]
            default: return [0, 1, 0, 0, 0, 1, 0, 1, 1, 0, 0, 1]
            }
        }
        let indices = Array(repeating: [0, 1, 2], count: SceneMesh.indexLimit / 3).flatMap { $0 }
        let normalMap: [String: Any] = [
            "width": 1,
            "height": 1,
            "linearRGBA": Data([128, 128, 255, 255]).base64EncodedString(),
        ]
        let materials: [[String: Any]] = (0..<SceneMesh.materialLimit).map { identifier in
            var material: [String: Any] = [
                "id": identifier,
                "linearColor": [1, 1, 1],
                "metallicRoughness": ["metallic": 0.25, "roughness": 0.75],
            ]
            if identifier == 0 { material["normalMap"] = normalMap }
            return material
        }
        let submeshes = (0..<SceneMesh.submeshLimit).map { index in
            ["indexStart": index * 192, "indexCount": 192, "material": index % SceneMesh.materialLimit]
        }
        let source = try JSONSerialization.data(withJSONObject: [
            "version": 5,
            "vertices": vertices,
            "indices": indices,
            "materials": materials,
            "submeshes": submeshes,
        ])

        XCTAssertLessThan(source.count, StaticMeshPack.maximumBytes)
        let mesh = try StaticMeshPack.decode(source)
        XCTAssertEqual(mesh.vertices.count, SceneMesh.vertexLimit)
        XCTAssertEqual(mesh.indices.count, SceneMesh.indexLimit)
        XCTAssertEqual(mesh.materials.count, SceneMesh.materialLimit)
        XCTAssertEqual(mesh.submeshes.count, SceneMesh.submeshLimit)
    }

    func testTexturedV2AndBounds() throws {
        let vertices: [[Double]] = [[0,0,0,0,1,0,0,0], [1,0,0,0,1,0,1,0], [0,0,1,0,1,0,0,1]]
        let sample = Data([0, 64, 128, 255]).base64EncodedString()
        let pixel: [String: Any] = ["width": 1, "height": 1, "srgbRGBA": sample]
        let v2: [String: Any] = ["version": 2, "vertices": vertices, "baseColor": pixel]
        let mesh = try StaticMeshPack.decode(bytes(v2))
        XCTAssertEqual(mesh.vertices[1].uv, [1, 0])
        XCTAssertEqual(mesh.baseColor?.rgba, [0, 64, 128, 255])
        var invalidUV = vertices
        invalidUV[0][6] = -1
        let cases: [[String: Any]] = [
            ["version": 1], ["vertices": invalidUV],
            ["baseColor": ["width": Int.max, "height": 1, "srgbRGBA": sample]],
            ["baseColor": ["width": 2, "height": 1, "srgbRGBA": sample]],
            ["baseColor": ["width": 1, "height": 1, "srgbRGBA": "!!!!!!!!"]],
        ]
        for mutation in cases {
            let invalid = v2.merging(mutation) { _, new in new }
            XCTAssertThrowsError(try StaticMeshPack.decode(bytes(invalid))) {
                XCTAssertEqual($0 as? StaticMeshPackError, .invalidMesh)
            }
        }
    }
    func testMetallicRoughnessV3IsExplicitAndValidated() throws {
        let vertices: [[Double]] = [[0,0,0,0,1,0,0,0], [1,0,0,0,1,0,1,0], [0,0,1,0,1,0,0,1]]
        let v3: [String: Any] = ["version": 3, "vertices": vertices,
                                 "metallicRoughness": ["metallic": 0.8, "roughness": 0.35]]
        let plain = try StaticMeshPack.decode(bytes(v3))
        XCTAssertEqual(plain.metallicRoughness?.metallic, 0.8)
        XCTAssertEqual(plain.metallicRoughness?.roughness, 0.35)
        XCTAssertNil(plain.baseColor)
        let pixel: [String: Any] = ["width": 1, "height": 1, "srgbRGBA": Data([128, 64, 32, 255]).base64EncodedString()]
        let textured = try StaticMeshPack.decode(bytes(v3.merging(["baseColor": pixel]) { _, new in new }))
        XCTAssertEqual(textured.baseColor?.rgba, [128, 64, 32, 255])
        for factors in [["metallic": -0.01, "roughness": 0.5], ["metallic": 1.01, "roughness": 0.5],
                        ["metallic": 0.5, "roughness": -0.01], ["metallic": 0.5, "roughness": 1.01]] {
            XCTAssertThrowsError(try StaticMeshPack.decode(bytes(v3.merging(["metallicRoughness": factors]) { _, new in new }))) {
                XCTAssertEqual($0 as? StaticMeshPackError, .invalidMesh)
            }
        }
        XCTAssertThrowsError(try StaticMeshPack.decode(bytes(["version": 3, "vertices": vertices]))) {
            XCTAssertEqual($0 as? StaticMeshPackError, .invalidMesh)
        }
        XCTAssertThrowsError(try StaticMeshPack.decode(bytes(["metallicRoughness": ["metallic": 0, "roughness": 1]]))) {
            XCTAssertEqual($0 as? StaticMeshPackError, .invalidMesh)
        }
    }

    func testMaterialFactorsRejectNonfiniteAndAcceptEndpoints() {
        XCTAssertNotNil(SceneMesh.MetallicRoughness(metallic: 0, roughness: 1))
        XCTAssertNotNil(SceneMesh.MetallicRoughness(metallic: 1, roughness: 0))
        for value: Float in [.nan, .infinity, -.infinity, -0.1, 1.1] {
            XCTAssertNil(SceneMesh.MetallicRoughness(metallic: value, roughness: 0.5))
            XCTAssertNil(SceneMesh.MetallicRoughness(metallic: 0.5, roughness: value))
        }
    }

    func testClearcoatFactorsAreBoundedAndValidatedWhenDecoded() throws {
        let factors = try XCTUnwrap(SceneMesh.MetallicRoughness(metallic: 0.2, roughness: 0.7))
        XCTAssertNotNil(SceneMesh.Material(handle: .init(rawValue: 0), linearColor: [1, 1, 1],
                                           metallicRoughness: factors, clearcoatFactor: 0,
                                           clearcoatRoughnessFactor: 1))
        for value: Float in [.nan, .infinity, -.infinity, -0.01, 1.01] {
            XCTAssertNil(SceneMesh.Material(handle: .init(rawValue: 0), linearColor: [1, 1, 1],
                                            metallicRoughness: factors, clearcoatFactor: value,
                                            clearcoatRoughnessFactor: 0))
            XCTAssertNil(SceneMesh.Material(handle: .init(rawValue: 0), linearColor: [1, 1, 1],
                                            metallicRoughness: factors, clearcoatFactor: 0,
                                            clearcoatRoughnessFactor: value))
        }

        let vertices: [[Double]] = [[0,0,0,0,0,1,0,0], [1,0,0,0,0,1,1,0], [0,1,0,0,0,1,0,1]]
        let valid: [String: Any] = [
            "version": 8, "vertices": vertices, "indices": [0, 1, 2],
            "materials": [["id": 0, "linearColor": [1, 1, 1],
                           "metallicRoughness": ["metallic": 0.2, "roughness": 0.7],
                           "clearcoatFactor": 0.8, "clearcoatRoughnessFactor": 0.15]],
            "submeshes": [["indexStart": 0, "indexCount": 3, "material": 0]],
        ]
        let decoded = try StaticMeshPack.decode(JSONSerialization.data(withJSONObject: valid))
        XCTAssertEqual(decoded.clearcoatFactor, 0.8, accuracy: 0.0001)
        for invalidValue in [-0.01, 1.01] {
            let invalid = valid.merging(["materials": [[
                "id": 0, "linearColor": [1, 1, 1],
                "metallicRoughness": ["metallic": 0.2, "roughness": 0.7],
                "clearcoatFactor": invalidValue,
            ]]]) { _, new in new }
            XCTAssertThrowsError(try StaticMeshPack.decode(JSONSerialization.data(withJSONObject: invalid))) {
                XCTAssertEqual($0 as? StaticMeshPackError, .invalidMesh)
            }
        }
    }
    func testLinearMapsAndTangentFramesV4() throws {
        let vertices: [[Double]] = [[0,0,0,0,1,0,0,0,1,0,0,1],
                                    [1,0,0,0,1,0,1,0,1,0,0,1],
                                    [0,0,1,0,1,0,0,1,1,0,0,1]]
        func packed(_ rgba: [UInt8]) -> [String: Any] {
            ["width": 1, "height": 1, "linearRGBA": Data(rgba).base64EncodedString()]
        }
        let v4: [String: Any] = ["version": 4, "vertices": vertices,
                                 "metallicRoughness": ["metallic": 0.7, "roughness": 0.6],
                                 "metallicRoughnessMap": packed([0, 128, 255, 255]),
                                 "normalMap": packed([128, 128, 255, 255])]
        let mesh = try StaticMeshPack.decode(bytes(v4))
        XCTAssertEqual(mesh.normalMap?.rgba, [128, 128, 255, 255])
        XCTAssertEqual(mesh.metallicRoughnessMap?.rgba, [0, 128, 255, 255])
        XCTAssertEqual(mesh.vertices[1].tangent, [1, 0, 0, 1])
        var noTangent = vertices
        noTangent[0].removeLast(4)
        var wrongDirection = vertices
        wrongDirection[0][8] = 0; wrongDirection[0][9] = 1
        var wrongHandedness = vertices
        wrongHandedness[0][11] = 0
        var mixedHandedness = vertices
        mixedHandedness[0][11] = -1
        let invalid: [[String: Any]] = [
            ["version": 3], ["vertices": noTangent], ["vertices": wrongDirection],
            ["vertices": wrongHandedness], ["vertices": mixedHandedness],
            ["normalMap": packed([128, 128, 127, 255])],
            ["metallicRoughnessMap": ["width": Int.max, "height": 1, "linearRGBA": "AAAAAA=="]],
            ["metallicRoughnessMap": ["width": 2, "height": 1, "linearRGBA": "AAAAAA=="]],
            ["metallicRoughnessMap": ["width": 1, "height": 1, "linearRGBA": "!!!!!!!!"]]
        ]
        for mutation in invalid {
            XCTAssertThrowsError(try StaticMeshPack.decode(bytes(v4.merging(mutation) { _, new in new }))) {
                XCTAssertEqual($0 as? StaticMeshPackError, .invalidMesh)
            }
        }
        let noMaps: [String: Any] = ["version": 4, "vertices": vertices.map { Array($0.prefix(8)) },
                                     "metallicRoughness": ["metallic": 0.7, "roughness": 0.6]]
        XCTAssertThrowsError(try StaticMeshPack.decode(bytes(noMaps))) {
            XCTAssertEqual($0 as? StaticMeshPackError, .invalidMesh)
        }
        let roughnessOnly = noMaps.merging(["metallicRoughnessMap": packed([0, 128, 255, 255])]) { _, new in new }
        XCTAssertNotNil(try StaticMeshPack.decode(bytes(roughnessOnly)).metallicRoughnessMap)
    }

    func testDirectLinearTextureAndNormalMapBounds() throws {
        XCTAssertNil(SceneMesh.LinearTexture(width: Int.max, height: 1, rgba: []))
        XCTAssertNil(SceneMesh.LinearTexture(width: 1, height: 1, rgba: [0, 128, 255]))
        let normal = try XCTUnwrap(SceneMesh.LinearTexture(width: 1, height: 1, rgba: [128, 128, 255, 255]))
        let vertices = [SceneMesh.Vertex(position: [0, 0, 0], normal: [0, 1, 0]),
                        SceneMesh.Vertex(position: [1, 0, 0], normal: [0, 1, 0]),
                        SceneMesh.Vertex(position: [0, 0, 1], normal: [0, 1, 0])]
        let material = try XCTUnwrap(SceneMesh.MetallicRoughness(metallic: 0, roughness: 0.5))
        XCTAssertNil(SceneMesh(vertices: vertices, indices: [0, 1, 2], linearColor: [1, 1, 1], normalMap: normal))
        XCTAssertNil(SceneMesh(vertices: vertices, indices: [0, 1, 2], linearColor: [1, 1, 1],
                               metallicRoughness: material, normalMap: normal))
        let invalid = SceneMesh.Vertex(position: [0, 0, 0], normal: [0, 1, 0], tangent: [.nan, 0, 0, 1])
        XCTAssertNil(SceneMesh(vertices: [invalid, vertices[1], vertices[2]], indices: [0, 1, 2],
                               linearColor: [1, 1, 1]))
    }

    func testV5MaterialHandlesAndSubmeshRanges() throws {
        let vertices: [[Double]] = [
            [-3,0,9,0,0,1,0,0], [-1,0,9,0,0,1,1,0], [-2,2,9,0,0,1,0.5,1],
            [-1,0,9,0,0,1,0,0], [1,0,9,0,0,1,1,0], [0,2,9,0,0,1,0.5,1],
            [1,0,9,0,0,1,0,0], [3,0,9,0,0,1,1,0], [2,2,9,0,0,1,0.5,1],
        ]
        let map: [String: Any] = ["width": 1, "height": 1,
                                  "srgbRGBA": Data([240, 32, 16, 255]).base64EncodedString()]
        let fixture: [String: Any] = [
            "version": 5, "vertices": vertices, "indices": Array(0..<9),
            "materials": [
                ["id": 7, "linearColor": [1, 0.1, 0.1], "baseColor": map,
                 "metallicRoughness": ["metallic": 0.0, "roughness": 0.8]],
                ["id": 11, "linearColor": [0.1, 0.1, 1.0],
                 "metallicRoughness": ["metallic": 0.8, "roughness": 0.25]],
            ],
            "submeshes": [["indexStart": 0, "indexCount": 3, "material": 7],
                           ["indexStart": 3, "indexCount": 3, "material": 11],
                           ["indexStart": 6, "indexCount": 3, "material": 7]],
        ]
        let mesh = try StaticMeshPack.decode(JSONSerialization.data(withJSONObject: fixture))
        XCTAssertEqual(mesh.materials.map(\.handle.rawValue), [7, 11])
        XCTAssertEqual(mesh.submeshes.map(\.material.rawValue), [7, 11, 7])
        XCTAssertEqual(mesh.submeshes.map(\.indexRange), [0..<3, 3..<6, 6..<9])
        XCTAssertEqual(mesh.materials[0].baseColor?.rgba, [240, 32, 16, 255])
        XCTAssertEqual(mesh.materials[1].metallicRoughness?.metallic, 0.8)
    }

    func testV5RejectsInvalidMaterialReferencesAndIndexPartitions() throws {
        let valid = multiMaterialFixture()
        let invalid: [[String: Any]] = [
            ["submeshes": [["indexStart": 0, "indexCount": 3, "material": 7],
                            ["indexStart": 4, "indexCount": 5, "material": 11]]],
            ["submeshes": [["indexStart": 0, "indexCount": 6, "material": 7],
                            ["indexStart": 3, "indexCount": 6, "material": 11]]],
            ["submeshes": [["indexStart": 0, "indexCount": 9, "material": 99]]],
            ["materials": [
                ["id": 7, "linearColor": [1, 0, 0]], ["id": 7, "linearColor": [0, 0, 1]],
            ]],
            ["materials": [["id": 7, "linearColor": [1, 0, 0]],
                           ["id": 11, "linearColor": [0, 0, 1]],
                           ["id": 12, "linearColor": [0, 1, 0]]]],
        ]
        for mutation in invalid {
            XCTAssertThrowsError(try StaticMeshPack.decode(JSONSerialization.data(
                withJSONObject: valid.merging(mutation) { _, new in new }))) {
                XCTAssertEqual($0 as? StaticMeshPackError, .invalidMesh)
            }
        }
        XCTAssertThrowsError(try StaticMeshPack.decode(JSONSerialization.data(
            withJSONObject: valid.merging(["linearColor": [1, 1, 1]]) { _, new in new }))) {
            XCTAssertEqual($0 as? StaticMeshPackError, .invalidMesh)
        }
    }

    private func multiMaterialFixture() -> [String: Any] {
        ["version": 5,
         "vertices": [[-1,0,9,0,0,1,0,0], [1,0,9,0,0,1,1,0], [0,2,9,0,0,1,0.5,1],
                      [-1,0,8,0,0,1,0,0], [1,0,8,0,0,1,1,0], [0,2,8,0,0,1,0.5,1],
                      [-1,0,7,0,0,1,0,0], [1,0,7,0,0,1,1,0], [0,2,7,0,0,1,0.5,1]],
         "indices": Array(0..<9),
         "materials": [["id": 7, "linearColor": [1, 0, 0]], ["id": 11, "linearColor": [0, 0, 1]]],
         "submeshes": [["indexStart": 0, "indexCount": 3, "material": 7],
                       ["indexStart": 3, "indexCount": 3, "material": 11],
                       ["indexStart": 6, "indexCount": 3, "material": 7]]]
    }

    private func bytes(_ change: [String: Any] = [:]) throws -> Data {
        let fixture: [String: Any] = ["version": 1, "linearColor": [0.3, 0.5, 0.7], "indices": [0,1,2],
                                    "vertices": [[0,0,0,0,1,0], [1,0,0,0,1,0], [0,0,1,0,1,0]]]
        return try JSONSerialization.data(withJSONObject: fixture.merging(change) { _, new in new })
    }
}
