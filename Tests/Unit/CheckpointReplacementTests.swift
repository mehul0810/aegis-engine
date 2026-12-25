import AegisAssets
import Foundation
import XCTest

final class CheckpointReplacementTests: XCTestCase {
    private enum Refusal: Error { case oldSchema, newSchema, cancelled }

    private func validateV1(_ data: Data) throws {
        guard data.count == 2, data.first == 1 else { throw Refusal.oldSchema }
    }

    private func validateV2(_ data: Data) throws {
        guard data.count == 3, data.first == 2 else { throw Refusal.newSchema }
    }

    func testVersionedReplacementPreservesPriorAndRejectsStaleOrForeignSnapshots() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let a = root.appendingPathComponent("a")
        let b = root.appendingPathComponent("b")
        try FileManager.default.createDirectory(at: a, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: b, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let slot = try CheckpointStore(directory: a)
        let other = try CheckpointStore(directory: b)
        let old = Data([1, 9])
        let migrated = Data([2, 9, 0])
        let first = try slot.replace(old, replacing: nil, validatePrevious: validateV1, validateReplacement: validateV1)
        let foreign = try other.replace(old, replacing: nil, validatePrevious: validateV1, validateReplacement: validateV1)
        XCTAssertEqual(first.generation, 1)
        XCTAssertEqual(foreign.generation, 1)
        XCTAssertEqual(first.payload, old)
        let reopened = try CheckpointStore(directory: a)
        XCTAssertEqual(try reopened.loadSnapshot(), first)
        let preservedSlot = a.appendingPathComponent("checkpoint-1")
        let originalBytes = try Data(contentsOf: preservedSlot)
        func stale(_ expected: CheckpointStore.Snapshot?) {
            XCTAssertThrowsError(try reopened.replace(migrated, replacing: expected, validatePrevious: validateV1,
                                                       validateReplacement: validateV2)) {
                XCTAssertEqual($0 as? CheckpointStore.ReplacementFailure, .stale)
            }
        }
        stale(foreign)
        stale(nil)
        XCTAssertThrowsError(try reopened.replace(migrated, replacing: first, validatePrevious: validateV2,
                                                  validateReplacement: validateV2))
        XCTAssertThrowsError(try reopened.replace(old, replacing: first, validatePrevious: validateV1,
                                                  validateReplacement: validateV2))
        XCTAssertThrowsError(try reopened.replace(migrated, replacing: first, validatePrevious: validateV1,
            validateReplacement: validateV2, beforePublish: { throw Refusal.cancelled }))
        XCTAssertEqual(try reopened.loadSnapshot(), first)
        XCTAssertEqual(try Data(contentsOf: preservedSlot), originalBytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: a.appendingPathComponent("checkpoint.pending").path))

        let result = try reopened.replace(migrated, replacing: first, validatePrevious: validateV1,
                                          validateReplacement: validateV2)
        XCTAssertEqual(result.generation, 2)
        XCTAssertEqual(result.payload, migrated)
        XCTAssertEqual(try reopened.loadSnapshot(), result)
        XCTAssertEqual(try Data(contentsOf: preservedSlot), originalBytes)
        stale(first)

        // Equal payload bytes are not an equal storage revision.
        let next = try reopened.replace(migrated, replacing: result, validatePrevious: validateV2,
                                        validateReplacement: validateV2)
        XCTAssertEqual(next.generation, 3)
        XCTAssertEqual(next.payload, result.payload)
        XCTAssertThrowsError(try reopened.replace(migrated, replacing: result, validatePrevious: validateV2,
                                                  validateReplacement: validateV2)) {
            XCTAssertEqual($0 as? CheckpointStore.ReplacementFailure, .stale)
        }
        XCTAssertEqual(try other.loadSnapshot(), foreign)
    }

    func testCorruptedNewestSlotFallsBackToExactLastGoodGeneration() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try CheckpointStore(directory: directory)
        let first = try store.replace(Data([1, 3]), replacing: nil, validatePrevious: validateV1,
                                      validateReplacement: validateV1)
        let second = try store.replace(Data([1, 4]), replacing: first, validatePrevious: validateV1,
                                       validateReplacement: validateV1)
        let firstBytes = try Data(contentsOf: directory.appendingPathComponent("checkpoint-1"))
        try Data([0]).write(to: directory.appendingPathComponent("checkpoint-0"))
        let recovered = try XCTUnwrap(store.loadSnapshot())
        XCTAssertEqual(recovered, first)
        XCTAssertThrowsError(try store.replace(Data([2, 4, 0]), replacing: second, validatePrevious: validateV1,
                                              validateReplacement: validateV2)) {
            XCTAssertEqual($0 as? CheckpointStore.ReplacementFailure, .stale)
        }
        let migrated = try store.replace(Data([2, 3, 0]), replacing: recovered, validatePrevious: validateV1,
                                         validateReplacement: validateV2)
        XCTAssertEqual(migrated.generation, 2)
        XCTAssertEqual(try store.loadSnapshot(), migrated)
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("checkpoint-1")), firstBytes)
    }

    func testChangedCheckpointAtPublicationBoundaryRefusesReplacement() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let a = root.appendingPathComponent("a")
        let b = root.appendingPathComponent("b")
        try FileManager.default.createDirectory(at: a, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: b, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try CheckpointStore(directory: a)
        let fixture = try CheckpointStore(directory: b)
        let first = try store.replace(Data([1, 1]), replacing: nil, validatePrevious: validateV1,
                                      validateReplacement: validateV1)
        try fixture.save(Data([1, 1]), validate: validateV1)
        try fixture.save(Data([1, 2]), validate: validateV1)
        let injected = try Data(contentsOf: b.appendingPathComponent("checkpoint-0"))
        let staged = a.appendingPathComponent("checkpoint.pending")
        let otherValid = a.appendingPathComponent("checkpoint-0")
        XCTAssertThrowsError(try store.replace(Data([2, 1, 0]), replacing: first, validatePrevious: validateV1,
            validateReplacement: validateV2, beforePublish: {
                // Controlled fixture mutation at the publication boundary:
                // emulate a changed committed generation, not a supported competing writer.
                XCTAssertTrue(FileManager.default.fileExists(atPath: staged.path))
                try injected.write(to: otherValid)
            })) {
            XCTAssertEqual($0 as? CheckpointStore.ReplacementFailure, .stale)
        }
        XCTAssertEqual(try Data(contentsOf: otherValid), injected)
        XCTAssertEqual(try store.loadSnapshot()?.payload, Data([1, 2]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.path))
    }
}
