import AegisAssets
import AegisCore
import CryptoKit
import Foundation
import XCTest

final class LocalContentUpdateTests: XCTestCase, @unchecked Sendable {
    // Published RFC 8032 TEST 1 Ed25519 seed; intentionally public and fixed.
    // Fixtures only. Never a production key, and no new credential is generated.
    private func fixtureSigner() throws -> Curve25519.Signing.PrivateKey {
        try Curve25519.Signing.PrivateKey(rawRepresentation: Data([
            0x9d,0x61,0xb1,0x9d,0xef,0xfd,0x5a,0x60,0xba,0x84,0x4a,0xf4,0x92,0xec,0x2c,0xc4,
            0x44,0x49,0xc5,0x69,0x7b,0x32,0x69,0x19,0x70,0x3b,0xac,0x03,0x1c,0xae,0x7f,0x60
        ]))
    }

    private func payload(base: UInt64, revision: UInt64, domain: UInt64 = 8,
                         saves: ClosedRange<UInt16> = 1...2,
                         files: [(UInt64, String, Data)], version: UInt16 = 1) -> Data {
        var data = Data("AEGCUPD1".utf8)
        func put(_ value: UInt64, _ width: Int) {
            for i in (0..<width).reversed() { data.append(UInt8(truncatingIfNeeded: value >> (8 * i))) }
        }
        put(UInt64(version), 2)
        put(domain, 8); put(base, 8); put(revision, 8)
        put(UInt64(saves.lowerBound), 2); put(UInt64(saves.upperBound), 2); put(UInt64(files.count), 2)
        for (id, name, bytes) in files {
            put(id, 8); put(UInt64(bytes.count), 4); put(UInt64(name.utf8.count), 2)
            data.append(contentsOf: name.utf8)
            data.append(contentsOf: SHA256.hash(data: bytes))
        }
        return data
    }

    private func verify(_ data: Data, budget: Int = 1024,
                        expectedDomain: UInt64 = 8) throws -> VerifiedContentManifest {
        let signer = try fixtureSigner()
        return try VerifiedContentManifest(payload: data, signature: signer.signature(for: data),
            trustedPublicKey: signer.publicKey.rawRepresentation, expectedDomain: expectedDomain,
            maximumTotalAssetBytes: budget)
    }

    func testSignatureCanonicalShapeAndManifestBudget() throws {
        let files: [(UInt64, String, Data)] = [(1,"asset",Data([1,2,3])),(2,"nested/mesh",Data([4]))]
        let original = payload(base: 0, revision: 1, files: files)
        let manifest = try verify(original)
        XCTAssertEqual(manifest.revision, 1)
        XCTAssertEqual(manifest.entries.map(\.identifier), [1,2])
        XCTAssertEqual(manifest.totalAssetBytes, 4)
        XCTAssertThrowsError(try verify(original, budget: 3))
        XCTAssertThrowsError(try verify(original, expectedDomain: 99))
        let signer = try fixtureSigner()
        var tampered = original
        tampered[tampered.index(before: tampered.endIndex)] ^= 1
        XCTAssertThrowsError(try VerifiedContentManifest(payload: tampered, signature: signer.signature(for: original),
            trustedPublicKey: signer.publicKey.rawRepresentation, expectedDomain: 8, maximumTotalAssetBytes: 1024))
        XCTAssertThrowsError(try verify(payload(base: 2, revision: 2, files: files)))
        XCTAssertThrowsError(try verify(payload(base: 0, revision: 1, files: files, version: 2)))
        XCTAssertThrowsError(try verify(payload(base: 0, revision: 1, files: Array(files.reversed()))))
        XCTAssertThrowsError(try verify(payload(base: 0, revision: 1, files: [files[0],files[0]])))
        XCTAssertThrowsError(try verify(payload(base: 0, revision: 1, files: [(1,"asset",Data()),(2,"asset",Data())])))
        for path in ["../escape", "a//b", "/root", "A", "a/./b", "a\\b", "a\0b", "é"] {
            XCTAssertThrowsError(try verify(payload(base: 0, revision: 1, files: [(1,path,Data([1]))])))
        }
        XCTAssertThrowsError(try verify(original + Data([0])))
        XCTAssertThrowsError(try verify(Data(original.dropLast())))
    }

    func testIncompleteCorruptStageAndRollbackWithoutRevisionReplay() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let first = root.appendingPathComponent("first"), second = root.appendingPathComponent("second")
        try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        // Cleanup only this test's own synthetic temporary directory.
        defer { try? FileManager.default.removeItem(at: root) }
        let a = Data([1]), b = Data([2])
        try a.write(to: first.appendingPathComponent("asset"))
        let jobs = EngineJobSystem(configuration: try XCTUnwrap(EngineJobSystemConfiguration(
            maximumConcurrentJobs: 1, maximumQueuedJobs: 8, maximumOutstandingMemoryBytes: 1_000_000)))
        let m1 = try verify(payload(base: 0, revision: 1, saves: 1...2, files: [(1,"asset",a)]))
        let m2 = try verify(payload(base: 1, revision: 2, saves: 2...3, files: [(1,"asset",b)]))
        let firstPrepared = try await PreparedContentGeneration.verify(manifest: m1, root: first, jobs: jobs)
        var owner = try LocalContentUpdate(active: firstPrepared, saveSchema: 2, highestAcceptedRevision: 1)
        do {
            _ = try await PreparedContentGeneration.verify(manifest: m2, root: second, jobs: jobs)
            XCTFail("missing staged file")
        } catch is AssetFileStore.Failure {}
        try a.write(to: second.appendingPathComponent("asset"))
        do {
            _ = try await PreparedContentGeneration.verify(manifest: m2, root: second, jobs: jobs)
            XCTFail("corrupt staged file")
        } catch let failure as AssetFileStore.Failure {
            XCTAssertEqual(failure, .integrityMismatch)
        }
        XCTAssertEqual(owner.active.manifest.revision, 1)
        XCTAssertNil(owner.staged)
        try b.write(to: second.appendingPathComponent("asset"))
        let staged = try await PreparedContentGeneration.verify(manifest: m2, root: second, jobs: jobs)
        XCTAssertThrowsError(try owner.stage(staged, saveSchema: 1))
        try owner.stage(staged, saveSchema: 2)
        XCTAssertThrowsError(try owner.activate(saveSchema: 1))
        XCTAssertEqual(owner.active.manifest.revision, 1)
        owner.abandonStage()
        XCTAssertNil(owner.staged)
        try owner.stage(staged, saveSchema: 2)
        try owner.activate(saveSchema: 2)
        XCTAssertEqual(owner.active.manifest.revision, 2)
        XCTAssertEqual(owner.rollbackGeneration?.manifest.revision, 1)
        XCTAssertEqual(owner.highestAcceptedRevision, 2)
        let newBytes = try await owner.active.store.read(1)
        XCTAssertEqual(newBytes, b)
        XCTAssertThrowsError(try owner.rollback(saveSchema: 3))
        try owner.rollback(saveSchema: 2)
        XCTAssertEqual(owner.active.manifest.revision, 1)
        XCTAssertEqual(owner.highestAcceptedRevision, 2)
        XCTAssertThrowsError(try owner.stage(staged, saveSchema: 2))
        let originalBytes = try await owner.active.store.read(1)
        XCTAssertEqual(originalBytes, a)
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.appendingPathComponent("asset").path))
        _ = await jobs.shutdown()
    }

    func testAuthenticatedSelectionPublicationAndRestore() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let first = root.appendingPathComponent("first")
        let second = root.appendingPathComponent("second")
        let selection = root.appendingPathComponent("selection")
        for directory in [first, second, selection] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = Data([1])
        for directory in [first, second] {
            try bytes.write(to: directory.appendingPathComponent("asset"))
        }
        let jobs = EngineJobSystem(configuration: try XCTUnwrap(EngineJobSystemConfiguration(
            maximumConcurrentJobs: 1, maximumQueuedJobs: 8, maximumOutstandingMemoryBytes: 1_000_000)))
        let m1 = try verify(payload(base: 0, revision: 1, files: [(1,"asset",bytes)]))
        let m2 = try verify(payload(base: 1, revision: 2, files: [(1,"asset",bytes)]))
        let a = try await PreparedContentGeneration.verify(manifest: m1, root: first, jobs: jobs)
        let b = try await PreparedContentGeneration.verify(manifest: m2, root: second, jobs: jobs)
        let key = SymmetricKey(data: Data(repeating: 7, count: 32))
        let wrongKey = SymmetricKey(data: Data(repeating: 8, count: 32))
        var owner = try LocalContentUpdate(active: a, saveSchema: 1, highestAcceptedRevision: 1)
        let prior = ContentSelectionReceipt(selection: owner)
        let encoded = try prior.encoded(using: key)
        XCTAssertEqual(encoded.count, ContentSelectionReceipt.byteCount)
        XCTAssertThrowsError(try ContentSelectionReceipt(authenticating: encoded, using: wrongKey))
        var altered = encoded
        altered[16] ^= 1
        XCTAssertThrowsError(try ContentSelectionReceipt(authenticating: altered, using: key))
        XCTAssertThrowsError(try prior.restore(active: b, saveSchema: 1, minimumTrustedRevision: 1))
        XCTAssertThrowsError(try prior.restore(active: a, saveSchema: 1, minimumTrustedRevision: 2))
        let store = try CheckpointStore(directory: selection)
        let initial = try store.replace(encoded, replacing: nil, validatePrevious: { _ in },
                                       validateReplacement: { _ in })
        try owner.stage(b, saveSchema: 1)
        struct Interrupted: Error {}
        XCTAssertThrowsError(try owner.activatePersistingSelection(saveSchema: 1, store: store,
            replacing: initial, key: key, beforePublish: { throw Interrupted() }))
        XCTAssertEqual(owner.active.manifest.revision, 1)
        XCTAssertEqual(owner.staged?.manifest.revision, 2)
        XCTAssertEqual(try store.loadSnapshot(), initial)
        let advanced = try owner.activatePersistingSelection(saveSchema: 1, store: store,
            replacing: initial, key: key)
        let reopened = try CheckpointStore(directory: selection)
        let observed = try XCTUnwrap(reopened.loadSnapshot())
        XCTAssertEqual(advanced.payload, observed.payload)
        let receipt = try ContentSelectionReceipt(authenticating: observed.payload, using: key)
        let restored = try receipt.restore(active: b, saveSchema: 1, minimumTrustedRevision: 2)
        XCTAssertEqual(restored.active.manifest.revision, 2)
        XCTAssertThrowsError(try owner.rollbackPersistingSelection(saveSchema: 1, store: store,
            replacing: initial, key: key))
        let rolledBack = try owner.rollbackPersistingSelection(saveSchema: 1, store: store,
            replacing: advanced, key: key)
        let previous = try ContentSelectionReceipt(authenticating: rolledBack.payload, using: key)
        let restoredRollback = try previous.restore(active: a, saveSchema: 1, minimumTrustedRevision: 2)
        XCTAssertEqual(restoredRollback.active.manifest.revision, 1)
        XCTAssertEqual(restoredRollback.highestAcceptedRevision, 2)
        _ = await jobs.shutdown()
    }
}
