@testable import AegisPlatform
import Dispatch
import Foundation
import XCTest

private final class DiagnosticAdmissionCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

final class NativeMetal4DiagnosticTests: XCTestCase {
    func testMissingDeviceProducesMachineReadableUnqualifiedResult() throws {
        let report = NativeMetal4Diagnostic.run(device: nil)

        XCTAssertEqual(report.status, .unavailable)
        XCTAssertNotEqual(report.sdkAPI, .notChecked)
        XCTAssertEqual(report.device, .unavailable)
        XCTAssertEqual(report.metal4Family, .notChecked)
        XCTAssertEqual(report.commandQueue, .notChecked)
        XCTAssertEqual(report.qualification, "not_qualified")

        let data = try JSONEncoder().encode(report)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["schemaVersion"] as? Int, 1)
        XCTAssertEqual(json["backend"] as? String, "metal4")
        XCTAssertEqual(json["status"] as? String, "unavailable")
        XCTAssertEqual(json["sdkAPI"] as? String, report.sdkAPI.rawValue)
        XCTAssertEqual(json["scope"] as? String, "one_shot_4kib_fill")
        XCTAssertEqual(json["qualification"] as? String, "not_qualified")
        XCTAssertEqual(json["completionTimeoutMilliseconds"] as? Int, 3_000)
        XCTAssertNil(json["failureCode"] as? String)
    }

    func testMetal4SmokePathCompletesWhenDeviceSupportsIt() throws {
        let report = NativeMetal4Diagnostic.run()

        guard report.sdkAPI == .available,
              report.osAPI == .available,
              report.metal4Family == .supported else {
            throw XCTSkip("Metal 4 SDK, OS, or device support is unavailable")
        }

        XCTAssertEqual(report.status, .passed)
        XCTAssertEqual(report.commandQueue, .available)
        XCTAssertEqual(report.explicitResidency, .passed)
        XCTAssertEqual(report.sharedEventCompletion, .passed)
        XCTAssertEqual(report.gpuReadback, .passed)
        XCTAssertEqual(report.matchedByteCount, NativeMetal4Diagnostic.bufferByteCount)
        XCTAssertEqual(report.qualification, "not_qualified")
    }

    func testSDKSupportGateProducesAnHonestUnavailableResult() {
        let report = NativeMetal4Diagnostic.run(device: nil)

        switch report.sdkAPI {
        case .unavailable:
            XCTAssertEqual(report.status, .unavailable)
            XCTAssertEqual(report.osAPI, .notChecked)
            XCTAssertEqual(report.commandQueue, .notChecked)
        case .available:
            XCTAssertEqual(report.status, .unavailable)
            XCTAssertEqual(report.device, .unavailable)
        default:
            XCTFail("SDK support must be reported as available or unavailable")
        }
    }

    func testRepeatedAndConcurrentAdmissionStaysClosedUntilCompletion() throws {
        let admission = NativeMetal4DiagnosticAdmission()
        let activePermit = try XCTUnwrap(admission.acquire())

        for _ in 0..<3 {
            let report = NativeMetal4Diagnostic.run(device: nil, admission: admission)
            XCTAssertEqual(report.status, .unavailable)
            XCTAssertEqual(report.sdkAPI, .notChecked)
            XCTAssertEqual(report.failureCode, "diagnostic_in_flight")
        }

        let unexpectedAdmissions = DiagnosticAdmissionCounter()
        DispatchQueue.concurrentPerform(iterations: 32) { _ in
            let report = NativeMetal4Diagnostic.run(device: nil, admission: admission)
            if report.status != .unavailable
                || report.sdkAPI != .notChecked
                || report.failureCode != "diagnostic_in_flight" {
                unexpectedAdmissions.increment()
            }
        }
        XCTAssertEqual(unexpectedAdmissions.value, 0)

        activePermit.release()
        let retriedReport = NativeMetal4Diagnostic.run(device: nil, admission: admission)
        XCTAssertEqual(retriedReport.status, .unavailable)
        XCTAssertNotEqual(retriedReport.sdkAPI, .notChecked)
        XCTAssertNil(retriedReport.failureCode)
    }
}
