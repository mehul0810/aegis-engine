import AegisAssets
import AegisCore
import CryptoKit
import Foundation
import XCTest

final class AssetFileStoreTests: XCTestCase, @unchecked Sendable {
    private func scheduler() throws -> EngineJobSystem {
        EngineJobSystem(configuration: try XCTUnwrap(EngineJobSystemConfiguration(
            maximumConcurrentJobs: 1, maximumQueuedJobs: 8, maximumOutstandingMemoryBytes: 1_000_000)))
    }

    private func entry(_ id: UInt64, _ path: String, _ data: Data) -> AssetFileStore.Entry {
        AssetFileStore.Entry(identifier: id, relativePath: path, byteCount: data.count,
                             sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
    }

    func testReadIntegrityAndDescriptorBoundaries() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let payload = Data((0..<100_000).map { UInt8($0 % 251) })
        let dir = temp.appendingPathComponent("sector")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try payload.write(to: dir.appendingPathComponent("mesh"))
        try FileManager.default.createSymbolicLink(at: temp.appendingPathComponent("alias"), withDestinationURL: dir)
        try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent("link"),
                                                    withDestinationURL: dir.appendingPathComponent("mesh"))
        let jobs = try scheduler()
        let index = [entry(1, "sector/mesh", payload), entry(2, "alias/mesh", payload),
                     entry(3, "sector/link", payload), entry(4, "sector/mesh", Data(repeating: 0, count: payload.count)),
                     entry(5, "sector/mesh", Data([1]))]
        let store = try AssetFileStore(root: temp, entries: index, jobs: jobs)
        let loaded = try await store.read(1, qos: .userInitiated)
        XCTAssertEqual(loaded, payload)
        for (id, expected) in [(2, AssetFileStore.Failure.inaccessible), (3, .inaccessible),
                               (4, .integrityMismatch), (5, .sizeMismatch), (6, .unknownAsset)] {
            do { _ = try await store.read(UInt64(id)); XCTFail("unexpected success") }
            catch let failure as AssetFileStore.Failure { XCTAssertEqual(failure, expected) }
        }
        _ = await jobs.shutdown()
    }

    func testRejectsTraversalMalformedManifestAndDuplicateIdentity() throws {
        let jobs = try scheduler()
        let root = FileManager.default.temporaryDirectory
        for path in ["../outside", "/absolute", "a/../b", "a//b", "a/./b", "x\0y"] {
            XCTAssertThrowsError(try AssetFileStore(root: root, entries: [entry(1, path, Data())], jobs: jobs))
        }
        let item = entry(1, "mesh", Data())
        XCTAssertThrowsError(try AssetFileStore(root: root, entries: [item, item], jobs: jobs))
        XCTAssertThrowsError(try AssetFileStore(root: root, entries: [
            .init(identifier: 1, relativePath: "mesh", byteCount: -1, sha256: item.sha256)
        ], jobs: jobs))
        XCTAssertThrowsError(try AssetFileStore(root: root, entries: [
            .init(identifier: 1, relativePath: "mesh", byteCount: 0, sha256: "BAD")
        ], jobs: jobs))
    }

    func testCanceledQueueEntryNeverLoadsAndAdmissionRecovers() async throws {
        actor Gate {
            var continuation: CheckedContinuation<Void, Never>?
            var opened = false
            func wait() async { if !opened { await withCheckedContinuation { continuation = $0 } } }
            func open() { opened = true; continuation?.resume(); continuation = nil }
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let data = Data("mesh".utf8)
        try data.write(to: root.appendingPathComponent("mesh"))
        let jobs = try scheduler()
        let gate = Gate()
        let started = expectation(description: "worker occupied")
        let first = try jobs.submit(estimatedMemoryBytes: 1) {
            started.fulfill()
            await gate.wait()
        }
        await fulfillment(of: [started], timeout: 3)
        let store = try AssetFileStore(root: root, entries: [entry(1, "mesh", data)], jobs: jobs)
        let pending = Task { try await store.read(1, qos: .background) }
        let deadline = ContinuousClock.now + .seconds(3)
        while jobs.metrics.queuedJobCount == 0 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertEqual(jobs.metrics.queuedJobCount, 1)
        pending.cancel()
        do { _ = try await pending.value; XCTFail("canceled read returned data") }
        catch is CancellationError {}
        await gate.open()
        _ = try await first.value()
        let recovered = try await store.read(1)
        XCTAssertEqual(recovered, data)
        let drained = await jobs.drain(timeout: 3)
        XCTAssertEqual(drained, .drained)
        XCTAssertEqual(jobs.metrics.reservedMemoryBytes, 0)
        _ = await jobs.shutdown()
    }
}
