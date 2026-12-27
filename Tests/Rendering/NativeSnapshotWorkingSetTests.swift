import AegisCore
@testable import AegisMetal
@testable import AegisPlatform
import Metal
import CryptoKit
import ImageIO
import QuartzCore
import MetalFX
import XCTest

private func waitForPressureSamplerSignal(_ semaphore: DispatchSemaphore) -> Bool {
    semaphore.wait(timeout: .now() + 1) == .success
}

@MainActor
final class NativeSnapshotWorkingSetTests: XCTestCase {
    func testPressureSamplerDrainsReadBeforeRestart() async throws {
        let cap = 1024
        let limits = try XCTUnwrap(ResourceResidencyBudgetLimits(maximumDecodePeakEstimatedBytes: 0,
            maximumStagingEstimatedBytes: 0, maximumResidentEstimatedBytes: cap,
            maximumInFlightRetirementEstimatedBytes: 0, maximumTotalEstimatedBytes: cap,
            maximumTotalLogicalBytes: cap, maximumLiveLeaseCount: 4))
        let budget = ResourceResidencyBudget(limits: limits)
        let thresholds = try XCTUnwrap(ResourcePressurePolicy.ByteThresholds(lowWaterBytes: 100,
            warningBytes: 500, criticalBytes: 900))
        let config = try XCTUnwrap(ResourcePressurePolicy.Configuration(budgetLimits: limits,
            engineEstimateThresholds: thresholds, maximumOptionalAdmissionEstimatedBytes: 100,
            maximumResidencyReductionEstimatedBytes: 0, minimumRecoverySamples: 1,
            recoveryCooldownNanoseconds: 0, observesSystemPressure: false))
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let monitor = NativeResourcePressureMonitor(budget: budget, policy: .init(configuration: config),
            source: nil, read: { entered.signal(); release.wait(); return (nil, nil) })
        let controls = try XCTUnwrap(NativeAdaptiveScene(rendererBudget: .standard, sharedBudget: budget,
                                                          budgetMilliseconds: 16))
        defer { release.signal(); controls.stopPressureSampling(); monitor.stop() }
        XCTAssertTrue(controls.startPressureSampling(monitor, intervalNanoseconds: 100_000_000,
                                                      maximumAgeNanoseconds: 200_000_000))
        let didEnter = await Task.detached { waitForPressureSamplerSignal(entered) }.value
        XCTAssertTrue(didEnter)
        controls.stopPressureSampling()
        XCTAssertFalse(controls.permitsIncrease(at: DispatchTime.now().uptimeNanoseconds))
        controls.clearPressureGate()
        XCTAssertTrue(controls.permitsIncrease(at: DispatchTime.now().uptimeNanoseconds))
        controls.stopPressureSampling()
        XCTAssertTrue(controls.permitsIncrease(at: DispatchTime.now().uptimeNanoseconds))
        XCTAssertFalse(controls.startPressureSampling(monitor, intervalNanoseconds: 100_000_000,
                                                       maximumAgeNanoseconds: 200_000_000))
        controls.setPressureDecision(nil, maximumAgeNanoseconds: 200_000_000)
        release.signal()
        var restarted = false
        for _ in 0..<100 {
            try await Task.sleep(nanoseconds: 10_000_000)
            XCTAssertFalse(controls.permitsIncrease(at: DispatchTime.now().uptimeNanoseconds))
            if controls.startPressureSampling(monitor, intervalNanoseconds: 100_000_000,
                                              maximumAgeNanoseconds: 200_000_000) { restarted = true; break }
        }
        XCTAssertTrue(restarted)
        controls.stopPressureSampling()
        XCTAssertFalse(controls.permitsIncrease(at: DispatchTime.now().uptimeNanoseconds))
    }
    func testAdaptivePressureGateRejectsStaleAndRecovers() throws {
        let cap = 1024
        let limits = try XCTUnwrap(ResourceResidencyBudgetLimits(maximumDecodePeakEstimatedBytes: 0,
            maximumStagingEstimatedBytes: 0, maximumResidentEstimatedBytes: cap,
            maximumInFlightRetirementEstimatedBytes: 0, maximumTotalEstimatedBytes: cap,
            maximumTotalLogicalBytes: cap, maximumLiveLeaseCount: 4))
        let ledger = ResourceResidencyBudget(limits: limits)
        let controls = try XCTUnwrap(NativeAdaptiveScene(rendererBudget: .standard, sharedBudget: ledger,
                                                         budgetMilliseconds: 16))
        let thresholds = try XCTUnwrap(ResourcePressurePolicy.ByteThresholds(lowWaterBytes: 100,
            warningBytes: 500, criticalBytes: 900))
        let config = try XCTUnwrap(ResourcePressurePolicy.Configuration(budgetLimits: limits,
            engineEstimateThresholds: thresholds, maximumOptionalAdmissionEstimatedBytes: 100,
            maximumResidencyReductionEstimatedBytes: 0, minimumRecoverySamples: 1,
            recoveryCooldownNanoseconds: 0, observesSystemPressure: true))
        var policy = ResourcePressurePolicy(configuration: config)
        func sample(_ time: UInt64, _ pressure: ResourcePressurePolicy.SystemPressure?) -> ResourcePressurePolicy.Decision {
            policy.evaluate(.init(residency: ledger.snapshot, systemPressure: pressure,
                                  monotonicTimeNanoseconds: time))
        }
        XCTAssertTrue(controls.permitsIncrease(at: 100))
        controls.setPressureDecision(nil, maximumAgeNanoseconds: 20, receivedAt: 100)
        XCTAssertFalse(controls.permitsIncrease(at: 100))
        let normal = sample(100, .normal)
        controls.setPressureDecision(normal, maximumAgeNanoseconds: 20, receivedAt: 100)
        XCTAssertTrue(controls.permitsIncrease(at: 120))
        XCTAssertFalse(controls.permitsIncrease(at: 121))
        XCTAssertFalse(controls.permitsIncrease(at: 99))
        controls.setPressureDecision(sample(130, .warning), maximumAgeNanoseconds: 20, receivedAt: 130)
        XCTAssertFalse(controls.permitsIncrease(at: 130))
        controls.setPressureDecision(normal, maximumAgeNanoseconds: 50, receivedAt: 131)
        XCTAssertFalse(controls.permitsIncrease(at: 131))
        XCTAssertFalse(controls.permitsIncrease(at: 130))
        let recovered = sample(140, .normal)
        controls.setPressureDecision(recovered, maximumAgeNanoseconds: 20, receivedAt: 139)
        XCTAssertFalse(controls.permitsIncrease(at: 140))
        controls.setPressureDecision(recovered, maximumAgeNanoseconds: 20, receivedAt: 140)
        XCTAssertTrue(controls.permitsIncrease(at: 140))
        controls.allowIncrease = false
        XCTAssertFalse(controls.permitsIncrease(at: 140))
        controls.clearPressureGate()
        XCTAssertFalse(controls.permitsIncrease(at: 140))
        controls.allowIncrease = true
        XCTAssertTrue(controls.permitsIncrease(at: 140))
    }
    func testAdaptiveHostSubmissionCutResizeAndDrain() async throws {
        try await checkAdaptiveHost(failDuringResize: false)
    }

    func testTerminalCommandDuringAdaptiveResizeDoesNotPrepareNewOutput() async throws {
        try await checkAdaptiveHost(failDuringResize: true)
    }

    private func checkAdaptiveHost(failDuringResize: Bool) async throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device required") }
        let limit = 16 << 20
        let ledger = ResourceResidencyBudget(limits: try XCTUnwrap(ResourceResidencyBudgetLimits(
            maximumDecodePeakEstimatedBytes: 0, maximumStagingEstimatedBytes: 0,
            maximumResidentEstimatedBytes: limit, maximumInFlightRetirementEstimatedBytes: 0,
            maximumTotalEstimatedBytes: limit, maximumTotalLogicalBytes: limit, maximumLiveLeaseCount: 32)))
        let budget = try rendererBudget()
        XCTAssertNil(NativeAdaptiveScene(rendererBudget: budget, sharedBudget: ledger, budgetMilliseconds: .nan))
        XCTAssertNil(NativeAdaptiveScene(rendererBudget: budget, sharedBudget: ledger,
                                         budgetMilliseconds: 16, maximumFramesInFlight: 4))
        let controls = try XCTUnwrap(NativeAdaptiveScene(rendererBudget: budget, sharedBudget: ledger,
                                                          budgetMilliseconds: 0.000001))
        let owner = SnapshotRendererOwner(meshes: [try mesh()], device: device, workingSet: nil, adaptive: controls)
        let subsystem = EngineSubsystem(identifier: "snapshot-renderer", start: { try owner.start() },
                                        stop: { owner.stop() })
        let runtime = try makeNativeSnapshotRuntime(configuration: .nativeLab, rendererSubsystem: subsystem)
        let lifecycle = NativeHostLifecycle(runtime: runtime)
        try lifecycle.start()
        let handle = try runtime.retainResource(XCTUnwrap(owner.renderer))
        XCTAssertEqual(handle.resource?.colorPixelFormat, .rgba16Float)
        let blue = try view(horizon: [0, 0, 1])
        let red = try view(horizon: [1, 0, 0])
        final class MutableState<T>: @unchecked Sendable {
            var value: T
            init(_ value: T) { self.value = value }
        }
        let snapshotBox = MutableState(blue)
        var now = 1.0, calls = 0
        var failDuringRetry: NativeFrameSubmissions.Ticket?
        var failures = [String]()
        let skipBox = MutableState(false)
        var driver: SnapshotDriver? = SnapshotDriver(renderer: handle, submissions: lifecycle.submissions,
            viewIdentifier: try XCTUnwrap(.init(rawValue: 1)), workingSet: nil, snapshotProvider: { aspect, _, _ in
                XCTAssertEqual(aspect, 1)
                calls += 1
                return skipBox.value ? nil : snapshotBox.value
            }, failureClock: {
                if let ticket = failDuringRetry {
                    failDuringRetry = nil
                    XCTAssertTrue(lifecycle.submissions.failGPUCompletion(ticket))
                }
                return now
            }, failureSink: { failures.append($0) })
        try driver?.enableAdaptive(controls)
        func output(_ side: Int) throws -> any MTLTexture {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb,
                width: side, height: side, mipmapped: false)
            descriptor.usage = .renderTarget
            descriptor.storageMode = .shared
            return try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        }
        let target = try output(256), resized = try output(128)
        func draw(_ texture: any MTLTexture) async throws -> AdaptiveSceneResolution.Decision {
            let initial = lifecycle.submissions.metrics.retiredCount
            driver?.draw(output: texture)
            for _ in 0..<500 {
                if lifecycle.submissions.metrics.retiredCount > initial { break }
                try await Task.sleep(for: .milliseconds(2))
            }
            XCTAssertEqual(lifecycle.submissions.metrics.retiredCount, initial + 1)
            XCTAssertFalse(lifecycle.submissions.hasGPUFailure)
            return try XCTUnwrap(controls.lastSubmission)
        }
        func pixels() -> [UInt32] {
            var data = [UInt32](repeating: 0, count: 256 * 256)
            data.withUnsafeMutableBytes { bytes in
                target.getBytes(bytes.baseAddress!, bytesPerRow: 1024, from: MTLRegionMake2D(0, 0, 256, 256),
                                mipmapLevel: 0)
            }
            return data
        }
        let initial = try await draw(target)
        XCTAssertNil(initial.previousGPUTimeMS)
        let reference = pixels()
        XCTAssertNotEqual(reference[0], reference[128 * 256 + 128])
        XCTAssertGreaterThan(Int(reference[0] & 255) - Int((reference[0] >> 16) & 255), 100)
        for _ in 0..<3 { _ = try await draw(target) }
        snapshotBox.value = red
        let lowered = try await draw(target)
        let supported = MTLFXSpatialScalerDescriptor.supportsDevice(device)
        XCTAssertEqual(lowered.input, supported ? SIMD2(192, 192) : SIMD2(256, 256))
        XCTAssertEqual(lowered.output, SIMD2(256, 256))
        let corner = pixels()[0]
        XCTAssertGreaterThan(Int((corner >> 16) & 255) - Int(corner & 255), 100)
        snapshotBox.value = blue
        controls.resetFeedback()
        skipBox.value = true
        driver?.draw(output: target)
        XCTAssertEqual(controls.lastSubmission?.input, lowered.input)
        skipBox.value = false
        let cut = try await draw(target)
        XCTAssertNil(cut.previousGPUTimeMS)
        XCTAssertEqual(pixels(), reference)
        let free = limit - ledger.snapshot.currentEstimatedByteCount
        let lease = try ledger.admit(XCTUnwrap(ResourceResidencyEstimate(logicalByteCount: free,
            estimatedByteCount: free)), to: .resident)
        let before = calls
        driver?.draw(output: resized)
        XCTAssertEqual(calls, before)
        XCTAssertEqual(driver?.lastFailureReceipt?.kind, .renderTargetAllocationFailed)
        XCTAssertEqual(controls.lastSubmission?.output, initial.output)
        driver?.draw(output: resized)
        XCTAssertEqual(calls, before)
        controls.spatialEnabled = false
        let recovered = try await draw(target)
        XCTAssertEqual(recovered.mode, .unavailable)
        XCTAssertEqual(pixels(), reference)
        XCTAssertTrue(ledger.release(lease))
        now += 2
        let smaller = try await draw(resized)
        XCTAssertEqual(smaller.output, SIMD2(128, 128))
        let callsAtStop = calls
        if failDuringResize {
            let ticket = try XCTUnwrap(lifecycle.submissions.reserve())
            XCTAssertTrue(lifecycle.submissions.submit(ticket))
            let beforeFault = ledger.snapshot
            failDuringRetry = ticket
            driver?.draw(output: try output(2048))
            XCTAssertNil(failDuringRetry)
            XCTAssertEqual(lifecycle.submissions.metrics.pendingCount, 0)
            XCTAssertTrue(lifecycle.submissions.hasGPUFailure)
            XCTAssertEqual(ledger.snapshot, beforeFault)
            XCTAssertEqual(calls, callsAtStop)
        }
        lifecycle.stopAdmission()
        XCTAssertEqual(failures.count, 1)
        let peak = ledger.snapshot.peakEstimatedByteCount
        driver?.draw(output: try output(2048))
        XCTAssertEqual(calls, callsAtStop)
        XCTAssertEqual(failures.count, 1)
        XCTAssertEqual(ledger.snapshot.peakEstimatedByteCount, peak)
        driver = nil
        guard case .stopped = await lifecycle.shutdown(timeout: 2) else { return XCTFail("Host did not drain") }
        XCTAssertEqual(ledger.snapshot.liveLeaseCount, 0)
    }

    func testDriverReportsDeniedResizeAndRateLimitsWithoutLosingLastGoodTarget() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device is required") }
        let renderer = try SceneSnapshotRenderer(device: device, color: .bgra8Unorm_srgb, meshes: [])
        let runtime = EngineRuntime(configuration: .nativeLab)
        try runtime.start()
        defer { _ = runtime.shutdown() }
        let handle = try runtime.retainResource(renderer)
        let shared = try budget(1_048_576)
        let workingSet = try NativeSceneSnapshotWorkingSet(rendererBudget: rendererBudget(),
            maximumTargetAllocationBytes: 1_048_576, maximumTargetResidencyBytes: 1_048_576,
            sharedBudget: shared)
        var now = 10.0
        var messages: [String] = []
        let frames = NativeFrameSubmissions()
        var failDuringRetry: NativeFrameSubmissions.Ticket?
        let driver = SnapshotDriver(renderer: handle, submissions: frames,
            viewIdentifier: try XCTUnwrap(.init(rawValue: 1)), workingSet: workingSet,
            snapshotProvider: { _, _, _ in nil }, failureClock: {
                if let ticket = failDuringRetry {
                    failDuringRetry = nil
                    XCTAssertTrue(frames.failGPUCompletion(ticket))
                }
                return now
            }, failureSink: { messages.append($0) })

        let original = try XCTUnwrap(driver.targetSet(width: 32, height: 32, device: device))
        XCTAssertNil(driver.targetSet(width: 16_384, height: 16_384, device: device))
        XCTAssertEqual(driver.lastFailureReceipt?.kind, .renderTargetAllocationFailed)
        XCTAssertEqual(messages.count, 1)
        XCTAssertTrue(messages[0].contains("renderTargetAllocationFailed"))
        XCTAssertTrue(driver.targetSet(width: 32, height: 32, device: device) === original)

        now = 10.5
        XCTAssertNil(driver.targetSet(width: 16_383, height: 16_384, device: device))
        XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(driver.lastFailureReceipt?.kind, .renderTargetAllocationFailed)
        now = 11
        XCTAssertNil(driver.targetSet(width: 16_382, height: 16_384, device: device))
        XCTAssertEqual(messages.count, 2)
        XCTAssertTrue(driver.targetSet(width: 32, height: 32, device: device) === original)
        let recovered = try XCTUnwrap(driver.targetSet(width: 64, height: 64, device: device))
        XCTAssertEqual(recovered.width, 64)
        XCTAssertEqual(recovered.height, 64)
        XCTAssertEqual(messages.count, 2)

        let previous = shared.snapshot
        let ticket = try XCTUnwrap(frames.reserve())
        XCTAssertTrue(frames.submit(ticket))
        driver.reportCommandFailure()
        XCTAssertEqual(messages.count, 2)
        failDuringRetry = ticket
        XCTAssertNil(driver.targetSet(width: 32, height: 32, device: device))
        XCTAssertNil(failDuringRetry)
        XCTAssertTrue(frames.canReplaceTargetGeneration)
        XCTAssertFalse(frames.canAdmitTargetReplacement)
        XCTAssertNil(driver.targetSet(width: 64, height: 64, device: device))
        XCTAssertEqual(shared.snapshot, previous)
        driver.reportCommandFailure()
        driver.reportCommandFailure()
        XCTAssertEqual(messages.count, 3)
        XCTAssertTrue(messages.last?.contains("gpuCommandCompletionFailed") == true)
        XCTAssertEqual(driver.lastFailureReceipt?.kind, .gpuCommandCompletionFailed)
    }

    private func budget(_ maximum: Int) throws -> ResourceResidencyBudget {
        ResourceResidencyBudget(limits: try XCTUnwrap(.init(
            maximumDecodePeakEstimatedBytes: 0, maximumStagingEstimatedBytes: 0,
            maximumResidentEstimatedBytes: maximum, maximumInFlightRetirementEstimatedBytes: 0,
            maximumTotalEstimatedBytes: maximum, maximumTotalLogicalBytes: maximum,
            maximumLiveLeaseCount: 8)))
    }

    func testDeniedTierReplacementKeepsOtherInFlightSlot() async throws {
        guard let device = MTLCreateSystemDefaultDevice(), MTLFXSpatialScalerDescriptor.supportsDevice(device),
              let gate = device.makeSharedEvent() else { throw XCTSkip("MetalFX and shared events required") }
        let cap = 768 << 20
        let ledger = ResourceResidencyBudget(limits: try XCTUnwrap(ResourceResidencyBudgetLimits(
            maximumDecodePeakEstimatedBytes: 0, maximumStagingEstimatedBytes: 0,
            maximumResidentEstimatedBytes: cap, maximumInFlightRetirementEstimatedBytes: 0,
            maximumTotalEstimatedBytes: cap, maximumTotalLogicalBytes: cap, maximumLiveLeaseCount: 32)))
        let renderer = try SceneSnapshotRenderer(device: device, color: .rgba16Float, meshes: [mesh()],
            budget: rendererBudget(), sharedBudget: ledger)
        let resolution = try AdaptiveSceneResolution(renderer: renderer, ledger: ledger,
            budgetMilliseconds: 0.000001, maximumFramesInFlight: 2, profile: .reconstructed4K(initial: .quality))
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb,
            width: 3840, height: 2160, mipmapped: false)
        desc.storageMode = .private
        desc.usage = .renderTarget
        let outputs = try (0..<2).map { _ in try XCTUnwrap(device.makeTexture(descriptor: desc)) }
        let snapshot = try view(aspectRatio: 16.0 / 9)
        func submit(_ slot: Int, waitingFor value: UInt64 = 0, rejected: Bool = false) throws -> SceneSnapshotFrame {
            let frame = try renderer.beginFrame()
            if value > 0 { try frame.wait(for: gate, value: value) }
            let decision = try resolution.encode(snapshot: snapshot, viewIdentifier: XCTUnwrap(.init(rawValue: 1)),
                                                  output: outputs[slot], frame: frame)
            XCTAssertEqual(decision.input, AdaptiveResolution.Tier.quality.size)
            XCTAssertEqual(decision.mode, .spatial)
            XCTAssertEqual(decision.rejectedReplacement, rejected ? AdaptiveResolution.Tier.balanced.size : nil)
            try frame.submit()
            return frame
        }
        for _ in 0..<3 { try submit(0).waitUntilCompleted() }
        try await Task.sleep(for: .seconds(5))
        let before = ledger.snapshot
        let occupied = cap - before.currentEstimatedByteCount - (70 << 20)
        let pressure = try ledger.admit(XCTUnwrap(ResourceResidencyEstimate(
            logicalByteCount: occupied, estimatedByteCount: occupied)), to: .resident)
        // Retire only the fourth timing. The fifth command still owns its target slot.
        defer { if gate.signaledValue < 2 { gate.signaledValue = 2 } }
        let fourth = try submit(0, waitingFor: 1)
        let fifth = try submit(1, waitingFor: 2)
        gate.signaledValue = 1
        try fourth.waitUntilCompleted()
        XCTAssertEqual(fourth.status, .completed)
        let retained = try submit(0, rejected: true)
        XCTAssertTrue(ledger.release(pressure))
        XCTAssertEqual(ledger.snapshot.liveLeaseCount, before.liveLeaseCount)
        XCTAssertEqual(ledger.snapshot.currentEstimatedByteCount, before.currentEstimatedByteCount)
        gate.signaledValue = 2
        for frame in [fifth, retained] {
            try frame.waitUntilCompleted()
            XCTAssertEqual(frame.status, .completed)
        }
        try submit(1).waitUntilCompleted()
    }

    func testReconstructedHostRecoversAbandonedScaler() async throws {
        guard let device = MTLCreateSystemDefaultDevice(), MTLFXSpatialScalerDescriptor.supportsDevice(device)
        else { throw XCTSkip("MetalFX spatial device required") }
        let limit = 512 << 20
        let ledger = ResourceResidencyBudget(limits: try XCTUnwrap(ResourceResidencyBudgetLimits(
            maximumDecodePeakEstimatedBytes: 0, maximumStagingEstimatedBytes: limit,
            maximumResidentEstimatedBytes: limit, maximumInFlightRetirementEstimatedBytes: 0,
            maximumTotalEstimatedBytes: limit, maximumTotalLogicalBytes: limit, maximumLiveLeaseCount: 32)))
        let budget = try rendererBudget()
        let controls = try XCTUnwrap(NativeAdaptiveScene(rendererBudget: budget, sharedBudget: ledger,
            budgetMilliseconds: 0.000001, maximumFramesInFlight: 1, profile: .reconstructed4K(initial: .quality)))
        let renderer = try SceneSnapshotRenderer(device: device, color: .rgba16Float, meshes: [mesh()],
            budget: budget, sharedBudget: ledger)
        let resolution = try controls.makeResolution(renderer: renderer)
        func target(_ width: Int, _ height: Int) throws -> any MTLTexture {
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb,
                width: width, height: height, mipmapped: false)
            desc.storageMode = .private
            desc.usage = .renderTarget
            return try XCTUnwrap(device.makeTexture(descriptor: desc))
        }
        let output = try target(3840, 2160)
        func encode(_ texture: any MTLTexture, abandon: Bool = false) throws -> AdaptiveSceneResolution.Decision {
            let frame = try renderer.beginFrame()
            let snapshot = try view(aspectRatio: Float(texture.width) / Float(texture.height))
            let decision = try controls.encode(resolution, snapshot: snapshot, view: XCTUnwrap(.init(rawValue: 1)),
                                               output: texture, frame: frame)
            if abandon {
                frame.abandon()
            } else {
                try frame.submit()
                controls.submitted(decision)
                try frame.waitUntilCompleted()
                XCTAssertEqual(frame.status, .completed)
            }
            return decision
        }
        XCTAssertEqual(try encode(output).input, SIMD2(2560, 1440))
        for _ in 0..<3 { XCTAssertEqual(try encode(output).input, SIMD2(2560, 1440)) }
        try await Task.sleep(for: .seconds(5))
        XCTAssertEqual(try encode(output).input, SIMD2(1920, 1080))
        controls.resetFeedback()
        XCTAssertEqual(try encode(output).input, SIMD2(1920, 1080))
        XCTAssertEqual(try encode(output, abandon: true).mode, .spatial)
        let retry = try encode(output)
        XCTAssertEqual(retry.mode, .spatial)
        XCTAssertEqual(retry.input, SIMD2(1920, 1080))
        XCTAssertNil(retry.previousGPUTimeMS)
        controls.spatialEnabled = false
        XCTAssertEqual(try encode(output).mode, .unavailable)
        controls.setPressureDecision(nil, maximumAgeNanoseconds: 1)
        controls.spatialEnabled = true
        let resumed = try encode(output)
        XCTAssertEqual(resumed.mode, .spatial)
        XCTAssertEqual(resumed.input, SIMD2(1920, 1080))
        XCTAssertNil(resumed.previousGPUTimeMS)
        XCTAssertEqual(try encode(target(256, 256)).mode, .unavailable)
    }

    func testSparseSnapshotChannelsDeadlinesAndRecovery() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device required") }
        typealias Samples = NativeFrameDiagnosticCaptureSession.SnapshotSamples
        func texture(_ format: MTLPixelFormat, width: Int = 3,
                     storage: MTLStorageMode = .shared) throws -> any MTLTexture {
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format,
                width: width, height: 2, mipmapped: false)
            desc.storageMode = storage
            return try XCTUnwrap(device.makeTexture(descriptor: desc))
        }
        let input = try texture(.bgra8Unorm_srgb)
        let bgra: [UInt8] = [0, 255, 4, 0,  125, 7, 86, 255,  18, 9, 240, 18,
                             19, 50, 73, 120,  255, 0, 0, 255,  8, 99, 12, 255]
        let rgba = Data([4, 255, 0, 0,  86, 7, 125, 255,  240, 9, 18, 18,
                         73, 50, 19, 120,  0, 0, 255, 255,  12, 99, 8, 255])
        bgra.withUnsafeBytes { raw in
            input.replace(region: MTLRegionMake2D(0, 0, 3, 2), mipmapLevel: 0,
                          withBytes: raw.baseAddress!, bytesPerRow: 12)
        }
        let expected = try XCTUnwrap(Samples.encodeRGBA(rgba, width: 3, height: 2) { true })
        for _ in 0..<2 {
            let pair = try XCTUnwrap(Samples.encode(input) { true })
            XCTAssertEqual(pair.png, expected.png)
            XCTAssertEqual(pair.hash, SHA256.hash(data: rgba).map { String(format: "%02x", $0) }.joined())
            XCTAssertNil(Samples.encode(input) { false })
            var windowChecks = 0
            XCTAssertNil(Samples.encode(input) {
                windowChecks += 1
                return windowChecks == 1
            })
            XCTAssertGreaterThan(windowChecks, 1)
            XCTAssertNil(try Samples.encode(texture(.rgba8Unorm_srgb)) { true })
            XCTAssertNil(try Samples.encode(texture(.bgra8Unorm_srgb, width: 3841)) { true })
            XCTAssertNil(try Samples.encode(texture(.bgra8Unorm_srgb, storage: .private)) { true })
        }
        XCTAssertEqual(Samples.encode(input) { true }?.png, expected.png)
    }

    func testSparseSpatialPairsMatchOffscreenOutputAndRequirePresentation() async throws {
        guard let device = MTLCreateSystemDefaultDevice(), MTLFXSpatialScalerDescriptor.supportsDevice(device)
        else { throw XCTSkip("MetalFX spatial device required") }
        let cap = 512 << 20
        let ledger = ResourceResidencyBudget(limits: try XCTUnwrap(ResourceResidencyBudgetLimits(
            maximumDecodePeakEstimatedBytes: 0, maximumStagingEstimatedBytes: cap,
            maximumResidentEstimatedBytes: cap, maximumInFlightRetirementEstimatedBytes: 0,
            maximumTotalEstimatedBytes: cap, maximumTotalLogicalBytes: cap, maximumLiveLeaseCount: 32)))
        let renderer = try SceneSnapshotRenderer(device: device, color: .rgba16Float, meshes: [mesh()],
            budget: rendererBudget(), sharedBudget: ledger)
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb,
            width: 3840, height: 2160, mipmapped: false)
        desc.storageMode = .shared
        desc.usage = .renderTarget
        let output = try XCTUnwrap(device.makeTexture(descriptor: desc))
        let snapshot = try view(horizon: [0, 0, 1], aspectRatio: 16.0 / 9)
        let digest = String(repeating: "a", count: 64)
        for (tier, presented) in [(AdaptiveResolution.Tier.quality, true), (.balanced, true), (.quality, false)] {
            let resolution = try AdaptiveSceneResolution(renderer: renderer, ledger: ledger, budgetMilliseconds: 16,
                maximumFramesInFlight: 1, profile: .reconstructed4K(initial: tier))
            let origin = CACurrentMediaTime() - 65
            let session = try NativeFrameDiagnosticCaptureSession(metadata: .init(
                evidenceScope: .synthetic, hostProfile: .synthetic,
                source: .init(commit: String(digest.prefix(40)), buildID: "synthetic", binarySHA256: digest,
                              toolchain: "synthetic"), hardwareReportSHA256: digest, routeSHA256: digest,
                workloadSHA256: digest, target: .init(targetFPS: 60, outputMode: .reconstructed,
                    internalWidth: tier.size.x, internalHeight: tier.size.y, outputWidth: 3840, outputHeight: 2160)),
                routeStartHostTime: origin, maximumRequests: 4, adaptive: true, captureVisualSamples: true, captureResources: true)
            let start = CACurrentMediaTime()
            let frame = try renderer.beginFrame()
            let decision = try resolution.encode(snapshot: snapshot, viewIdentifier: XCTUnwrap(.init(rawValue: 1)),
                                                 output: output, frame: frame)
            let observation = try XCTUnwrap(session.beginSnapshot(routeFrameID: 1, decision: decision,
                drawableSize: SIMD2(3840, 2160), cpuStart: start, requestedAt: CACurrentMediaTime()))
            let samples = try XCTUnwrap(session.snapshotSamples)
            // Exhaust staging headroom before attempting the optional pair.
            let free = cap - ledger.snapshot.currentEstimatedByteCount
            let reservation = try ledger.admit(XCTUnwrap(ResourceResidencyEstimate(
                logicalByteCount: free, estimatedByteCount: free)), to: .staging)
            XCTAssertNil(resolution.sample(frame))
            XCTAssertTrue(ledger.release(reservation))
            samples.stage(observation.receipt, width: decision.input.x, resolution: resolution, frame: frame)
            let charged = ledger.snapshot.staging.estimatedByteCount
            XCTAssertGreaterThan(charged, 0)
            samples.stage(observation.receipt, width: decision.input.x, resolution: resolution, frame: frame)
            XCTAssertEqual(ledger.snapshot.staging.estimatedByteCount, charged)
            observation.sampleResources(device: device)
            try frame.submit()
            observation.finish(committedAt: CACurrentMediaTime(), handlerInstalled: true)
            try frame.waitUntilCompleted()
            let completedAt = CACurrentMediaTime()
            var completedOutput: Data?
            if presented {
                var bytes = Data(count: 3840 * 2160 * 4)
                bytes.withUnsafeMutableBytes { (storage: UnsafeMutableRawBufferPointer) in
                    output.getBytes(storage.baseAddress!, bytesPerRow: 3840 * 4,
                                    from: MTLRegionMake2D(0, 0, 3840, 2160), mipmapLevel: 0)
                }
                completedOutput = bytes
            }
            observation.complete(frame.status, start: frame.gpuStartTime, end: frame.gpuEndTime, at: completedAt)
            // Synthetic callback only. No drawable is presented in this control.
            _ = session.bridge.recordPresentationTime(presented ? CACurrentMediaTime() : 0,
                                                       for: observation.receipt.presentationToken)
            let result = await session.finishAfterCallbacks(by: .now() + 5)
            guard case .finalized(let report) = result else { return XCTFail("Capture did not drain") }
            XCTAssertFalse(report.captureEvidenceComplete)
            XCTAssertEqual(ledger.snapshot.staging.estimatedByteCount, 0)
            XCTAssertEqual(report.resourceWindowCovered, false)
            XCTAssertEqual(report.resourceSampleCount, 1)
            let resource = try XCTUnwrap(report.resourceWindow?.rows.first)
            XCTAssertEqual(resource.frameID, observation.receipt.frame.frameID)
            XCTAssertGreaterThan(resource.processBytes, 0)
            XCTAssertGreaterThanOrEqual(resource.metalBytes, 0)
            XCTAssertEqual(report.visualSamples.count, presented ? 1 : 0)
            let manager = FileManager.default
            let parent = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try manager.createDirectory(at: parent, withIntermediateDirectories: false)
            defer { try? manager.removeItem(at: parent) }
            let run = parent.appendingPathComponent("run-01")
            try report.writeCapture(in: parent, runName: "run-01")
            XCTAssertThrowsError(try report.writeCapture(in: parent, runName: "run-01"))
            XCTAssertEqual(try manager.contentsOfDirectory(atPath: parent.path), ["run-01"])
            XCTAssertEqual(try Data(contentsOf: run.appendingPathComponent("capture-events.jsonl")), report.ledgerJSONL)
            guard presented else {
                XCTAssertFalse(manager.fileExists(atPath: run.appendingPathComponent("pixels").path))
                continue
            }
            let pair = try XCTUnwrap(report.visualSamples.first)
            let prefix = "pixels/visual-samples/\(pair.id)"
            let savedInput = try Data(contentsOf: run.appendingPathComponent(prefix + ".internal.png"))
            let savedOutput = try Data(contentsOf: run.appendingPathComponent(prefix + ".output.png"))
            XCTAssertEqual(savedInput, pair.internalPNG)
            XCTAssertEqual(savedOutput, pair.outputPNG)
            let lines = try XCTUnwrap(report.ledgerJSONL).split(separator: 10)
            let rows = try lines.map { try JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let row = try XCTUnwrap(rows.compactMap { $0 }.first { $0["type"] as? String == "visualSample" })
            XCTAssertEqual(row["sampleId"] as? String, pair.id)
            for (png, size, key) in [(savedInput, tier.size, "internalPixelSha256"),
                                     (savedOutput, decision.output, "outputPixelSha256")] {
                // Match the physical bundle reporter's noninterlaced RGBA8 IHDR contract.
                XCTAssertEqual(Array(png.dropFirst(24).prefix(5)), [8, 6, 0, 0, 0])
                let source = try XCTUnwrap(CGImageSourceCreateWithData(png as CFData, nil))
                let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
                XCTAssertEqual(SIMD2(image.width, image.height), size)
                let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
                let rect = CGRect(x: 0, y: 0, width: size.x, height: size.y)
                func decode(_ format: UInt32) throws -> Data {
                    let context = try XCTUnwrap(CGContext(data: nil, width: size.x, height: size.y,
                        bitsPerComponent: 8, bytesPerRow: size.x * 4, space: space, bitmapInfo: format))
                    context.draw(image, in: rect)
                    return Data(bytes: try XCTUnwrap(context.data), count: size.x * size.y * 4)
                }
                let rgba = try decode(CGImageAlphaInfo.premultipliedLast.rawValue)
                XCTAssertEqual(row[key] as? String, SHA256.hash(data: rgba).map { String(format: "%02x", $0) }.joined())
                if size == decision.output {
                    var actual = Data(count: size.x * size.y * 4)
                    actual.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
                        output.getBytes(bytes.baseAddress!, bytesPerRow: size.x * 4,
                            from: MTLRegionMake2D(0, 0, size.x, size.y), mipmapLevel: 0)
                    }
                    XCTAssertNotEqual(actual[0], actual[(size.y / 2 * size.x + size.x / 2) * 4])
                    func compare(_ lhs: Data, _ rhs: Data, _ label: String) {
                        guard lhs != rhs else { return }
                        let first = lhs.withUnsafeBytes { (left: UnsafeRawBufferPointer) in
                            rhs.withUnsafeBytes { (right: UnsafeRawBufferPointer) -> Int? in
                                for i in 0..<min(left.count, right.count) where left[i] != right[i] { return i }
                                return nil
                            }
                        }
                        XCTFail("\(label), tier \(tier), first differing byte: \(first.map(String.init) ?? "length")")
                    }
                    let before = try XCTUnwrap(completedOutput)
                    compare(actual, before, "Output changed after GPU completion")
                    var swizzled = rgba
                    swizzled.withUnsafeMutableBytes { (storage: UnsafeMutableRawBufferPointer) in
                        let p = storage.baseAddress!.assumingMemoryBound(to: UInt8.self)
                        for i in stride(from: 0, to: storage.count, by: 4) {
                            let red = p[i]
                            p[i] = p[i + 2]
                            p[i + 2] = red
                        }
                    }
                    compare(before, swizzled, "Captured RGBA differs from completed output")
                    let decoded = try decode(CGBitmapInfo.byteOrder32Little.rawValue
                                             | CGImageAlphaInfo.premultipliedFirst.rawValue)
                    compare(swizzled, decoded, "PNG decodes differently into BGRA")
                    XCTAssertEqual(actual, decoded)
                }
            }
        }
    }

    private func rendererBudget() throws -> SceneSnapshotRendererBudget {
        try XCTUnwrap(.init(maximumMeshes: 4, maximumInstances: 4, maximumResourceBytes: 65_536,
                             maximumTextures: 4, maximumDrawCalls: 4))
    }

    private func mesh() throws -> SceneRenderMesh {
        let vertices = [SceneMesh.Vertex(position: [-1, -1, 0], normal: [0, 0, 1]),
                        SceneMesh.Vertex(position: [1, -1, 0], normal: [0, 0, 1]),
                        SceneMesh.Vertex(position: [0, 1, 0], normal: [0, 0, 1])]
        let mesh = try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0, 1, 2], linearColor: [1, 0, 0]))
        return SceneRenderMesh(identifier: try XCTUnwrap(.init(rawValue: 1)), mesh: mesh)
    }

    private func view(horizon: SIMD3<Float>? = nil, aspectRatio: Float = 1) throws -> RenderSceneSnapshot {
        let origin = try XCTUnwrap(WorldPosition(meters: .zero))
        let camera = SceneCameraPose(position: origin, orientation: .identity)
        let projection = try XCTUnwrap(ScenePerspectiveProjection(verticalFieldOfViewRadians: .pi / 3,
                                                                   aspectRatio: aspectRatio, nearPlaneMeters: 0.1,
                                                                   farPlaneMeters: 100))
        let view = try XCTUnwrap(SceneRenderView(identifier: .init(rawValue: 1)!,
                                                previousCameraPose: camera, currentCameraPose: camera,
                                                projection: projection, worldOrigin: origin,
                                                maximumAxisOffsetMeters: 100, visibilityMask: .max))
        let position = try XCTUnwrap(origin.offset(by: [0, 0, -3]))
        let pose = try XCTUnwrap(SceneRenderPose(position: position, orientation: .identity))
        let instance = SceneRenderInstance(identifier: .init(rawValue: 2)!, entityIdentifier: .init(rawValue: 3)!,
                                           meshIdentifier: .init(rawValue: 1)!, previousPose: pose,
                                           currentPose: pose, visibilityMask: .max)
        var air = [SceneRenderIdentifier: SceneAtmosphere]()
        if let horizon {
            air[try XCTUnwrap(.init(rawValue: 1))] = try XCTUnwrap(SceneAtmosphere(linearHazeColor: horizon,
                extinctionPerMeter: 0, wetness: 0, reflectsWetSurfaces: false,
                usesHazeBackground: true, usesWetnessMask: false))
        }
        return try XCTUnwrap(RenderSceneSnapshot(frameIdentifier: 1, interpolationAlpha: 0,
                                                 views: [view], instances: [instance],
                                                 budget: .init(maximumViews: 1, maximumInstances: 1,
                                                               maximumLogicalBytes: 4096)!, localLights: nil, atmospheres: air))
    }

    func testSharedTargetReservationRejectsAndRecoversTransactionally() throws {
        let shared = try budget(100)
        var other: ResourceResidencyLease? = try shared.admit(.init(logicalByteCount: 30, estimatedByteCount: 30)!,
                                                              to: .resident)
        let targets = try SceneSnapshotRenderTargetResidencyBudget(maximumByteCount: 100, sharedBudget: shared)
        var target: SceneSnapshotRenderTargetResidencyBudget.Reservation? = try targets.reserve(60)
        XCTAssertEqual(shared.snapshot.currentEstimatedByteCount, 90)
        XCTAssertEqual(shared.snapshot.currentLogicalByteCount, 30)
        XCTAssertThrowsError(try XCTUnwrap(target).resize(to: 80)) {
            XCTAssertEqual($0 as? SceneSnapshotRenderTargetError, .sharedResidencyBudgetExceeded)
        }
        XCTAssertEqual(targets.reservedByteCount, 60)
        XCTAssertEqual(shared.snapshot.currentEstimatedByteCount, 90)
        other = nil
        XCTAssertNil(other)
        try XCTUnwrap(target).resize(to: 80)
        XCTAssertEqual(targets.reservedByteCount, 80)
        XCTAssertEqual(shared.snapshot.currentEstimatedByteCount, 80)
        target = nil
        XCTAssertEqual(targets.reservedByteCount, 0)
        XCTAssertEqual(shared.snapshot.liveLeaseCount, 0)
    }

    func testRendererAdmissionFailureAndStartupFailureReleaseReservations() throws {
        let resource = try mesh()
        let planned = try SceneSnapshotRenderer.admittedLogicalResourceBytes([resource], budget: rendererBudget())
        let limited = try budget(planned - 1)
        let bounded = try NativeSceneSnapshotWorkingSet(rendererBudget: rendererBudget(),
                                                        maximumTargetAllocationBytes: 128,
                                                        maximumTargetResidencyBytes: 128, sharedBudget: limited)
        if let device = MTLCreateSystemDefaultDevice() {
            let rejected = SnapshotRendererOwner(meshes: [resource], device: device, workingSet: bounded)
            XCTAssertThrowsError(try rejected.start()) {
                XCTAssertEqual($0 as? ResourceResidencyBudgetError,
                               .phaseBudgetExceeded(phase: .resident, requiredEstimatedByteCount: planned,
                                                    limit: planned - 1))
            }
            XCTAssertEqual(limited.snapshot.liveLeaseCount, 0)
        }
        let sufficient = try budget(planned + 128)
        let retry = try NativeSceneSnapshotWorkingSet(rendererBudget: rendererBudget(),
                                                      maximumTargetAllocationBytes: 128,
                                                      maximumTargetResidencyBytes: 128, sharedBudget: sufficient)
        XCTAssertThrowsError(try SnapshotRendererOwner(meshes: [resource], device: nil, workingSet: retry).start())
        XCTAssertEqual(sufficient.snapshot.liveLeaseCount, 0)
        XCTAssertNil(try? NativeSceneSnapshotWorkingSet(rendererBudget: rendererBudget(),
                                                        maximumTargetAllocationBytes: 129,
                                                        maximumTargetResidencyBytes: 128, sharedBudget: sufficient))
    }

    func testRendererLeaseFollowsSubmittedAndAbandonedFrames() throws {
        guard let device = MTLCreateSystemDefaultDevice(), let gate = device.makeSharedEvent() else {
            throw XCTSkip("Metal and shared events are required")
        }
        defer { gate.signaledValue = 1 }
        let resource = try mesh()
        let planned = try SceneSnapshotRenderer.admittedLogicalResourceBytes([resource], budget: rendererBudget())
        let shared = try budget(planned)
        var renderer: SceneSnapshotRenderer? = try SceneSnapshotRenderer(device: device, color: .bgra8Unorm_srgb,
                                                                         meshes: [resource], budget: rendererBudget(),
                                                                         sharedBudget: shared)
        let rendererWasReleased = { [weak renderer] in renderer == nil }
        let targets = try SceneSnapshotRenderTargetSet(device: device, colorPixelFormat: .bgra8Unorm_srgb,
                                                       width: 32, height: 32, allocationBudgetBytes: 262_144)
        let frame = try XCTUnwrap(renderer).beginFrame()
        try frame.wait(for: gate, value: 1)
        _ = try XCTUnwrap(renderer).encode(snapshot: view(), viewIdentifier: .init(rawValue: 1)!,
                                            renderTargets: targets, frame: frame)
        try frame.submit()
        renderer = nil
        XCTAssertTrue(rendererWasReleased())
        XCTAssertEqual(shared.snapshot.resident.logicalByteCount, planned)
        XCTAssertEqual(shared.snapshot.liveLeaseCount, 1)
        XCTAssertThrowsError(try SceneSnapshotRenderer(device: device, color: .bgra8Unorm_srgb,
                                                        meshes: [resource], budget: rendererBudget(),
                                                        sharedBudget: shared))
        gate.signaledValue = 1
        try frame.waitUntilCompleted()
        XCTAssertEqual(frame.status, .completed)
        XCTAssertEqual(shared.snapshot.liveLeaseCount, 0)
        var retry: SceneSnapshotRenderer? = try SceneSnapshotRenderer(device: device, color: .bgra8Unorm_srgb,
                                                                      meshes: [resource], budget: rendererBudget(),
                                                                      sharedBudget: shared)
        let abandoned = try XCTUnwrap(retry).beginFrame()
        retry = nil
        XCTAssertEqual(shared.snapshot.liveLeaseCount, 1)
        abandoned.abandon()
        XCTAssertEqual(shared.snapshot.liveLeaseCount, 0)
    }

    func testDrainedResizeRecoversFromOverlapAndPreservesImpossibleRequest() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device is required") }
        let allocationLimit = 1_048_576
        // Ask the real graph to report planning and reconciliation for both extents.
        func actual(_ side: Int) throws -> (planned: Int, allocated: Int) {
            let initial = try SceneSnapshotRenderTargetSet(device: device, colorPixelFormat: .bgra8Unorm_srgb,
                width: 16, height: 16, allocationBudgetBytes: allocationLimit)
            var observed: [Int] = []
            let temporary = try initial.resized(width: side, height: side, observingHeapBytes: { observed.append($0) })
            XCTAssertEqual(observed.first, temporary.plannedHeapByteCount)
            XCTAssertEqual(observed.max(), max(temporary.plannedHeapByteCount, temporary.allocatedByteCount))
            return (temporary.plannedHeapByteCount, temporary.allocatedByteCount)
        }
        let small = try actual(32)
        let large = try actual(64)
        let cap = max(small.allocated, large.allocated)
        let shared = try budget(cap)
        let workingSet = try NativeSceneSnapshotWorkingSet(rendererBudget: rendererBudget(),
            maximumTargetAllocationBytes: cap, maximumTargetResidencyBytes: cap, sharedBudget: shared)
        var current: SceneSnapshotRenderTargetSet? = try .init(device: device, colorPixelFormat: .bgra8Unorm_srgb,
            width: 32, height: 32, allocationBudgetBytes: cap, residencyBudget: workingSet.targetBudget)
        func advance(_ width: Int, _ height: Int, _ drained: Bool) throws {
            let next = try SnapshotTargetRecovery.resize(current: &current, width: width, height: height,
                                                          device: device, workingSet: workingSet,
                                                          submissionsDrained: drained)
            current = next
        }
        let firstBytes = try XCTUnwrap(current).allocatedByteCount
        var failedSizes: [Int] = []
        XCTAssertThrowsError(try XCTUnwrap(current).resized(width: 64, height: 64,
                                                            observingHeapBytes: { failedSizes.append($0) }))
        XCTAssertEqual(failedSizes.first, large.planned)
        XCTAssertEqual(failedSizes.max(), failedSizes.last)
        XCTAssertThrowsError(try advance(64, 64, false))
        XCTAssertEqual(current?.width, 32)
        XCTAssertEqual(shared.snapshot.currentEstimatedByteCount, firstBytes)
        do {
            let retained = try XCTUnwrap(current)
            XCTAssertThrowsError(try advance(64, 64, true))
            XCTAssertTrue(current === retained)
            XCTAssertEqual(shared.snapshot.currentEstimatedByteCount, firstBytes)
        }
        try advance(64, 64, true)
        let secondBytes = try XCTUnwrap(current).allocatedByteCount
        XCTAssertEqual(current?.width, 64)
        XCTAssertEqual(shared.snapshot.currentEstimatedByteCount, secondBytes)
        try advance(32, 32, true)
        XCTAssertEqual(current?.width, 32)
        XCTAssertEqual(shared.snapshot.currentEstimatedByteCount, firstBytes)
        XCTAssertThrowsError(try advance(16_384, 16_384, true))
        XCTAssertEqual(current?.width, 32)
        XCTAssertEqual(shared.snapshot.currentEstimatedByteCount, firstBytes)
        current = nil
        XCTAssertEqual(shared.snapshot.liveLeaseCount, 0)
    }

    func testExternalTextureRemainsChargedDuringResizeRecovery() async throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device is required") }
        let probe = try SceneSnapshotRenderTargetSet(device: device, colorPixelFormat: .bgra8Unorm_srgb,
                                                     width: 64, height: 64, allocationBudgetBytes: 1_048_576)
        let cap = probe.allocatedByteCount
        let shared = try budget(cap)
        let workingSet = try NativeSceneSnapshotWorkingSet(rendererBudget: rendererBudget(),
            maximumTargetAllocationBytes: cap, maximumTargetResidencyBytes: cap, sharedBudget: shared)
        var current: SceneSnapshotRenderTargetSet? = try .init(device: device, colorPixelFormat: .bgra8Unorm_srgb,
            width: 64, height: 64, allocationBudgetBytes: cap, residencyBudget: workingSet.targetBudget)
        var texture: (any MTLTexture)? = try XCTUnwrap(current).colorTexture
        XCTAssertThrowsError(try SnapshotTargetRecovery.resize(current: &current, width: 32, height: 32,
                                                               device: device, workingSet: workingSet,
                                                               submissionsDrained: true))
        XCTAssertNotNil(texture)
        XCTAssertEqual(shared.snapshot.currentEstimatedByteCount, cap)
        current = nil
        let blocked = try await shared.waitForDrain(timeout: .milliseconds(10))
        XCTAssertNil(blocked)
        withExtendedLifetime(texture) {
            XCTAssertNotNil(texture)
            XCTAssertEqual(workingSet.targetBudget.reservedByteCount, cap)
            XCTAssertEqual(shared.snapshot.currentEstimatedByteCount, cap)
        }
        texture = nil
        let drained = try await shared.waitForDrain(timeout: .milliseconds(500))
        XCTAssertNotNil(drained)
        XCTAssertEqual(workingSet.targetBudget.reservedByteCount, 0)
        XCTAssertEqual(shared.snapshot.liveLeaseCount, 0)
    }

    func testRendererAndResizedTargetRetireWithNativeHost() async throws {
        guard let device = MTLCreateSystemDefaultDevice(), let gate = device.makeSharedEvent() else {
            throw XCTSkip("Metal and shared events are required")
        }
        defer { gate.signaledValue = 1 }
        let resource = try mesh()
        let planned = try SceneSnapshotRenderer.admittedLogicalResourceBytes([resource], budget: rendererBudget())
        let shared = try budget(1_048_576)
        let workingSet = try NativeSceneSnapshotWorkingSet(rendererBudget: rendererBudget(),
                                                          maximumTargetAllocationBytes: 262_144,
                                                          maximumTargetResidencyBytes: 524_288,
                                                          sharedBudget: shared)
        let owner = SnapshotRendererOwner(meshes: [resource], device: device, workingSet: workingSet)
        let subsystem = EngineSubsystem(identifier: "snapshot-renderer", start: { try owner.start() },
                                        stop: { owner.stop() })
        let runtime = try makeNativeSnapshotRuntime(configuration: .nativeLab, rendererSubsystem: subsystem)
        let lifecycle = NativeHostLifecycle(runtime: runtime)
        try lifecycle.start()
        var renderer: SceneSnapshotRenderer? = try XCTUnwrap(owner.renderer)
        XCTAssertEqual(renderer?.logicalResourceByteCount, planned)
        XCTAssertEqual(shared.snapshot.resident.logicalByteCount, planned)
        let handle = try runtime.retainResource(XCTUnwrap(renderer))
        var targets: SceneSnapshotRenderTargetSet? = try .init(
            device: device, colorPixelFormat: .bgra8Unorm_srgb, width: 32, height: 32,
            allocationBudgetBytes: workingSet.maximumTargetAllocationBytes, residencyBudget: workingSet.targetBudget)
        let firstBytes = try XCTUnwrap(targets).allocatedByteCount
        XCTAssertEqual(shared.snapshot.currentEstimatedByteCount, planned + firstBytes)
        targets = try XCTUnwrap(targets).resized(width: 64, height: 64)
        let targetBytes = try XCTUnwrap(targets).allocatedByteCount
        XCTAssertEqual(shared.snapshot.currentEstimatedByteCount, planned + targetBytes)
        let frame = try XCTUnwrap(renderer).beginFrame()
        try frame.wait(for: gate, value: 1)
        _ = try XCTUnwrap(renderer).encode(snapshot: view(), viewIdentifier: .init(rawValue: 1)!,
                                                      renderTargets: XCTUnwrap(targets), frame: frame)
        let ticket = try XCTUnwrap(lifecycle.submissions.reserve())
        XCTAssertTrue(try lifecycle.submissions.submit(ticket, committing: { try frame.submit() }))
        try frame.addCompletedHandler { _, _ in lifecycle.submissions.complete(ticket) }
        targets = nil
        renderer = nil
        guard case .waitingForFrames = await lifecycle.shutdown(timeout: 0) else {
            return XCTFail("A pending frame must retain the host resources")
        }
        XCTAssertNotNil(handle.resource)
        XCTAssertEqual(shared.snapshot.currentEstimatedByteCount, planned + targetBytes)
        gate.signaledValue = 1
        try frame.waitUntilCompleted()
        guard case let .stopped(released, frames, _) = await lifecycle.shutdown(timeout: 2) else {
            return XCTFail("Retired frame should allow host shutdown")
        }
        XCTAssertEqual(released, 1)
        XCTAssertEqual(frames.submittedCount, 1)
        XCTAssertEqual(frames.retiredCount, 1)
        XCTAssertNil(handle.resource)
        // A retained-reference command can still hold a target through its
        // completion callback. Require both ledgers to drain after it returns.
        let drained = try await shared.waitForDrain(timeout: .milliseconds(500))
        XCTAssertNotNil(drained)
        XCTAssertEqual(workingSet.targetBudget.reservedByteCount, 0)
        XCTAssertEqual(shared.snapshot.liveLeaseCount, 0)
        XCTAssertEqual(shared.snapshot.currentEstimatedByteCount, 0)
    }
}
