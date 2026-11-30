import AegisPlatform
import Foundation
import Metal
import XCTest

final class NativeHardwareReportTests: XCTestCase {
    func testReportSucceedsWithNoDeviceOrDisplayAndEncodesKnownSchema() async throws {
        try await MainActor.run {
            let report = NativeHardwareReport(device: nil, screen: nil)
            XCTAssertNil(report.gpu)
            XCTAssertNil(report.display)
            XCTAssertGreaterThan(report.activeLogicalCPUCount, 0)
            XCTAssertGreaterThan(report.physicalMemoryBytes, 0)
            let encoded = try JSONEncoder().encode(report)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
            XCTAssertEqual(json["schemaVersion"] as? Int, 1)
            XCTAssertNotNil(json["macOSVersion"] as? String)
            XCTAssertNil(json["gpu"])
            XCTAssertNil(json["display"])
        }
    }

    func testGPUValuesUseTheProvidedMetalDevice() async throws {
        try await MainActor.run {
            guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("No Metal device") }
            let gpu = try XCTUnwrap(NativeHardwareReport(device: device, screen: nil).gpu)
            XCTAssertEqual(gpu.name, device.name)
            XCTAssertEqual(gpu.recommendedWorkingSetBytes, device.recommendedMaxWorkingSetSize)
            XCTAssertEqual(gpu.maximumBufferBytes, device.maxBufferLength)
            XCTAssertEqual(gpu.unifiedMemory, device.hasUnifiedMemory)
            XCTAssertEqual(gpu.supportsRayTracingAPI, device.supportsRaytracing)
            XCTAssertEqual(gpu.supportedFamilies.contains("apple7"), device.supportsFamily(.apple7))
        }
    }
}
