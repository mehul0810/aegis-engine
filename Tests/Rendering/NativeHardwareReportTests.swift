import AegisCore
@testable import AegisPlatform
import Foundation
import Metal
import MetalFX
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
            XCTAssertEqual(json["schemaVersion"] as? Int, 2)
            XCTAssertNotNil(json["macOSVersion"] as? String)
            XCTAssertNil(json["gpu"])
            XCTAssertNil(json["display"])
            XCTAssertNil(json["gpuDeviceIdentity"])
        }
    }

    func testGPUValuesUseTheProvidedMetalDevice() async throws {
        try await MainActor.run {
            guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("No Metal device") }
            let report = NativeHardwareReport(device: device, screen: nil)
            let gpu = try XCTUnwrap(report.gpu)
            XCTAssertNil(report.techniqueEnvironment(engineRevision: "test", workloadID: "test").hardwareScopeID)
            XCTAssertEqual(report.techniqueEnvironment(engineRevision: "test", workloadID: "test",
                                                        hardwareScopeID: "frozen-device-config-1").hardwareScopeID,
                           "frozen-device-config-1")
            let boundDiagnostic = NativeMetal4Diagnostic.runBound(device: device)
            XCTAssertTrue(report.accepts(boundDiagnostic))
            XCTAssertEqual(report.techniqueEnvironment(engineRevision: "test", workloadID: "test",
                                                       metal4Diagnostic: boundDiagnostic).deviceAvailability,
                           .available)
            XCTAssertEqual(gpu.name, device.name)
            XCTAssertEqual(gpu.recommendedWorkingSetBytes, device.recommendedMaxWorkingSetSize)
            XCTAssertEqual(gpu.maximumBufferBytes, device.maxBufferLength)
            XCTAssertEqual(gpu.unifiedMemory, device.hasUnifiedMemory)
            XCTAssertEqual(gpu.supportsRayTracingAPI, device.supportsRaytracing)
            XCTAssertEqual(gpu.supportedFamilies.contains("apple7"), device.supportsFamily(.apple7))
            if #available(macOS 26.0, *) {
                XCTAssertEqual(gpu.supportsMetal4Family, device.supportsFamily(.metal4))
                XCTAssertEqual(gpu.supportedFamilies.contains("metal4"), device.supportsFamily(.metal4))
                XCTAssertEqual(gpu.supportsMetal4FXSpatial, MTLFXSpatialScalerDescriptor.supportsMetal4FX(device))
                XCTAssertEqual(gpu.supportsMetal4FXTemporal, MTLFXTemporalScalerDescriptor.supportsMetal4FX(device))
                XCTAssertEqual(gpu.supportsMetalFXFrameInterpolation, MTLFXFrameInterpolatorDescriptor.supportsDevice(device))
                XCTAssertEqual(gpu.supportsMetal4FXFrameInterpolation, MTLFXFrameInterpolatorDescriptor.supportsMetal4FX(device))
                let facts = report.techniqueEnvironment(engineRevision: "test", workloadID: "test")
                XCTAssertEqual(facts.deviceSupport["metalfx.frame_interpolation"],
                               gpu.supportsMetalFXFrameInterpolation == true ? .supported : .unsupported)
                XCTAssertEqual(facts.deviceSupport["metalfx.frame_interpolation.metal4"],
                               gpu.supportsMetal4FXFrameInterpolation == true ? .supported : .unsupported)
                XCTAssertEqual(facts.commandQueueAvailability, .unknown)
            } else {
                XCTAssertFalse(gpu.supportsMetal4Family)
                XCTAssertFalse(gpu.supportedFamilies.contains("metal4"))
                XCTAssertFalse(gpu.supportsMetal4FXSpatial)
                XCTAssertFalse(gpu.supportsMetal4FXTemporal)
                XCTAssertNil(gpu.supportsMetalFXFrameInterpolation)
                XCTAssertNil(gpu.supportsMetal4FXFrameInterpolation)
            }
        }
    }

    func testQualityDeviceUsesQueriedCeilingAndCallerBudgetWhenAvailable() async throws {
        try await MainActor.run {
            let report = NativeHardwareReport()
            guard let gpu = report.gpu, let display = report.display,
                  let displayFPS = display.advertisedMaximumFPS, let modeRefresh = display.modeRefreshHz,
                  let displayID = display.displayID,
                  report.thermalState != "unknown", gpu.recommendedWorkingSetBytes > 0
            else { throw XCTSkip("Metal display capability snapshot unavailable") }
            XCTAssertGreaterThan(displayID, 0)
            XCTAssertGreaterThan(display.modeWidthPixels ?? 0, 0)
            XCTAssertGreaterThan(display.modeHeightPixels ?? 0, 0)
            XCTAssertGreaterThan(modeRefresh, 0)
            let policy = try XCTUnwrap(report.qualityDevice(physicalBudgetBytes: 128, gpuBudgetBytes: .max))
            XCTAssertEqual(policy.advertisedMaximumFPS, displayFPS)
            XCTAssertEqual(policy.activeRefreshHz, modeRefresh)
            XCTAssertEqual(policy.physicalBudgetBytes, 128)
            XCTAssertEqual(policy.gpuBudgetBytes, gpu.recommendedWorkingSetBytes)
            XCTAssertEqual(policy.supportsTemporal, gpu.supportsMetalFXTemporal)
            XCTAssertNil(report.qualityDevice(physicalBudgetBytes: 0, gpuBudgetBytes: .max))
        }
    }

    func testTechniqueEnvironmentSeparatesOSDeviceQueueFeaturesAndResources() async throws {
        try await MainActor.run {
            let report = NativeHardwareReport(device: nil, screen: nil)
            let diagnostic = NativeMetal4Diagnostic.runBound(device: nil)
            let environment = report.techniqueEnvironment(
                engineRevision: "engine-test-revision", workloadID: "hardware-report-fixture",
                resourceAvailability: ["upload-budget": .available], metal4Diagnostic: diagnostic
            )

            XCTAssertEqual(environment.engineRevision, "engine-test-revision")
            XCTAssertEqual(environment.workloadID, "hardware-report-fixture")
            XCTAssertEqual(environment.apiAvailability["metal4.sdk"], .available)
            if #available(macOS 26.0, *) {
                XCTAssertEqual(environment.apiAvailability["metal4.os"], .available)
                XCTAssertEqual(environment.apiAvailability["metalfx.spatial.metal4.api"], .available)
                XCTAssertEqual(environment.apiAvailability["metalfx.temporal.metal4.api"], .available)
            } else {
                XCTAssertEqual(environment.apiAvailability["metal4.os"], .unavailable)
                XCTAssertEqual(environment.apiAvailability["metalfx.spatial.metal4.api"], .unavailable)
                XCTAssertEqual(environment.apiAvailability["metalfx.temporal.metal4.api"], .unavailable)
            }
            XCTAssertEqual(environment.deviceAvailability, .unavailable)
            XCTAssertEqual(environment.commandQueueAvailability, .unknown)
            XCTAssertEqual(environment.deviceSupport["metal4.family"], .unknown)
            XCTAssertEqual(environment.deviceSupport["metal4.command_queue"], .unknown)
            XCTAssertEqual(environment.deviceSupport["metalfx.spatial.metal4"], .unknown)
            XCTAssertEqual(environment.deviceSupport["metalfx.frame_interpolation"], .unknown)
            XCTAssertEqual(environment.deviceSupport["metalfx.frame_interpolation.metal4"], .unknown)
            if #available(macOS 26.0, *) {
                XCTAssertEqual(environment.apiAvailability["metalfx.frame_interpolation.api"], .available)
                XCTAssertEqual(environment.apiAvailability["metalfx.frame_interpolation.metal4.api"], .available)
            } else {
                XCTAssertEqual(environment.apiAvailability["metalfx.frame_interpolation.api"], .unavailable)
                XCTAssertEqual(environment.apiAvailability["metalfx.frame_interpolation.metal4.api"], .unavailable)
            }
            XCTAssertEqual(environment.resourceAvailability["upload-budget"], .available)

            let evidence = try XCTUnwrap(TechniqueCatalog.Measurement(
                engineRevision: environment.engineRevision, workloadID: environment.workloadID,
                hardwareScopeID: "fixture-device", cost: 1, benefit: 1
            ))
            let catalog = try TechniqueCatalog([
                .init(id: "native", qualification: .qualified, qualificationEvidence: evidence),
                .init(id: "metal4-spatial", qualification: .qualified,
                      requiredAPIs: ["metal4.sdk", "metal4.os"],
                      requiredDeviceFeatures: ["metal4.family", "metal4.command_queue"],
                      requiredResources: ["upload-budget"], qualificationEvidence: evidence,
                      fallbackID: "native")
            ])
            let decision = catalog.select(preferences: ["metal4-spatial"], environment: environment)
            XCTAssertNil(decision.selectedID)
            XCTAssertEqual(decision.rejections, [
                .missingOrStaleEvidence("metal4-spatial"), .missingOrStaleEvidence("native")
            ])

            var diagnosticObject = try XCTUnwrap(
                JSONSerialization.jsonObject(with: JSONEncoder().encode(diagnostic.report)) as? [String: Any]
            )
            diagnosticObject["status"] = "passed"
            diagnosticObject["device"] = "available"
            diagnosticObject["metal4Family"] = "supported"
            diagnosticObject["commandQueue"] = "available"
            let foreignReport = try JSONDecoder().decode(
                NativeMetal4Diagnostic.Report.self,
                from: JSONSerialization.data(withJSONObject: diagnosticObject)
            )
            let otherDevice = NSObject()
            let foreignDiagnostic = NativeMetal4Diagnostic.DeviceBoundReport(
                report: foreignReport, deviceIdentity: NativeMetalDeviceIdentity(object: otherDevice)
            )
            XCTAssertFalse(report.accepts(foreignDiagnostic))
            let foreignEnvironment = report.techniqueEnvironment(
                engineRevision: "engine-test-revision", workloadID: "hardware-report-fixture",
                metal4Diagnostic: foreignDiagnostic
            )
            XCTAssertEqual(foreignEnvironment.deviceAvailability, .unavailable)
            XCTAssertEqual(foreignEnvironment.commandQueueAvailability, .unknown)
            XCTAssertEqual(foreignEnvironment.deviceSupport["metal4.family"], .unknown)
            XCTAssertEqual(foreignEnvironment.deviceSupport["metal4.command_queue"], .unknown)

            let encoded = try JSONEncoder().encode(environment)
            let roundTrip = try JSONDecoder().decode(TechniqueCatalog.Environment.self, from: encoded)
            XCTAssertEqual(roundTrip.deviceAvailability, .unavailable)
            XCTAssertEqual(roundTrip.commandQueueAvailability, .unknown)
            XCTAssertNil(roundTrip.hardwareScopeID)
        }
    }
}
