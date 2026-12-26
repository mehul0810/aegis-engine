import AegisCore
@testable import AegisPlatform
import AppKit
import MetalKit
import XCTest

final class NativeFrameCadenceTests: XCTestCase, @unchecked Sendable {
    private func device(advertised: Int = 120, active: Double? = 120,
                        thermal: QualityProfileAdvisor.Thermal = .nominal) throws -> QualityProfileAdvisor.Device {
        try XCTUnwrap(.init(advertisedMaximumFPS: advertised, activeRefreshHz: active,
                            physicalBudgetBytes: 100, gpuBudgetBytes: 100,
                            supportsSpatial: false, supportsTemporal: false, thermal: thermal))
    }

    private func limits(_ device: QualityProfileAdvisor.Device?, lowPower: Bool = false,
                        process: UInt64? = 1, metal: UInt64? = 1) -> NativeCadenceLimits {
        .init(device: device, lowPower: lowPower, processBytes: process, metalBytes: metal)
    }

    private func record(_ window: NativeCadenceWindow, count: Int, cpu: Double, gpu: Double) {
        for _ in 0..<count { window.record(cpu: cpu, gpuStart: 1, gpuEnd: 1 + gpu) }
    }

    private func presented(_ window: NativeCadenceWindow, fps: Int, count: Int? = nil) {
        for index in 1...(count ?? fps) { window.presented(at: Double(index) / Double(fps)) }
    }

    private func assertLoad(_ window: NativeCadenceWindow, _ expected: NativeCadenceWindow.Load,
                            file: StaticString = #filePath, line: UInt = #line) {
        switch (window.load(elapsed: 0.1), expected) {
        case (.insufficient, .insufficient), (.high, .high), (.steady, .steady), (.spare, .spare): break
        default: XCTFail("Unexpected cadence load", file: file, line: line)
        }
    }

    func testDisplayAndResourceLimitsUseKnownCeilingsAndFailSafeOnMissingInputs() throws {
        XCTAssertEqual(limits(try device()).maximumRequestedFPS, 120)
        XCTAssertEqual(limits(try device(advertised: 120, active: 60)).maximumRequestedFPS, 60)
        XCTAssertEqual(limits(try device(advertised: 60, active: 120)).maximumRequestedFPS, 60)
        XCTAssertEqual(limits(try device(active: nil)).maximumRequestedFPS, 60)
        XCTAssertEqual(limits(try device(active: 29)).reason, .missingTelemetry)
        XCTAssertEqual(limits(nil).reason, .missingTelemetry)
        XCTAssertEqual(limits(try device(), process: nil).reason, .missingTelemetry)
        XCTAssertEqual(limits(try device(), metal: nil).reason, .missingTelemetry)
        XCTAssertEqual(limits(try device(thermal: .fair)).maximumRequestedFPS, 60)
        XCTAssertEqual(limits(try device(thermal: .fair)).reason, .thermal)
        XCTAssertEqual(limits(try device(thermal: .serious)).reason, .thermal)
        XCTAssertEqual(limits(try device(thermal: .critical)).maximumRequestedFPS, 30)
        XCTAssertEqual(limits(try device(), lowPower: true).reason, .lowPower)
        XCTAssertEqual(limits(try device(), process: 100).reason, .memory)
        XCTAssertEqual(limits(try device(), metal: 100).reason, .memory)
        XCTAssertEqual(limits(try device(), process: 99, metal: 99).maximumRequestedFPS, 120)
        XCTAssertNil(QualityProfileAdvisor.Device(advertisedMaximumFPS: 120, activeRefreshHz: .nan,
                                                   physicalBudgetBytes: 100, gpuBudgetBytes: 100,
                                                   supportsSpatial: false, supportsTemporal: false, thermal: .nominal))
    }

    func testWindowBoundsThresholdsAndInvalidTimingFailClosed() {
        let window = NativeCadenceWindow(fps: 60)
        presented(window, fps: 60, count: 8)
        record(window, count: 7, cpu: 0.001, gpu: 0.001)
        assertLoad(window, .insufficient)
        record(window, count: 1, cpu: 0.001, gpu: 0.001)
        assertLoad(window, .spare)
        // A single over-budget sample is already at least ten percent of eight.
        window.record(cpu: 0.02, gpuStart: 1, gpuEnd: 1.001)
        assertLoad(window, .high)
        let gpuBound = NativeCadenceWindow(fps: 60)
        presented(gpuBound, fps: 60, count: 8)
        record(gpuBound, count: 8, cpu: 0.001, gpu: 0.02)
        assertLoad(gpuBound, .high)
        let steady = NativeCadenceWindow(fps: 60)
        presented(steady, fps: 60, count: 20)
        record(steady, count: 19, cpu: 0.001, gpu: 0.001)
        record(steady, count: 1, cpu: 0.01, gpu: 0.001)
        assertLoad(steady, .spare)
        record(steady, count: 1, cpu: 0.01, gpu: 0.001)
        assertLoad(steady, .steady)
        let bounded = NativeCadenceWindow(fps: 60)
        presented(bounded, fps: 60, count: 512)
        record(bounded, count: 512, cpu: 0.001, gpu: 0.001)
        record(bounded, count: 100, cpu: 1, gpu: 1)
        assertLoad(bounded, .spare)
        let invalid = NativeCadenceWindow(fps: 60)
        presented(invalid, fps: 60, count: 8)
        record(invalid, count: 8, cpu: 0.001, gpu: 0.001)
        invalid.record(cpu: .nan, gpuStart: 1, gpuEnd: 2)
        assertLoad(invalid, .insufficient)
        let missingGPU = NativeCadenceWindow(fps: 60)
        presented(missingGPU, fps: 60, count: 8)
        record(missingGPU, count: 8, cpu: 0.001, gpu: 0.001)
        missingGPU.record(cpu: 0.001, gpuStart: 0, gpuEnd: 0)
        assertLoad(missingGPU, .insufficient)
    }

    func testFastEncodingAloneCannotPromoteAStarvedOrUnobservedDisplay() {
        let window = NativeCadenceWindow(fps: 60)
        record(window, count: 60, cpu: 0.001, gpu: 0.002)
        assertLoad(window, .insufficient)
        presented(window, fps: 30)
        assertLoad(window, .high)
        window.presented(at: 0)
        assertLoad(window, .insufficient)
        // Even regular display callbacks do not prove that nearly all
        // completed new frames reached presentation.
        let unpresented = NativeCadenceWindow(fps: 60)
        record(unpresented, count: 100, cpu: 0.001, gpu: 0.002)
        presented(unpresented, fps: 60)
        XCTAssertEqual(unpresented.load(elapsed: 1), .high)
        let sparse = NativeCadenceWindow(fps: 60)
        presented(sparse, fps: 60)
        record(sparse, count: 47, cpu: 0.001, gpu: 0.002)
        XCTAssertEqual(sparse.load(elapsed: 1), .insufficient)
        let partial = NativeCadenceWindow(fps: 60)
        record(partial, count: 60, cpu: 0.001, gpu: 0.002)
        presented(partial, fps: 60, count: 30)
        XCTAssertEqual(partial.load(elapsed: 1), .high)
    }

    func testControllerHysteresisPollingScreenResetAndLateCompletion() async throws {
        try await MainActor.run {
            let controller = NativeCadenceController(maximum: .oneTwenty)
            let available = limits(try device())
            var polls = 0
            @MainActor func update(_ time: Double, _ ceiling: NativeCadenceLimits) -> Int {
                controller.update(at: time) { polls += 1; return ceiling }
            }
            XCTAssertEqual(update(0, available), 60)
            XCTAssertEqual(update(0.5, available), 60)
            XCTAssertEqual(update(.nan, available), 60)
            XCTAssertEqual(polls, 1)
            for second in 1...4 {
                presented(try XCTUnwrap(controller.window), fps: controller.requestedFPS)
                record(try XCTUnwrap(controller.window), count: controller.requestedFPS, cpu: 0.001, gpu: 0.001)
                XCTAssertEqual(update(Double(second), available), second == 4 ? 120 : 60)
            }
            for second in 5...6 {
                presented(try XCTUnwrap(controller.window), fps: controller.requestedFPS)
                record(try XCTUnwrap(controller.window), count: controller.requestedFPS, cpu: 0.04, gpu: 0.001)
                XCTAssertEqual(update(Double(second), available), second == 6 ? 60 : 120)
            }
            for second in 7...8 {
                // Inadequate timing samples fail closed after two windows.
                XCTAssertEqual(update(Double(second), available), second == 8 ? 30 : 60)
            }
            let oldWindow = try XCTUnwrap(controller.window)
            controller.invalidate()
            XCTAssertNil(controller.window)
            XCTAssertEqual(update(9, available), 30)
            record(oldWindow, count: 8, cpu: 0.001, gpu: 0.001)
            assertLoad(try XCTUnwrap(controller.window), .insufficient)
            let slowDisplay = limits(try device(advertised: 30, active: 30))
            XCTAssertEqual(update(10, slowDisplay), 30)
            XCTAssertEqual(polls, 11)
        }
    }

    func testControllerGapClearsHysteresisAndNeverExceedsCallerMaximum() async throws {
        try await MainActor.run {
            let available = limits(try device())
            let controller = NativeCadenceController(maximum: .sixty)
            XCTAssertEqual(controller.update(at: 0) { available }, 60)
            for time in 1...6 {
                presented(try XCTUnwrap(controller.window), fps: controller.requestedFPS)
                record(try XCTUnwrap(controller.window), count: controller.requestedFPS, cpu: 0.001, gpu: 0.001)
                XCTAssertEqual(controller.update(at: Double(time)) { available }, 60)
            }
            let adaptive = NativeCadenceController(maximum: .oneTwenty)
            XCTAssertEqual(adaptive.update(at: 0) { available }, 60)
            for time in 1...3 {
                presented(try XCTUnwrap(adaptive.window), fps: adaptive.requestedFPS)
                record(try XCTUnwrap(adaptive.window), count: adaptive.requestedFPS, cpu: 0.001, gpu: 0.001)
                XCTAssertEqual(adaptive.update(at: Double(time)) { available }, 60)
            }
            record(try XCTUnwrap(adaptive.window), count: adaptive.requestedFPS, cpu: 0.001, gpu: 0.001)
            XCTAssertEqual(adaptive.update(at: 6.1) { available }, 60)
            for time in [7.1, 8.1, 9.1] {
                presented(try XCTUnwrap(adaptive.window), fps: adaptive.requestedFPS)
                record(try XCTUnwrap(adaptive.window), count: adaptive.requestedFPS, cpu: 0.001, gpu: 0.001)
                XCTAssertEqual(adaptive.update(at: time) { available }, 60)
            }
            presented(try XCTUnwrap(adaptive.window), fps: adaptive.requestedFPS)
            record(try XCTUnwrap(adaptive.window), count: adaptive.requestedFPS, cpu: 0.001, gpu: 0.001)
            XCTAssertEqual(adaptive.update(at: 10.1) { available }, 120)
        }
    }

    func testFixedCadenceSkipsSamplingAndPromotionDoesNotSurviveAChangeOfContext() async throws {
        try await MainActor.run {
            XCTAssertNil(NativeFrameCadence.fixed(.oneTwenty).controller())
            XCTAssertEqual(NativeFrameCadence.fixed(.oneTwenty).initialRequest, .oneTwenty)
            let available = limits(try device())
            for reset in ["screen", "resize", "pause"] {
                let controller = try XCTUnwrap(NativeFrameCadence.adaptive(maximum: .oneTwenty).controller())
                controller.update(at: 0) { available }
                for time in 1...4 {
                    let window = try XCTUnwrap(controller.window)
                    presented(window, fps: 60)
                    record(window, count: 60, cpu: 0.001, gpu: 0.002)
                    controller.update(at: Double(time)) { available }
                }
                XCTAssertEqual(controller.requestedFPS, 120)
                if reset == "screen" { controller.invalidate() }
                if reset == "resize" { controller.drawableResized() }
                if reset != "pause" { XCTAssertEqual(controller.requestedFPS, 60) }
                // Resize cannot preserve a 120 Hz request even within its
                // existing hardware polling interval.
                let next: Double = reset == "pause" ? 9 : 4.1
                XCTAssertEqual(controller.update(at: next) { available }, 60, reset)
            }
        }
    }

    func testHardwareReportAndUnattachedViewUseSafeFallback() async throws {
        try await MainActor.run {
            let absent = NativeHardwareReport(device: nil, screen: nil)
            XCTAssertEqual(absent.cadenceLimits(device: nil).reason, .missingTelemetry)
            guard let gpu = MTLCreateSystemDefaultDevice() else { throw XCTSkip("No Metal device") }
            let headless = NativeHardwareReport(device: gpu, screen: nil)
            XCTAssertEqual(headless.cadenceLimits(device: gpu).maximumRequestedFPS, 30)
            XCTAssertEqual(headless.cadenceLimits(device: nil).reason, .missingTelemetry)
            let view = MTKView(frame: .zero, device: gpu)
            view.preferredFramesPerSecond = 120
            NativeCadenceController(maximum: .oneTwenty).apply(to: view)
            XCTAssertEqual(view.preferredFramesPerSecond, 30)
        }
    }
}
