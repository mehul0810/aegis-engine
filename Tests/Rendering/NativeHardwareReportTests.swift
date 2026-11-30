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
            XCTAssertNil(report.qualityDevice(physicalBudgetBytes: .max, gpuBudgetBytes: .max))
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

    func testQualityDeviceUsesQueriedCeilingAndCallerBudgetWhenAvailable() async throws {
        try await MainActor.run {
            let report = NativeHardwareReport()
            guard let gpu = report.gpu, let displayFPS = report.display?.advertisedMaximumFPS,
                  report.thermalState != "unknown", gpu.recommendedWorkingSetBytes > 0
            else { throw XCTSkip("Metal display capability snapshot unavailable") }
            let policy = try XCTUnwrap(report.qualityDevice(physicalBudgetBytes: 128, gpuBudgetBytes: .max))
            XCTAssertEqual(policy.advertisedMaximumFPS, displayFPS)
            XCTAssertEqual(policy.physicalBudgetBytes, 128)
            XCTAssertEqual(policy.gpuBudgetBytes, gpu.recommendedWorkingSetBytes)
            XCTAssertEqual(policy.supportsTemporal, gpu.supportsMetalFXTemporal)
            XCTAssertNil(report.qualityDevice(physicalBudgetBytes: 0, gpuBudgetBytes: .max))
        }
    }
}
