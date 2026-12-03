@testable import AegisAssets
import Foundation
import XCTest

final class BoundedAssetFileTests: XCTestCase {
    func testReadsRegularFileWithinByteBudget() throws {
        try withTemporaryDirectory { directory in
            let file = directory.appendingPathComponent("asset.bin")
            let bytes = Data([1, 2, 3, 4])
            try bytes.write(to: file)

            XCTAssertEqual(try BoundedAssetFile.read(file, maximumBytes: 4), bytes)
            XCTAssertEqual(try BoundedAssetFile.read(file, maximumBytes: 4, exactBytes: 4), bytes)
        }
    }

    func testRejectsFileLargerThanBudgetBeforeReadingItsContents() throws {
        try withTemporaryDirectory { directory in
            let file = directory.appendingPathComponent("sparse.bin")
            let handle = try FileHandle(forWritingTo: createEmptyFile(at: file))
            try handle.seek(toOffset: 1024 * 1024)
            try handle.write(contentsOf: Data([1]))
            try handle.close()

            XCTAssertThrowsError(try BoundedAssetFile.read(file, maximumBytes: 8)) {
                XCTAssertEqual($0 as? BoundedAssetFile.Rejection, .tooLarge)
            }
        }
    }

    func testRejectsUnexpectedExactSize() throws {
        try withTemporaryDirectory { directory in
            let file = directory.appendingPathComponent("asset.bin")
            try Data([1, 2, 3, 4]).write(to: file)

            XCTAssertThrowsError(try BoundedAssetFile.read(file, maximumBytes: 8, exactBytes: 3)) {
                XCTAssertEqual($0 as? BoundedAssetFile.Rejection, .unexpectedSize)
            }
        }
    }

    func testRejectsDirectoriesAndSymbolicLinks() throws {
        try withTemporaryDirectory { directory in
            let target = directory.appendingPathComponent("target.bin")
            try Data([1]).write(to: target)
            let link = directory.appendingPathComponent("link.bin")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

            for file in [directory, link] {
                XCTAssertThrowsError(try BoundedAssetFile.read(file, maximumBytes: 8)) {
                    XCTAssertEqual($0 as? BoundedAssetFile.Rejection, .invalidFile)
                }
            }
        }
    }

    func testRejectsInvalidCallerBudgetsBeforeOpeningFile() throws {
        try withTemporaryDirectory { directory in
            let missingFile = directory.appendingPathComponent("missing.bin")
            let invalidBudgets: [(Int, Int?)] = [
                (-1, nil),
                (Int.max, nil),
                (8, -1),
                (8, 9),
            ]

            for (maximumBytes, exactBytes) in invalidBudgets {
                XCTAssertThrowsError(
                    try BoundedAssetFile.read(missingFile, maximumBytes: maximumBytes, exactBytes: exactBytes)
                ) {
                    XCTAssertEqual($0 as? BoundedAssetFile.Rejection, .invalidLimit)
                }
            }
        }
    }

    private func createEmptyFile(at url: URL) throws -> URL {
        guard FileManager.default.createFile(atPath: url.path, contents: Data()) else {
            throw CocoaError(.fileWriteUnknown)
        }
        return url
    }

    private func withTemporaryDirectory(_ body: (URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("aegis-bounded-asset-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        try body(directory)
    }
}
