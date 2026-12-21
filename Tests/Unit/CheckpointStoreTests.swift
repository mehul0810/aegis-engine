import AegisAssets
import Foundation
import XCTest

final class CheckpointStoreTests: XCTestCase {
    func testPartialWriteLimitsPreserveBothSlotsAndAllowRetry() throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: directory) }
        let store = try CheckpointStore(directory: directory)
        let pending = directory.appendingPathComponent("checkpoint.pending")
        func slots() throws -> [Data] {
            try [0, 1].map { try Data(contentsOf: directory.appendingPathComponent("checkpoint-\($0)")) }
        }
        try store.save(Data([1]), validate: { _ in })
        try store.save(Data([2]), validate: { _ in })
        let original = try slots()
        let full = Data(count: CheckpointStore.maximumPayload)
        let faults: [(Error, CheckpointStore.WriteLimit)] = [
            (POSIXError(.ENOSPC), .outOfSpace), (POSIXError(.EDQUOT), .outOfSpace),
            (CocoaError(.fileWriteOutOfSpace), .outOfSpace),
            (NSError(domain: NSCocoaErrorDomain, code: CocoaError.fileWriteUnknown.rawValue,
                     userInfo: [NSFilePathErrorKey: pending.path, NSUnderlyingErrorKey: POSIXError(.EFBIG) as NSError]),
             .fileTooLarge)
        ]
        for (fault, expected) in faults {
            XCTAssertThrowsError(try store.save(full, validate: { _ in }, beforePublish: {
                XCTFail("Publication reached after a failed write")
            }, interruptWrite: { handle, bytes in
                try handle.write(contentsOf: bytes.prefix(32))
                XCTAssertEqual(try Data(contentsOf: pending), bytes.prefix(32))
                throw fault
            })) { error in
                XCTAssertEqual(error as? CheckpointStore.WriteLimit, expected)
                XCTAssertFalse(String(describing: error).contains(directory.path))
            }
            XCTAssertFalse(files.fileExists(atPath: pending.path))
            XCTAssertEqual(try slots(), original)
            XCTAssertEqual(try CheckpointStore(directory: directory).load(), Data([2]))
        }
        // Caller failures must remain distinguishable from storage failures.
        XCTAssertThrowsError(try store.save(full, validate: { _ in }, beforePublish: {
            throw POSIXError(.ENOSPC)
        })) { XCTAssertEqual(($0 as? POSIXError)?.code, .ENOSPC) }
        try store.save(full, validate: { _ in })
        XCTAssertEqual(try store.load(), full)
    }

    func testDirectoryAtReservedStagingPathPreservesLastGoodGeneration() throws {
        let fileManager = FileManager.default
        let directory = fileManager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? fileManager.removeItem(at: directory) }

        let store = try CheckpointStore(directory: directory)
        let good = Data("last-good-generation".utf8)
        try store.save(good, validate: { _ in })

        let stagingDirectory = directory.appendingPathComponent("checkpoint.pending", isDirectory: true)
        try fileManager.createDirectory(at: stagingDirectory, withIntermediateDirectories: false)
        XCTAssertThrowsError(try store.save(Data("replacement".utf8), validate: { _ in })) { error in
            guard let failure = error as? CheckpointStore.Failure else {
                XCTFail("Expected a typed checkpoint I/O failure, received \(type(of: error))")
                return
            }
            guard case .unavailable = failure else {
                XCTFail("Expected unavailable checkpoint storage, received \(failure)")
                return
            }
            XCTAssertFalse(String(describing: error).contains(directory.path))
        }

        XCTAssertEqual(try store.load(), good)
        XCTAssertTrue(fileManager.fileExists(atPath: stagingDirectory.path))
    }

    func testBoundsAndRecovery() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try CheckpointStore(directory: directory)
        let good = Data([1])
        XCTAssertNil(try store.load())
        try store.save(good, validate: { _ in })
        XCTAssertThrowsError(try store.save(Data(), validate: { _ in }))
        XCTAssertThrowsError(try store.save(Data(count: CheckpointStore.maximumPayload + 1), validate: { _ in }))
        XCTAssertThrowsError(try store.save(Data([2]), validate: {
            if $0 == good { throw CheckpointStore.Failure.invalid }
        }))
        XCTAssertThrowsError(try store.save(Data([2]), validate: { _ in },
                                              beforePublish: { throw CheckpointStore.Failure.invalid }))
        XCTAssertEqual(try store.load(), good)
        let full = Data(count: CheckpointStore.maximumPayload)
        try store.save(full, validate: { _ in })
        XCTAssertEqual(try store.load(), full)
        try Data([0]).write(to: directory.appendingPathComponent("checkpoint-0"))
        XCTAssertEqual(try store.load(), good)
        try Data([0]).write(to: directory.appendingPathComponent("checkpoint-1"))
        XCTAssertThrowsError(try store.load())
        XCTAssertThrowsError(try store.save(good, validate: { _ in }))
    }
}
