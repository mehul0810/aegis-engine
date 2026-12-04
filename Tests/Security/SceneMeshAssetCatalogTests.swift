import AegisAssets
import AegisCore
import Darwin
import Foundation
import XCTest

final class SceneMeshAssetCatalogTests: XCTestCase {
    func testStandardAndHardLogicalBudgetsAreBounded() {
        XCTAssertEqual(SceneMeshAssetCatalogBudget.standard.maximumAggregateLogicalBytes, 128 * 1_024 * 1_024)
        XCTAssertEqual(SceneMeshAssetCatalogBudget.maximumAggregateLogicalBytes, 1_073_741_824)
    }

    func testLoadsEachReferencedMeshOnceInDeterministicIDOrder() throws {
        let document = try sceneDocument(meshIdentifiers: [10, 9, 10])
        let directory = try temporaryDirectory()
        let data = meshPack()
        let url = directory.appendingPathComponent("mesh.agmesh")
        try data.write(to: url)
        var resolved: [UInt64] = []

        let catalog = try SceneMeshAssetCatalog.load(for: document, resolveURL: { identifier in
            resolved.append(identifier.rawValue)
            return url
        })

        XCTAssertEqual(resolved, [9, 10])
        XCTAssertEqual(catalog.assets.map { $0.identifier.rawValue }, [9, 10])
        XCTAssertEqual(catalog.assets.map { $0.mesh.vertices.count }, [3, 3])
        XCTAssertEqual(catalog.sourceByteCount, data.count * 2)
        XCTAssertEqual(catalog.logicalByteCount, catalog.assets.reduce(0) { $0 + $1.mesh.logicalByteCount })
    }

    func testLoadsEachReferencedMeshOnceThroughBoundedDataResolver() throws {
        let document = try sceneDocument(meshIdentifiers: [10, 9, 10])
        let data = meshPack()
        var resolved: [UInt64] = []
        var requestedLimits: [Int] = []

        let catalog = try SceneMeshAssetCatalog.load(for: document, resolveData: { identifier, maximumBytes in
            resolved.append(identifier.rawValue)
            requestedLimits.append(maximumBytes)
            return data
        })

        XCTAssertEqual(resolved, [9, 10])
        XCTAssertEqual(requestedLimits, [StaticMeshPack.maximumInputBytes, StaticMeshPack.maximumInputBytes])
        XCTAssertEqual(catalog.assets.map { $0.identifier.rawValue }, [9, 10])
        XCTAssertEqual(catalog.sourceByteCount, data.count * 2)
    }

    func testBoundedDataResolverReportsAggregateSourceBudgetFailure() throws {
        let document = try sceneDocument(meshIdentifiers: [9])
        let budget = try XCTUnwrap(SceneMeshAssetCatalogBudget(maximumUniqueMeshes: 1,
                                                              maximumAggregateSourceBytes: 64))

        XCTAssertThrowsError(try SceneMeshAssetCatalog.load(for: document, budget: budget,
                                                             resolveData: { _, maximumBytes in
            XCTAssertEqual(maximumBytes, 64)
            throw SceneMeshAssetCatalogDataReadError.tooLarge(actualBytes: 80)
        })) {
            XCTAssertEqual($0 as? SceneMeshAssetCatalogError,
                           .sourceBudgetExceeded(required: 80, limit: 64))
        }
    }

    func testRejectsTooManyUniqueMeshesBeforeCallingGameResolver() throws {
        let document = try sceneDocument(meshIdentifiers: [9, 10])
        let budget = try XCTUnwrap(SceneMeshAssetCatalogBudget(maximumUniqueMeshes: 1,
                                                              maximumAggregateSourceBytes: 1024))
        var resolverCalled = false

        XCTAssertThrowsError(try SceneMeshAssetCatalog.load(for: document, budget: budget, resolveURL: { _ in
            resolverCalled = true
            return nil
        })) {
            XCTAssertEqual($0 as? SceneMeshAssetCatalogError, .tooManyMeshes(actual: 2, limit: 1))
        }
        XCTAssertFalse(resolverCalled)
    }

    func testReportsMissingAndMalformedAssetsByMeshIdentifier() throws {
        let document = try sceneDocument(meshIdentifiers: [9])
        XCTAssertThrowsError(try SceneMeshAssetCatalog.load(for: document, resolveURL: { _ in nil })) {
            XCTAssertEqual($0 as? SceneMeshAssetCatalogError, .missingAsset(9))
        }

        let directory = try temporaryDirectory()
        let corrupt = directory.appendingPathComponent("corrupt.agmesh")
        try Data("invalid mesh pack".utf8).write(to: corrupt)
        XCTAssertThrowsError(try SceneMeshAssetCatalog.load(for: document, resolveURL: { _ in corrupt })) {
            XCTAssertEqual($0 as? SceneMeshAssetCatalogError, .invalidPack(9, .malformed))
        }
    }

    func testPropagatesGameResolverErrors() throws {
        enum ResolverError: Error { case expected }
        let document = try sceneDocument(meshIdentifiers: [9])

        XCTAssertThrowsError(try SceneMeshAssetCatalog.load(for: document, resolveURL: { _ in
            throw ResolverError.expected
        })) {
            XCTAssertTrue($0 is ResolverError)
        }
    }

    func testEnforcesAggregateSourceBytesBeforeDecodingTheNextPack() throws {
        let document = try sceneDocument(meshIdentifiers: [9, 10])
        let directory = try temporaryDirectory()
        let data = meshPack()
        let url = directory.appendingPathComponent("mesh.agmesh")
        try data.write(to: url)
        let limit = data.count + 1
        let budget = try XCTUnwrap(SceneMeshAssetCatalogBudget(maximumUniqueMeshes: 2,
                                                              maximumAggregateSourceBytes: limit))

        XCTAssertThrowsError(try SceneMeshAssetCatalog.load(for: document, budget: budget,
                                                             resolveURL: { _ in url })) {
            XCTAssertEqual($0 as? SceneMeshAssetCatalogError,
                           .sourceBudgetExceeded(required: data.count * 2, limit: limit))
        }
    }

    func testZeroAggregateBudgetFailsBeforeCallingTheGameResolver() throws {
        let document = try sceneDocument(meshIdentifiers: [9])
        let budget = try XCTUnwrap(SceneMeshAssetCatalogBudget(maximumUniqueMeshes: 1,
                                                              maximumAggregateSourceBytes: 0))
        var resolverCalled = false

        XCTAssertThrowsError(try SceneMeshAssetCatalog.load(for: document, budget: budget, resolveURL: { _ in
            resolverCalled = true
            return nil
        })) {
            XCTAssertEqual($0 as? SceneMeshAssetCatalogError, .sourceBudgetExceeded(required: 1, limit: 0))
        }
        XCTAssertFalse(resolverCalled)
    }

    func testEnforcesAggregateLogicalBytesAcrossDecodedMeshes() throws {
        let document = try sceneDocument(meshIdentifiers: [9, 10])
        let directory = try temporaryDirectory()
        let data = meshPack()
        let url = directory.appendingPathComponent("mesh.agmesh")
        try data.write(to: url)
        let logicalBytes = try StaticMeshPack.decode(data).logicalByteCount
        let limit = logicalBytes * 2 - 1
        let budget = try XCTUnwrap(SceneMeshAssetCatalogBudget(
            maximumUniqueMeshes: 2,
            maximumAggregateSourceBytes: data.count * 2,
            maximumAggregateLogicalBytes: limit
        ))

        XCTAssertThrowsError(try SceneMeshAssetCatalog.load(
            for: document,
            budget: budget,
            resolveURL: { _ in url }
        )) {
            XCTAssertEqual(
                $0 as? SceneMeshAssetCatalogError,
                .logicalByteBudgetExceeded(required: logicalBytes * 2, limit: limit)
            )
        }
    }

    func testRejectsSymlinkAndOversizedPackFiles() throws {
        let document = try sceneDocument(meshIdentifiers: [9])
        let directory = try temporaryDirectory()
        let target = directory.appendingPathComponent("target.agmesh")
        let symlink = directory.appendingPathComponent("linked.agmesh")
        try meshPack().write(to: target)
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: target)
        XCTAssertThrowsError(try SceneMeshAssetCatalog.load(for: document, resolveURL: { _ in symlink })) {
            XCTAssertEqual($0 as? SceneMeshAssetCatalogError, .invalidPack(9, .malformed))
        }

        let oversized = directory.appendingPathComponent("oversized.agmesh")
        try Data(repeating: 0, count: StaticMeshPack.maximumInputBytes + 1).write(to: oversized)
        XCTAssertThrowsError(try SceneMeshAssetCatalog.load(for: document, resolveURL: { _ in oversized })) {
            XCTAssertEqual($0 as? SceneMeshAssetCatalogError, .invalidPack(9, .tooLarge))
        }

        let fifo = directory.appendingPathComponent("pipe.agmesh")
        XCTAssertEqual(fifo.path.withCString { Darwin.mkfifo($0, mode_t(S_IRUSR | S_IWUSR)) }, 0)
        XCTAssertThrowsError(try SceneMeshAssetCatalog.load(for: document, resolveURL: { _ in fifo })) {
            XCTAssertEqual($0 as? SceneMeshAssetCatalogError, .invalidPack(9, .malformed))
        }
    }

    private func sceneDocument(meshIdentifiers: [UInt64]) throws -> SceneDocument {
        let view: [String: Any] = [
            "identifier": 1,
            "camera": ["positionMeters": [0, 0, 0], "orientationXYZW": [0, 0, 0, 1]],
            "projection": ["verticalFieldOfViewRadians": 1, "aspectRatio": 1,
                           "nearPlaneMeters": 0.1, "farPlaneMeters": 1000],
            "worldOriginMeters": [0, 0, 0],
            "maximumAxisOffsetMeters": 100,
            "visibilityMask": 1,
        ]
        let instances: [[String: Any]] = meshIdentifiers.enumerated().map { index, meshIdentifier in
            [
                "identifier": index + 1,
                "entityIdentifier": index + 1,
                "meshIdentifier": meshIdentifier,
                "positionMeters": [0, 0, 0],
                "orientationXYZW": [0, 0, 0, 1],
                "scale": [1, 1, 1],
                "visibilityMask": 1,
            ]
        }
        let source: [String: Any] = ["schemaVersion": 1, "views": [view], "instances": instances]
        return try SceneDocument.decode(JSONSerialization.data(withJSONObject: source))
    }

    private func meshPack() -> Data {
        Data(#"{"version":1,"vertices":[[0,0,0,0,0,1],[1,0,0,0,0,1],[0,1,0,0,0,1]],"indices":[0,1,2],"linearColor":[0.3,0.5,0.7]}"#.utf8)
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("aegis-scene-assets-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
}
