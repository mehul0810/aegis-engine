import AegisPlatform
import Foundation
import Metal
import XCTest

final class NativePresentationCaptureTests: XCTestCase {
    @MainActor
    func testFinishedCapturePreservesDiagnosticsAndCanRetryAtNewPath() async throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("No Metal device") }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let destination = directory.appendingPathComponent("intervals.txt")

        let capture = NativePresentationCapture(device: device)
        XCTAssertEqual(capture.pendingCallbacks, 0)
        let report = try XCTUnwrap(capture.finish())
        XCTAssertEqual(report.intervalCount, 0)
        XCTAssertFalse(report.isCompleteAtFixedSize)
        XCTAssertTrue(report.summary.contains("0 intervals; 0 submitted"))
        XCTAssertTrue(report.summary.contains("Presentation resource samples: 2"))
        XCTAssertNil(capture.finish())

        let existing = Data("existing evidence".utf8)
        try existing.write(to: destination)
        XCTAssertThrowsError(try report.writeIntervals(to: destination))
        XCTAssertEqual(try Data(contentsOf: destination), existing)
        let retry = directory.appendingPathComponent("retry.txt")
        try report.writeIntervals(to: retry)
        XCTAssertEqual(try Data(contentsOf: retry), Data())
    }
}
