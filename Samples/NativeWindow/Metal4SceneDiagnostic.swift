import AegisCore
import AegisMetal
import AegisPlatform
import CryptoKit
import Foundation
import Metal

/// A diagnostic over SnapshotLabScene's existing rigid content. Every readback
/// is offscreen. "passed" means parity on this device, never qualification.
@MainActor
enum Metal4SceneDiagnostic {
    struct Sample: Encodable {
        let tick, width, height: Int
        let ordinaryCPUMs, ordinaryGPUMs, metal4CPUMs, metal4GPUMs: Double
        let ordinarySHA256, metal4SHA256: String
        let ordinaryPixels, metal4Pixels: Data?
    }

    struct FailedPair: Encodable {
        struct Readback: Encodable {
            let sha256: String
            let instances, draws, triangles: Int
            let cpuMs, gpuMs: Double
            let pixels: Data?
        }

        let tick, width, height: Int
        let ordinary, metal4: Readback?
    }

    struct Report: Encodable {
        let schemaVersion = 1
        let workload = "snapshot-lab-rigid-opaque-resolve-v1"
        let qualification = "not_qualified"
        let mode = "native_offscreen_bgra8_srgb"
        let presentedFrames = 0
        let hardware: NativeHardwareReport
        let probe: NativeMetal4Diagnostic.Report
        let apiAvailability, deviceSupport: [String: TechniqueCatalog.Fact]
        var status = NativeMetal4Diagnostic.Status.failed
        var stage = "device"
        var fallback = "not_run"
        let injectMismatch: Bool
        var failure: String?
        var failedPair: FailedPair?
        var referenceSHA256: String?
        var injectedUnavailableSHA256, injectedRefusalSHA256, restartSHA256: String?
        var rendererBytes, peakOrdinaryHeapBytes, peakMetal4HeapBytes: Int?
        var remainingHeapBytes: Int?
        var ordinaryReadbacks = 0
        var metal4Readbacks = 0
        var reuses = 0
        var samples = [Sample]()
        var memory = [MetalMemorySample]()
    }

    private static let format = MTLPixelFormat.bgra8Unorm_srgb
    private static let clear = MTLClearColorMake(0.015, 0.04, 0.09, 1)
    private static let view = SnapshotLabScene.viewID
    private static let checkpoints = [12, 71, 72, 131, 132, 191]

    private struct Frame {
        let pixels: Data
        let stats: SceneSnapshotRenderStatistics
        let cpu, gpu: Double
        var hash: String { SHA256.hash(data: pixels).map { String(format: "%02x", $0) }.joined() }
    }

    private static func failure(_ ordinary: Frame?, _ metal4: Frame?, tick: Int, generation: Generation,
                                includePixels: Bool) -> FailedPair {
        func readback(_ item: Frame) -> FailedPair.Readback {
            .init(sha256: item.hash, instances: item.stats.submittedInstances, draws: item.stats.drawCalls,
                  triangles: item.stats.submittedTriangles, cpuMs: item.cpu, gpuMs: item.gpu,
                  pixels: includePixels ? item.pixels : nil)
        }
        return FailedPair(tick: tick, width: generation.output.width, height: generation.output.height,
                          ordinary: ordinary.map(readback), metal4: metal4.map(readback))
    }

    @MainActor
    private struct Generation {
        let targets: SceneSnapshotRenderTargetSet
        let output: any MTLTexture
        let poison: Data

        init(device: any MTLDevice, ledger: SceneSnapshotRenderTargetResidencyBudget,
             previous: Generation? = nil, width: Int = 640, candidate: Bool = false) throws {
            let height = width * 9 / 16
            if let previous {
                targets = try previous.targets.resized(width: width, height: height)
            } else {
                targets = try SceneSnapshotRenderTargetSet(
                    device: device, colorPixelFormat: format, width: width, height: height,
                    allocationBudgetBytes: 8 << 20, residencyBudget: ledger
                )
            }
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: format, width: width, height: height, mipmapped: false
            )
            descriptor.storageMode = .shared
            descriptor.usage = .renderTarget
            guard let texture = device.makeTexture(descriptor: descriptor) else { throw RenderError.resources }
            output = texture
            poison = Data(repeating: candidate ? 0xa5 : 0x5a, count: width * height * 4)
        }

        private var region: MTLRegion { MTLRegionMake2D(0, 0, output.width, output.height) }

        func prime() {
            poison.withUnsafeBytes {
                output.replace(region: region, mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: output.width * 4)
            }
        }

        func read(_ stats: SceneSnapshotRenderStatistics, cpu: Double, gpu: Double) throws -> Frame {
            guard stats.submittedInstances == 3, stats.drawCalls == 3, stats.submittedTriangles > 0,
                  cpu.isFinite, cpu > 0, gpu.isFinite, gpu > 0 else { throw RenderError.resources }
            var bytes = Data(count: poison.count)
            bytes.withUnsafeMutableBytes {
                output.getBytes($0.baseAddress!, bytesPerRow: output.width * 4, from: region, mipmapLevel: 0)
            }
            guard bytes != poison else { throw RenderError.resources }
            return Frame(pixels: bytes, stats: stats, cpu: cpu, gpu: gpu)
        }
    }

    private static func snapshot(_ tick: Int) throws -> RenderSceneSnapshot {
        guard let snapshot = SnapshotLabScene.makeSnapshot(
            aspectRatio: 16.0 / 9, frameIdentifier: UInt64(tick), elapsedSeconds: Double(tick) / 60
        ) else { throw SnapshotLabSceneError.invalidFixture }
        return snapshot
    }

    private static func ordinary(_ renderer: SceneSnapshotRenderer, _ generation: Generation,
                                 _ scene: RenderSceneSnapshot) throws -> Frame {
        generation.prime()
        let start = DispatchTime.now().uptimeNanoseconds
        let frame = try renderer.beginFrame()
        let targets = generation.targets
        let stats = try renderer.encodeScheduled(snapshot: scene, viewIdentifier: view, renderTargets: targets,
                                                  pass: targets.makeRenderPassDescriptor(clearColor: clear), frame: frame)
        try renderer.encodeResolve(renderTargets: targets, to: generation.output, frame: frame)
        try frame.submit()
        let cpu = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
        let done = DispatchSemaphore(value: 0)
        try frame.addCompletedHandler { _, _ in done.signal() }
        guard done.wait(timeout: .now() + .seconds(3)) == .success,
              frame.status == .completed, frame.error == nil else { throw RenderError.resources }
        return try generation.read(stats, cpu: cpu, gpu: (frame.gpuEndTime - frame.gpuStartTime) * 1000)
    }

    @available(macOS 26.0, *)
    private static func candidate(_ graph: Metal4SnapshotGraph, _ generation: Generation,
                                  _ scene: RenderSceneSnapshot, expectReuse: Bool,
                                  changeClear: Bool = false) throws -> Frame {
        generation.prime()
        let start = DispatchTime.now().uptimeNanoseconds
        let work = try graph.submit(snapshot: scene, viewIdentifier: view, renderTargets: generation.targets,
                                    to: generation.output,
                                    clearColor: changeClear ? MTLClearColorMake(1, 0, 1, 1) : clear)
        let cpu = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
        let gpu = try work.wait()
        guard work.reusedStorage == expectReuse, graph.status.inFlight == 0 else { throw RenderError.resources }
        return try generation.read(work.statistics, cpu: cpu, gpu: gpu)
    }

    private static func fallback(_ renderer: SceneSnapshotRenderer, ledger: SceneSnapshotRenderTargetResidencyBudget,
                                 expected: String?, report: inout Report) throws -> String {
        try autoreleasepool {
            // Never hand an unconfirmed target or output to the ordinary queue.
            let fresh = try Generation(device: renderer.device, ledger: ledger)
            let frame = try ordinary(renderer, fresh, snapshot(12))
            report.ordinaryReadbacks += 1
            let hash = frame.hash
            guard expected == nil || expected == hash else { throw RenderError.resources }
            return hash
        }
    }

    @available(macOS 26.0, *)
    private static func pairs(_ renderer: SceneSnapshotRenderer, includePixels: Bool,
                              reference: String, normal: SceneSnapshotRenderTargetResidencyBudget,
                              pilot: SceneSnapshotRenderTargetResidencyBudget, report: inout Report) throws {
        let device = renderer.device
        let graph = try Metal4SnapshotGraph(renderer: renderer)
        defer { graph.stopAdmission() }
        var a = try Generation(device: device, ledger: normal)
        var b = try Generation(device: device, ledger: pilot, candidate: true)
        for tick in 0..<192 {
            try autoreleasepool {
                if tick == 72 || tick == 132 {
                    let width = tick == 72 ? 320 : 640
                    a = try Generation(device: device, ledger: normal, previous: a, width: width)
                    b = try Generation(device: device, ledger: pilot, previous: b, width: width, candidate: true)
                }
                let scene = try snapshot(tick)
                var baselineFrame, candidateFrame: Frame?
                do {
                    // Alternate submission order, preserving completed work
                    // even when the other backend fails before readback.
                    for useOrdinary in [tick.isMultiple(of: 2), !tick.isMultiple(of: 2)] {
                        if useOrdinary {
                            baselineFrame = try ordinary(renderer, a, scene)
                            report.ordinaryReadbacks += 1
                        } else {
                            candidateFrame = try candidate(graph, b, scene, expectReuse: tick > 0,
                                                   changeClear: report.injectMismatch && tick == 12)
                            report.metal4Readbacks += 1
                            if tick > 0 { report.reuses += 1 }
                        }
                    }
                } catch {
                    report.failedPair = failure(baselineFrame, candidateFrame, tick: tick, generation: a, includePixels: includePixels)
                    throw error
                }
                guard let baseline = baselineFrame, let test = candidateFrame, baseline.stats == test.stats,
                      baseline.pixels == test.pixels else {
                    report.failedPair = failure(baselineFrame, candidateFrame, tick: tick, generation: a, includePixels: includePixels)
                    report.failure = "parity_mismatch"
                    throw RenderError.resources
                }
                guard tick >= 12 else { return }
                let save = includePixels && checkpoints.contains(tick)
                report.samples.append(Sample(
                    tick: tick, width: a.output.width, height: a.output.height,
                    ordinaryCPUMs: baseline.cpu, ordinaryGPUMs: baseline.gpu,
                    metal4CPUMs: test.cpu, metal4GPUMs: test.gpu,
                    ordinarySHA256: baseline.hash, metal4SHA256: test.hash,
                    ordinaryPixels: save ? baseline.pixels : nil, metal4Pixels: save ? test.pixels : nil
                ))
                if checkpoints.contains(tick) { report.memory.append(MetalMemorySample(device: device)) }
            }
        }
        graph.stopAdmission()
        guard graph.status.isDrained, graph.status.cachedSlots == 0, !graph.status.failed,
              report.samples.first?.ordinarySHA256 == reference,
              report.samples.last?.ordinarySHA256 != reference else { throw RenderError.resources }
    }

    @available(macOS 26.0, *)
    private static func checkRecovery(_ renderer: SceneSnapshotRenderer, reference: String,
                                      normal: SceneSnapshotRenderTargetResidencyBudget,
                                      pilot: SceneSnapshotRenderTargetResidencyBudget,
                                      report: inout Report) throws {
        report.stage = "injected_feedback_refusal"
        let refused = try Metal4SnapshotGraph(renderer: renderer, rejectFeedback: true)
        try autoreleasepool {
            let generation = try Generation(device: renderer.device, ledger: pilot, candidate: true)
            do {
                _ = try candidate(refused, generation, snapshot(12), expectReuse: false)
                throw RenderError.resources
            } catch Metal4SnapshotGraph.Failure.rejected {
                guard refused.status.failed, refused.status.isDrained, refused.status.cachedSlots == 0 else {
                    throw RenderError.resources
                }
            }
        }
        report.injectedRefusalSHA256 = try fallback(renderer, ledger: normal, expected: reference, report: &report)
        report.stage = "restart"
        try autoreleasepool {
            let restarted = try Metal4SnapshotGraph(renderer: renderer)
            defer { restarted.stopAdmission() }
            let generation = try Generation(device: renderer.device, ledger: pilot, candidate: true)
            let frame = try candidate(restarted, generation, snapshot(12), expectReuse: false)
            report.metal4Readbacks += 1
            report.restartSHA256 = frame.hash
            guard report.restartSHA256 == reference else { throw RenderError.resources }
        }
    }

    // No raw device errors or local paths in machine-readable output.
    private static func diagnosticCode(_ error: Error) -> String {
        if #available(macOS 26.0, *), let failure = error as? Metal4SnapshotGraph.Failure {
            switch failure {
            case .gpu: return "invalid_gpu_feedback"
            case .rejected: return "feedback_rejected"
            case .timeout: return "feedback_timeout"
            case .unsupported: return "unsupported_scene"
            case .invalid: return "invalid_graph"
            }
        }
        if error is Metal4FrameScheduler.Failure { return "scheduler" }
        if error is SceneSnapshotRenderTargetError { return "target_generation" }
        if error is SceneSnapshotRendererError { return "snapshot" }
        return "diagnostic_failed"
    }

    static func run(includePixels: Bool, injectMismatch: Bool) -> Report {
        let device = MTLCreateSystemDefaultDevice()
        let hardware = NativeHardwareReport(device: device)
        let probe = NativeMetal4Diagnostic.runBound(device: device)
        let facts = hardware.techniqueEnvironment(engineRevision: "unqualified", workloadID: "snapshot-lab",
                                                  metal4Diagnostic: probe)
        var result = Report(hardware: hardware, probe: probe.report,
                            apiAvailability: facts.apiAvailability, deviceSupport: facts.deviceSupport,
                            injectMismatch: injectMismatch)
        guard let device else {
            result.status = .unavailable
            return result
        }
        measure(device: device, facts: facts, includePixels: includePixels, result: &result)
        return result
    }

    private static func measure(device: any MTLDevice, facts: TechniqueCatalog.Environment,
                                includePixels: Bool, result: inout Report) {
        do {
            result.stage = "baseline"
            guard let budget = SceneSnapshotRendererBudget(maximumMeshes: 3, maximumInstances: 3,
                maximumResourceBytes: 16 << 20, maximumTextures: 4, maximumDrawCalls: 3) else {
                throw RenderError.resources
            }
            let renderer = try SceneSnapshotRenderer(device: device, color: format,
                meshes: SnapshotLabScene.makeMeshes(), budget: budget)
            let normal = try SceneSnapshotRenderTargetResidencyBudget(maximumByteCount: 16 << 20)
            let pilot = try SceneSnapshotRenderTargetResidencyBudget(maximumByteCount: 16 << 20)
            defer {
                result.peakOrdinaryHeapBytes = normal.peakReservedByteCount
                result.peakMetal4HeapBytes = pilot.peakReservedByteCount
                result.remainingHeapBytes = normal.reservedByteCount + pilot.reservedByteCount
            }
            result.rendererBytes = renderer.logicalResourceByteCount
            let reference = try fallback(renderer, ledger: normal, expected: nil, report: &result)
            result.referenceSHA256 = reference

            func useOrdinaryIfNeeded(_ availability: NativeMetal4Diagnostic.Status, report: inout Report) throws -> String? {
                guard availability != .passed else { return nil }
                return try fallback(renderer, ledger: normal, expected: reference, report: &report)
            }

            result.stage = "availability"
            let supported = facts.apiAvailability["metal4.os"] == .available &&
                facts.apiAvailability["metal4.sdk"] == .available && facts.deviceAvailability == .available &&
                facts.deviceSupport["metal4.family"] == .supported &&
                facts.deviceSupport["metal4.command_queue"] == .supported && facts.commandQueueAvailability == .available
            let decision = result.probe.status == .passed && !supported ? .failed : result.probe.status
            if decision != .passed {
                result.fallback = "failed"
                _ = try useOrdinaryIfNeeded(decision, report: &result)
                result.status = decision
                result.fallback = "ordinary"
                return
            }
            guard #available(macOS 26.0, *) else { throw RenderError.resources }
            do {
                result.injectedUnavailableSHA256 = try useOrdinaryIfNeeded(.unavailable, report: &result)
                try checkRecovery(renderer, reference: reference, normal: normal, pilot: pilot, report: &result)
                result.stage = "paired_graph"
                try autoreleasepool {
                    try pairs(renderer, includePixels: includePixels, reference: reference,
                              normal: normal, pilot: pilot, report: &result)
                }
                guard !result.injectMismatch else {
                    result.failure = "missed_injected_mismatch"
                    throw RenderError.resources
                }
                result.stage = "drain"
                guard normal.reservedByteCount == 0, pilot.reservedByteCount == 0 else { throw RenderError.resources }
            } catch {
                result.failure = result.failure ?? diagnosticCode(error)
                result.fallback = "failed"
                _ = try fallback(renderer, ledger: normal, expected: reference, report: &result)
                result.fallback = "ordinary"
                return
            }
            result.stage = "complete"
            result.status = .passed
        } catch {
            result.status = .failed
            result.failure = result.failure ?? diagnosticCode(error)
        }
    }
}
