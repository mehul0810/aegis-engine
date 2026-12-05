import AegisPlatform
import Foundation
import Metal
import XCTest

final class NativeMetal4DiagnosticTests: XCTestCase {
    func testMissingDeviceProducesMachineReadableUnqualifiedResult() throws {
        let report = NativeMetal4Diagnostic.run(device: nil)

        XCTAssertEqual(report.status, .unavailable)
        XCTAssertEqual(report.device, .unavailable)
        XCTAssertEqual(report.metal4Family, .notChecked)
        XCTAssertEqual(report.commandQueue, .notChecked)
        XCTAssertEqual(report.qualification, "not_qualified")

        let data = try JSONEncoder().encode(report)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["schemaVersion"] as? Int, 1)
        XCTAssertEqual(json["backend"] as? String, "metal4")
        XCTAssertEqual(json["status"] as? String, "unavailable")
        XCTAssertEqual(json["scope"] as? String, "one_shot_4kib_fill")
        XCTAssertEqual(json["qualification"] as? String, "not_qualified")
        XCTAssertEqual(json["completionTimeoutMilliseconds"] as? Int, 3_000)
        XCTAssertNil(json["failureCode"] as? String)
    }

    func testMetal4SmokePathCompletesWhenDeviceSupportsIt() throws {
        guard #available(macOS 26.0, *) else { throw XCTSkip("Metal 4 APIs require macOS 26") }
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("No Metal device") }
        guard device.supportsFamily(.metal4) else { throw XCTSkip("Device does not report the Metal 4 family") }

        let report = NativeMetal4Diagnostic.run(device: device)

        XCTAssertEqual(report.status, .passed)
        XCTAssertEqual(report.commandQueue, .available)
        XCTAssertEqual(report.explicitResidency, .passed)
        XCTAssertEqual(report.sharedEventCompletion, .passed)
        XCTAssertEqual(report.gpuReadback, .passed)
        XCTAssertEqual(report.matchedByteCount, NativeMetal4Diagnostic.bufferByteCount)
        XCTAssertEqual(report.qualification, "not_qualified")
    }
}
