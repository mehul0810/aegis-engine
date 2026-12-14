import AegisAssets
import AegisCore
import CryptoKit
import Compression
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
        let oversized = String(repeating: "x/", count: AssetFileStore.maximumPathBytes)
        XCTAssertThrowsError(try AssetFileStore(root: root, entries: [entry(1, oversized, Data())], jobs: jobs))
        let item = entry(1, "mesh", Data())
        XCTAssertThrowsError(try AssetFileStore(root: root, entries: [item, item], jobs: jobs))
        XCTAssertThrowsError(try AssetFileStore(root: root, entries: [
            .init(identifier: 1, relativePath: "mesh", byteCount: -1, sha256: item.sha256)
        ], jobs: jobs))
        XCTAssertThrowsError(try AssetFileStore(root: root, entries: [
            .init(identifier: 1, relativePath: "mesh", byteCount: 0, sha256: "BAD")
        ], jobs: jobs))
    }

    func testArchiveRangesDecodeAndRejectInvalidContents() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var state: UInt32 = 0x12345678
        let payload = Data((0..<200_000).map { _ in
            state ^= state << 13
            state ^= state >> 17
            state ^= state << 5
            return UInt8(truncatingIfNeeded: state)
        })
        var compressed = [UInt8](repeating: 0, count: payload.count * 2)
        let compressedCount = payload.withUnsafeBytes { src in
            compressed.withUnsafeMutableBufferPointer { dst in
                compression_encode_buffer(dst.baseAddress!, dst.count, src.bindMemory(to: UInt8.self).baseAddress!,
                                          src.count, nil, COMPRESSION_LZFSE)
            }
        }
        XCTAssertGreaterThan(compressedCount, 64 * 1_024)
        let encoded = Data(compressed.prefix(compressedCount))
        var archive = Data([7, 8, 9])
        archive.append(encoded)
        archive.append(Data([4, 5]))
        try archive.write(to: root.appendingPathComponent("pack"))
        let digest = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        let range = AssetFileStore.ArchiveRange(offset: 3, storedByteCount: encoded.count,
                                                archiveByteCount: Int64(archive.count), encoding: .lzfse(storedSHA256: SHA256.hash(data: encoded)))
        let truncated = AssetFileStore.ArchiveRange(offset: 3, storedByteCount: encoded.count - 1,
                                                    archiveByteCount: Int64(archive.count), encoding: .lzfse(storedSHA256: SHA256.hash(data: encoded)))
        let trailing = AssetFileStore.ArchiveRange(offset: 3, storedByteCount: encoded.count + 1,
                                                   archiveByteCount: Int64(archive.count), encoding: .lzfse(storedSHA256: SHA256.hash(data: encoded)))
        let index = [
            AssetFileStore.Entry(identifier: 1, relativePath: "pack", byteCount: payload.count, sha256: digest, archiveRange: range),
            AssetFileStore.Entry(identifier: 2, relativePath: "pack", byteCount: payload.count, sha256: digest, archiveRange: truncated),
            AssetFileStore.Entry(identifier: 3, relativePath: "pack", byteCount: payload.count - 1, sha256: digest, archiveRange: range),
            AssetFileStore.Entry(identifier: 4, relativePath: "pack", byteCount: payload.count, sha256: digest, archiveRange: trailing),
            AssetFileStore.Entry(identifier: 5, relativePath: "pack", byteCount: payload.count, sha256: String(repeating: "0", count: 64), archiveRange: range),
            AssetFileStore.Entry(identifier: 6, relativePath: "pack", byteCount: 3,
                sha256: SHA256.hash(data: Data([7, 8, 9])).map { String(format: "%02x", $0) }.joined(),
                archiveRange: .init(offset: 0, storedByteCount: 3, archiveByteCount: Int64(archive.count)))
        ]
        let jobs = try scheduler()
        let store = try AssetFileStore(root: root, entries: index, jobs: jobs)
        let result = try await store.read(1)
        XCTAssertEqual(result, payload)
        let prefix = try await store.read(6)
        XCTAssertEqual(prefix, Data([7, 8, 9]))
        for id in 2...5 {
            do { _ = try await store.read(UInt64(id)); XCTFail("invalid archive accepted") }
            catch is AssetFileStore.Failure {}
        }
        do {
            _ = try await store.read(1, deadline: ContinuousClock.now - .seconds(1))
            XCTFail("expired deadline accepted")
        } catch let failure as AssetFileStore.Failure { XCTAssertEqual(failure, .deadlineExceeded) }
        XCTAssertThrowsError(try AssetFileStore(root: root, entries: [
            .init(identifier: 1, relativePath: "pack", byteCount: 1, sha256: digest,
                  archiveRange: .init(offset: Int64.max, storedByteCount: 1, archiveByteCount: Int64.max))
        ], jobs: jobs))
        _ = await jobs.shutdown()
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
        let watchdog = Task {
            try await Task.sleep(for: .seconds(3))
            await gate.open()
        }
        defer { watchdog.cancel() }
        do {
            _ = try await store.read(1, deadline: .now + .milliseconds(40))
            XCTFail("expired queued request returned bytes")
        } catch AssetFileStore.Failure.deadlineExceeded {}
        XCTAssertEqual(jobs.metrics.queuedJobCount, 0)
        XCTAssertEqual(jobs.metrics.reservedMemoryBytes, 1)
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
