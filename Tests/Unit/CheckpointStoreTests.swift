import AegisAssets
import Foundation
import XCTest

final class CheckpointStoreTests: XCTestCase {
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
